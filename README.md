# Auto SSL Certificate Manager

> Production-grade automated SSL/TLS certificate monitoring and renewal for RHEL 9, Rocky Linux, Ubuntu Server, and any systemd-based Linux distribution.
> Monitors all your domains daily, auto-renews Let's Encrypt certs before they expire, and alerts via **Email, Slack, Microsoft Teams, and PagerDuty**.

[![CI](https://github.com/samiulAsumel/auto-ssl-manager/actions/workflows/ci.yml/badge.svg)](https://github.com/samiulAsumel/auto-ssl-manager/actions/workflows/ci.yml)
![Bash](https://img.shields.io/badge/shell-bash%205%2B-brightgreen)
![License](https://img.shields.io/badge/license-MIT-blue)
![Version](https://img.shields.io/badge/version-1.0.0-orange)

---

## Why This Exists

| Pain | Solution |
|---|---|
| SSL cert expires → visitors see scary browser warning | Monitors all certs daily; alerts 30 days before expiry |
| Revenue drops every time SSL lapses | Auto-renews Let's Encrypt certs — zero manual intervention |
| Google penalises sites with expired SSL | Never have an expired cert again |
| 90-day Let's Encrypt panic every renewal | Fully automated renewal via certbot |
| Multiple domains across multiple servers | One config file tracks unlimited domains |
| Commercial cert expiry goes unnoticed | Alerts for all cert types (LE, commercial, self-signed) |
| "$50-100/month SSL management tools" | Free — runs on your own infrastructure |

---

## Quick Start

```bash
# 1. Clone
git clone https://github.com/samiulAsumel/auto-ssl-manager.git
cd auto-ssl-manager

# 2. Add your domains
nano domains.conf

# 3. Configure alerts and settings
nano config.conf    # Set ALERT_EMAIL, SLACK_WEBHOOK, etc.

# 4. Install (as root — auto-detects systemd vs cron)
sudo bash install.sh

# 5. Test immediately
sudo bash /usr/local/bin/sslmanager/ssl_manager.sh --verbose

# 6. Health check
bash /usr/local/bin/sslmanager/scripts/health_check.sh
```

---

## Architecture

```
Daily at 06:00 (cron or systemd timer):
┌──────────────────────────────────────────────────────────────────────┐
│  ssl_manager.sh  (orchestrator)                                      │
│                                                                      │
│  01 Acquire lock (prevent overlapping runs)                          │
│  02 For each domain in domains.conf:                                 │
│     ├── check_expiry.sh     → openssl s_client → parse expiry date  │
│     │                       → OK / WARNING / URGENT / CRITICAL / EXPIRED│
│     └── If Let's Encrypt + days ≤ RENEWAL_THRESHOLD (30):           │
│         ├── renew_letsencrypt.sh → certbot renew --cert-name DOMAIN  │
│         │   ├── On success: reload_webserver.sh + verify_renewal.sh  │
│         │   └── On failure: retry once, then send CRITICAL alert     │
│  03 Dispatch alerts:                                                 │
│     ├── EXPIRED    → immediate alert (no rate limit)                 │
│     ├── CRITICAL   → immediate alert (no rate limit)                 │
│     ├── URGENT     → rate-limited (once per 24 hours)               │
│     └── WARNING    → rate-limited (once per 48 hours)               │
│  04 Send daily HTML status report (all domains in one table)         │
└──────────────────────────────────────────────────────────────────────┘

Weekly on Sunday at 03:00 (sslmanager-backup.timer):
┌──────────────────────────────────────────────────────────────────────┐
│  ssl_manager.sh --backup                                             │
│                                                                      │
│  01 Compress /etc/letsencrypt → timestamped tar.gz                  │
│  02 Optional: GPG-encrypt the archive                               │
│  03 Optional: rsync to remote backup host                           │
│  04 Purge archives older than BACKUP_KEEP_DAYS (default: 90)        │
└──────────────────────────────────────────────────────────────────────┘
```

---

## Expiry Thresholds

| Days Remaining | Status | Action |
|---|---|---|
| > 30 | **OK** | Log only |
| 15–30 | **WARNING** | Email alert (rate-limited: once per 48h) |
| 7–14 | **URGENT** | Email + Slack/Teams alert (rate-limited: once per 24h) |
| < 7 | **CRITICAL** | Immediate alert + auto-renew attempt |
| < 0 | **EXPIRED** | Immediate alert, no rate limit, PagerDuty triggered |

---

## domains.conf

```bash
# Format: domain:port:type:notify_email
#   type: letsencrypt | commercial | self-signed
#   notify_email: per-domain override (optional — falls back to ALERT_EMAIL)

example.com:443:letsencrypt:admin@example.com
api.example.com:443:letsencrypt:admin@example.com
shop.example.com:443:commercial:ecommerce@example.com
internal.company.com:8443:self-signed:it@company.com
```

---

## File Structure

```
auto-ssl-manager/
├── config.conf                    # All settings (edit this first)
├── domains.conf                   # Domains to monitor (edit this second)
├── ssl_manager.sh                 # Main orchestrator (runs daily)
├── install.sh                     # One-command installer
├── modules/
│   ├── alert_engine.sh            # Email, Slack, Teams, PagerDuty delivery
│   ├── check_expiry.sh            # openssl-based cert expiry checker
│   ├── renew_letsencrypt.sh       # certbot auto-renewal with retry
│   ├── notify_expiry.sh           # Alert dispatcher + daily report builder
│   ├── reload_webserver.sh        # nginx/Apache reload after renewal
│   ├── verify_renewal.sh          # Post-renewal cert verification
│   └── backup_certs.sh            # /etc/letsencrypt backup (tar.gz + GPG + rsync)
├── reports/
│   └── generate_report.sh         # On-demand HTML status report
├── scripts/
│   ├── health_check.sh            # Nagios-compatible health check
│   └── export_status.sh           # Export cert status: JSON / NDJSON / CSV
├── systemd/
│   ├── sslmanager.service         # systemd service (daily check)
│   ├── sslmanager.timer           # systemd timer (06:00 daily)
│   ├── sslmanager-backup.service  # systemd service (weekly backup)
│   └── sslmanager-backup.timer    # systemd timer (Sunday 03:00)
├── tests/
│   └── test_ssl_manager.sh        # Test suite (no live TLS needed)
└── .github/
    └── workflows/ci.yml           # GitHub Actions: lint + test + security scan
```

---

## Configuration

Edit `/etc/sslmanager/config.conf` after installation, or `config.conf` in the source directory.

### Essential Settings

```bash
# ── Alert email ───────────────────────────────────────────────────────────────
ALERT_EMAIL="ops@yourcompany.com"

# ── Alert channels ────────────────────────────────────────────────────────────
ALERT_METHOD="email"               # email | slack | teams | email,slack | both

SLACK_WEBHOOK="https://hooks.slack.com/services/XXX/YYY/ZZZ"
TEAMS_WEBHOOK="https://outlook.office.com/webhook/..."
PAGERDUTY_KEY="abc123..."          # Fires automatically on CRITICAL + EXPIRED

# ── Renewal ───────────────────────────────────────────────────────────────────
AUTO_RENEW=true                    # true = certbot renew runs automatically
RENEWAL_THRESHOLD=30               # renew Let's Encrypt certs < this many days
CERTBOT_PATH="certbot"             # full path if certbot not in $PATH

# ── Web server ────────────────────────────────────────────────────────────────
WEBSERVER="auto"                   # auto | nginx | apache

# ── Thresholds ────────────────────────────────────────────────────────────────
THRESHOLD_WARNING=30
THRESHOLD_URGENT=14
THRESHOLD_CRITICAL=7
```

### Multi-Channel Alerts

```bash
ALERT_METHOD="email,slack"
SLACK_WEBHOOK="https://hooks.slack.com/services/..."

# Teams + PagerDuty on CRITICAL/EXPIRED
ALERT_METHOD="teams"
TEAMS_WEBHOOK="https://outlook.office.com/webhook/..."
PAGERDUTY_KEY="your-events-v2-key"
```

---

## Usage

```bash
# Daily check (what the timer runs)
sudo bash /usr/local/bin/sslmanager/ssl_manager.sh

# Verbose terminal output
sudo bash /usr/local/bin/sslmanager/ssl_manager.sh --verbose

# Check a single domain only
sudo bash /usr/local/bin/sslmanager/ssl_manager.sh --domain=example.com --verbose

# Dry-run — no state changes, no alerts, no renewals
sudo bash /usr/local/bin/sslmanager/ssl_manager.sh --dry-run --verbose

# Force backup immediately
sudo bash /usr/local/bin/sslmanager/ssl_manager.sh --backup

# On-demand status report (re-checks live + sends email)
sudo bash /usr/local/bin/sslmanager/reports/generate_report.sh

# Print status table to terminal
sudo bash /usr/local/bin/sslmanager/reports/generate_report.sh --stdout

# Health check (Nagios-compatible)
bash /usr/local/bin/sslmanager/scripts/health_check.sh
bash /usr/local/bin/sslmanager/scripts/health_check.sh --json

# Export cert status for SIEM / monitoring
bash /usr/local/bin/sslmanager/scripts/export_status.sh --format=json
bash /usr/local/bin/sslmanager/scripts/export_status.sh --format=ndjson --out=/tmp/certs.ndjson
bash /usr/local/bin/sslmanager/scripts/export_status.sh --format=csv
```

---

## Scheduling

The installer auto-detects systemd and installs timers if available, otherwise falls back to cron.

### systemd (preferred)

```bash
# View timer status
systemctl status sslmanager.timer
systemctl status sslmanager-backup.timer

# List upcoming timer runs
systemctl list-timers sslmanager*

# View logs
journalctl -u sslmanager.service -f

# Trigger a check right now
systemctl start sslmanager.service
```

### cron (fallback)

```bash
# View schedule
cat /etc/cron.d/sslmanager

# View output
tail -f /var/log/sslmanager/cron.log
```

---

## Installation Details

| Path | Purpose |
|---|---|
| `/usr/local/bin/sslmanager/` | All scripts |
| `/usr/local/bin/sslmanager/modules/` | Module scripts |
| `/usr/local/bin/sslmanager/scripts/` | Utility scripts (health, export) |
| `/etc/sslmanager/config.conf` | Configuration (mode 640) |
| `/etc/sslmanager/domains.conf` | Domain list (mode 640) |
| `/var/log/sslmanager/` | Logs |
| `/var/lib/sslmanager/cooldowns/` | Rate-limit timestamps |
| `/var/lib/sslmanager/renewals/` | Renewal attempt history |
| `/var/backups/ssl-certs/` | Certificate backup archives |
| `/etc/systemd/system/sslmanager*.{service,timer}` | systemd units |
| `/etc/cron.d/sslmanager` | Cron schedule (fallback) |
| `/etc/logrotate.d/sslmanager` | Log rotation config |

---

## Alert Email Format

**Immediate CRITICAL/EXPIRED/URGENT alert:**
- Subject: `[SSLAlert][CRITICAL] 2 SSL certificate(s) expiring in < 7 days on server01`
- HTML body with colour-coded domain table: Domain | Port | Type | Status | Expiry Date | Days Left

**Daily status report (06:00):**
- Subject: `[SSLReport] 2026-05-28 — 5 domain(s) on server01`
- Summary grid: OK / WARNING / URGENT / CRITICAL / EXPIRED / UNREACHABLE counts
- Full domain table with all details

---

## OS Compatibility

| OS | Tested | Notes |
|---|---|---|
| RHEL 9 / Rocky Linux 9 | ✅ | Default webserver: `httpd` |
| CentOS Stream 9 | ✅ | Same as RHEL 9 |
| Ubuntu 22.04 / 24.04 | ✅ | Default webserver: `apache2` |
| Debian 12 | ✅ | Same as Ubuntu |
| Any systemd Linux | ✅ | Adjust webserver service name in config |

---

## Troubleshooting

```bash
# View logs
tail -100 /var/log/sslmanager/ssl_manager.log

# Check cert manually
echo | openssl s_client -connect example.com:443 -servername example.com 2>/dev/null \
  | openssl x509 -noout -enddate

# Run health check
bash /usr/local/bin/sslmanager/scripts/health_check.sh

# Check timer status
systemctl list-timers sslmanager*

# Test renewal manually (dry-run)
certbot renew --cert-name example.com --dry-run

# Test email delivery
echo "SSL Manager test" | mailx -s "Test email" admin@company.com

# Check renewal history
ls -lt /var/lib/sslmanager/renewals/

# View rate-limit state
ls -lt /var/lib/sslmanager/cooldowns/
```

---

## SIEM / Monitoring Integration

Export cert status for ingestion into Splunk, Elasticsearch, or any SIEM:

```bash
# NDJSON for Filebeat
bash /usr/local/bin/sslmanager/scripts/export_status.sh --format=ndjson \
  --out=/var/lib/sslmanager/status.ndjson

# JSON for REST upload
bash /usr/local/bin/sslmanager/scripts/export_status.sh --format=json \
  --out=/tmp/ssl_status.json

# CSV for spreadsheet import
bash /usr/local/bin/sslmanager/scripts/export_status.sh --format=csv
```

**Filebeat configuration:**
```yaml
filebeat.inputs:
  - type: log
    paths:
      - /var/lib/sslmanager/status.ndjson
    json.keys_under_root: true
    json.add_error_key: true
```

---

## Uninstall

```bash
sudo bash install.sh --uninstall
# Logs, state, and backups are preserved — remove manually if desired:
# sudo rm -rf /var/log/sslmanager /var/lib/sslmanager /var/backups/ssl-certs
```

---

## CI / Testing

```bash
# Run the full test suite locally (no root or live TLS needed)
bash tests/test_ssl_manager.sh --verbose

# ShellCheck lint
shellcheck -S warning modules/*.sh ssl_manager.sh install.sh

# Bash syntax check
bash -n ssl_manager.sh && echo OK
```

GitHub Actions runs lint, syntax check, test suite, secrets scan, and domains.conf format validation on every push and pull request.

---

## Certbot Installation

```bash
# RHEL 9 / Rocky Linux / CentOS Stream
sudo dnf install epel-release
sudo dnf install certbot python3-certbot-nginx   # or python3-certbot-apache

# Ubuntu / Debian
sudo apt install certbot python3-certbot-nginx   # or python3-certbot-apache
# Or via snap:
sudo snap install --classic certbot
```

---

*Built with Bash · No external dependencies beyond openssl and certbot · RHEL 9 / Rocky Linux / Ubuntu 22.04 / Ubuntu 24.04*

## Author

Designed & developed by [samiulAsumel](https://github.com/samiulAsumel) · Built with Claude Code
