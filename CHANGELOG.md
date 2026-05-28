# Changelog

All notable changes to the Auto SSL Certificate Manager are documented here.

---

## [1.0.0] — 2026-05-28

### Added
- `ssl_manager.sh` — main orchestrator with lock file, domain iteration, auto-renewal dispatch, and run summary
- `modules/alert_engine.sh` — multi-channel alert delivery: email (mailx/sendmail), Slack, Microsoft Teams, PagerDuty; rate-limiting per severity level
- `modules/check_expiry.sh` — TLS cert expiry check via `openssl s_client`; categorises into OK / WARNING / URGENT / CRITICAL / EXPIRED / UNREACHABLE
- `modules/renew_letsencrypt.sh` — certbot-based auto-renewal with configurable retry; calls reload and verify on success; sends CRITICAL alert on failure
- `modules/notify_expiry.sh` — alert dispatcher (`_dispatch_ssl_alerts`) and daily HTML status report builder (`_send_daily_status_report`)
- `modules/reload_webserver.sh` — auto-detects nginx or Apache; tests config before reload; falls back gracefully if systemctl is unavailable
- `modules/verify_renewal.sh` — post-renewal verification: confirms new cert is valid for > 60 days
- `modules/backup_certs.sh` — creates timestamped tar.gz of `/etc/letsencrypt`; optional GPG encryption; optional rsync to remote host; purges archives older than `BACKUP_KEEP_DAYS`
- `reports/generate_report.sh` — on-demand SSL status report: re-checks all domains live, sends full HTML email, also prints text table with `--stdout`
- `scripts/health_check.sh` — Nagios/Icinga-compatible health check (exit 0/1/2); supports `--json` output; checks script presence, openssl, certbot, log activity, state dir, disk space
- `scripts/export_status.sh` — exports current cert status as **JSON**, **NDJSON** (Filebeat/Fluentd), or **CSV**; supports `--out=FILE`
- `systemd/sslmanager.service` — oneshot service unit; resource limits (CPUQuota=25%, MemoryMax=256M)
- `systemd/sslmanager.timer` — daily at 06:00; `Persistent=true` so missed runs fire on next boot
- `systemd/sslmanager-backup.service` — weekly backup service unit
- `systemd/sslmanager-backup.timer` — weekly Sunday 03:00
- `install.sh` — one-command installer: dependency check, OS detection, directory setup, config install, script install, systemd timers or cron, logrotate, dry-run test, post-install guide
- `tests/test_ssl_manager.sh` — test suite: threshold categorisation, counter logic, domains.conf parsing, rate-limit logic, HTML row builder, date parsing, config validation, syntax check for all scripts
- `config.conf` — all settings: thresholds, renewal, webserver, alert channels, backup, scheduling, state paths
- `domains.conf` — example domain list with format documentation
- `.github/workflows/ci.yml` — GitHub Actions: ShellCheck lint, bash syntax check, test suite, secrets scan, domains.conf format validation
- `.gitignore` — excludes lock files, runtime artifacts, editor directories, and potential secret files
