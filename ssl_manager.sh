#!/usr/bin/env bash
# ssl_manager.sh — Auto SSL Certificate Manager  Orchestrator v1.0.0
# Runs daily at 06:00 via cron/systemd timer. Checks all TLS certs in domains.conf.
# Auto-renews Let's Encrypt certs near expiry. Alerts via Email/Slack/Teams/PagerDuty.
# Usage: ./ssl_manager.sh [--dry-run] [--verbose] [--force] [--domain=NAME]
#                         [--backup] [--check]
# Cron:  0 6 * * * /usr/local/bin/sslmanager/ssl_manager.sh
# Timer: systemctl enable --now sslmanager.timer
set -euo pipefail
trap '_on_error $LINENO "$BASH_COMMAND"' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Error handler ─────────────────────────────────────────────────────────────
_on_error() {
    local line="$1" cmd="$2"
    local msg="Fatal error at line ${line}: ${cmd}"
    if declare -f log &>/dev/null; then
        log "ERROR" "ORCHESTRATOR" "$msg"
    else
        echo "[ERROR] [ORCHESTRATOR] ${msg}" >&2
    fi
    exit 1
}

# ── Source configuration ──────────────────────────────────────────────────────
CONFIG_FILE="${SCRIPT_DIR}/config.conf"
[[ -f "$CONFIG_FILE" ]] || { echo "[FATAL] config.conf not found at ${CONFIG_FILE}" >&2; exit 1; }
# shellcheck source=config.conf
source "$CONFIG_FILE"

# ── Source modules ────────────────────────────────────────────────────────────
for _mod in alert_engine check_expiry renew_letsencrypt notify_expiry \
            reload_webserver verify_renewal backup_certs; do
    _path="${SCRIPT_DIR}/modules/${_mod}.sh"
    [[ -f "$_path" ]] || { echo "[FATAL] Module missing: ${_path}" >&2; exit 1; }
    # shellcheck disable=SC1090
    source "$_path"
done

# ── Runtime flags ─────────────────────────────────────────────────────────────
DRY_RUN=false; VERBOSE=false; FORCE=false; ONLY_DOMAIN=""; DO_BACKUP=false

for _arg in "$@"; do
    case "$_arg" in
        --dry-run)  DRY_RUN=true  ;;
        --verbose)  VERBOSE=true  ;;
        --force)    FORCE=true    ;;
        --domain=*) ONLY_DOMAIN="${_arg#*=}" ;;
        --backup)   DO_BACKUP=true ;;
        --check)    ;;   # --check is the default mode; accepted for explicitness
    esac
done

# ── Colours (terminal only) ───────────────────────────────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    CYAN='\033[0;36m'; AMBER='\033[0;33m'; BOLD='\033[1m'; RESET='\033[0m'
    MAGENTA='\033[0;35m'; BLUE='\033[0;34m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; AMBER=''; BOLD=''; RESET=''
    MAGENTA=''; BLUE=''
fi

# ── Initialise directories ────────────────────────────────────────────────────
$DRY_RUN || {
    mkdir -p "$LOG_DIR" "$STATE_DIR" "$COOLDOWN_DIR" "$RENEWALS_DIR"
    chmod 750 "$STATE_DIR" "$COOLDOWN_DIR" "$RENEWALS_DIR"
}

# ── Logging ───────────────────────────────────────────────────────────────────
RUN_START=$(date +%s)
RUN_ID=$(date '+%Y%m%d_%H%M%S')
HOSTNAME_DISPLAY="$(hostname -s 2>/dev/null || echo unknown)"

_sev_colour() {
    case "${1^^}" in
        ERROR|CRITICAL|EXPIRED) echo "$RED"    ;;
        URGENT)                 echo "$AMBER"  ;;
        WARNING|WARN)           echo "$YELLOW" ;;
        OK)                     echo "$GREEN"  ;;
        *)                      echo "$RESET"  ;;
    esac
}

log() {
    local level="$1" module="$2" msg="$3"
    local ts entry colour
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    entry="[${ts}] [${module}] [${level}] ${msg}"
    $DRY_RUN || echo "$entry" >> "$LOG_FILE"
    if [[ -t 1 ]] || $VERBOSE; then
        colour=$(_sev_colour "$level")
        echo -e "${colour}${entry}${RESET}"
    fi
}

# ── Lock file ─────────────────────────────────────────────────────────────────
LOCK_FILE="${STATE_DIR}/ssl_manager.lock"

acquire_lock() {
    if [[ -f "$LOCK_FILE" ]]; then
        local old_pid
        old_pid=$(cat "$LOCK_FILE" 2>/dev/null || echo 0)
        if kill -0 "$old_pid" 2>/dev/null; then
            log "WARN" "LOCK" "Another instance running (PID ${old_pid}) — exiting"
            exit 0
        else
            log "WARN" "LOCK" "Stale lock from PID ${old_pid}, removing"
            $DRY_RUN || rm -f "$LOCK_FILE"
        fi
    fi
    $DRY_RUN || echo $$ > "$LOCK_FILE"
    log "OK" "LOCK" "Acquired lock (PID $$)"
}

