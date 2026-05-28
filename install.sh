#!/usr/bin/env bash
# install.sh — One-command setup for Auto SSL Certificate Manager v1.0.0
# Installs scripts, configures cron jobs or systemd timers, creates directories.
# Usage: sudo bash install.sh [--uninstall] [--dry-run] [--systemd] [--cron]
set -euo pipefail
trap 'echo -e "\n[ERROR] Installation failed at line ${LINENO}. Check output above." >&2; exit 1' ERR

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; AMBER='\033[0;33m'; BOLD='\033[1m'; RESET='\033[0m'

log()  { echo -e "${CYAN}[$(date '+%H:%M:%S')]  INFO ${RESET} $*"; }
ok()   { echo -e "${GREEN}[$(date '+%H:%M:%S')]   OK  ${RESET} $*"; }
warn() { echo -e "${YELLOW}[$(date '+%H:%M:%S')]  WARN ${RESET} $*"; }
die()  { echo -e "${RED}[$(date '+%H:%M:%S')]  FAIL ${RESET} $*" >&2; exit 1; }
step() { echo -e "\n${BOLD}${AMBER}══════ $* ══════${RESET}"; }

# ── Paths ─────────────────────────────────────────────────────────────────────
INSTALL_DIR="/usr/local/bin/sslmanager"
CONFIG_DIR="/etc/sslmanager"
LOG_DIR="/var/log/sslmanager"
STATE_DIR="/var/lib/sslmanager"
BACKUP_DIR="/var/backups/ssl-certs"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN=false; USE_SYSTEMD=false; FORCE_CRON=false
for _arg in "$@"; do
    case "$_arg" in
        --dry-run)  DRY_RUN=true   ;;
        --systemd)  USE_SYSTEMD=true ;;
        --cron)     FORCE_CRON=true  ;;
    esac
done

# Auto-detect systemd if available and --cron not explicitly set
if ! $FORCE_CRON && command -v systemctl &>/dev/null && systemctl is-system-running &>/dev/null 2>&1; then
    USE_SYSTEMD=true
fi

$DRY_RUN && echo -e "${YELLOW}${BOLD}[DRY-RUN] No changes will be made${RESET}\n"
$USE_SYSTEMD && echo -e "${CYAN}[INFO] systemd detected — will install timers instead of cron${RESET}"

# ── Root check ────────────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "Must be run as root: sudo bash install.sh"

# ── Source config for scheduling crons ───────────────────────────────────────
if [[ -f "${SRC_DIR}/config.conf" ]]; then
    # shellcheck source=config.conf
    source "${SRC_DIR}/config.conf" 2>/dev/null || true
else
    warn "config.conf not found at ${SRC_DIR}/config.conf — using built-in defaults"
    DAILY_CHECK_CRON="0 6 * * *"
    WEEKLY_BACKUP_CRON="0 3 * * 0"
fi

# ── Uninstall mode ────────────────────────────────────────────────────────────
if [[ "${1:-}" == "--uninstall" ]]; then
    step "UNINSTALLING Auto SSL Certificate Manager"
    systemctl stop  sslmanager.timer         2>/dev/null && ok "Stopped sslmanager.timer"         || true
    systemctl stop  sslmanager-backup.timer  2>/dev/null && ok "Stopped sslmanager-backup.timer"  || true
    systemctl disable sslmanager.timer       2>/dev/null || true
    systemctl disable sslmanager-backup.timer 2>/dev/null || true
    rm -f /etc/systemd/system/sslmanager{,-backup}.{service,timer}
    systemctl daemon-reload 2>/dev/null || true
    rm -f /etc/cron.d/sslmanager              && ok "Cron jobs removed"
    rm -rf "$INSTALL_DIR"                     && ok "Scripts removed: ${INSTALL_DIR}"
    rm -rf "$CONFIG_DIR"                      && ok "Config removed: ${CONFIG_DIR}"
    warn "Logs preserved at ${LOG_DIR}. Remove manually: rm -rf ${LOG_DIR}"
    warn "State preserved at ${STATE_DIR}. Remove manually: rm -rf ${STATE_DIR}"
    warn "Backups preserved at ${BACKUP_DIR}. Remove manually: rm -rf ${BACKUP_DIR}"
    echo -e "\n${GREEN}${BOLD}Uninstall complete.${RESET}"
    exit 0
