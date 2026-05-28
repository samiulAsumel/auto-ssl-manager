#!/usr/bin/env bash
# modules/alert_engine.sh — Alert Engine  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: _send_alert  _alert_allowed  _build_email_html  _build_slack_payload
#           _build_teams_payload  _send_pagerduty
# Channels: email (sendmail/mailx), Slack, Microsoft Teams, PagerDuty
# set -euo pipefail is inherited from the orchestrator.

# ── Rate-limit helper ─────────────────────────────────────────────────────────
# Returns 0 (allow) or 1 (suppressed) for a given alert key.
_alert_allowed() {
    local key="$1" cooldown_min="${2:-${URGENT_ALERT_COOLDOWN:-1440}}"
    local slug; slug=$(echo "$key" | tr -cs 'a-zA-Z0-9' '_')
    local stamp_file="${COOLDOWN_DIR:-/var/lib/sslmanager/cooldowns}/${slug}"
    local now; now=$(date +%s)
    local cutoff=$(( now - cooldown_min * 60 ))

    if [[ -f "$stamp_file" ]]; then
        local last; last=$(cat "$stamp_file" 2>/dev/null || echo 0)
        if [[ "$last" -gt "$cutoff" ]]; then
            local wait=$(( (last - cutoff) / 60 ))
            log "INFO" "ALERT" "Rate-limited '${key}' — suppressed for ${wait} more min"
            return 1
        fi
    fi
    ${DRY_RUN:-false} || echo "$now" > "$stamp_file"
    return 0
}

# ── HTML email body builder ───────────────────────────────────────────────────
# _build_email_html SUBJECT SEVERITY ROW [ROW ...]
# Each ROW is a pipe-delimited string to be rendered in the table.
# Columns depend on caller; rows are pre-formatted as <tr>...</tr> HTML.
_build_email_html() {
    local subject="$1" severity="$2"
    shift 2
    local rows=("$@")

    local colour
    case "${severity^^}" in
        CRITICAL|EXPIRED) colour="#cc0000" ;;
        URGENT)           colour="#e65c00" ;;
        WARNING)          colour="#e6b800" ;;
        OK)               colour="#2e7d32" ;;
        *)                colour="#0073e6" ;;
    esac

    cat <<HTML
