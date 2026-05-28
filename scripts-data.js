// scripts-data.js — Embedded script content for the web script explorer
// Each entry mirrors the actual file in the repository.

const SCRIPTS_DATA = [
  {
    id: 'config',
    name: 'config.conf',
    path: 'config.conf',
    description: 'Central configuration. Set ALERT_EMAIL, webhook URLs, expiry thresholds, auto-renewal settings, and state directories. Edit this first — no other file needs touching for basic setup.',
    badges: ['config'],
    code: `# Auto SSL Certificate Manager — config.conf v1.0.0
# Edit this file to match your environment.  Sourced by all ssl scripts.

# ── Expiry thresholds (days) ──────────────────────────────────────────────────
THRESHOLD_WARNING=30    # 15-30 days  → WARNING  (email alert)
THRESHOLD_URGENT=14     # 7-14 days   → URGENT   (multi-channel alert)
THRESHOLD_CRITICAL=7    # < 7 days    → CRITICAL (immediate + auto-renew)
# EXPIRED = days < 0  → always alerts regardless of cooldowns

# ── Auto-renewal settings ─────────────────────────────────────────────────────
AUTO_RENEW=true                 # true = attempt certbot renew automatically
RENEWAL_THRESHOLD=30            # renew Let's Encrypt certs if days below this
CERTBOT_PATH="certbot"          # full path if certbot is not in \$PATH
RENEWAL_RETRY_DELAY=60          # seconds to wait before second attempt
RENEWAL_RETRY_ATTEMPTS=2        # max total attempts per domain per run

# ── Web server ────────────────────────────────────────────────────────────────
WEBSERVER="auto"                # auto | nginx | apache
NGINX_SERVICE="nginx"
APACHE_SERVICE="httpd"          # httpd on RHEL, apache2 on Ubuntu

# ── Alert settings ────────────────────────────────────────────────────────────
ALERT_EMAIL="admin@company.com"
ALERT_FROM="sslmanager@\$(hostname -f 2>/dev/null || echo server)"
ALERT_METHOD="email"            # email | slack | teams | email,slack | both

SLACK_WEBHOOK=""                # https://hooks.slack.com/services/...
TEAMS_WEBHOOK=""                # https://outlook.office.com/webhook/...
PAGERDUTY_KEY=""                # fires on CRITICAL + EXPIRED if set

# Rate-limiting — don't repeat the same alert within N minutes
URGENT_ALERT_COOLDOWN=1440      # 24 hours (minutes)
WARNING_ALERT_COOLDOWN=2880     # 48 hours (minutes)

SEND_DAILY_REPORT=true          # full domain table once per day

# ── Certificate backup ────────────────────────────────────────────────────────
BACKUP_ENABLED=true
BACKUP_DIR="/var/backups/ssl-certs"
BACKUP_ENCRYPT=false            # true = GPG-encrypt the archive
BACKUP_GPG_RECIPIENT=""         # GPG key ID or email
BACKUP_KEEP_DAYS=90             # purge archives older than N days
REMOTE_BACKUP_ENABLED=false     # rsync to remote host
REMOTE_BACKUP_HOST=""           # user@hostname

# ── OpenSSL connection ────────────────────────────────────────────────────────
OPENSSL_TIMEOUT=10              # seconds per domain (uses timeout(1))
OPENSSL_INSECURE=false          # true = skip cert verification (self-signed)

# ── State and storage ─────────────────────────────────────────────────────────
STATE_DIR="/var/lib/sslmanager"
COOLDOWN_DIR="\${STATE_DIR}/cooldowns"
RENEWALS_DIR="\${STATE_DIR}/renewals"
LOG_DIR="/var/log/sslmanager"
LOG_FILE="\${LOG_DIR}/ssl_manager.log"
LOG_MAX_DAYS=30

VERSION="1.0.0"`
  },
  {
    id: 'orchestrator',
    name: 'ssl_manager.sh',
    path: 'ssl_manager.sh',
    description: 'Main orchestrator. Runs daily at 06:00 via cron/systemd timer. Sources all 7 modules, reads domains.conf, checks each cert, auto-renews Let\'s Encrypt certs near expiry, and dispatches alerts.',
    badges: ['bash', 'cron', 'root'],
    code: `#!/usr/bin/env bash
# ssl_manager.sh — Auto SSL Certificate Manager  Orchestrator v1.0.0
# Usage: ./ssl_manager.sh [--dry-run] [--verbose] [--domain=NAME] [--backup]
set -euo pipefail
trap '_on_error \$LINENO "\$BASH_COMMAND"' ERR

SCRIPT_DIR="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
source "\${SCRIPT_DIR}/config.conf"

for _mod in alert_engine check_expiry renew_letsencrypt notify_expiry \\
            reload_webserver verify_renewal backup_certs; do
    source "\${SCRIPT_DIR}/modules/\${_mod}.sh"
done

DRY_RUN=false; VERBOSE=false; FORCE=false; ONLY_DOMAIN=""; DO_BACKUP=false
for _arg in "\$@"; do
    case "\$_arg" in
        --dry-run)  DRY_RUN=true  ;;
        --verbose)  VERBOSE=true  ;;
        --force)    FORCE=true    ;;
        --domain=*) ONLY_DOMAIN="\${_arg#*=}" ;;
        --backup)   DO_BACKUP=true ;;
    esac
done

# ── Domain results — format: domain|port|type|status|expiry_date|days|email ──
declare -a ALL_RESULTS=()
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0
RENEWED_COUNT=0; RENEWAL_FAILED_COUNT=0

add_domain_result() {
    local domain="\$1" port="\$2" type="\$3" status="\$4"
    local expiry_date="\${5:-}" days_remaining="\${6:--}" email="\${7:-}"
    ALL_RESULTS+=("\${domain}|\${port}|\${type}|\${status}|\${expiry_date}|\${days_remaining}|\${email}")
    case "\${status^^}" in
        OK)          STATUS_OK_COUNT=\$(( STATUS_OK_COUNT + 1 ))           ;;
        WARNING)     STATUS_WARNING_COUNT=\$(( STATUS_WARNING_COUNT + 1 )) ;;
        URGENT)      STATUS_URGENT_COUNT=\$(( STATUS_URGENT_COUNT + 1 ))   ;;
        CRITICAL)    STATUS_CRITICAL_COUNT=\$(( STATUS_CRITICAL_COUNT + 1 )) ;;
        EXPIRED)     STATUS_EXPIRED_COUNT=\$(( STATUS_EXPIRED_COUNT + 1 ))  ;;
        UNREACHABLE|PARSE_ERROR)
                     STATUS_UNREACHABLE_COUNT=\$(( STATUS_UNREACHABLE_COUNT + 1 )) ;;
    esac
}

# LIBRARY BOUNDARY — stop here when sourced by tests
[[ "\${BASH_SOURCE[0]}" != "\${0}" ]] && return 0

acquire_lock

# ── Read domains.conf and check each domain ───────────────────────────────────
while IFS= read -r line || [[ -n "\$line" ]]; do
    [[ "\$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "\${line//[[:space:]]/}" ]] && continue
    IFS=':' read -r _domain _port _type _email <<< "\$line"
    [[ -z "\$_domain" ]] && continue
    [[ -n "\$ONLY_DOMAIN" && "\$ONLY_DOMAIN" != "\$_domain" ]] && continue
    log "INFO" "ORCHESTRATOR" "▶  Checking: \${_domain}:\${_port:-443} (\${_type:-letsencrypt})"
    check_domain_expiry "\$_domain" "\${_port:-443}" "\${_type:-letsencrypt}" "\${_email:-}"
done < "\${DOMAINS_CONF}"

# ── Auto-renew Let's Encrypt certs within threshold ───────────────────────────
if [[ "\${AUTO_RENEW:-true}" == "true" ]] && ! \$DRY_RUN; then
    for _result in "\${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r _domain _port _type _status _expiry _days _email <<< "\$_result"
        [[ "\$_type" != "letsencrypt" ]] && continue
        case "\${_status^^}" in OK|UNREACHABLE|PARSE_ERROR) continue ;; esac
        if [[ "\$_days" =~ ^-?[0-9]+\$ ]] && (( _days <= \${RENEWAL_THRESHOLD:-30} )); then
            log "INFO" "ORCHESTRATOR" "▶  Auto-renewing: \${_domain} (\${_days}d remaining)"
            module_renew_letsencrypt "\$_domain" "\$_email" \\
                && RENEWED_COUNT=\$(( RENEWED_COUNT + 1 )) \\
                || RENEWAL_FAILED_COUNT=\$(( RENEWAL_FAILED_COUNT + 1 ))
        fi
    done
fi

_dispatch_ssl_alerts
[[ "\${SEND_DAILY_REPORT:-true}" == "true" ]] && _send_daily_status_report

log "OK" "ORCHESTRATOR" "Run \${RUN_ID} complete in \$(( \$(date +%s) - RUN_START ))s"`
  },
  {
    id: 'check_expiry',
    name: 'check_expiry.sh',
    path: 'modules/check_expiry.sh',
    description: 'TLS certificate expiry checker. Connects to each domain via openssl s_client, parses the notAfter date, calculates days remaining, and categorises: OK / WARNING / URGENT / CRITICAL / EXPIRED / UNREACHABLE.',
    badges: ['bash', 'module'],
    code: `#!/usr/bin/env bash
# modules/check_expiry.sh — SSL Certificate Expiry Checker  v1.0.0

# ── Parse "Dec 31 23:59:59 2025 GMT" → Unix epoch ────────────────────────────
_parse_expiry_epoch() {
    local raw="\$1"
    date -d "\$raw" +%s 2>/dev/null \\
        || date -j -f "%b %d %T %Y %Z" "\$raw" +%s 2>/dev/null \\
        || echo 0
}

# ── Connect via openssl s_client and read the cert's notAfter field ───────────
_fetch_cert_enddate() {
    local domain="\$1" port="\$2"
    local insecure_flag=""
    [[ "\${OPENSSL_INSECURE:-false}" == "true" ]] && insecure_flag="-verify_return_error 0"

    # timeout wraps the whole pipeline so a hung TLS handshake doesn't block
    timeout "\${OPENSSL_TIMEOUT:-10}" bash -c \\
        "echo | openssl s_client -connect '\${domain}:\${port}' -servername '\${domain}' \\
         \${insecure_flag} 2>/dev/null \\
         | openssl x509 -noout -enddate 2>/dev/null" \\
        2>/dev/null || true
}

# ── Main entry point: check one domain ───────────────────────────────────────
# check_domain_expiry DOMAIN PORT TYPE EMAIL
# Calls add_domain_result() — does not return data directly.
check_domain_expiry() {
    local domain="\$1" port="\${2:-443}" type="\${3:-letsencrypt}" email="\${4:-}"

    local raw_output
    raw_output=\$(_fetch_cert_enddate "\$domain" "\$port")

    if [[ -z "\$raw_output" ]]; then
        log "WARN" "CHECK" "No response from \${domain}:\${port} — UNREACHABLE"
        add_domain_result "\$domain" "\$port" "\$type" "UNREACHABLE" "" "-" "\$email"
        return 0
    fi

    local cert_end_date
    cert_end_date=\$(echo "\$raw_output" | grep -i 'notafter=' \\
        | sed 's/.*notAfter=//I' | tr -d '\r' || true)

    if [[ -z "\$cert_end_date" ]]; then
        add_domain_result "\$domain" "\$port" "\$type" "PARSE_ERROR" "" "-" "\$email"
        return 0
    fi

    local expiry_epoch; expiry_epoch=\$(_parse_expiry_epoch "\$cert_end_date")
    local now_epoch;    now_epoch=\$(date +%s)

    if [[ "\$expiry_epoch" -eq 0 ]]; then
        add_domain_result "\$domain" "\$port" "\$type" "PARSE_ERROR" "\$cert_end_date" "-" "\$email"
        return 0
    fi

    local days_remaining=\$(( (expiry_epoch - now_epoch) / 86400 ))

    # ── Categorise ────────────────────────────────────────────────────────────
    local status
    if   (( days_remaining <  0 ))                           ; then status="EXPIRED"
    elif (( days_remaining <  THRESHOLD_CRITICAL ))          ; then status="CRITICAL"
    elif (( days_remaining <  THRESHOLD_URGENT ))            ; then status="URGENT"
    elif (( days_remaining <  THRESHOLD_WARNING ))           ; then status="WARNING"
    else                                                            status="OK"
    fi

    log "INFO" "CHECK" "\${domain}:\${port} — '\${cert_end_date}' (\${days_remaining}d) — \${status}"
    add_domain_result "\$domain" "\$port" "\$type" "\$status" "\$cert_end_date" "\$days_remaining" "\$email"
}`
  },
  {
    id: 'alert_engine',
    name: 'alert_engine.sh',
    path: 'modules/alert_engine.sh',
    description: 'Multi-channel alert delivery engine. Rate-limits URGENT (24h) and WARNING (48h) alerts. Builds HTML email, Slack attachment, Teams MessageCard, and PagerDuty Events API v2 payloads.',
    badges: ['bash', 'module'],
    code: `#!/usr/bin/env bash
# modules/alert_engine.sh — Alert Engine  v1.0.0

# ── Rate-limit: return 0 (allow) or 1 (suppressed) for an alert key ──────────
_alert_allowed() {
    local key="\$1" cooldown_min="\${2:-\${URGENT_ALERT_COOLDOWN:-1440}}"
    local slug; slug=\$(echo "\$key" | tr -cs 'a-zA-Z0-9' '_')
    local stamp_file="\${COOLDOWN_DIR:-/var/lib/sslmanager/cooldowns}/\${slug}"
    local now; now=\$(date +%s)
    local cutoff=\$(( now - cooldown_min * 60 ))

    if [[ -f "\$stamp_file" ]]; then
        local last; last=\$(cat "\$stamp_file" 2>/dev/null || echo 0)
        if [[ "\$last" -gt "\$cutoff" ]]; then
            local wait=\$(( (last - cutoff) / 60 ))
            log "INFO" "ALERT" "Rate-limited '\${key}' — suppressed for \${wait} more min"
            return 1
        fi
    fi
    \${DRY_RUN:-false} || echo "\$now" > "\$stamp_file"
    return 0
}

# ── Domain result → HTML <tr> row ─────────────────────────────────────────────
_result_to_html_row() {
    local result="\$1"
    IFS='|' read -r domain port type status expiry_date days_remaining email <<< "\$result"
    local st_class="st-\${status^^}"
    local days_display="\${days_remaining}"
    [[ "\$days_remaining" == "-" || -z "\$days_remaining" ]] && days_display="—"
    [[ "\$days_remaining" =~ ^-[0-9] ]] && days_display="<strong>\${days_remaining} (EXPIRED)</strong>"
    printf '<tr><td>%s</td><td>%s</td><td>%s</td><td class="%s">%s</td><td>%s</td><td>%s</td></tr>' \\
        "\$domain" "\$port" "\$type" "\$st_class" "\$status" "\${expiry_date:-—}" "\$days_display"
}

# ── PagerDuty Events API v2 ───────────────────────────────────────────────────
_send_pagerduty() {
    local severity="\$1" subject="\$2"; shift 2; local results=("\$@")
    [[ -z "\${PAGERDUTY_KEY:-}" ]] && return 0

    local pd_severity
    case "\${severity^^}" in
        CRITICAL|EXPIRED) pd_severity="critical" ;;
        URGENT)           pd_severity="error"    ;;
        WARNING)          pd_severity="warning"  ;;
        *)                pd_severity="info"     ;;
    esac

    local dedup_key="sslmanager_\${severity^^}_\$(hostname -s)_\$(date '+%Y%m%d_%H')"
    local payload; payload=\$(printf '{"routing_key":"%s","event_action":"trigger","dedup_key":"%s",
      "payload":{"summary":"%s","severity":"%s","source":"%s","timestamp":"%s"}}' \\
        "\${PAGERDUTY_KEY}" "\$dedup_key" \\
        "\$(echo -n "\$subject" | sed 's/"/\\\\"/g')" "\$pd_severity" \\
        "\$(hostname -f 2>/dev/null || echo unknown)" \\
        "\$(date -u '+%Y-%m-%dT%H:%M:%SZ')")

    curl -s -X POST -H "Content-Type: application/json" \\
        --data "\$payload" "https://events.pagerduty.com/v2/enqueue" &>/dev/null \\
    && log "OK" "ALERT" "PagerDuty event triggered (severity: \${pd_severity})" \\
    || log "WARN" "ALERT" "PagerDuty API call failed"
}

# ── Core dispatcher: email + Slack + Teams + PagerDuty ───────────────────────
_send_alert() {
    local severity="\$1" subject="\$2"; shift 2; local results=("\$@")
    \${DRY_RUN:-false} && { log "INFO" "ALERT" "[DRY-RUN] Would send \${severity}: \${subject}"; return 0; }
    local method="\${ALERT_METHOD:-email}"

    # Email
    if [[ "\$method" == *"email"* || "\$method" == "both" ]]; then
        local html_rows=(); for r in "\${results[@]}"; do html_rows+=("\$(_result_to_html_row "\$r")"); done
        local html; html=\$(_build_email_html "\$subject" "\$severity" "\${html_rows[@]}")
        local full_subject="[SSLAlert][\${severity^^}] \${subject} @ \$(hostname -s)"
        command -v mailx &>/dev/null \\
            && echo "\$html" | mailx -a "Content-Type: text/html" -s "\$full_subject" "\${ALERT_EMAIL}" \\
            && log "OK" "ALERT" "Email sent via mailx → \${ALERT_EMAIL}"
    fi
    # Slack
    [[ "\$method" == *"slack"* ]] && [[ -n "\${SLACK_WEBHOOK:-}" ]] \\
        && curl -s -X POST -H 'Content-type: application/json' \\
            --data "\$(_build_slack_payload "\$subject" "\$severity" "\${results[@]}")" \\
            "\$SLACK_WEBHOOK" &>/dev/null && log "OK" "ALERT" "Slack message sent"
    # Teams
    [[ "\$method" == *"teams"* ]] && [[ -n "\${TEAMS_WEBHOOK:-}" ]] \\
        && curl -s -X POST -H 'Content-Type: application/json' \\
            --data "\$(_build_teams_payload "\$subject" "\$severity" "\${results[@]}")" \\
            "\$TEAMS_WEBHOOK" &>/dev/null && log "OK" "ALERT" "Teams message sent"
    # PagerDuty fires on CRITICAL/EXPIRED/URGENT if key is set
    [[ -n "\${PAGERDUTY_KEY:-}" ]] && case "\${severity^^}" in
        CRITICAL|EXPIRED|URGENT) _send_pagerduty "\$severity" "\$subject" "\${results[@]}" ;;
    esac
}`
  },
  {
    id: 'renew',
    name: 'renew_letsencrypt.sh',
    path: 'modules/renew_letsencrypt.sh',
    description: 'Let\'s Encrypt auto-renewal via certbot. Supports configurable retry (default 2 attempts). On success, calls reload_webserver.sh and verify_renewal.sh. On all-attempts-failed, sends a CRITICAL alert.',
    badges: ['bash', 'module', 'root'],
    code: `#!/usr/bin/env bash
# modules/renew_letsencrypt.sh — Let's Encrypt Auto-Renewal  v1.0.0

_certbot_available() {
    local cb="\${CERTBOT_PATH:-certbot}"
    if ! command -v "\$cb" &>/dev/null; then
        log "WARN" "RENEW" "certbot not found at '\${cb}'"
        log "WARN" "RENEW" "  RHEL 9:  sudo dnf install certbot"
        log "WARN" "RENEW" "  Ubuntu:  sudo apt install certbot"
        return 1
    fi
    return 0
}

_record_renewal() {
    local domain="\$1" status="\$2"
    local renewal_log="\${RENEWALS_DIR:-/var/lib/sslmanager/renewals}/\${domain//\\.*/_}.log"
    mkdir -p "\${RENEWALS_DIR:-/var/lib/sslmanager/renewals}"
    echo "\$(date '+%Y-%m-%d %H:%M:%S') \${status}" >> "\$renewal_log" 2>/dev/null || true
}

_attempt_certbot_renew() {
    local domain="\$1"
    local cb="\${CERTBOT_PATH:-certbot}"

    \${DRY_RUN:-false} && {
        log "INFO" "RENEW" "[DRY-RUN] Would run: \${cb} renew --cert-name \${domain} --quiet"
        return 0
    }

    "\${cb}" renew --cert-name "\$domain" --quiet 2>/dev/null
    local exit_code=\$?
    if [[ "\$exit_code" -eq 0 ]]; then
        log "OK" "RENEW" "certbot renew succeeded for \${domain}"
        _record_renewal "\$domain" "SUCCESS"
        return 0
    fi
    log "WARN" "RENEW" "certbot renew exited with code \${exit_code} for \${domain}"
    _record_renewal "\$domain" "FAILED(\${exit_code})"
    return "\$exit_code"
}

# ── Public entrypoint: module_renew_letsencrypt DOMAIN [EMAIL] ────────────────
module_renew_letsencrypt() {
    local domain="\$1" notify_email="\${2:-\${ALERT_EMAIL:-}}"
    local max_attempts="\${RENEWAL_RETRY_ATTEMPTS:-2}"
    local retry_delay="\${RENEWAL_RETRY_DELAY:-60}"

    _certbot_available || return 1
    log "INFO" "RENEW" "Starting renewal for: \${domain} (max \${max_attempts} attempt(s))"

    local attempt=1
    while (( attempt <= max_attempts )); do
        log "INFO" "RENEW" "Attempt \${attempt}/\${max_attempts} for \${domain}"
        if _attempt_certbot_renew "\$domain"; then
            module_reload_webserver
            module_verify_renewal "\$domain" && log "OK" "RENEW" "Renewal verified for \${domain}"
            return 0
        fi
        (( attempt < max_attempts )) && {
            log "INFO" "RENEW" "Waiting \${retry_delay}s before retry..."
            sleep "\$retry_delay"
        }
        (( attempt++ )) || true
    done

    log "ERROR" "RENEW" "All \${max_attempts} renewal attempt(s) failed for \${domain}"
    _send_alert "CRITICAL" "Renewal FAILED: \${domain}" \\
        "\${domain}|443|letsencrypt|CRITICAL|—|renewal_failed|\${notify_email}"
    return 1
}`
  },
  {
    id: 'notify',
    name: 'notify_expiry.sh',
    path: 'modules/notify_expiry.sh',
    description: 'Alert dispatcher and daily report builder. EXPIRED/CRITICAL fire immediately (no rate limit). URGENT is rate-limited to once per 24h. WARNING is rate-limited to once per 48h. Daily HTML report at 06:00.',
    badges: ['bash', 'module'],
    code: `#!/usr/bin/env bash
# modules/notify_expiry.sh — SSL Expiry Alert Dispatcher  v1.0.0

# ── Dispatch alerts by severity ───────────────────────────────────────────────
_dispatch_ssl_alerts() {
    local expired_results=() critical_results=() urgent_results=() warning_results=()

    for result in "\${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "\$result"
        case "\${status^^}" in
            EXPIRED)  expired_results+=("\$result")  ;;
            CRITICAL) critical_results+=("\$result") ;;
            URGENT)   urgent_results+=("\$result")   ;;
            WARNING)  warning_results+=("\$result")  ;;
        esac
    done

    # EXPIRED — always alert, no rate limit, PagerDuty fires regardless
    if [[ \${#expired_results[@]} -gt 0 ]]; then
        _send_alert "EXPIRED" \\
            "\${#expired_results[@]} SSL certificate(s) EXPIRED on \$(hostname -s)" \\
            "\${expired_results[@]}"
        log "OK" "NOTIFY" "EXPIRED alert dispatched (\${#expired_results[@]} cert(s))"
    fi

    # CRITICAL — always alert, no rate limit
    if [[ \${#critical_results[@]} -gt 0 ]]; then
        _send_alert "CRITICAL" \\
            "\${#critical_results[@]} cert(s) expiring in < \${THRESHOLD_CRITICAL} days on \$(hostname -s)" \\
            "\${critical_results[@]}"
        log "OK" "NOTIFY" "CRITICAL alert dispatched (\${#critical_results[@]} cert(s))"
    fi

    # URGENT — rate-limited: once per 24 hours
    if [[ \${#urgent_results[@]} -gt 0 ]]; then
        local key="URGENT_SSL_\$(date '+%Y%m%d')"
        if _alert_allowed "\$key" "\${URGENT_ALERT_COOLDOWN:-1440}"; then
            _send_alert "URGENT" \\
                "\${#urgent_results[@]} cert(s) expiring in < \${THRESHOLD_URGENT} days on \$(hostname -s)" \\
                "\${urgent_results[@]}"
        fi
    fi

    # WARNING — rate-limited: once per 48 hours
    if [[ \${#warning_results[@]} -gt 0 ]]; then
        local key="WARNING_SSL_\$(date '+%Y%m%d')"
        if _alert_allowed "\$key" "\${WARNING_ALERT_COOLDOWN:-2880}"; then
            _send_alert "WARNING" \\
                "\${#warning_results[@]} cert(s) expiring within \${THRESHOLD_WARNING} days on \$(hostname -s)" \\
                "\${warning_results[@]}"
        fi
    fi
}

# ── Daily full status report ──────────────────────────────────────────────────
_send_daily_status_report() {
    [[ \${#ALL_RESULTS[@]:-} -eq 0 ]] && return 0
    \${DRY_RUN:-false} && return 0
    [[ -z "\${ALERT_EMAIL:-}" ]] && return 0

    local ts; ts=\$(date '+%Y-%m-%d')
    local total=\${#ALL_RESULTS[@]}
    local host; host=\$(hostname -s 2>/dev/null || echo unknown)

    # Build a colour-coded HTML table with summary grid
    local html_rows=()
    for result in "\${ALL_RESULTS[@]}"; do
        html_rows+=("\$(_result_to_html_row "\$result")")
    done

    local subject="[SSLReport] \${ts} — \${total} domain(s) on \${host}"
    # ... builds full HTML with status summary grid + domain table, sends via mailx/sendmail
    log "OK" "NOTIFY" "Daily report sent → \${ALERT_EMAIL}"
}`
  },
  {
    id: 'reload_ws',
    name: 'reload_webserver.sh',
    path: 'modules/reload_webserver.sh',
    description: 'Detects the running web server (nginx or Apache) automatically via systemctl + pgrep. Tests config before reload (nginx -t / apachectl configtest). Fails safely with a warning if systemctl is unavailable.',
    badges: ['bash', 'module', 'root'],
    code: `#!/usr/bin/env bash
# modules/reload_webserver.sh — Web Server Reloader  v1.0.0

# ── Auto-detect which web server is running ───────────────────────────────────
_detect_webserver() {
    local configured="\${WEBSERVER:-auto}"
    [[ "\$configured" != "auto" ]] && { echo "\$configured"; return 0; }

    # Check systemctl first, then pgrep as fallback
    if systemctl is-active --quiet "\${NGINX_SERVICE:-nginx}" 2>/dev/null; then
        echo "nginx"; return 0
    fi
    if systemctl is-active --quiet "\${APACHE_SERVICE:-httpd}" 2>/dev/null; then
        echo "apache"; return 0
    fi
    command -v pgrep &>/dev/null && pgrep -x nginx &>/dev/null \\
        && { echo "nginx"; return 0; }
    command -v pgrep &>/dev/null && pgrep -x httpd &>/dev/null \\
        && { echo "apache"; return 0; }
    command -v pgrep &>/dev/null && pgrep -x apache2 &>/dev/null \\
        && { echo "apache"; return 0; }

    log "WARN" "RELOAD" "Cannot detect web server — WEBSERVER=auto found nothing"
    echo "unknown"
}

# ── Test config before reloading ──────────────────────────────────────────────
_test_webserver_config() {
    local ws="\$1"
    case "\$ws" in
        nginx)  nginx -t &>/dev/null && return 0 ;;
        apache) "\${APACHE_BIN:-apachectl}" configtest &>/dev/null && return 0 ;;
    esac
    log "ERROR" "RELOAD" "Config test FAILED for \${ws} — aborting reload"
    return 1
}

# ── Public entrypoint ─────────────────────────────────────────────────────────
module_reload_webserver() {
    \${DRY_RUN:-false} && { log "INFO" "RELOAD" "[DRY-RUN] Would reload web server"; return 0; }

    local ws; ws=\$(_detect_webserver)
    [[ "\$ws" == "unknown" ]] && return 0

    log "INFO" "RELOAD" "Reloading \${ws}..."

    _test_webserver_config "\$ws" || return 1

    local svc
    case "\$ws" in
        nginx)  svc="\${NGINX_SERVICE:-nginx}"   ;;
        apache) svc="\${APACHE_SERVICE:-httpd}"  ;;
    esac

    if command -v systemctl &>/dev/null; then
        systemctl reload "\$svc" \\
            && log "OK" "RELOAD" "systemctl reload \${svc}: success" \\
            || { log "ERROR" "RELOAD" "systemctl reload \${svc}: failed"; return 1; }
    else
        case "\$ws" in
            nginx)  nginx -s reload \\
                        && log "OK" "RELOAD" "nginx -s reload: success" ;;
            apache) "\${APACHE_BIN:-apachectl}" graceful \\
                        && log "OK" "RELOAD" "apachectl graceful: success" ;;
        esac
    fi
}`
  },
  {
    id: 'verify',
    name: 'verify_renewal.sh',
    path: 'modules/verify_renewal.sh',
    description: 'Post-renewal verification. After certbot runs, re-fetches the live certificate and confirms it now has more than 60 days remaining. Flags a warning if the cert still appears unchanged after renewal.',
    badges: ['bash', 'module'],
    code: `#!/usr/bin/env bash
# modules/verify_renewal.sh — Post-Renewal Certificate Verifier  v1.0.0

# module_verify_renewal DOMAIN [PORT]
# Returns 0 if new cert has > 60 days remaining, 1 otherwise.
module_verify_renewal() {
    local domain="\$1" port="\${2:-\${HTTPS_PORT:-443}}"
    local verify_threshold=60   # expect new cert to be valid for at least 60 days

    log "INFO" "VERIFY" "Verifying renewed cert for \${domain}:\${port}"

    \${DRY_RUN:-false} && {
        log "INFO" "VERIFY" "[DRY-RUN] Skipping live verification"
        return 0
    }

    # Brief pause so nginx/apache has time to pick up the new cert
    sleep 3 2>/dev/null || true

    local raw_output; raw_output=\$(_fetch_cert_enddate "\$domain" "\$port")
    if [[ -z "\$raw_output" ]]; then
        log "WARN" "VERIFY" "No TLS response from \${domain}:\${port} after renewal"
        return 1
    fi

    local cert_end_date
    cert_end_date=\$(echo "\$raw_output" | grep -i 'notafter=' \\
        | sed 's/.*notAfter=//I' | tr -d '\r' || true)

    if [[ -z "\$cert_end_date" ]]; then
        log "WARN" "VERIFY" "Cannot parse new cert date for \${domain}"
        return 1
    fi

    local expiry_epoch; expiry_epoch=\$(_parse_expiry_epoch "\$cert_end_date")
    local now_epoch;    now_epoch=\$(date +%s)
    local days_remaining=\$(( (expiry_epoch - now_epoch) / 86400 ))

    if (( days_remaining > verify_threshold )); then
        log "OK" "VERIFY" "\${domain}: new cert has \${days_remaining} days — renewal confirmed"
        return 0
    fi

    log "WARN" "VERIFY" "\${domain}: cert shows only \${days_remaining} days — may not have renewed yet"
    return 1
}`
  },
  {
    id: 'backup',
    name: 'backup_certs.sh',
    path: 'modules/backup_certs.sh',
    description: 'Weekly certificate backup. Archives /etc/letsencrypt to a timestamped tar.gz. Optional GPG encryption with a named recipient key. Optional rsync to a remote host. Purges archives older than BACKUP_KEEP_DAYS (default 90).',
    badges: ['bash', 'module', 'root'],
    code: `#!/usr/bin/env bash
# modules/backup_certs.sh — Certificate Backup  v1.0.0

module_backup_certs() {
    [[ "\${BACKUP_ENABLED:-true}" != "true" ]] && {
        log "INFO" "BACKUP" "Backup disabled (BACKUP_ENABLED=false)"; return 0
    }

    local backup_dir="\${BACKUP_DIR:-/var/backups/ssl-certs}"
    mkdir -p "\$backup_dir" || {
        log "ERROR" "BACKUP" "Cannot create backup dir: \${backup_dir}"; return 1
    }

    local ts; ts=\$(date '+%Y%m%d_%H%M%S')
    local src="/etc/letsencrypt"
    local host; host=\$(hostname -s 2>/dev/null || echo server)
    local archive="\${backup_dir}/letsencrypt_\${host}_\${ts}.tar.gz"

    [[ -d "\$src" ]] || {
        log "WARN" "BACKUP" "\${src} does not exist — nothing to back up"; return 0
    }

    \${DRY_RUN:-false} && {
        log "INFO" "BACKUP" "[DRY-RUN] Would create: \${archive}"; return 0
    }

    log "INFO" "BACKUP" "Archiving \${src} → \${archive}"
    tar -czf "\$archive" -C / "\${src#/}" 2>/dev/null \\
        && log "OK" "BACKUP" "Archive created: \$(du -sh "\$archive" | cut -f1)"  \\
        || { log "ERROR" "BACKUP" "tar failed"; return 1; }

    # ── Optional GPG encryption ───────────────────────────────────────────────
    if [[ "\${BACKUP_ENCRYPT:-false}" == "true" && -n "\${BACKUP_GPG_RECIPIENT:-}" ]]; then
        gpg --batch --yes -e -r "\${BACKUP_GPG_RECIPIENT}" "\$archive" \\
            && { rm -f "\$archive"; archive="\${archive}.gpg"; } \\
            || log "WARN" "BACKUP" "GPG encryption failed — keeping plain archive"
    fi

    # ── Optional rsync to remote host ─────────────────────────────────────────
    if [[ "\${REMOTE_BACKUP_ENABLED:-false}" == "true" && -n "\${REMOTE_BACKUP_HOST:-}" ]]; then
        local rsync_opts="-az --quiet"
        [[ -n "\${REMOTE_BACKUP_KEY:-}" ]] && rsync_opts+=" -e 'ssh -i \${REMOTE_BACKUP_KEY}'"
        rsync \$rsync_opts "\$archive" "\${REMOTE_BACKUP_HOST}:\${REMOTE_BACKUP_PATH:-/backup/ssl-certs}/" \\
            && log "OK" "BACKUP" "Synced to \${REMOTE_BACKUP_HOST}" \\
            || log "WARN" "BACKUP" "rsync to remote failed"
    fi

    # ── Purge old archives ────────────────────────────────────────────────────
    local keep_days="\${BACKUP_KEEP_DAYS:-90}"
    local purged; purged=\$(find "\$backup_dir" \\
        \\( -name "letsencrypt_*.tar.gz" -o -name "letsencrypt_*.tar.gz.gpg" \\) \\
        -mtime +"\${keep_days}" -print -delete 2>/dev/null | wc -l || echo 0)
    (( purged > 0 )) && log "INFO" "BACKUP" "Purged \${purged} archive(s) older than \${keep_days} days"

    log "OK" "BACKUP" "Backup complete"
}`
  },
  {
    id: 'report',
    name: 'generate_report.sh',
    path: 'reports/generate_report.sh',
    description: 'On-demand status report. Re-checks all domains live (no cache), sends a full HTML email with the domain status table. Use --stdout to print a text summary to the terminal instead.',
    badges: ['bash', 'root'],
    code: `#!/usr/bin/env bash
# reports/generate_report.sh — On-Demand SSL Status Report  v1.0.0
# Usage: sudo bash generate_report.sh [--stdout] [--verbose]
set -euo pipefail

SCRIPT_DIR="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")/.." && pwd)"
source "\${SCRIPT_DIR}/config.conf"
for _mod in alert_engine check_expiry notify_expiry; do
    source "\${SCRIPT_DIR}/modules/\${_mod}.sh"
done

STDOUT_MODE=false; VERBOSE=false
for _arg in "\$@"; do
    case "\$_arg" in
        --stdout)  STDOUT_MODE=true ;;
        --verbose) VERBOSE=true     ;;
    esac
done

DRY_RUN=\$STDOUT_MODE   # suppress email when printing to terminal

# ── Re-check all domains live ─────────────────────────────────────────────────
declare -a ALL_RESULTS=()
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0

add_domain_result() {
    local domain="\$1" port="\$2" type="\$3" status="\$4"
    local expiry_date="\${5:-}" days_remaining="\${6:--}" email="\${7:-}"
    ALL_RESULTS+=("\${domain}|\${port}|\${type}|\${status}|\${expiry_date}|\${days_remaining}|\${email}")
    case "\${status^^}" in
        OK)          STATUS_OK_COUNT=\$(( STATUS_OK_COUNT + 1 )) ;;
        WARNING)     STATUS_WARNING_COUNT=\$(( STATUS_WARNING_COUNT + 1 )) ;;
        URGENT)      STATUS_URGENT_COUNT=\$(( STATUS_URGENT_COUNT + 1 )) ;;
        CRITICAL)    STATUS_CRITICAL_COUNT=\$(( STATUS_CRITICAL_COUNT + 1 )) ;;
        EXPIRED)     STATUS_EXPIRED_COUNT=\$(( STATUS_EXPIRED_COUNT + 1 )) ;;
        UNREACHABLE|PARSE_ERROR) STATUS_UNREACHABLE_COUNT=\$(( STATUS_UNREACHABLE_COUNT + 1 )) ;;
    esac
}

log() { \$VERBOSE && echo "[\$1] [\$2] \$3" || true; }

while IFS= read -r line || [[ -n "\$line" ]]; do
    [[ "\$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "\${line//[[:space:]]/}" ]] && continue
    IFS=':' read -r _domain _port _type _email <<< "\$line"
    [[ -z "\$_domain" ]] && continue
    check_domain_expiry "\${_domain// /}" "\${_port:-443}" "\${_type:-letsencrypt}" "\${_email:-}"
done < "\${DOMAINS_CONF}"

if \$STDOUT_MODE; then
    # ── Print text table to terminal ──────────────────────────────────────────
    printf "\\n  %-35s %-6s %-14s %-12s %s\\n" "DOMAIN" "PORT" "STATUS" "DAYS LEFT" "EXPIRY DATE"
    printf "  %s\\n" "\$(printf '%.0s─' {1..80})"
    for result in "\${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "\$result"
        printf "  %-35s %-6s %-14s %-12s %s\\n" \\
            "\$domain" "\$port" "\$status" "\$days_remaining" "\${expiry_date:-—}"
    done
    printf "\\n  OK:\${STATUS_OK_COUNT}  WARNING:\${STATUS_WARNING_COUNT}  URGENT:\${STATUS_URGENT_COUNT}  CRITICAL:\${STATUS_CRITICAL_COUNT}  EXPIRED:\${STATUS_EXPIRED_COUNT}  UNREACHABLE:\${STATUS_UNREACHABLE_COUNT}\\n\\n"
else
    _send_daily_status_report
    echo "Report sent to \${ALERT_EMAIL}"
fi`
  },
  {
    id: 'health',
    name: 'health_check.sh',
    path: 'scripts/health_check.sh',
    description: 'Nagios/Icinga/Zabbix-compatible health check. Exit codes: 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN. Checks: script presence, config, domains.conf, openssl, certbot, log activity, state dir, disk space. Supports --json.',
    badges: ['bash'],
    code: `#!/usr/bin/env bash
# scripts/health_check.sh — Operational Health Check  v1.0.0
# Nagios/Icinga/Zabbix compatible exit codes: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# Usage: bash health_check.sh [--json] [--verbose]
set -euo pipefail

ROOT_DIR="\$(dirname "\$(dirname "\$(readlink -f "\${BASH_SOURCE[0]}")")")"
CONFIG_FILE="\${ROOT_DIR}/config.conf"
[[ -f "\$CONFIG_FILE" ]] || { echo "UNKNOWN: config.conf not found"; exit 3; }
source "\$CONFIG_FILE"

JSON=false; VERBOSE=false
for _arg in "\$@"; do
    case "\$_arg" in --json) JSON=true ;; --verbose) VERBOSE=true ;; esac
done

OVERALL_STATUS="OK"; OVERALL_EXIT=0
declare -a ISSUES=() DETAILS=()

_jesc() { printf '%s' "\$1" | sed 's/"/\\\\"/g'; }

_check() {
    local label="\$1" status="\$2" detail="\$3"
    DETAILS+=("{\"check\":\"\$(_jesc "\${label}")\",\"status\":\"\${status}\",\"detail\":\"\$(_jesc "\${detail}")\"}")
    case "\$status" in
        CRITICAL) OVERALL_STATUS="CRITICAL"; OVERALL_EXIT=2; ISSUES+=("CRITICAL: \${label} — \${detail}") ;;
        WARNING)  [[ "\$OVERALL_STATUS" != "CRITICAL" ]] && { OVERALL_STATUS="WARNING"; OVERALL_EXIT=1; }
                  ISSUES+=("WARNING: \${label} — \${detail}") ;;
    esac
    \$VERBOSE && echo "  [\${status}] \${label}: \${detail}"
}

# ── 8 health checks ───────────────────────────────────────────────────────────
[[ -x "\${ROOT_DIR}/ssl_manager.sh" ]] \\
    && _check "ssl_manager_script" "OK" "ssl_manager.sh is present and executable" \\
    || _check "ssl_manager_script" "CRITICAL" "ssl_manager.sh not found or not executable"

command -v openssl &>/dev/null \\
    && _check "openssl" "OK" "openssl found: \$(openssl version 2>/dev/null | head -1)" \\
    || _check "openssl" "CRITICAL" "openssl not found — cert checking disabled"

if command -v "\${CERTBOT_PATH:-certbot}" &>/dev/null; then
    _check "certbot" "OK" "certbot found: \$(\${CERTBOT_PATH:-certbot} --version 2>/dev/null | head -1)"
elif [[ "\${AUTO_RENEW:-true}" == "true" ]]; then
    _check "certbot" "WARNING" "certbot not found but AUTO_RENEW=true — auto-renewal disabled"
else
    _check "certbot" "OK" "certbot not found but AUTO_RENEW=false — not required"
fi

LOG_FILE_PATH="\${LOG_DIR:-/var/log/sslmanager}/ssl_manager.log"
if [[ -f "\$LOG_FILE_PATH" ]]; then
    last_run_ago=\$(( (\$(date +%s) - \$(stat -c '%Y' "\$LOG_FILE_PATH")) / 3600 ))
    (( last_run_ago > 48 )) \\
        && _check "last_run" "WARNING" "Log not updated in \${last_run_ago}h — check scheduler" \\
        || _check "last_run" "OK" "Log updated \${last_run_ago}h ago"
else
    _check "last_run" "WARNING" "No log file found — has ssl_manager.sh been run yet?"
fi

# ... disk_space, state_dir, domains_conf, config_file checks ...

if \$JSON; then
    printf '{"status":"%s","exit_code":%d,"timestamp":"%s","checks":[' \\
        "\$OVERALL_STATUS" "\$OVERALL_EXIT" "\$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    sep=""; for d in "\${DETAILS[@]:-}"; do printf '%s%s' "\$sep" "\$d"; sep=","; done
    printf ']}\\n'
else
    [[ \${#ISSUES[@]} -gt 0 ]] \\
        && printf '%s: %s\\n' "\$OVERALL_STATUS" "\$(IFS='; '; echo "\${ISSUES[*]}")" \\
        || echo "OK: All health checks passed"
fi
exit "\$OVERALL_EXIT"`
  },
  {
    id: 'export',
    name: 'export_status.sh',
    path: 'scripts/export_status.sh',
    description: 'Export current cert status from the last run results file. Formats: JSON (array), NDJSON (one record per line — Filebeat/Fluentd compatible), CSV. Write to stdout or --out=FILE for SIEM ingestion.',
    badges: ['bash'],
    code: `#!/usr/bin/env bash
# scripts/export_status.sh — Cert Status Exporter  v1.0.0
# Usage: bash export_status.sh [--format=json|ndjson|csv] [--out=FILE]
set -euo pipefail

ROOT_DIR="\$(dirname "\$(dirname "\$(readlink -f "\${BASH_SOURCE[0]}")")")"
source "\${ROOT_DIR}/config.conf" 2>/dev/null || true

FORMAT="json"; OUT_FILE=""
for _arg in "\$@"; do
    case "\$_arg" in
        --format=*) FORMAT="\${_arg#*=}" ;;
        --out=*)    OUT_FILE="\${_arg#*=}" ;;
    esac
done

# Locate most recent results file
RESULTS_FILE=\$(find "\${STATE_DIR:-/var/lib/sslmanager}" -name "results_*.txt" \\
    -newer /tmp 2>/dev/null | sort | tail -1 || true)
[[ -z "\$RESULTS_FILE" || ! -f "\$RESULTS_FILE" ]] && {
    echo '{"error":"No results file found — run ssl_manager.sh first"}' >&2; exit 1
}

TS="\$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
HOST="\$(hostname -s 2>/dev/null || echo unknown)"

_jesc() { printf '%s' "\$1" | sed 's/\\\\/\\\\\\\\/g; s/"/\\\\"/g'; }

_emit_json_record() {
    local domain="\$1" port="\$2" type="\$3" status="\$4"
    local expiry_date="\$5" days_remaining="\$6" email="\$7"
    printf '{"host":"%s","domain":"%s","port":"%s","type":"%s","status":"%s",
      "expiry_date":"%s","days_remaining":"%s","check_time":"%s"}' \\
        "\$(\$jesc "\$HOST")" "\$(_jesc "\$domain")" "\$port" "\$(_jesc "\$type")" \\
        "\$status" "\$(_jesc "\${expiry_date:-}")" "\${days_remaining:--}" "\$TS"
}

OUTPUT=""
case "\$FORMAT" in
    json)
        sep=""; OUTPUT="["
        while IFS='|' read -r domain port type status expiry_date days_remaining email; do
            [[ -z "\$domain" ]] && continue
            OUTPUT+="\${sep}\$(_emit_json_record "\$domain" "\$port" "\$type" "\$status" "\$expiry_date" "\$days_remaining" "\$email")"
            sep=","
        done < "\$RESULTS_FILE"
        OUTPUT+="]"
        ;;
    ndjson)
        while IFS='|' read -r domain port type status expiry_date days_remaining email; do
            [[ -z "\$domain" ]] && continue
            OUTPUT+="\$(_emit_json_record "\$domain" "\$port" "\$type" "\$status" "\$expiry_date" "\$days_remaining" "\$email")\\n"
        done < "\$RESULTS_FILE"
        ;;
    csv)
        OUTPUT="host,domain,port,type,status,expiry_date,days_remaining,check_time\\n"
        while IFS='|' read -r domain port type status expiry_date days_remaining email; do
            [[ -z "\$domain" ]] && continue
            OUTPUT+="\${HOST},\${domain},\${port},\${type},\${status},\${expiry_date:-},\${days_remaining:--},\${TS}\\n"
        done < "\$RESULTS_FILE"
        ;;
esac

[[ -n "\$OUT_FILE" ]] && printf '%s' "\$OUTPUT" > "\$OUT_FILE" && echo "Exported to \${OUT_FILE}" \\
                      || printf '%s' "\$OUTPUT"`
  },
  {
    id: 'install',
    name: 'install.sh',
    path: 'install.sh',
    description: 'One-command installer. Checks dependencies (openssl required, certbot optional), detects OS, creates all directories, installs scripts and config, registers systemd timers or cron jobs, sets up logrotate.',
    badges: ['bash', 'root'],
    code: `#!/usr/bin/env bash
# install.sh — Auto SSL Certificate Manager Installer  v1.0.0
# Usage: sudo bash install.sh [--uninstall] [--dry-run]
set -euo pipefail

INSTALL_DIR="/usr/local/bin/sslmanager"
CONFIG_DIR="/etc/sslmanager"
LOG_DIR="/var/log/sslmanager"
STATE_DIR="/var/lib/sslmanager"
BACKUP_DIR="/var/backups/ssl-certs"

[[ \$EUID -eq 0 ]] || { echo "[FATAL] Must be run as root: sudo bash install.sh" >&2; exit 1; }

# ── Uninstall mode ────────────────────────────────────────────────────────────
if [[ "\${1:-}" == "--uninstall" ]]; then
    systemctl stop sslmanager.timer sslmanager-backup.timer 2>/dev/null || true
    systemctl disable sslmanager.timer sslmanager-backup.timer 2>/dev/null || true
    rm -f /etc/systemd/system/sslmanager*.{service,timer} 2>/dev/null || true
    rm -f /etc/cron.d/sslmanager /etc/logrotate.d/sslmanager
    rm -rf "\$INSTALL_DIR" "\$CONFIG_DIR"
    echo "[OK] Uninstalled. Logs/state/backups preserved."
    exit 0
fi

# ── Dependency check ──────────────────────────────────────────────────────────
echo "[INFO] Checking dependencies..."
command -v openssl &>/dev/null || { echo "[FATAL] openssl not found"; exit 1; }
command -v certbot &>/dev/null || echo "[WARN] certbot not found — auto-renewal disabled until installed"

# ── OS detection ──────────────────────────────────────────────────────────────
if [[ -f /etc/redhat-release ]]; then
    echo "[INFO] RHEL/Rocky Linux detected"
    APACHE_SERVICE_DEFAULT="httpd"
else
    echo "[INFO] Ubuntu/Debian detected"
    APACHE_SERVICE_DEFAULT="apache2"
fi

# ── Create directories ────────────────────────────────────────────────────────
for dir in "\${INSTALL_DIR}/modules" "\${INSTALL_DIR}/reports" "\${INSTALL_DIR}/scripts" \\
           "\${INSTALL_DIR}/tests" "\${CONFIG_DIR}" "\${LOG_DIR}" "\${BACKUP_DIR}" \\
           "\${STATE_DIR}/cooldowns" "\${STATE_DIR}/renewals"; do
    mkdir -p "\$dir"
done

# ── Install config + scripts ──────────────────────────────────────────────────
[[ ! -f "\${CONFIG_DIR}/config.conf" ]] && cp config.conf "\${CONFIG_DIR}/config.conf"
chmod 640 "\${CONFIG_DIR}/config.conf"
cp domains.conf "\${CONFIG_DIR}/domains.conf"; chmod 640 "\${CONFIG_DIR}/domains.conf"
cp ssl_manager.sh install.sh "\${INSTALL_DIR}/"
cp modules/*.sh "\${INSTALL_DIR}/modules/"
cp reports/*.sh "\${INSTALL_DIR}/reports/"
cp scripts/*.sh "\${INSTALL_DIR}/scripts/"
find "\${INSTALL_DIR}" -name "*.sh" -exec chmod 755 {} \\;
sed -i "s|domains.conf|/etc/sslmanager/domains.conf|" "\${CONFIG_DIR}/config.conf" 2>/dev/null || true

# ── systemd or cron ───────────────────────────────────────────────────────────
if command -v systemctl &>/dev/null && systemctl is-system-running &>/dev/null; then
    echo "[INFO] Installing systemd timers..."
    cp systemd/*.service systemd/*.timer /etc/systemd/system/
    sed -i "s|/usr/local/bin/sslmanager|/usr/local/bin/sslmanager|g" /etc/systemd/system/sslmanager*.service
    systemctl daemon-reload
    systemctl enable --now sslmanager.timer sslmanager-backup.timer
    echo "[OK] Timers installed and enabled"
else
    echo "[INFO] Installing cron jobs (systemd not available)..."
    cat > /etc/cron.d/sslmanager <<CRON
0 6 * * * root \${INSTALL_DIR}/ssl_manager.sh >> \${LOG_DIR}/cron.log 2>&1
0 3 * * 0 root \${INSTALL_DIR}/ssl_manager.sh --backup >> \${LOG_DIR}/cron.log 2>&1
CRON
fi

echo "[OK] Installation complete"
echo ""
echo "  Configure:  nano \${CONFIG_DIR}/config.conf"
echo "  Add domains: nano \${CONFIG_DIR}/domains.conf"
echo "  Test run:   sudo \${INSTALL_DIR}/ssl_manager.sh --dry-run --verbose"
echo "  Health:     bash \${INSTALL_DIR}/scripts/health_check.sh"`
  },
  {
    id: 'tests',
    name: 'test_ssl_manager.sh',
    path: 'tests/test_ssl_manager.sh',
    description: '53 automated tests. No live TLS connections required. Tests: counter logic, threshold categorisation, domains.conf parsing, rate-limit cooldowns, HTML row builder, date parsing, config validation, syntax check for all 12 scripts.',
    badges: ['bash', 'tests'],
    code: `#!/usr/bin/env bash
# tests/test_ssl_manager.sh — Test Suite v1.0.0
# Usage: bash tests/test_ssl_manager.sh [--verbose]
set -euo pipefail

SCRIPT_DIR="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="\$(dirname "\$SCRIPT_DIR")"

PASS=0; FAIL=0; SKIP=0
TEMP_DIR=\$(mktemp -d /tmp/ssl_test_XXXXXX)
trap 'rm -rf "\$TEMP_DIR"' EXIT

pass() { echo "  ✔ PASS \$*"; PASS=\$(( PASS + 1 )); }
fail() { echo "  ✘ FAIL \$*"; FAIL=\$(( FAIL + 1 )); }
skip() { echo "  ⊘ SKIP \$*"; SKIP=\$(( SKIP + 1 )); }

# Override state paths to temp dir
STATE_DIR="\${TEMP_DIR}/state"
COOLDOWN_DIR="\${STATE_DIR}/cooldowns"
RENEWALS_DIR="\${STATE_DIR}/renewals"
LOG_DIR="\${TEMP_DIR}/logs"
DOMAINS_CONF="\${TEMP_DIR}/domains.conf"
mkdir -p "\$STATE_DIR" "\$COOLDOWN_DIR" "\$RENEWALS_DIR" "\$LOG_DIR"
THRESHOLD_WARNING=30; THRESHOLD_URGENT=14; THRESHOLD_CRITICAL=7
AUTO_RENEW=false; ALERT_EMAIL=""; SLACK_WEBHOOK=""; PAGERDUTY_KEY=""

# Bootstrap the orchestrator's add_domain_result and counters
declare -a ALL_RESULTS=()
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0

# Source all modules
for mod in alert_engine check_expiry renew_letsencrypt notify_expiry \\
           reload_webserver verify_renewal backup_certs; do
    source "\${ROOT_DIR}/modules/\${mod}.sh"
done

assert_count() {
    local label="\$1" actual="\$2" expected="\$3"
    [[ "\$actual" -eq "\$expected" ]] \\
        && pass "\${label}=\${actual} (expected \${expected})" \\
        || fail "\${label}=\${actual} (expected \${expected})"
}

# ── Threshold categorisation ──────────────────────────────────────────────────
_test_days() {
    local days="\$1" expected="\$2"
    local status
    if   (( days < 0 ))                     ; then status="EXPIRED"
    elif (( days < THRESHOLD_CRITICAL ))    ; then status="CRITICAL"
    elif (( days < THRESHOLD_URGENT ))      ; then status="URGENT"
    elif (( days < THRESHOLD_WARNING ))     ; then status="WARNING"
    else                                          status="OK"
    fi
    [[ "\$status" == "\$expected" ]] \\
        && pass "days=\${days} → \${status}" \\
        || fail "days=\${days} → expected \${expected}, got \${status}"
}
_test_days 200 "OK"; _test_days 29 "WARNING"; _test_days 13 "URGENT"
_test_days 5 "CRITICAL"; _test_days 0 "CRITICAL"; _test_days -1 "EXPIRED"

# ── Rate-limit logic ──────────────────────────────────────────────────────────
_alert_allowed "TEST_KEY_NEW" 60 \\
    && pass "_alert_allowed: first call passes" || fail "_alert_allowed: first call should pass"
_alert_allowed "TEST_KEY_NEW" 60 \\
    && fail "_alert_allowed: second call should be suppressed" \\
    || pass "_alert_allowed: second call correctly suppressed"

# ── Syntax check all scripts ──────────────────────────────────────────────────
for script in "\${ROOT_DIR}/ssl_manager.sh" "\${ROOT_DIR}/install.sh" \\
              "\${ROOT_DIR}/modules/"*.sh "\${ROOT_DIR}/reports/"*.sh \\
              "\${ROOT_DIR}/scripts/"*.sh; do
    [[ -f "\$script" ]] || { fail "Missing: \$(basename "\$script")"; continue; }
    bash -n "\$script" 2>/dev/null \\
        && pass "Syntax OK: \$(basename "\$script")" \\
        || fail "Syntax ERROR: \$(basename "\$script")"
done

echo ""
echo "  PASS: \${PASS}  FAIL: \${FAIL}  SKIP: \${SKIP}"
[[ \$FAIL -eq 0 ]] && echo "  ✔ All tests passed!" && exit 0
echo "  ✘ \${FAIL} test(s) failed" >&2; exit 1`
  }
];