fi

# ── Banner ────────────────────────────────────────────────────────────────────
echo -e "${BOLD}${CYAN}"
cat <<'BANNER'
╔══════════════════════════════════════════════════════════════════╗
║   Auto SSL Certificate Manager  —  Installer  v1.0.0            ║
║   RHEL 9 / Rocky Linux / CentOS Stream / Ubuntu Server           ║
╚══════════════════════════════════════════════════════════════════╝
BANNER
echo -e "${RESET}"

# ── Dependency check ──────────────────────────────────────────────────────────
step "Checking dependencies"

MISSING=()
for cmd in bash openssl date stat grep sed awk find wc; do
    command -v "$cmd" &>/dev/null && ok "Found: $cmd" || { MISSING+=("$cmd"); warn "Missing: $cmd"; }
done

[[ ${#MISSING[@]} -gt 0 ]] && die "Required commands missing: ${MISSING[*]}. Install them first."

# Optional tools
for cmd in certbot mailx sendmail curl rsync gpg timeout; do
    command -v "$cmd" &>/dev/null \
        && ok "Found: $cmd (optional)" \
        || warn "Not found: $cmd — some features disabled"
done

# ── Detect OS ─────────────────────────────────────────────────────────────────
step "Detecting OS"
OS_ID="unknown"
if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
fi

case "$OS_ID" in
    rhel|centos|rocky|almalinux|fedora)
        ok "RHEL-family OS detected: ${OS_ID}"
        warn "If using Apache, ensure APACHE_SERVICE=httpd in config.conf"
        ;;
    ubuntu|debian)
        ok "Debian-family OS detected: ${OS_ID}"
        warn "If using Apache, set APACHE_SERVICE=apache2 in config.conf"
        ;;
    *)
        warn "Unknown OS: ${OS_ID} — assuming RHEL defaults (edit config.conf if needed)"
        ;;
esac

# ── Create directories ────────────────────────────────────────────────────────
step "Creating directories"

for dir in \
    "$INSTALL_DIR" \
    "$INSTALL_DIR/modules" \
    "$INSTALL_DIR/reports" \
    "$INSTALL_DIR/scripts" \
    "$CONFIG_DIR" \
    "$LOG_DIR" \
    "$STATE_DIR" \
    "${STATE_DIR}/cooldowns" \
    "${STATE_DIR}/renewals" \
    "$BACKUP_DIR"; do
    if $DRY_RUN; then
        log "[DRY-RUN] Would create: $dir"
    else
        mkdir -p "$dir"
        ok "Created: $dir"
    fi
done

$DRY_RUN || {
    chmod 750 "$STATE_DIR" "${STATE_DIR}/cooldowns" "${STATE_DIR}/renewals"
    chmod 700 "$BACKUP_DIR"
}

# ── Install configuration ─────────────────────────────────────────────────────
step "Installing configuration"

if [[ -f "${CONFIG_DIR}/config.conf" ]]; then
    warn "Existing config found — backing up to config.conf.bak.$(date +%s)"
    $DRY_RUN || cp "${CONFIG_DIR}/config.conf" "${CONFIG_DIR}/config.conf.bak.$(date +%s)"
fi

if $DRY_RUN; then
    log "[DRY-RUN] Would install: ${SRC_DIR}/config.conf → ${CONFIG_DIR}/config.conf"
    log "[DRY-RUN] Would install: ${SRC_DIR}/domains.conf → ${CONFIG_DIR}/domains.conf"