release_lock() {
    $DRY_RUN || rm -f "$LOCK_FILE"
}
trap 'release_lock' EXIT

# ════════════════════════════════════════════════════════════════════════════
# DOMAIN RESULTS AGGREGATION
# ════════════════════════════════════════════════════════════════════════════

declare -a ALL_RESULTS=()
RESULT_FILE="${STATE_DIR}/results_${RUN_ID}.txt"
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0
RENEWED_COUNT=0; RENEWAL_FAILED_COUNT=0

# Add a domain result — format: domain|port|type|status|expiry_date|days_remaining|email
add_domain_result() {
    local domain="$1" port="$2" type="$3" status="$4"
    local expiry_date="${5:-}" days_remaining="${6:--}" email="${7:-}"
    local entry="${domain}|${port}|${type}|${status}|${expiry_date}|${days_remaining}|${email}"
    ALL_RESULTS+=("$entry")
    $DRY_RUN || echo "$entry" >> "$RESULT_FILE"

    case "${status^^}" in
        OK)          STATUS_OK_COUNT=$(( STATUS_OK_COUNT + 1 ))                     ;;
        WARNING)     STATUS_WARNING_COUNT=$(( STATUS_WARNING_COUNT + 1 ))           ;;
        URGENT)      STATUS_URGENT_COUNT=$(( STATUS_URGENT_COUNT + 1 ))             ;;
        CRITICAL)    STATUS_CRITICAL_COUNT=$(( STATUS_CRITICAL_COUNT + 1 ))         ;;
        EXPIRED)     STATUS_EXPIRED_COUNT=$(( STATUS_EXPIRED_COUNT + 1 ))           ;;
        UNREACHABLE|PARSE_ERROR)
                     STATUS_UNREACHABLE_COUNT=$(( STATUS_UNREACHABLE_COUNT + 1 ))   ;;
    esac
}

# ════════════════════════════════════════════════════════════════════════════
# LIBRARY BOUNDARY — when sourced (e.g., by tests), stop here.
# Functions defined above are available to the caller.
# ════════════════════════════════════════════════════════════════════════════
[[ "${BASH_SOURCE[0]}" != "${0}" ]] && return 0

# ════════════════════════════════════════════════════════════════════════════
# BANNER
# ════════════════════════════════════════════════════════════════════════════

if [[ -t 1 ]] || $VERBOSE; then
    echo -e "${BOLD}${CYAN}"
    cat <<'BANNER'
╔══════════════════════════════════════════════════════════════════╗
║    Auto SSL Certificate Manager  —  v1.0.0                      ║
║    RHEL 9 / Rocky Linux / Ubuntu / Any systemd Linux             ║
╚══════════════════════════════════════════════════════════════════╝
BANNER
    echo -e "${RESET}"
fi

log "INFO" "ORCHESTRATOR" "Run ${RUN_ID} started on ${HOSTNAME_DISPLAY}"
$DRY_RUN && log "WARN" "ORCHESTRATOR" "DRY-RUN mode — no changes, no alerts sent"

acquire_lock

# ── Rotate own logs ───────────────────────────────────────────────────────────
$DRY_RUN || find "$LOG_DIR" -name "*.log" -mtime +"${LOG_MAX_DAYS:-30}" -delete 2>/dev/null || true
$DRY_RUN || find "$STATE_DIR" -name "results_*.txt" -mtime +7 -delete 2>/dev/null || true

# ════════════════════════════════════════════════════════════════════════════
# BACKUP MODE (--backup)
# ════════════════════════════════════════════════════════════════════════════

if $DO_BACKUP; then
    log "INFO" "ORCHESTRATOR" "Backup mode — running certificate backup"
    module_backup_certs
    log "OK" "ORCHESTRATOR" "Backup complete"
    exit 0
fi

# ════════════════════════════════════════════════════════════════════════════
# READ domains.conf AND CHECK EACH DOMAIN
# ════════════════════════════════════════════════════════════════════════════

[[ -f "${DOMAINS_CONF}" ]] || {
    log "ERROR" "ORCHESTRATOR" "domains.conf not found: ${DOMAINS_CONF}"
    exit 1
}

DOMAIN_COUNT=0

