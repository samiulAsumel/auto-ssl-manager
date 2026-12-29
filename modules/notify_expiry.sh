#!/usr/bin/env bash
# modules/notify_expiry.sh — SSL Expiry Alert Dispatcher  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: _dispatch_ssl_alerts  _send_daily_status_report
# Depends on: alert_engine.sh (must be sourced first), ALL_RESULTS array
# set -euo pipefail is inherited from the orchestrator.

# ── Dispatch immediate alerts for EXPIRED / CRITICAL / URGENT / WARNING ───────
_dispatch_ssl_alerts() {
    local expired_results=()
    local critical_results=()
    local urgent_results=()
    local warning_results=()

    for result in "${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$result"
        case "${status^^}" in
            EXPIRED)  expired_results+=("$result")  ;;
            CRITICAL) critical_results+=("$result") ;;
            URGENT)   urgent_results+=("$result")   ;;
            WARNING)  warning_results+=("$result")  ;;
        esac
    done

    # ── EXPIRED — always alert, no rate limit ─────────────────────────────
    if [[ ${#expired_results[@]} -gt 0 ]]; then
        local subject
        subject="${#expired_results[@]} SSL certificate(s) EXPIRED on $(hostname -s)"
        _send_alert "EXPIRED" "$subject" "${expired_results[@]}"
        log "OK" "NOTIFY" "EXPIRED alert dispatched (${#expired_results[@]} cert(s))"
    fi

    # ── CRITICAL — always alert, no rate limit ────────────────────────────
    if [[ ${#critical_results[@]} -gt 0 ]]; then
        local subject
        subject="${#critical_results[@]} SSL certificate(s) expiring in < ${THRESHOLD_CRITICAL} days on $(hostname -s)"
        _send_alert "CRITICAL" "$subject" "${critical_results[@]}"
        log "OK" "NOTIFY" "CRITICAL alert dispatched (${#critical_results[@]} cert(s))"
    fi

    # ── URGENT — rate-limited (once per 24 hours) ─────────────────────────
    if [[ ${#urgent_results[@]} -gt 0 ]]; then
        local key
        key="URGENT_SSL_$(date '+%Y%m%d')"
        if _alert_allowed "$key" "${URGENT_ALERT_COOLDOWN:-1440}"; then
            local subject
            subject="${#urgent_results[@]} SSL certificate(s) expiring in < ${THRESHOLD_URGENT} days on $(hostname -s)"
            _send_alert "URGENT" "$subject" "${urgent_results[@]}"
            log "OK" "NOTIFY" "URGENT alert dispatched (${#urgent_results[@]} cert(s))"
        fi
    fi

    # ── WARNING — rate-limited (once per 48 hours) ────────────────────────
    if [[ ${#warning_results[@]} -gt 0 ]]; then
        local key
        key="WARNING_SSL_$(date '+%Y%m%d')"
        if _alert_allowed "$key" "${WARNING_ALERT_COOLDOWN:-2880}"; then
            local subject
            subject="${#warning_results[@]} SSL certificate(s) expiring within ${THRESHOLD_WARNING} days on $(hostname -s)"
            _send_alert "WARNING" "$subject" "${warning_results[@]}"
            log "OK" "NOTIFY" "WARNING alert dispatched (${#warning_results[@]} cert(s))"
        fi
    fi
}

# ── Daily full-domain status report ──────────────────────────────────────────
_send_daily_status_report() {
    [[ ${#ALL_RESULTS[@]:-} -eq 0 ]] && {
        log "INFO" "NOTIFY" "No domain results — skipping daily report"
        return 0
    }

    ${DRY_RUN:-false} && {
        log "INFO" "NOTIFY" "[DRY-RUN] Would send daily status report"
        return 0
    }

    if [[ -z "${ALERT_EMAIL:-}" ]]; then
        log "WARN" "NOTIFY" "ALERT_EMAIL not set — skipping daily report"
        return 0
    fi

    local host; host=$(hostname -s 2>/dev/null || echo unknown)
    local ts; ts=$(date '+%Y-%m-%d')
    local total=${#ALL_RESULTS[@]}

    # Determine overall severity for header colour
    local overall_severity="OK"
    (( STATUS_EXPIRED_COUNT > 0 ))  && overall_severity="EXPIRED"
    (( STATUS_CRITICAL_COUNT > 0 )) && [[ "$overall_severity" == "OK" ]] && overall_severity="CRITICAL"
    (( STATUS_URGENT_COUNT > 0 ))   && [[ "$overall_severity" == "OK" ]] && overall_severity="URGENT"
    (( STATUS_WARNING_COUNT > 0 ))  && [[ "$overall_severity" == "OK" ]] && overall_severity="WARNING"

    # Build HTML rows for all domains
    local html_rows=()
    for result in "${ALL_RESULTS[@]}"; do
        html_rows+=("$(_result_to_html_row "$result")")
    done

    local subject="[SSLReport] ${ts} — ${total} domain(s) on ${host}"
    local full_subject="${subject}"

    # Build a full HTML body with summary grid + table
    local colour
    case "${overall_severity^^}" in
        EXPIRED)  colour="#cc0000" ;;
        CRITICAL) colour="#cc0000" ;;
        URGENT)   colour="#e65c00" ;;
        WARNING)  colour="#e6b800" ;;
        *)        colour="#2e7d32" ;;
    esac

    local html
    html=$(cat <<HTML
<!DOCTYPE html>
<html>
<head><meta charset="UTF-8">
<style>
  body   { font-family: 'Segoe UI', Arial, sans-serif; background:#f4f4f4; margin:0; padding:0; }
  .wrap  { max-width:760px; margin:30px auto; background:#fff;
           border-radius:8px; overflow:hidden; box-shadow:0 2px 8px rgba(0,0,0,.12); }
  .hdr   { background:${colour}; color:#fff; padding:24px 32px; }
  .hdr h1{ margin:0; font-size:20px; }
  .hdr p { margin:6px 0 0; opacity:.85; font-size:13px; }
  .body  { padding:28px 32px; }
  .grid  { display:flex; gap:12px; margin-bottom:24px; flex-wrap:wrap; }
  .card  { flex:1; min-width:80px; text-align:center; border-radius:6px;
           padding:12px 8px; }
  .c-ok  { background:#e8f5e9; color:#2e7d32; }
  .c-warn{ background:#fff8e1; color:#f57c00; }
  .c-urg { background:#fff3e0; color:#e65c00; }
  .c-crit{ background:#ffebee; color:#cc0000; }
  .c-exp { background:#fce4ec; color:#880e4f; }
  .c-un  { background:#f5f5f5; color:#555; }
  .num   { font-size:28px; font-weight:700; }
  .lbl   { font-size:11px; text-transform:uppercase; margin-top:4px; }
  table  { width:100%; border-collapse:collapse; margin:16px 0; }
  th     { background:#f0f0f0; text-align:left; padding:8px 12px;
           font-size:12px; text-transform:uppercase; color:#555; }
  td     { padding:8px 12px; border-bottom:1px solid #eee; font-size:13px; vertical-align:top; }
  .st-OK       { color:#2e7d32; font-weight:600; }
  .st-WARNING  { color:#f57c00; font-weight:600; }
  .st-URGENT   { color:#e65c00; font-weight:700; }
  .st-CRITICAL { color:#cc0000; font-weight:700; }
  .st-EXPIRED  { color:#7b0000; font-weight:700; background:#fff3f3; }
  .st-UNREACHABLE{ color:#777; font-style:italic; }
  .footer { background:#f9f9f9; padding:16px 32px; font-size:11px; color:#999;
            border-top:1px solid #eee; }
</style></head>
<body>
<div class="wrap">
  <div class="hdr">
    <h1>&#128274; SSL Certificate Status Report — ${ts}</h1>
    <p>Host: $(hostname -f 2>/dev/null || echo unknown) &nbsp;|&nbsp; ${total} domain(s) monitored</p>
  </div>
  <div class="body">
    <div class="grid">
      <div class="card c-ok">
        <div class="num">${STATUS_OK_COUNT:-0}</div><div class="lbl">OK</div>
      </div>
      <div class="card c-warn">
        <div class="num">${STATUS_WARNING_COUNT:-0}</div><div class="lbl">Warning</div>
      </div>
      <div class="card c-urg">
        <div class="num">${STATUS_URGENT_COUNT:-0}</div><div class="lbl">Urgent</div>
      </div>
      <div class="card c-crit">
        <div class="num">${STATUS_CRITICAL_COUNT:-0}</div><div class="lbl">Critical</div>
      </div>
      <div class="card c-exp">
        <div class="num">${STATUS_EXPIRED_COUNT:-0}</div><div class="lbl">Expired</div>
      </div>
      <div class="card c-un">
        <div class="num">${STATUS_UNREACHABLE_COUNT:-0}</div><div class="lbl">Unreachable</div>
      </div>
    </div>
    <table>
      <tr>
        <th>Domain</th><th>Port</th><th>Type</th>
        <th>Status</th><th>Expiry Date</th><th>Days Left</th>
      </tr>
HTML
)

    for row in "${html_rows[@]}"; do
        html+="      ${row}"$'\n'
    done

    html+=$(cat <<HTML
    </table>
    <p style="font-size:12px;color:#777;margin-top:20px;">
      Auto SSL Certificate Manager v${VERSION:-1.0.0} — run ${RUN_ID:-}
    </p>
  </div>
  <div class="footer">This is an automated daily report. Do not reply to this message.</div>
</div>
</body></html>
HTML
)

    if command -v mailx &>/dev/null; then
        echo "$html" | mailx -a "Content-Type: text/html" \
            -s "$full_subject" \
            -r "${ALERT_FROM:-sslmanager@localhost}" \
            "$ALERT_EMAIL" 2>/dev/null \
        && log "OK" "NOTIFY" "Daily report sent via mailx → ${ALERT_EMAIL}" \
        || log "WARN" "NOTIFY" "mailx failed for daily report"

    elif command -v sendmail &>/dev/null; then
        {
            echo "To: ${ALERT_EMAIL}"
            echo "From: ${ALERT_FROM:-sslmanager@localhost}"
            echo "Subject: ${full_subject}"
            echo "Content-Type: text/html; charset=UTF-8"
            echo "MIME-Version: 1.0"
            echo ""
            echo "$html"
        } | sendmail -t 2>/dev/null \
        && log "OK" "NOTIFY" "Daily report sent via sendmail → ${ALERT_EMAIL}" \
        || log "WARN" "NOTIFY" "sendmail failed for daily report"
    else
        log "WARN" "NOTIFY" "No mail agent found — daily report not sent"
    fi
}
