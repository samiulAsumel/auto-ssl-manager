#!/usr/bin/env bash
# scripts/export_status.sh — SSL Status Export  v1.0.0
# Exports current certificate status as JSON, NDJSON, or CSV.
# Usage: bash export_status.sh [--format=json|ndjson|csv] [--out=FILE] [--verbose]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

CONFIG_FILE="${ROOT_DIR}/config.conf"
[[ -f "$CONFIG_FILE" ]] || { echo "[FATAL] config.conf not found" >&2; exit 1; }
# shellcheck source=../config.conf
source "$CONFIG_FILE"

# shellcheck disable=SC1090
source "${ROOT_DIR}/modules/check_expiry.sh"

FORMAT="json"; OUT_FILE=""; VERBOSE=false
for _arg in "$@"; do
    case "$_arg" in
        --format=*) FORMAT="${_arg#*=}"  ;;
        --out=*)    OUT_FILE="${_arg#*=}" ;;
        --verbose)  VERBOSE=true          ;;
    esac
done

LOG_DIR="${LOG_DIR:-/var/log/sslmanager}"
COOLDOWN_DIR="${COOLDOWN_DIR:-/var/lib/sslmanager/cooldowns}"
HOSTNAME_DISPLAY="$(hostname -s 2>/dev/null || echo unknown)"
RUN_ID="export_$(date '+%Y%m%d_%H%M%S')"
mkdir -p "$LOG_DIR" 2>/dev/null || true

log() {
    local level="$1" module="$2" msg="$3"
    $VERBOSE && echo "[${level}] [${module}] ${msg}" >&2 || true
}

declare -a ALL_RESULTS=()
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0
DRY_RUN=false; FORCE=false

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
        *)           STATUS_UNREACHABLE_COUNT=$(( STATUS_UNREACHABLE_COUNT + 1 ))  ;;
    esac
}

DOMAINS_FILE="${DOMAINS_CONF:-${ROOT_DIR}/domains.conf}"
[[ -f "$DOMAINS_FILE" ]] || { echo "[FATAL] domains.conf not found: ${DOMAINS_FILE}" >&2; exit 1; }

while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    IFS=':' read -r _domain _port _type _email <<< "$line"
    _domain="${_domain// /}"; _port="${_port:-443}"; _type="${_type:-letsencrypt}"; _email="${_email// /}"
    [[ -z "$_domain" ]] && continue
    check_domain_expiry "$_domain" "$_port" "$_type" "$_email"
done < "$DOMAINS_FILE"

# ── JSON escaping helper ──────────────────────────────────────────────────────
_jesc() { echo -n "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# ── Build output ──────────────────────────────────────────────────────────────
_ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

build_output() {
    case "$FORMAT" in
        json)
            printf '{"export_id":"%s","host":"%s","timestamp":"%s","version":"%s",' \
                "$RUN_ID" "$HOSTNAME_DISPLAY" "$_ts" "${VERSION:-1.0.0}"
            printf '"counts":{"ok":%d,"warning":%d,"urgent":%d,"critical":%d,"expired":%d,"unreachable":%d},' \
                "$STATUS_OK_COUNT" "$STATUS_WARNING_COUNT" "$STATUS_URGENT_COUNT" \
                "$STATUS_CRITICAL_COUNT" "$STATUS_EXPIRED_COUNT" "$STATUS_UNREACHABLE_COUNT"
            printf '"certificates":['
            local sep=""
            for r in "${ALL_RESULTS[@]:-}"; do
                IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
                printf '%s{"domain":"%s","port":%s,"type":"%s","status":"%s","expiry_date":"%s","days_remaining":%s}' \
                    "$sep" \
                    "$(_jesc "$domain")" "$port" "$(_jesc "$type")" "$(_jesc "$status")" \
                    "$(_jesc "$expiry_date")" \
                    "$([ "$days_remaining" = "-" ] && echo "null" || echo "$days_remaining")"
                sep=","
            done
            printf ']}\n'
            ;;
        ndjson)
            for r in "${ALL_RESULTS[@]:-}"; do
                IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
                printf '{"host":"%s","timestamp":"%s","domain":"%s","port":%s,"type":"%s","status":"%s","expiry_date":"%s","days_remaining":%s}\n' \
                    "$HOSTNAME_DISPLAY" "$_ts" \
                    "$(_jesc "$domain")" "$port" "$(_jesc "$type")" "$(_jesc "$status")" \
                    "$(_jesc "$expiry_date")" \
                    "$([ "$days_remaining" = "-" ] && echo "null" || echo "$days_remaining")"
            done
            ;;
        csv)
            echo "host,timestamp,domain,port,type,status,expiry_date,days_remaining"
            for r in "${ALL_RESULTS[@]:-}"; do
                IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
                printf '%s,%s,%s,%s,%s,%s,"%s",%s\n' \
                    "$HOSTNAME_DISPLAY" "$_ts" \
                    "$domain" "$port" "$type" "$status" \
                    "${expiry_date/,/ }" \
                    "${days_remaining:--}"
            done
            ;;
        *)
            echo "[FATAL] Unknown format: ${FORMAT}. Use: json | ndjson | csv" >&2
            exit 1
            ;;
    esac
}

if [[ -n "$OUT_FILE" ]]; then
    build_output > "$OUT_FILE"
    log "OK" "EXPORT" "Exported ${#ALL_RESULTS[@]} cert(s) → ${OUT_FILE} (format: ${FORMAT})"
    echo "Exported → ${OUT_FILE}"
else
    build_output
fi
