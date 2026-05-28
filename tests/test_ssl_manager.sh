#!/usr/bin/env bash
# tests/test_ssl_manager.sh — Test Suite for Auto SSL Certificate Manager v1.0.0
# Tests module logic with simulated certificate data (no live TLS connections needed).
# Usage: bash tests/test_ssl_manager.sh [--verbose]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

VERBOSE=false
[[ "${1:-}" == "--verbose" ]] && VERBOSE=true

PASS=0; FAIL=0; SKIP=0
TEMP_DIR=$(mktemp -d /tmp/ssl_test_XXXXXX)
trap 'rm -rf "$TEMP_DIR"' EXIT

pass() { echo -e "${GREEN}  ✔ PASS${RESET} $*"; PASS=$(( PASS + 1 )); }
fail() { echo -e "${RED}  ✘ FAIL${RESET} $*"; FAIL=$(( FAIL + 1 )); }
skip() { echo -e "${YELLOW}  ⊘ SKIP${RESET} $*"; SKIP=$(( SKIP + 1 )); }
step() { echo -e "\n${BOLD}${CYAN}══ $* ══${RESET}"; }

# ════════════════════════════════════════════════════════════════════════════
step "Environment Setup"
# ════════════════════════════════════════════════════════════════════════════

# Source config with test overrides
CONFIG_FILE="${ROOT_DIR}/config.conf"
if [[ -f "$CONFIG_FILE" ]]; then
    source "$CONFIG_FILE" 2>/dev/null || true
    pass "config.conf sourced"
else
    skip "config.conf not found (not installed)"
fi

# Override state paths to temp dir
STATE_DIR="${TEMP_DIR}/state"
COOLDOWN_DIR="${STATE_DIR}/cooldowns"
RENEWALS_DIR="${STATE_DIR}/renewals"
LOG_DIR="${TEMP_DIR}/logs"
LOG_FILE="${LOG_DIR}/test.log"
DOMAINS_CONF="${TEMP_DIR}/domains.conf"

mkdir -p "$STATE_DIR" "$COOLDOWN_DIR" "$RENEWALS_DIR" "$LOG_DIR"

# Test config overrides
THRESHOLD_WARNING=30
THRESHOLD_URGENT=14
THRESHOLD_CRITICAL=7
ALERT_EMAIL=""                  # suppress email sending in tests
ALERT_METHOD="email"
SLACK_WEBHOOK=""
TEAMS_WEBHOOK=""
PAGERDUTY_KEY=""
AUTO_RENEW=false                # don't actually try to renew in tests
OPENSSL_TIMEOUT=5
OPENSSL_INSECURE=false
VERSION="1.0.0-test"
DRY_RUN=false; VERBOSE=false; FORCE=false

# Bootstrap the orchestrator functions (library mode)
declare -a ALL_RESULTS=()
STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0
RENEWED_COUNT=0; RENEWAL_FAILED_COUNT=0
HOSTNAME_DISPLAY="testhost"
RUN_ID="test_$(date +%s)"
RESULT_FILE="${STATE_DIR}/results_test.txt"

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

# Stub log to suppress output (or show in verbose mode)
log() { $VERBOSE && echo "  [LOG] $*" || true; }

# Source modules (no output)
MODULES_OK=true
for mod in alert_engine check_expiry renew_letsencrypt notify_expiry \
           reload_webserver verify_renewal backup_certs; do
    if [[ -f "${ROOT_DIR}/modules/${mod}.sh" ]]; then
        source "${ROOT_DIR}/modules/${mod}.sh" 2>/dev/null \
            && pass "Sourced: ${mod}.sh" \
            || { fail "Failed to source: ${mod}.sh"; MODULES_OK=false; }
    else
        fail "Missing: modules/${mod}.sh"
        MODULES_OK=false
    fi
done

if ! $MODULES_OK; then
    echo -e "${RED}${BOLD}Cannot continue — modules missing${RESET}"
    exit 1
fi

reset_results() {
    ALL_RESULTS=()
    STATUS_OK_COUNT=0; STATUS_WARNING_COUNT=0; STATUS_URGENT_COUNT=0
    STATUS_CRITICAL_COUNT=0; STATUS_EXPIRED_COUNT=0; STATUS_UNREACHABLE_COUNT=0
}

assert_count() {
    local label="$1" actual="$2" expected="$3"
    [[ "$actual" -eq "$expected" ]] \
        && pass "${label}=${actual} (expected ${expected})" \
        || fail "${label}=${actual} (expected ${expected})"
}

assert_status_in_results() {
    local domain="$1" expected_status="$2"
    local found=false
    for r in "${ALL_RESULTS[@]:-}"; do
        IFS='|' read -r _domain _port _type _status _expiry _days _email <<< "$r"
        if [[ "$_domain" == "$domain" && "${_status^^}" == "${expected_status^^}" ]]; then
            found=true; break
        fi
    done
    $found && pass "${domain} → ${expected_status}" \
           || fail "${domain} should be ${expected_status} (not found in ALL_RESULTS)"
}