else
    cp "${SRC_DIR}/config.conf"  "${CONFIG_DIR}/config.conf"
    cp "${SRC_DIR}/domains.conf" "${CONFIG_DIR}/domains.conf"
    chmod 640 "${CONFIG_DIR}/config.conf"
    chmod 640 "${CONFIG_DIR}/domains.conf"
    ln -sf "${CONFIG_DIR}/config.conf"  "${INSTALL_DIR}/config.conf"
    ln -sf "${CONFIG_DIR}/domains.conf" "${INSTALL_DIR}/domains.conf"
    ok "Config installed: ${CONFIG_DIR}/config.conf (mode 640)"
    ok "Domains installed: ${CONFIG_DIR}/domains.conf (mode 640)"
fi

# ── Install scripts ───────────────────────────────────────────────────────────
step "Installing scripts"

if $DRY_RUN; then
    log "[DRY-RUN] Would install ssl_manager.sh and all modules"
else
    cp "${SRC_DIR}/ssl_manager.sh" "${INSTALL_DIR}/"

    for mod in alert_engine check_expiry renew_letsencrypt notify_expiry \
               reload_webserver verify_renewal backup_certs; do
        if [[ -f "${SRC_DIR}/modules/${mod}.sh" ]]; then
            cp "${SRC_DIR}/modules/${mod}.sh" "${INSTALL_DIR}/modules/"
            ok "Installed module: ${mod}.sh"
        else
            warn "Module not found (skipped): modules/${mod}.sh"
        fi
    done

    if [[ -f "${SRC_DIR}/reports/generate_report.sh" ]]; then
        cp "${SRC_DIR}/reports/generate_report.sh" "${INSTALL_DIR}/reports/"
        ok "Installed: generate_report.sh"
    fi

    if [[ -d "${SRC_DIR}/scripts" ]]; then
        cp "${SRC_DIR}/scripts/"*.sh "${INSTALL_DIR}/scripts/" 2>/dev/null || true
        ok "Installed utility scripts → ${INSTALL_DIR}/scripts/"
    fi

    find "$INSTALL_DIR" -name "*.sh" -exec chmod 755 {} \;
    ok "All scripts installed and made executable (chmod 755)"
fi

# ── Scheduling (systemd timers or cron) ───────────────────────────────────────
step "Setting up scheduling"

if $USE_SYSTEMD; then
    SYSTEMD_UNIT_DIR="/etc/systemd/system"
    if $DRY_RUN; then
        log "[DRY-RUN] Would install systemd units to ${SYSTEMD_UNIT_DIR}"
    else
        for unit in sslmanager.service sslmanager.timer \
                    sslmanager-backup.service sslmanager-backup.timer; do
            if [[ -f "${SRC_DIR}/systemd/${unit}" ]]; then
                cp "${SRC_DIR}/systemd/${unit}" "${SYSTEMD_UNIT_DIR}/${unit}"
                ok "Installed systemd unit: ${unit}"
            else
                warn "Systemd unit not found (skipped): systemd/${unit}"
            fi
        done

        systemctl daemon-reload
        systemctl enable --now sslmanager.timer
        systemctl enable --now sslmanager-backup.timer
        ok "Systemd timers enabled and started"
        ok "  sslmanager.timer        — daily at 06:00"
        ok "  sslmanager-backup.timer — weekly Sunday 03:00"
    fi
else
    CRON_CHECK="${DAILY_CHECK_CRON:-0 6 * * *} root ${INSTALL_DIR}/ssl_manager.sh >> ${LOG_DIR}/cron.log 2>&1"
    CRON_BACKUP="${WEEKLY_BACKUP_CRON:-0 3 * * 0} root ${INSTALL_DIR}/ssl_manager.sh --backup >> ${LOG_DIR}/cron.log 2>&1"
    CRON_FILE="/etc/cron.d/sslmanager"

    if $DRY_RUN; then
        log "[DRY-RUN] Would install cron at: ${CRON_FILE}"
        log "  Daily check:   ${DAILY_CHECK_CRON:-0 6 * * *}"
        log "  Weekly backup: ${WEEKLY_BACKUP_CRON:-0 3 * * 0}"
    else
        cat > "$CRON_FILE" <<CRONTAB
# Auto SSL Certificate Manager — auto-generated by install.sh v1.0.0
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

