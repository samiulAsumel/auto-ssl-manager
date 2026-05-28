#!/usr/bin/env bash
# scripts/health_check.sh — Operational Health Check  v1.0.0
# Nagios/Icinga/Zabbix compatible exit codes: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# Usage: bash health_check.sh [--json] [--verbose]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

CONFIG_FILE="${ROOT_DIR}/config.conf"
[[ -f "$CONFIG_FILE" ]] || { echo "UNKNOWN: config.conf not found"; exit 3; }
# shellcheck source=../config.conf
source "$CONFIG_FILE"

JSON=false; VERBOSE=false
for _arg in "$@"; do
    case "$_arg" in
        --json)    JSON=true    ;;
        --verbose) VERBOSE=true ;;
    esac
done

OVERALL_STATUS="OK"
OVERALL_EXIT=0
declare -a ISSUES=()
declare -a DETAILS=()

_jesc_hc() { printf '%s' "$1" | sed 's/"/\\"/g'; }

_check() {
    local label="$1" status="$2" detail="$3"
    DETAILS+=("{\"check\":\"$(_jesc_hc "${label}")\",\"status\":\"${status}\",\"detail\":\"$(_jesc_hc "${detail}")\"}")
    case "$status" in
        CRITICAL)
            OVERALL_STATUS="CRITICAL"; OVERALL_EXIT=2
            ISSUES+=("CRITICAL: ${label} — ${detail}")
            ;;
        WARNING)
            [[ "$OVERALL_STATUS" == "OK" ]] && { OVERALL_STATUS="WARNING"; OVERALL_EXIT=1; }
            [[ "$OVERALL_STATUS" != "CRITICAL" ]] && OVERALL_EXIT=1
            ISSUES+=("WARNING: ${label} — ${detail}")
            ;;
    esac
    $VERBOSE && echo "  [${status}] ${label}: ${detail}"
}

# ── Check 1: ssl_manager.sh exists and is executable ─────────────────────────
if [[ -x "${ROOT_DIR}/ssl_manager.sh" ]] || [[ -x "/usr/local/bin/sslmanager/ssl_manager.sh" ]]; then
    _check "ssl_manager_script" "OK" "ssl_manager.sh is present and executable"
else
    _check "ssl_manager_script" "CRITICAL" "ssl_manager.sh not found or not executable"
fi

# ── Check 2: config.conf readable ────────────────────────────────────────────
if [[ -r "$CONFIG_FILE" ]] || [[ -r "/etc/sslmanager/config.conf" ]]; then
    _check "config_file" "OK" "config.conf is readable"
else
    _check "config_file" "WARNING" "config.conf not readable — check permissions"
fi

# ── Check 3: domains.conf exists and is non-empty ────────────────────────────
DOMAINS_FILE="${DOMAINS_CONF:-${ROOT_DIR}/domains.conf}"
if [[ ! -f "$DOMAINS_FILE" ]]; then
    _check "domains_conf" "WARNING" "domains.conf not found at ${DOMAINS_FILE}"
else
    local_domain_count=0
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line//[[:space:]]/}" ]] && continue
        (( local_domain_count++ )) || true
    done < "$DOMAINS_FILE"
    if (( local_domain_count == 0 )); then
        _check "domains_conf" "WARNING" "domains.conf exists but contains no domains"
    else
        _check "domains_conf" "OK" "${local_domain_count} domain(s) configured"
    fi
fi

# ── Check 4: openssl available ────────────────────────────────────────────────
if command -v openssl &>/dev/null; then
    _check "openssl" "OK" "openssl found: $(openssl version 2>/dev/null | head -1)"
else
    _check "openssl" "CRITICAL" "openssl not found — cert checking disabled"
fi

# ── Check 5: certbot available (only warn, not critical) ─────────────────────
if command -v "${CERTBOT_PATH:-certbot}" &>/dev/null; then
    _check "certbot" "OK" "certbot found: $(${CERTBOT_PATH:-certbot} --version 2>/dev/null | head -1)"
elif [[ "${AUTO_RENEW:-true}" == "true" ]]; then
    _check "certbot" "WARNING" "certbot not found but AUTO_RENEW=true — auto-renewal disabled"
else
    _check "certbot" "OK" "certbot not found but AUTO_RENEW=false — not required"
fi

# ── Check 6: recent log activity ─────────────────────────────────────────────
LOG_FILE_PATH="${LOG_DIR:-/var/log/sslmanager}/ssl_manager.log"
if [[ -f "$LOG_FILE_PATH" ]]; then
    last_run_ago=$(( ($(date +%s) - $(stat -c '%Y' "$LOG_FILE_PATH" 2>/dev/null || echo 0)) / 3600 ))
    if (( last_run_ago > 48 )); then
        _check "last_run" "WARNING" "Log file not updated in ${last_run_ago}h — check scheduler"
    else
        _check "last_run" "OK" "Log updated ${last_run_ago}h ago"
    fi
else
    _check "last_run" "WARNING" "No log file found — has ssl_manager.sh been run yet?"
fi

# ── Check 7: state directory writable ────────────────────────────────────────
STATE_PATH="${STATE_DIR:-/var/lib/sslmanager}"
if [[ -d "$STATE_PATH" && -w "$STATE_PATH" ]]; then
    _check "state_dir" "OK" "${STATE_PATH} is writable"
elif [[ ! -d "$STATE_PATH" ]]; then
    _check "state_dir" "WARNING" "${STATE_PATH} does not exist — run install.sh first"
else
    _check "state_dir" "WARNING" "${STATE_PATH} is not writable — check permissions"
fi

# ── Check 8: disk space for backups ──────────────────────────────────────────
BACKUP_PATH="${BACKUP_DIR:-/var/backups/ssl-certs}"
if [[ -d "$BACKUP_PATH" ]]; then
    disk_used_pct=$(df "$BACKUP_PATH" 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}' || echo 0)
    if (( disk_used_pct >= 95 )); then
        _check "disk_space" "CRITICAL" "Disk at ${disk_used_pct}% — backup partition nearly full"
    elif (( disk_used_pct >= 85 )); then
        _check "disk_space" "WARNING" "Disk at ${disk_used_pct}% — consider cleanup"
    else
        _check "disk_space" "OK" "Disk at ${disk_used_pct}%"
    fi
fi

# ── Output ────────────────────────────────────────────────────────────────────
if $JSON; then
    printf '{"status":"%s","exit_code":%d,"timestamp":"%s","host":"%s","checks":[' \
        "$OVERALL_STATUS" "$OVERALL_EXIT" \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        "$(hostname -s 2>/dev/null || echo unknown)"
    sep=""
    for d in "${DETAILS[@]:-}"; do
        printf '%s%s' "$sep" "$d"
        sep=","
    done
    printf ']}\n'
else
    if [[ ${#ISSUES[@]} -gt 0 ]]; then
        printf '%s: %s\n' "$OVERALL_STATUS" "$(IFS='; '; echo "${ISSUES[*]}")"
    else
        echo "OK: All health checks passed"
    fi
fi

exit "$OVERALL_EXIT"