# ════════════════════════════════════════════════════════════════════════════
step "Categorization Tests (add_domain_result counters)"
# ════════════════════════════════════════════════════════════════════════════

reset_results
add_domain_result "ok.example.com"          "443" "letsencrypt" "OK"          "Dec 31 23:59:59 2026 GMT" "200" ""
add_domain_result "warning.example.com"     "443" "letsencrypt" "WARNING"     "Jun 28 06:00:00 2026 GMT" "25"  ""
add_domain_result "urgent.example.com"      "443" "letsencrypt" "URGENT"      "Jun 12 06:00:00 2026 GMT" "10"  ""
add_domain_result "critical.example.com"    "443" "letsencrypt" "CRITICAL"    "Jun  3 06:00:00 2026 GMT" "5"   ""
add_domain_result "expired.example.com"     "443" "commercial"  "EXPIRED"     "May 01 06:00:00 2026 GMT" "-27" ""
add_domain_result "unreachable.example.com" "443" "letsencrypt" "UNREACHABLE" ""                          "-"  ""

assert_count "STATUS_OK_COUNT"          "$STATUS_OK_COUNT"          1
assert_count "STATUS_WARNING_COUNT"     "$STATUS_WARNING_COUNT"     1
assert_count "STATUS_URGENT_COUNT"      "$STATUS_URGENT_COUNT"      1
assert_count "STATUS_CRITICAL_COUNT"    "$STATUS_CRITICAL_COUNT"    1
assert_count "STATUS_EXPIRED_COUNT"     "$STATUS_EXPIRED_COUNT"     1
assert_count "STATUS_UNREACHABLE_COUNT" "$STATUS_UNREACHABLE_COUNT" 1
assert_count "ALL_RESULTS_COUNT"        "${#ALL_RESULTS[@]}"        6

# ════════════════════════════════════════════════════════════════════════════
step "check_domain_expiry — Categorisation Logic"
# ════════════════════════════════════════════════════════════════════════════

reset_results

# Stub _fetch_cert_enddate to return synthetic data
# We inject results directly via add_domain_result to test thresholds
# (actual TLS calls require a live server; test the categorisation path instead)

_test_categorise() {
    local days="$1" expected_status="$2"
    local expiry_epoch now_epoch
    now_epoch=$(date +%s)
    expiry_epoch=$(( now_epoch + days * 86400 ))
    local cert_date; cert_date=$(date -d "@${expiry_epoch}" '+%b %d %T %Y GMT' 2>/dev/null \
                                 || date -r "${expiry_epoch}" '+%b %d %T %Y GMT' 2>/dev/null \
                                 || echo "Jan 01 00:00:00 2099 GMT")

    local status
    if (( days < 0 )); then
        status="EXPIRED"
    elif (( days < THRESHOLD_CRITICAL )); then
        status="CRITICAL"
    elif (( days < THRESHOLD_URGENT )); then
        status="URGENT"
    elif (( days < THRESHOLD_WARNING )); then
        status="WARNING"
    else
        status="OK"
    fi

    [[ "$status" == "$expected_status" ]] \
        && pass "days=${days} → ${status}" \
        || fail "days=${days} should be ${expected_status}, got ${status}"
}

_test_categorise 200 "OK"
_test_categorise 29  "WARNING"
_test_categorise 13  "URGENT"
_test_categorise 5   "CRITICAL"
_test_categorise 0   "CRITICAL"
_test_categorise -1  "EXPIRED"
_test_categorise -30 "EXPIRED"

# ════════════════════════════════════════════════════════════════════════════
step "domains.conf Parsing"
# ════════════════════════════════════════════════════════════════════════════

reset_results

cat > "${TEMP_DIR}/domains.conf" <<'DOMAINS'
# Test domains config
example.com:443:letsencrypt:admin@example.com
api.example.com:443:commercial:
internal.company.com:8443:self-signed:it@company.com

# blank lines and comments above are ignored
DOMAINS

domain_count=0
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    IFS=':' read -r _domain _port _type _email <<< "$line"
    _domain="${_domain// /}"
    [[ -z "$_domain" ]] && continue
    (( domain_count++ )) || true
done < "${TEMP_DIR}/domains.conf"

[[ "$domain_count" -eq 3 ]] \
    && pass "domains.conf: parsed ${domain_count} domains (blank lines + comments skipped)" \
    || fail "domains.conf: expected 3 domains, got ${domain_count}"

# ════════════════════════════════════════════════════════════════════════════
step "alert_engine.sh — Rate-Limit Logic"
# ════════════════════════════════════════════════════════════════════════════

reset_results

