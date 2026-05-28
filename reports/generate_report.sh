#!/usr/bin/env bash
# reports/generate_report.sh — On-demand SSL Status Report  v1.0.0
# Reads domain results from the latest state file and emails a full HTML report.
# Can also be run on-demand to get an immediate status snapshot.
# Usage: bash generate_report.sh [--dry-run] [--verbose] [--stdout]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

CONFIG_FILE="${ROOT_DIR}/config.conf"
[[ -f "$CONFIG_FILE" ]] || { echo "[FATAL] config.conf not found" >&2; exit 1; }
# shellcheck source=../config.conf
source "$CONFIG_FILE"

# shellcheck disable=SC1090
source "${ROOT_DIR}/modules/alert_engine.sh"
# shellcheck disable=SC1090
source "${ROOT_DIR}/modules/notify_expiry.sh"
# shellcheck disable=SC1090
source "${ROOT_DIR}/modules/check_expiry.sh"

DRY_RUN=false; VERBOSE=false; STDOUT=false
for _arg in "$@"; do
    case "$_arg" in
        --dry-run) DRY_RUN=true  ;;
        --verbose) VERBOSE=true  ;;
        --stdout)  STDOUT=true   ;;
    esac
done

if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    CYAN='\033[0;36m'; AMBER='\033[0;33m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; AMBER=''; BOLD=''; RESET=''
fi

LOG_DIR="${LOG_DIR:-/var/log/sslmanager}"
COOLDOWN_DIR="${COOLDOWN_DIR:-/var/lib/sslmanager/cooldowns}"
RUN_ID="report_$(date '+%Y%m%d_%H%M%S')"
HOSTNAME_DISPLAY="$(hostname -s 2>/dev/null || echo unknown)"
LOG_FILE="${LOG_DIR}/report.log"
mkdir -p "$LOG_DIR" "$COOLDOWN_DIR" 2>/dev/null || true

log() {
    local level="$1" module="$2" msg="$3"
    local ts; ts=$(date '+%Y-%m-%d %H:%M:%S')
    local entry="[${ts}] [${module}] [${level}] ${msg}"
    $DRY_RUN || echo "$entry" >> "$LOG_FILE" 2>/dev/null || true
    [[ -t 1 ]] || $VERBOSE && echo "$entry"
    return 0
}

log "INFO" "REPORT" "Generating on-demand status report..."

# Re-check all domains fresh
declare -a ALL_RESULTS=()
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0

add_domain_result() {
    local domain="$1" port="$2" type="$3" status="$4"
    local expiry_date="${5:-}" days_remaining="${6:--}" email="${7:-}"
    ALL_RESULTS+=("${domain}|${port}|${type}|${status}|${expiry_date}|${days_remaining}|${email}")
    case "${status^^}" in
        OK)          STATUS_OK_COUNT=$(( STATUS_OK_COUNT + 1 ))                    ;;
        WARNING)     STATUS_WARNING_COUNT=$(( STATUS_WARNING_COUNT + 1 ))          ;;
        URGENT)      STATUS_URGENT_COUNT=$(( STATUS_URGENT_COUNT + 1 ))            ;;
        CRITICAL)    STATUS_CRITICAL_COUNT=$(( STATUS_CRITICAL_COUNT + 1 ))        ;;
        EXPIRED)     STATUS_EXPIRED_COUNT=$(( STATUS_EXPIRED_COUNT + 1 ))          ;;
        UNREACHABLE|PARSE_ERROR)
                     STATUS_UNREACHABLE_COUNT=$(( STATUS_UNREACHABLE_COUNT + 1 ))  ;;
    esac
}

DOMAINS_CONF="${DOMAINS_CONF:-${ROOT_DIR}/domains.conf}"

[[ -f "$DOMAINS_CONF" ]] || { echo "[FATAL] domains.conf not found: ${DOMAINS_CONF}" >&2; exit 1; }

while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue

    IFS=':' read -r _domain _port _type _email <<< "$line"
    _domain="${_domain// /}"; _port="${_port// /}"
    _type="${_type// /}";     _email="${_email// /}"
    [[ -z "$_domain" ]] && continue

    _port="${_port:-443}"
    _type="${_type:-letsencrypt}"
    _email="${_email:-${ALERT_EMAIL:-}}"

    check_domain_expiry "$_domain" "$_port" "$_type" "$_email"
done < "$DOMAINS_CONF"

log "INFO" "REPORT" "Checked ${#ALL_RESULTS[@]} domain(s)"

# Print table to stdout if requested
if $STDOUT; then
    printf "%-40s %-6s %-14s %-12s %-30s %s\n" \
        "DOMAIN" "PORT" "TYPE" "STATUS" "EXPIRY DATE" "DAYS"
    printf '%s\n' "$(printf '─%.0s' {1..110})"
    for r in "${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
        printf "%-40s %-6s %-14s %-12s %-30s %s\n" \
            "$domain" "$port" "$type" "$status" "${expiry_date:-—}" "${days_remaining:-—}"
    done
fi

# Send email report
_send_daily_status_report

log "OK" "REPORT" "Report complete"