${CRON_CHECK}
${CRON_BACKUP}
CRONTAB
        chmod 644 "$CRON_FILE"
        ok "Cron installed: ${CRON_FILE}"
        ok "  Daily check:   ${DAILY_CHECK_CRON:-0 6 * * *}"
        ok "  Weekly backup: ${WEEKLY_BACKUP_CRON:-0 3 * * 0}"
    fi
fi

# ── Log rotation setup ────────────────────────────────────────────────────────
step "Configuring log rotation"

LOGROTATE_FILE="/etc/logrotate.d/sslmanager"
if $DRY_RUN; then
    log "[DRY-RUN] Would install logrotate config at ${LOGROTATE_FILE}"
else
    cat > "$LOGROTATE_FILE" <<LOGROTATE
${LOG_DIR}/*.log {
    daily
    rotate 30
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    dateext
    dateformat -%Y%m%d
}
LOGROTATE
    chmod 644 "$LOGROTATE_FILE"
    ok "Log rotation configured: ${LOGROTATE_FILE}"
fi

# ── Initial dry-run test ──────────────────────────────────────────────────────
step "Running initial test (dry-run)"

if $DRY_RUN; then
    log "[DRY-RUN] Would run: ssl_manager.sh --dry-run --verbose"
else
    if bash "${INSTALL_DIR}/ssl_manager.sh" --dry-run --verbose; then
        ok "Dry-run test passed"
    else
        warn "Dry-run returned non-zero — check config then run manually"
        warn "  sudo bash ${INSTALL_DIR}/ssl_manager.sh --verbose"
    fi
fi

# ── Post-install summary ──────────────────────────────────────────────────────
echo -e "\n${GREEN}${BOLD}╔══════════════════════════════════════════════════════════════════╗${RESET}"
echo -e "${GREEN}${BOLD}║         Installation complete!                                   ║${RESET}"
echo -e "${GREEN}${BOLD}╚══════════════════════════════════════════════════════════════════╝${RESET}"

SCHED_INFO="cron (/etc/cron.d/sslmanager)"
$USE_SYSTEMD && SCHED_INFO="systemd timers (sslmanager.timer)"

cat <<INFO

  Config:          ${CONFIG_DIR}/config.conf
  Domains:         ${CONFIG_DIR}/domains.conf
  Scripts:         ${INSTALL_DIR}/
  State files:     ${STATE_DIR}/
  Logs:            ${LOG_DIR}/ssl_manager.log
  Backups:         ${BACKUP_DIR}/
  Scheduling:      ${SCHED_INFO}

  NEXT STEPS:
  ─────────────────────────────────────────────────────────────────────
  1. Edit domains:   nano ${CONFIG_DIR}/domains.conf
     Add your domains in format: domain:port:type:email

  2. Edit config:    nano ${CONFIG_DIR}/config.conf
     Set: ALERT_EMAIL, SLACK_WEBHOOK, TEAMS_WEBHOOK, PAGERDUTY_KEY

  3. Run manually:   sudo bash ${INSTALL_DIR}/ssl_manager.sh --verbose

  4. Check 1 domain: sudo bash ${INSTALL_DIR}/ssl_manager.sh --domain=example.com --verbose

  5. Dry-run:        sudo bash ${INSTALL_DIR}/ssl_manager.sh --dry-run --verbose

  6. Force backup:   sudo bash ${INSTALL_DIR}/ssl_manager.sh --backup

  7. View logs:      tail -f ${LOG_DIR}/ssl_manager.log

  8. Health check:   bash ${INSTALL_DIR}/scripts/health_check.sh

  9. Export status:  bash ${INSTALL_DIR}/scripts/export_status.sh --format=json

  10. Uninstall:     sudo bash ${SRC_DIR}/install.sh --uninstall
  ─────────────────────────────────────────────────────────────────────

  CERTBOT INSTALL (if not already installed):
    RHEL 9:   sudo dnf install epel-release && sudo dnf install certbot
    Ubuntu:   sudo apt install certbot
  ─────────────────────────────────────────────────────────────────────

INFO