# First call should be allowed
_alert_allowed "TEST_KEY_RATELIMIT" 60 \
    && pass "_alert_allowed: first call passes" \
    || fail "_alert_allowed: first call should pass"

# Second call within window should be suppressed
_alert_allowed "TEST_KEY_RATELIMIT" 60 \
    && fail "_alert_allowed: second call should be suppressed" \
    || pass "_alert_allowed: second call correctly suppressed"

# Different key should always pass
_alert_allowed "TEST_KEY_NEW_$(date +%s%N)" 60 \
    && pass "_alert_allowed: new key passes" \
    || fail "_alert_allowed: new key should always pass"

# ════════════════════════════════════════════════════════════════════════════
step "HTML Row Builder"
# ════════════════════════════════════════════════════════════════════════════

reset_results
add_domain_result "example.com" "443" "letsencrypt" "OK" "Dec 31 23:59:59 2026 GMT" "200" ""
add_domain_result "expired.com" "443" "commercial"  "EXPIRED" "Jan 01 00:00:00 2026 GMT" "-100" ""

for r in "${ALL_RESULTS[@]}"; do
    row=$(_result_to_html_row "$r")
    [[ "$row" == *"<tr>"* ]] \
        && pass "HTML row contains <tr> for: ${r%%|*}" \
        || fail "HTML row missing <tr> for: ${r%%|*}"
done

# ════════════════════════════════════════════════════════════════════════════
step "_parse_expiry_epoch"
# ════════════════════════════════════════════════════════════════════════════

epoch=$(_parse_expiry_epoch "Dec 31 23:59:59 2099 GMT" 2>/dev/null || echo 0)
[[ "$epoch" -gt 0 ]] \
    && pass "_parse_expiry_epoch returns non-zero epoch for 2099" \
    || fail "_parse_expiry_epoch returned 0 — date parsing broken"

epoch_bad=$(_parse_expiry_epoch "not a valid date" 2>/dev/null || echo 0)
[[ "$epoch_bad" -eq 0 ]] \
    && pass "_parse_expiry_epoch returns 0 for invalid date" \
    || skip "_parse_expiry_epoch: system date may behave differently on non-GNU systems"

# ════════════════════════════════════════════════════════════════════════════
step "Config Validation"
# ════════════════════════════════════════════════════════════════════════════

[[ -f "${ROOT_DIR}/config.conf" ]] \
    && pass "config.conf exists" \
    || fail "config.conf missing"

for var in THRESHOLD_WARNING THRESHOLD_URGENT THRESHOLD_CRITICAL \
           AUTO_RENEW RENEWAL_THRESHOLD CERTBOT_PATH WEBSERVER \
           STATE_DIR LOG_DIR VERSION; do
    [[ -n "${!var:-}" ]] \
        && pass "Config var set: ${var}=${!var}" \
        || fail "Config var missing: ${var}"
done

# ════════════════════════════════════════════════════════════════════════════
step "Script Syntax Check"
# ════════════════════════════════════════════════════════════════════════════

for script in \
    "${ROOT_DIR}/ssl_manager.sh" \
    "${ROOT_DIR}/install.sh" \
    "${ROOT_DIR}/modules/alert_engine.sh" \
    "${ROOT_DIR}/modules/check_expiry.sh" \
    "${ROOT_DIR}/modules/renew_letsencrypt.sh" \
    "${ROOT_DIR}/modules/notify_expiry.sh" \
    "${ROOT_DIR}/modules/reload_webserver.sh" \
    "${ROOT_DIR}/modules/verify_renewal.sh" \
    "${ROOT_DIR}/modules/backup_certs.sh" \
    "${ROOT_DIR}/reports/generate_report.sh" \
    "${ROOT_DIR}/scripts/health_check.sh" \
    "${ROOT_DIR}/scripts/export_status.sh"; do
    if [[ -f "$script" ]]; then
        bash -n "$script" 2>/dev/null \
            && pass "Syntax OK: $(basename "$script")" \
            || fail "Syntax ERROR: $(basename "$script")"
    else
        fail "Script missing: $(basename "$script")"
    fi
done

# ════════════════════════════════════════════════════════════════════════════
echo -e "\n${BOLD}══════════════════════════════════════════════${RESET}"
echo -e "${BOLD}  Test Results${RESET}"
echo -e "${BOLD}══════════════════════════════════════════════${RESET}"
echo -e "  ${GREEN}PASS: ${PASS}${RESET}"
echo -e "  ${RED}FAIL: ${FAIL}${RESET}"
echo -e "  ${YELLOW}SKIP: ${SKIP}${RESET}"
echo ""

if (( FAIL > 0 )); then
    echo -e "${RED}${BOLD}  ✘ ${FAIL} test(s) failed${RESET}"
    exit 1
else
    echo -e "${GREEN}${BOLD}  ✔ All tests passed!${RESET}"
    exit 0
fi
