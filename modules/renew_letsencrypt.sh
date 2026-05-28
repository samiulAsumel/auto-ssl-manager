#!/usr/bin/env bash
# modules/renew_letsencrypt.sh — Let's Encrypt Auto-Renewal  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: module_renew_letsencrypt
# set -euo pipefail is inherited from the orchestrator.

# ── Check certbot availability ────────────────────────────────────────────────
_certbot_available() {
    local cb="${CERTBOT_PATH:-certbot}"
    if ! command -v "$cb" &>/dev/null; then
        log "WARN" "RENEW" "certbot not found at '${cb}' — install it first"
        log "WARN" "RENEW" "  RHEL 9:   sudo dnf install certbot"
        log "WARN" "RENEW" "  Ubuntu:   sudo apt install certbot"
        return 1
    fi
    return 0
}

# ── Record renewal attempt ────────────────────────────────────────────────────
_record_renewal() {
    local domain="$1" status="$2" timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local renewal_log="${RENEWALS_DIR:-/var/lib/sslmanager/renewals}/${domain//\.*/_}.log"
    mkdir -p "${RENEWALS_DIR:-/var/lib/sslmanager/renewals}"
    echo "${timestamp} ${status}" >> "$renewal_log" 2>/dev/null || true
}

# ── Attempt a single certbot renewal ─────────────────────────────────────────
_attempt_certbot_renew() {
    local domain="$1"
    local cb="${CERTBOT_PATH:-certbot}"
    local exit_code=0

    log "INFO" "RENEW" "Running: ${cb} renew --cert-name ${domain} --quiet"

    if ${DRY_RUN:-false}; then
        log "INFO" "RENEW" "[DRY-RUN] Would run: ${cb} renew --cert-name ${domain} --quiet"
        return 0
    fi

    "${cb}" renew --cert-name "$domain" --quiet 2>/dev/null
    exit_code=$?

    if [[ "$exit_code" -eq 0 ]]; then
        log "OK" "RENEW" "certbot renew succeeded for ${domain}"
        _record_renewal "$domain" "SUCCESS"
        return 0
    else
        log "WARN" "RENEW" "certbot renew exited with code ${exit_code} for ${domain}"
        _record_renewal "$domain" "FAILED(${exit_code})"
        return "$exit_code"
    fi
}

# ── Public: renew a Let's Encrypt certificate ─────────────────────────────────
# module_renew_letsencrypt DOMAIN [NOTIFY_EMAIL]
# Returns 0 on success, 1 on failure.
module_renew_letsencrypt() {
    local domain="$1" notify_email="${2:-${ALERT_EMAIL:-}}"
    local max_attempts="${RENEWAL_RETRY_ATTEMPTS:-2}"
    local retry_delay="${RENEWAL_RETRY_DELAY:-60}"

    _certbot_available || return 1

    log "INFO" "RENEW" "Starting renewal for: ${domain} (max ${max_attempts} attempt(s))"

    local attempt=1
    while (( attempt <= max_attempts )); do
        log "INFO" "RENEW" "Attempt ${attempt}/${max_attempts} for ${domain}"

        if _attempt_certbot_renew "$domain"; then
            # Reload web server with the new certificate
            module_reload_webserver

            # Verify the renewal actually updated the cert
            if module_verify_renewal "$domain"; then
                log "OK" "RENEW" "Renewal verified for ${domain}"
                return 0
            else
                log "WARN" "RENEW" "Renewal reported success but cert still looks old for ${domain}"
                # Not a fatal error — cert may take a moment; verify will recheck on next run
                return 0
            fi
        fi

        if (( attempt < max_attempts )); then
            log "INFO" "RENEW" "Waiting ${retry_delay}s before retry..."
            ${DRY_RUN:-false} || sleep "$retry_delay"
        fi
        (( attempt++ )) || true
    done

    log "ERROR" "RENEW" "All ${max_attempts} renewal attempt(s) failed for ${domain}"

    # Send a critical alert about the renewal failure
    local subject="Renewal FAILED: ${domain}"
    local failed_result="${domain}|${HTTPS_PORT:-443}|letsencrypt|CRITICAL|—|renewal_failed|${notify_email}"
    _send_alert "CRITICAL" "$subject" "$failed_result"

    return 1
}
