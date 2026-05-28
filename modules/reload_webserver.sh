#!/usr/bin/env bash
# modules/reload_webserver.sh — Web Server Reload  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: module_reload_webserver  _detect_webserver
# set -euo pipefail is inherited from the orchestrator.

# ── Detect which web server is running ───────────────────────────────────────
_detect_webserver() {
    local configured="${WEBSERVER:-auto}"

    if [[ "$configured" != "auto" ]]; then
        echo "$configured"
        return 0
    fi

    # Auto-detect: check which service is active
    if command -v systemctl &>/dev/null; then
        systemctl is-active --quiet "${NGINX_SERVICE:-nginx}"   2>/dev/null && echo "nginx"  && return 0
        systemctl is-active --quiet "${APACHE_SERVICE:-httpd}"  2>/dev/null && echo "apache" && return 0
        systemctl is-active --quiet "apache2"                   2>/dev/null && echo "apache" && return 0
    fi

    # Fallback: check running processes
    pgrep -x nginx   &>/dev/null && echo "nginx"  && return 0
    pgrep -x httpd   &>/dev/null && echo "apache" && return 0
    pgrep -x apache2 &>/dev/null && echo "apache" && return 0

    echo "none"
}

# ── Test configuration before reload ─────────────────────────────────────────
_test_webserver_config() {
    local server="$1"
    case "$server" in
        nginx)
            local nginx_bin="${NGINX_BIN:-nginx}"
            if command -v "$nginx_bin" &>/dev/null; then
                "$nginx_bin" -t 2>/dev/null \
                    && log "OK" "RELOAD" "nginx config test passed" \
                    || { log "ERROR" "RELOAD" "nginx config test FAILED — aborting reload"; return 1; }
            fi
            ;;
        apache)
            local apache_bin="${APACHE_BIN:-apachectl}"
            if command -v "$apache_bin" &>/dev/null; then
                "$apache_bin" -t 2>/dev/null \
                    && log "OK" "RELOAD" "apache config test passed" \
                    || { log "ERROR" "RELOAD" "apache config test FAILED — aborting reload"; return 1; }
            fi
            ;;
    esac
    return 0
}

# ── Public: reload the active web server ─────────────────────────────────────
module_reload_webserver() {
    local server
    server=$(_detect_webserver)

    if [[ "$server" == "none" ]]; then
        log "WARN" "RELOAD" "No running web server detected — skipping reload"
        return 0
    fi

    log "INFO" "RELOAD" "Web server detected: ${server}"

    if ${DRY_RUN:-false}; then
        log "INFO" "RELOAD" "[DRY-RUN] Would reload ${server}"
        return 0
    fi

    _test_webserver_config "$server" || return 1

    case "$server" in
        nginx)
            local svc="${NGINX_SERVICE:-nginx}"
            systemctl reload "$svc" 2>/dev/null \
                && log "OK" "RELOAD" "nginx reloaded (systemctl reload ${svc})" \
                || {
                    log "WARN" "RELOAD" "systemctl reload failed — trying nginx -s reload"
                    "${NGINX_BIN:-nginx}" -s reload 2>/dev/null \
                        && log "OK" "RELOAD" "nginx reloaded via signal" \
                        || { log "ERROR" "RELOAD" "nginx reload failed"; return 1; }
                }
            ;;
        apache)
            local svc="${APACHE_SERVICE:-httpd}"
            # Try systemctl first, then apachectl graceful
            if systemctl reload "$svc" 2>/dev/null; then
                log "OK" "RELOAD" "Apache reloaded (systemctl reload ${svc})"
            elif systemctl reload "apache2" 2>/dev/null; then
                log "OK" "RELOAD" "Apache reloaded (systemctl reload apache2)"
            else
                "${APACHE_BIN:-apachectl}" graceful 2>/dev/null \
                    && log "OK" "RELOAD" "Apache reloaded via apachectl graceful" \
                    || { log "ERROR" "RELOAD" "Apache reload failed"; return 1; }
            fi
            ;;
    esac

    return 0
}