<!DOCTYPE html>
<html>
<head><meta charset="UTF-8">
<style>
  body   { font-family: 'Segoe UI', Arial, sans-serif; background:#f4f4f4; margin:0; padding:0; }
  .wrap  { max-width:720px; margin:30px auto; background:#fff;
           border-radius:8px; overflow:hidden; box-shadow:0 2px 8px rgba(0,0,0,.12); }
  .hdr   { background:${colour}; color:#fff; padding:24px 32px; }
  .hdr h1{ margin:0; font-size:20px; }
  .hdr p { margin:6px 0 0; opacity:.85; font-size:13px; }
  .body  { padding:28px 32px; }
  table  { width:100%; border-collapse:collapse; margin:16px 0; }
  th     { background:#f0f0f0; text-align:left; padding:8px 12px;
           font-size:12px; text-transform:uppercase; color:#555; }
  td     { padding:8px 12px; border-bottom:1px solid #eee; font-size:13px; vertical-align:top; }
  .st-OK       { color:#2e7d32; font-weight:600; }
  .st-WARNING  { color:#f57c00; font-weight:600; }
  .st-URGENT   { color:#e65c00; font-weight:700; }
  .st-CRITICAL { color:#cc0000; font-weight:700; }
  .st-EXPIRED  { color:#7b0000; font-weight:700; background:#fff3f3; }
  .st-UNREACHABLE { color:#777; font-style:italic; }
  .footer { background:#f9f9f9; padding:16px 32px; font-size:11px; color:#999;
            border-top:1px solid #eee; }
</style></head>
<body>
<div class="wrap">
  <div class="hdr">
    <h1>&#128274; ${subject}</h1>
    <p>Host: $(hostname -f 2>/dev/null || echo unknown) &nbsp;|&nbsp; $(date '+%Y-%m-%d %H:%M:%S %Z')</p>
  </div>
  <div class="body">
    <table>
      <tr>
        <th>Domain</th><th>Port</th><th>Type</th>
        <th>Status</th><th>Expiry Date</th><th>Days Left</th>
      </tr>
HTML

    for row in "${rows[@]}"; do
        echo "      ${row}"
    done

    cat <<HTML
    </table>
    <p style="font-size:12px;color:#777;margin-top:20px;">
      Auto SSL Certificate Manager v${VERSION:-1.0.0}
    </p>
  </div>
  <div class="footer">This is an automated alert. Do not reply to this message.</div>
</div>
</body></html>
HTML
}

# ── Domain result → HTML table row ───────────────────────────────────────────
_result_to_html_row() {
    local result="$1"
    IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$result"
    local st_class="st-${status^^}"
    local days_display="${days_remaining}"
    [[ "$days_remaining" == "-" || -z "$days_remaining" ]] && days_display="—"
    [[ "$days_remaining" =~ ^-[0-9] ]] && days_display="<strong>${days_remaining} (EXPIRED)</strong>"

    printf '<tr><td>%s</td><td>%s</td><td>%s</td><td class="%s">%s</td><td>%s</td><td>%s</td></tr>' \
        "$domain" "$port" "$type" "$st_class" "$status" \
        "${expiry_date:-—}" "$days_display"
}

# ── Slack message builder ─────────────────────────────────────────────────────
_build_slack_payload() {
    local subject="$1" severity="$2"
    shift 2
    local results=("$@")

    local emoji colour
    case "${severity^^}" in
        CRITICAL|EXPIRED) emoji=":red_circle:";    colour="danger"  ;;
        URGENT)           emoji=":orange_circle:"; colour="warning" ;;
        WARNING)          emoji=":yellow_circle:"; colour="warning" ;;
        *)                emoji=":white_check_mark:"; colour="good" ;;
    esac

    local text fields=""
    text="${emoji} *${subject}* on \`$(hostname -s 2>/dev/null)\`\n"

    for r in "${results[@]:0:8}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
        fields+="*[${status^^}]* \`${domain}:${port}\` — ${days_remaining} days (${type})\n"
    done

    printf '{"attachments":[{"color":"%s","text":"%s","fields":[{"value":"%s","short":false}],"footer":"SSL Manager v%s","ts":%s}]}' \
        "$colour" \
        "$(echo -n "$text" | sed 's/"/\\"/g')" \
        "$(echo -n "$fields" | sed 's/"/\\"/g')" \
        "${VERSION:-1.0.0}" \
        "$(date +%s)"
}

# ── Microsoft Teams message builder ──────────────────────────────────────────
_build_teams_payload() {
    local subject="$1" severity="$2"
    shift 2
    local results=("$@")

    local colour
    case "${severity^^}" in
        CRITICAL|EXPIRED) colour="FF0000" ;;
        URGENT)           colour="FF6600" ;;
        WARNING)          colour="FFCC00" ;;
        *)                colour="2e7d32" ;;
    esac

    local facts=""
    local i=0
    for r in "${results[@]:0:8}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
        [[ $i -gt 0 ]] && facts+=","
        facts+="{\"name\":\"[${status^^}] ${domain}:${port}\",\"value\":\"${days_remaining} days — expires ${expiry_date}\"}"
        (( i++ )) || true
    done

    local host; host=$(hostname -f 2>/dev/null || echo unknown)
    local ts; ts=$(date '+%Y-%m-%d %H:%M:%S %Z')

    printf '{"@type":"MessageCard","@context":"https://schema.org/extensions","themeColor":"%s","summary":"%s","sections":[{"activityTitle":"**%s**","activitySubtitle":"Host: %s | %s","facts":[%s]}]}' \
        "$colour" \
        "$(echo -n "$subject" | sed 's/"/\\"/g')" \
        "$(echo -n "$subject" | sed 's/"/\\"/g')" \
        "$host" "$ts" "$facts"
}

# ── PagerDuty event sender ────────────────────────────────────────────────────
_send_pagerduty() {
    local severity="$1" subject="$2"
    shift 2
    local results=("$@")

    [[ -z "${PAGERDUTY_KEY:-}" ]] && {
        log "WARN" "ALERT" "PAGERDUTY_KEY not set — skipping PagerDuty"
        return 0
    }
    command -v curl &>/dev/null || {
        log "WARN" "ALERT" "curl not found — PagerDuty alert skipped"
        return 0
    }

    local pd_severity
    case "${severity^^}" in
        CRITICAL|EXPIRED) pd_severity="critical" ;;
        URGENT)           pd_severity="error"    ;;
        WARNING)          pd_severity="warning"  ;;
        *)                pd_severity="info"     ;;
    esac

    local dedup_key; dedup_key="sslmanager_${severity^^}_$(hostname -s)_$(date '+%Y%m%d_%H')"
    local host; host=$(hostname -f 2>/dev/null || echo unknown)

    local details="" i=0
    for r in "${results[@]:0:10}"; do
        IFS='|' read -r domain port type status expiry_date days_remaining email <<< "$r"
        [[ $i -gt 0 ]] && details+=","
        details+="\"domain_$((i+1))\":\"[${status}] ${domain}:${port} — ${days_remaining} days\""
        (( i++ )) || true
    done

    local payload
    payload=$(printf '{
  "routing_key": "%s",
  "event_action": "trigger",
  "dedup_key": "%s",
  "payload": {
    "summary": "%s",
    "severity": "%s",
    "source": "%s",
    "timestamp": "%s",
    "custom_details": { %s }
  }
}' \
        "${PAGERDUTY_KEY}" \
        "$dedup_key" \
        "$(echo -n "$subject" | sed 's/"/\\"/g')" \
        "$pd_severity" \
        "$host" \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        "$details")

    curl -s -X POST \
        -H "Content-Type: application/json" \
        --data "$payload" \
        "https://events.pagerduty.com/v2/enqueue" &>/dev/null \
    && log "OK" "ALERT" "PagerDuty event triggered (severity: ${pd_severity})" \
    || log "WARN" "ALERT" "PagerDuty API call failed"
}