while IFS= read -r line || [[ -n "$line" ]]; do
    # Skip comments and blank lines
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue

    # Parse: domain:port:type:email
    IFS=':' read -r _domain _port _type _email <<< "$line"
    _domain="${_domain// /}"; _port="${_port// /}"
    _type="${_type// /}";     _email="${_email// /}"

    [[ -z "$_domain" ]] && continue
    _port="${_port:-443}"
    _type="${_type:-letsencrypt}"
    _email="${_email:-${ALERT_EMAIL:-}}"

    # Filter when --domain= is specified
    [[ -n "$ONLY_DOMAIN" && "$ONLY_DOMAIN" != "$_domain" ]] && continue

    DOMAIN_COUNT=$(( DOMAIN_COUNT + 1 ))
    log "INFO" "ORCHESTRATOR" "▶  Checking: ${_domain}:${_port} (${_type})"

    check_domain_expiry "$_domain" "$_port" "$_type" "$_email"

done < "${DOMAINS_CONF}"

log "INFO" "ORCHESTRATOR" "Checked ${DOMAIN_COUNT} domain(s)"

# ════════════════════════════════════════════════════════════════════════════
# AUTO-RENEW — Let's Encrypt domains within renewal threshold
# ════════════════════════════════════════════════════════════════════════════

if [[ "${AUTO_RENEW:-true}" == "true" ]] && ! $DRY_RUN; then
    log "INFO" "ORCHESTRATOR" "Evaluating domains for auto-renewal..."
    _renewal_threshold="${RENEWAL_THRESHOLD:-30}"

    for _result in "${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r _domain _port _type _status _expiry _days _email <<< "$_result"

        [[ "$_type" != "letsencrypt" ]] && continue
        case "${_status^^}" in
            OK|UNREACHABLE|PARSE_ERROR) continue ;;
        esac

        if [[ "$_days" =~ ^-?[0-9]+$ ]] && (( _days <= _renewal_threshold )); then
            log "INFO" "ORCHESTRATOR" "▶  Auto-renewing: ${_domain} (${_days}d remaining)"
            if module_renew_letsencrypt "$_domain" "$_email"; then
                RENEWED_COUNT=$(( RENEWED_COUNT + 1 ))
                log "OK" "ORCHESTRATOR" "✔  Renewed: ${_domain}"
            else
                RENEWAL_FAILED_COUNT=$(( RENEWAL_FAILED_COUNT + 1 ))
                log "ERROR" "ORCHESTRATOR" "✘  Renewal FAILED: ${_domain}"
            fi
        fi
    done
fi

# ════════════════════════════════════════════════════════════════════════════
# ALERT DISPATCH
# ════════════════════════════════════════════════════════════════════════════

log "INFO" "ORCHESTRATOR" "Results — OK:${STATUS_OK_COUNT} WARNING:${STATUS_WARNING_COUNT} URGENT:${STATUS_URGENT_COUNT} CRITICAL:${STATUS_CRITICAL_COUNT} EXPIRED:${STATUS_EXPIRED_COUNT} UNREACHABLE:${STATUS_UNREACHABLE_COUNT}"

_dispatch_ssl_alerts

# ════════════════════════════════════════════════════════════════════════════
# DAILY STATUS REPORT
# ════════════════════════════════════════════════════════════════════════════

if [[ "${SEND_DAILY_REPORT:-true}" == "true" ]] && ! $DRY_RUN; then
    _send_daily_status_report
fi

# ════════════════════════════════════════════════════════════════════════════
# SUMMARY
# ════════════════════════════════════════════════════════════════════════════

RUN_END=$(date +%s)
RUN_DURATION=$(( RUN_END - RUN_START ))

log "OK" "ORCHESTRATOR" "Run ${RUN_ID} complete in ${RUN_DURATION}s"

if [[ -t 1 ]] || $VERBOSE; then
    echo -e "\n${BOLD}${GREEN}══════ SSL Check Summary ══════${RESET}"
    printf "  %s%-16s%s %d\n" "$GREEN"  "OK"           "$RESET" "$STATUS_OK_COUNT"
    printf "  %s%-16s%s %d\n" "$YELLOW" "WARNING"       "$RESET" "$STATUS_WARNING_COUNT"
    printf "  %s%-16s%s %d\n" "$AMBER"  "URGENT"        "$RESET" "$STATUS_URGENT_COUNT"
    printf "  %s%-16s%s %d\n" "$RED"    "CRITICAL"      "$RESET" "$STATUS_CRITICAL_COUNT"
    printf "  %s%-16s%s %d\n" "$RED"    "EXPIRED"       "$RESET" "$STATUS_EXPIRED_COUNT"
    printf "  %s%-16s%s %d\n" "$CYAN"   "UNREACHABLE"   "$RESET" "$STATUS_UNREACHABLE_COUNT"
    printf "  %-16s %d\n"     "Renewed"                          "$RENEWED_COUNT"
    (( RENEWAL_FAILED_COUNT > 0 )) && \
        printf "  %s%-16s%s %d\n" "$RED" "Renew FAILED" "$RESET" "$RENEWAL_FAILED_COUNT"
    printf "  %-16s %ds\n"    "Duration"                         "$RUN_DURATION"
    echo ""
fi
