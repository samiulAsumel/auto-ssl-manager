#!/usr/bin/env bash
# modules/backup_certs.sh — Certificate Backup  v1.0.0
# Sourced by ssl_manager.sh.
# Provides: module_backup_certs
# set -euo pipefail is inherited from the orchestrator.

# ── Create a timestamped backup archive ──────────────────────────────────────
module_backup_certs() {
    local backup_dir="${BACKUP_DIR:-/var/backups/ssl-certs}"
    local timestamp; timestamp=$(date '+%Y%m%d_%H%M%S')
    local archive_name="ssl_certs_${HOSTNAME_DISPLAY:-$(hostname -s)}_${timestamp}.tar.gz"
    local archive_path="${backup_dir}/${archive_name}"
    local le_dir="/etc/letsencrypt"

    log "INFO" "BACKUP" "Starting certificate backup..."

    if ${DRY_RUN:-false}; then
        log "INFO" "BACKUP" "[DRY-RUN] Would back up ${le_dir} → ${archive_path}"
        return 0
    fi

    if [[ ! -d "$le_dir" ]]; then
        log "WARN" "BACKUP" "${le_dir} not found — nothing to back up"
        return 0
    fi

    mkdir -p "$backup_dir"
    chmod 700 "$backup_dir"

    # Create compressed archive
    tar -czf "$archive_path" -C / "$(echo "$le_dir" | sed 's|^/||')" 2>/dev/null
    local exit_code=$?

    if [[ "$exit_code" -ne 0 ]]; then
        log "ERROR" "BACKUP" "tar failed (exit ${exit_code}) — backup not created"
        return 1
    fi

    local size
    size=$(du -sh "$archive_path" 2>/dev/null | cut -f1 || echo "?")
    log "OK" "BACKUP" "Archive created: ${archive_path} (${size})"

    # Optional GPG encryption
    if [[ "${BACKUP_ENCRYPT:-false}" == "true" ]]; then
        if [[ -z "${BACKUP_GPG_RECIPIENT:-}" ]]; then
            log "WARN" "BACKUP" "BACKUP_ENCRYPT=true but BACKUP_GPG_RECIPIENT not set — skipping encryption"
        elif command -v gpg &>/dev/null; then
            gpg --batch --yes --recipient "${BACKUP_GPG_RECIPIENT}" \
                --output "${archive_path}.gpg" --encrypt "$archive_path" 2>/dev/null \
            && { rm -f "$archive_path"; log "OK" "BACKUP" "Encrypted: ${archive_path}.gpg"; archive_path="${archive_path}.gpg"; } \
            || log "WARN" "BACKUP" "GPG encryption failed — keeping unencrypted archive"
        else
            log "WARN" "BACKUP" "gpg not found — keeping unencrypted archive"
        fi
    fi

    # Optional remote sync
    if [[ "${REMOTE_BACKUP_ENABLED:-false}" == "true" ]]; then
        if [[ -z "${REMOTE_BACKUP_HOST:-}" ]]; then
            log "WARN" "BACKUP" "REMOTE_BACKUP_ENABLED=true but REMOTE_BACKUP_HOST not set"
        elif command -v rsync &>/dev/null; then
            local rsync_opts="-az --quiet"
            [[ -n "${REMOTE_BACKUP_KEY:-}" ]] && rsync_opts+=" -e 'ssh -i ${REMOTE_BACKUP_KEY}'"
            eval "rsync ${rsync_opts} '${archive_path}' '${REMOTE_BACKUP_HOST}:${REMOTE_BACKUP_PATH:-/backup/ssl-certs}/'" 2>/dev/null \
            && log "OK" "BACKUP" "Remote sync complete → ${REMOTE_BACKUP_HOST}:${REMOTE_BACKUP_PATH:-/backup/ssl-certs}/" \
            || log "WARN" "BACKUP" "Remote rsync failed — local backup still available"
        else
            log "WARN" "BACKUP" "rsync not found — remote backup skipped"
        fi
    fi

    # Purge old archives
    local keep_days="${BACKUP_KEEP_DAYS:-90}"
    local deleted
    deleted=$(find "$backup_dir" -name "ssl_certs_*.tar.gz*" -mtime +"$keep_days" -print -delete 2>/dev/null | wc -l || echo 0)
    [[ "$deleted" -gt 0 ]] && log "OK" "BACKUP" "Purged ${deleted} archive(s) older than ${keep_days} days"

    log "OK" "BACKUP" "Backup complete"
    return 0
}
