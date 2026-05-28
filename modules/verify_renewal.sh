#!/usr/bin/env bash
# modules/verify_renewal.sh — Post-Renewal Certificate Verification  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: module_verify_renewal
# set -euo pipefail is inherited from the orchestrator.

# ── Verify that a cert was actually renewed (expiry now > 60 days) ────────────
# module_verify_renewal DOMAIN [PORT]
# Returns 0 if cert is now valid for > 60 days, 1 otherwise.
module_verify_renewal() {
    local domain="$1" port="${2:-443}"
    local min_days=60   # after a successful renewal, cert should have at least this many days

    log "INFO" "VERIFY" "Verifying renewal for ${domain}:${port}..."

    # Brief pause to let the web server apply the new cert
    ${DRY_RUN:-false} || sleep 2

    local raw_output
    raw_output=$(_fetch_cert_enddate "$domain" "$port")

    if [[ -z "$raw_output" ]]; then
        log "WARN" "VERIFY" "Cannot connect to ${domain}:${port} for post-renewal verification"
        return 1
    fi

    local cert_end_date
    cert_end_date=$(echo "$raw_output" | grep -i 'notafter=' | sed 's/.*notAfter=//I' | tr -d '\r' || true)

    if [[ -z "$cert_end_date" ]]; then
        log "WARN" "VERIFY" "Cannot parse post-renewal expiry from ${domain}:${port}"
        return 1
    fi

    local expiry_epoch now_epoch days_remaining
    expiry_epoch=$(_parse_expiry_epoch "$cert_end_date")
    now_epoch=$(date +%s)
    days_remaining=$(( (expiry_epoch - now_epoch) / 86400 ))

    if (( days_remaining >= min_days )); then
        log "OK" "VERIFY" "${domain}:${port} — new expiry: '${cert_end_date}' (${days_remaining} days) ✔"
        return 0
    else
        log "WARN" "VERIFY" "${domain}:${port} — cert still has only ${days_remaining} days — renewal may not have applied yet"
        return 1
    fi
}
