#!/usr/bin/env bash
# modules/check_expiry.sh — SSL Certificate Expiry Checker  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: check_domain_expiry  _parse_expiry_epoch
# set -euo pipefail is inherited from the orchestrator.

# ── Parse openssl date string to Unix epoch ───────────────────────────────────
# Handles: "Dec 31 23:59:59 2025 GMT"  (openssl default format)
_parse_expiry_epoch() {
    local raw="$1"
    # Try GNU date first, then BSD date fallback
    date -d "$raw" +%s 2>/dev/null \
        || date -j -f "%b %d %T %Y %Z" "$raw" +%s 2>/dev/null \
        || echo 0
}

# ── Get raw cert expiry string from a live TLS endpoint ──────────────────────
# Returns: "notAfter=Dec 31 23:59:59 2025 GMT" or empty string on failure
_fetch_cert_enddate() {
    local domain="$1" port="$2"
    local insecure_flag=""
    [[ "${OPENSSL_INSECURE:-false}" == "true" ]] && insecure_flag="-verify_return_error 0"

    # timeout wraps the whole pipeline so a hung TLS handshake doesn't block forever
    timeout "${OPENSSL_TIMEOUT:-10}" bash -c \
        "echo | openssl s_client -connect '${domain}:${port}' -servername '${domain}' \
         ${insecure_flag} 2>/dev/null \
         | openssl x509 -noout -enddate 2>/dev/null" \
        2>/dev/null || true
}

# ── Main expiry check ─────────────────────────────────────────────────────────
# check_domain_expiry DOMAIN PORT TYPE EMAIL
# Populates ALL_RESULTS via add_domain_result; does NOT return data directly.
check_domain_expiry() {
    local domain="$1" port="${2:-443}" type="${3:-letsencrypt}" email="${4:-}"

    log "INFO" "CHECK" "Connecting to ${domain}:${port}..."

    local raw_output
    raw_output=$(_fetch_cert_enddate "$domain" "$port")

    if [[ -z "$raw_output" ]]; then
        log "WARN" "CHECK" "No response from ${domain}:${port} — marking UNREACHABLE"
        add_domain_result "$domain" "$port" "$type" "UNREACHABLE" "" "-" "$email"
        return 0
    fi

    # Extract "notAfter=Dec 31 23:59:59 2025 GMT"
    local cert_end_date
    cert_end_date=$(echo "$raw_output" | grep -i 'notafter=' | sed 's/.*notAfter=//I' | tr -d '\r' || true)

    if [[ -z "$cert_end_date" ]]; then
        log "WARN" "CHECK" "Cannot parse expiry date from ${domain}:${port}"
        add_domain_result "$domain" "$port" "$type" "PARSE_ERROR" "" "-" "$email"
        return 0
    fi

    local expiry_epoch now_epoch days_remaining
    expiry_epoch=$(_parse_expiry_epoch "$cert_end_date")
    now_epoch=$(date +%s)

    if [[ "$expiry_epoch" -eq 0 ]]; then
        log "WARN" "CHECK" "Cannot convert expiry date to epoch: '${cert_end_date}'"
        add_domain_result "$domain" "$port" "$type" "PARSE_ERROR" "$cert_end_date" "-" "$email"
        return 0
    fi

    days_remaining=$(( (expiry_epoch - now_epoch) / 86400 ))

    # Categorise
    local status
    if (( days_remaining < 0 )); then
        status="EXPIRED"
    elif (( days_remaining < THRESHOLD_CRITICAL )); then
        status="CRITICAL"
    elif (( days_remaining < THRESHOLD_URGENT )); then
        status="URGENT"
    elif (( days_remaining < THRESHOLD_WARNING )); then
        status="WARNING"
    else
        status="OK"
    fi

    log "INFO" "CHECK" "${domain}:${port} — expires '${cert_end_date}' (${days_remaining}d) — ${status}"
    add_domain_result "$domain" "$port" "$type" "$status" "$cert_end_date" "$days_remaining" "$email"
}