# ── Core send function ────────────────────────────────────────────────────────
# _send_alert SEVERITY SUBJECT HTML_ROWS RESULT [RESULT ...]
# html_rows and results are positional; html_rows is a newline-joined string.
_send_alert() {
    local severity="$1" subject="$2"
    shift 2
    local results=("$@")

    ${DRY_RUN:-false} && {
        log "INFO" "ALERT" "[DRY-RUN] Would send ${severity} alert: ${subject}"
        return 0
    }

    local method="${ALERT_METHOD:-email}"

    # Build HTML rows for email
    local html_rows=()
    for r in "${results[@]}"; do
        html_rows+=("$(_result_to_html_row "$r")")
    done

    # ── Email ──────────────────────────────────────────────────────────────
    if [[ "$method" == *"email"* || "$method" == "both" ]]; then
        if [[ -z "${ALERT_EMAIL:-}" ]]; then
            log "WARN" "ALERT" "ALERT_EMAIL not set — skipping email"
        else
            local html
            html=$(_build_email_html "$subject" "$severity" "${html_rows[@]}")
            local full_subject
            full_subject="[SSLAlert][${severity^^}] ${subject} @ $(hostname -s)"

            if command -v mailx &>/dev/null; then
                echo "$html" | mailx -a "Content-Type: text/html" \
                    -s "$full_subject" \
                    -r "${ALERT_FROM:-sslmanager@localhost}" \
                    "$ALERT_EMAIL" 2>/dev/null \
                && log "OK" "ALERT" "Email sent via mailx → ${ALERT_EMAIL}" \
                || log "WARN" "ALERT" "mailx failed"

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
                && log "OK" "ALERT" "Email sent via sendmail → ${ALERT_EMAIL}" \
                || log "WARN" "ALERT" "sendmail failed"
            else
                log "WARN" "ALERT" "No mail agent found (mailx/sendmail) — email not sent"
            fi
        fi
    fi

    # ── Slack ──────────────────────────────────────────────────────────────
    if [[ "$method" == *"slack"* || "$method" == "both" ]]; then
        if [[ -z "${SLACK_WEBHOOK:-}" ]]; then
            log "WARN" "ALERT" "SLACK_WEBHOOK not set — skipping Slack"
        elif command -v curl &>/dev/null; then
            local payload
            payload=$(_build_slack_payload "$subject" "$severity" "${results[@]}")
            curl -s -X POST -H 'Content-type: application/json' \
                --data "$payload" \
                "$SLACK_WEBHOOK" &>/dev/null \
            && log "OK" "ALERT" "Slack message sent" \
            || log "WARN" "ALERT" "Slack webhook call failed"
        else
            log "WARN" "ALERT" "curl not found — Slack alert skipped"
        fi
    fi

    # ── Microsoft Teams ────────────────────────────────────────────────────
    if [[ "$method" == *"teams"* ]]; then
        if [[ -z "${TEAMS_WEBHOOK:-}" ]]; then
            log "WARN" "ALERT" "TEAMS_WEBHOOK not set — skipping Teams"
        elif command -v curl &>/dev/null; then
            local payload
            payload=$(_build_teams_payload "$subject" "$severity" "${results[@]}")
            curl -s -X POST -H 'Content-Type: application/json' \
                --data "$payload" \
                "$TEAMS_WEBHOOK" &>/dev/null \
            && log "OK" "ALERT" "Teams message sent" \
            || log "WARN" "ALERT" "Teams webhook call failed"
        else
            log "WARN" "ALERT" "curl not found — Teams alert skipped"
        fi
    fi

    # ── PagerDuty (CRITICAL/EXPIRED/URGENT if key is set) ─────────────────
    if [[ -n "${PAGERDUTY_KEY:-}" ]]; then
        case "${severity^^}" in
            CRITICAL|EXPIRED|URGENT)
                _send_pagerduty "$severity" "$subject" "${results[@]}" ;;
        esac
    fi
}
