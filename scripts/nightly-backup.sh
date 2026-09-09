#!/usr/bin/env bash
# nightly-backup.sh — QuailSync nightly SQLite backup via rsync-over-SSH
# Cron: 0 2 * * * /home/gwetherholt/QuailSyncV2/scripts/nightly-backup.sh
#
# Replaces the previous SMB/CIFS-based backup. SSH key auth eliminates
# Windows password-rotation breakage.

set -euo pipefail

# ─── Configuration ────────────────────────────────────────────────────
QUAILSYNC_DIR="$HOME/QuailSyncV2"
DB_PATH="$QUAILSYNC_DIR/data/quailsync.db"
LOGFILE="/var/log/quailsync-backup.log"
ALERT_URL="http://localhost:3000/api/alerts"

# SSH target (Windows machine "Ironman")
# Ironman's LAN address is DHCP-assigned and DOES move — a Wi-Fi reset in
# Aug 2026 silently shifted it off 192.168.0.228 and killed every off-device
# backup for three weeks (KAN-55). Always use the Tailscale address, which is
# stable for the life of the machine's tailnet enrolment.
SSH_USER="Georgia"
SSH_HOST="100.102.228.80"   # Ironman, Tailscale — do NOT replace with a LAN IP
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new"
REMOTE_DIR="/cygdrive/c/QuailSyncSnapshots/nightly"
# NOTE: If using Windows OpenSSH (not Cygwin), the path format is:
# REMOTE_DIR="C:/QuailSyncSnapshots/nightly"
# Test with: ssh Georgia@100.102.228.80 "ls C:/QuailSyncSnapshots/"
# and adjust REMOTE_DIR to whichever format works.

# Local backup (cheap insurance against SSH/network failures)
LOCAL_BACKUP_DIR="$HOME/quailsync-local-backups"
LOCAL_RETENTION_DAYS=3

# Remote retention (DB snapshots only — see the trail cam note below)
REMOTE_RETENTION_DAYS=7

# ─── Trail cam photos ─────────────────────────────────────────────────
# The trail cam pipeline's working tree: staging/ (downloaded, awaiting
# detection), processed/ (annotated), archive/ (originals), models/ (YOLO
# weights). 620+ files as of Sep 2026 and in NO backup at all until now
# (KAN-55) — the DB recorded the detections while the photos themselves existed
# only on the Pi's SD card.
#
# Set TRAILCAM_BACKUP_ENABLED=0 on a Pi with no trail cam pipeline. Otherwise a
# missing source is a misconfiguration and alerts, exactly like the DB path —
# "nothing to do" is only an acceptable answer when we have positively
# confirmed there is genuinely nothing to do.
TRAILCAM_BACKUP_ENABLED="${TRAILCAM_BACKUP_ENABLED:-1}"
TRAILCAM_SRC_DIR="${TRAILCAM_SRC_DIR:-$HOME/trailcam}"
REMOTE_TRAILCAM_DIR="/cygdrive/c/QuailSyncSnapshots/trailcam"
# NOTE: same Cygwin-vs-Windows-OpenSSH path caveat as REMOTE_DIR above.

# Excluded: the virtualenv and bytecode are re-derivable and would add thousands
# of files to every run. models/ is NOT excluded — best.pt is a trained model,
# not something you can regenerate from a requirements.txt.
TRAILCAM_EXCLUDES=(
    --exclude "venv/"
    --exclude "__pycache__/"
    --exclude "*.pyc"
)

# First run does a full checksum comparison; later runs trust size+mtime, which
# is what makes the nightly incremental cheap. The marker records that the
# checksum pass has happened. Delete it to force a full re-verify.
TRAILCAM_MARKER="$LOCAL_BACKUP_DIR/.trailcam-first-sync-done"

# ─── Helpers ──────────────────────────────────────────────────────────
DATE=$(date +%Y-%m-%d)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
BACKUP_FILENAME="quailsync-${DATE}.db.gz"

# --- ntfy alerting -----------------------------------------------------------
# Shared implementation: scripts/lib/ntfy.sh, also installed to
# /usr/local/lib/quailsync/ntfy.sh for copies that run outside the repo.
#
# If it cannot be found we define a minimal inline push rather than run with no
# alerting at all. Losing the alert path is the precise failure this ticket
# exists to prevent, so the last-resort path deliberately depends on nothing
# but curl (KAN-55).
_qs_ntfy_lib=""
for _qs_c in "${QS_NTFY_LIB:-}" \
             "$(dirname "${BASH_SOURCE[0]}")/lib/ntfy.sh" \
             /usr/local/lib/quailsync/ntfy.sh; do
    if [[ -n "$_qs_c" && -r "$_qs_c" ]]; then _qs_ntfy_lib="$_qs_c"; break; fi
done
if [[ -n "$_qs_ntfy_lib" ]]; then
    # shellcheck source=lib/ntfy.sh
    . "$_qs_ntfy_lib"
else
    echo "WARNING: scripts/lib/ntfy.sh not found — using inline fallback push." >&2
    ntfy_push() {
        curl -fsS -m 15 -H "Title: $2" -H "Priority: $1" -d "$3" \
            "${NTFY_SERVER:-https://ntfy.sh}/${NTFY_TOPIC:-}" >/dev/null 2>&1 \
            || echo "UNDELIVERED ALERT: [$2] $3" >&2
        return 0
    }
fi

# Every line logged at ERROR also pushes to ntfy. Wiring it into log() rather
# than bolting a push onto each failure branch makes it structural: an ERROR
# line that reaches this log CANNOT exist without a push having been attempted,
# including ERROR lines added later. Previously these lines went to
# /var/log/quailsync-backup.log and nowhere else, which is how a dead backup
# went unnoticed for three weeks (KAN-55).
log() {
    local msg="$1"
    echo "${TIMESTAMP} [BACKUP] $msg" | tee -a "$LOGFILE"
    case "$msg" in
        ERROR:*)
            # Deliberately generic about WHAT failed: this same log() serves the
            # DB steps and the trail cam step, and a trail cam failure must not
            # claim the database wasn't backed up when it was. The ERROR text
            # itself always names the step.
            ntfy_push urgent "QuailSync nightly backup FAILED ($(hostname 2>/dev/null || echo pi))" \
                "$msg (host $(hostname 2>/dev/null || echo pi), $(date '+%Y-%m-%d %H:%M')). Part of tonight's off-device backup did not complete — see /var/log/quailsync-backup.log." || true
            ;;
    esac
    # Must return 0: under `set -e` a non-zero return from log() would abort the
    # script at the log line itself, losing the cleanup that follows.
    return 0
}

alert() {
    local level="$1"
    local message="$2"
    local alert_key="$3"
    curl -sf -X POST "$ALERT_URL" \
        -H "Content-Type: application/json" \
        -d "{\"level\":\"${level}\",\"message\":\"${message}\",\"alert_key\":\"${alert_key}\"}" \
        >> "$LOGFILE" 2>&1 || true
}

cleanup_local() {
    log "Pruning local backups older than ${LOCAL_RETENTION_DAYS} days..."
    find "$LOCAL_BACKUP_DIR" -name "quailsync-*.db.gz" -mtime +${LOCAL_RETENTION_DAYS} -delete 2>/dev/null || true
}

cleanup_remote() {
    log "Pruning remote backups older than ${REMOTE_RETENTION_DAYS} days..."
    # Run prune via PowerShell on Windows OpenSSH — `find -mtime -delete`
    # doesn't exist on the Windows side (no GNU coreutils, no Cygwin in this
    # path). `$_` is escaped so bash doesn't expand it locally; the inner
    # double quotes around the -Command argument are also escaped.
    ssh $SSH_OPTS "${SSH_USER}@${SSH_HOST}" "powershell -Command \"Get-ChildItem 'C:\\QuailSyncSnapshots\\nightly\\quailsync-*.db.gz' | Where-Object { \$_.LastWriteTime -lt (Get-Date).AddDays(-${REMOTE_RETENTION_DAYS}) } | Remove-Item -Force\"" 2>/dev/null || {
        log "WARNING: Remote cleanup failed (non-critical)"
    }
}

# ─── Pre-flight checks ───────────────────────────────────────────────
if [[ ! -f "$DB_PATH" ]]; then
    log "ERROR: Database not found at ${DB_PATH}"
    alert "error" "Nightly backup failed: database file missing" "backup_db_missing"
    exit 1
fi

mkdir -p "$LOCAL_BACKUP_DIR"

# SSH reachability check (replaces old `mountpoint -q` SMB check)
log "Checking SSH connectivity to ${SSH_HOST}..."
if ! ssh $SSH_OPTS "${SSH_USER}@${SSH_HOST}" "echo ok" > /dev/null 2>&1; then
    log "ERROR: Cannot reach ${SSH_HOST} via SSH"
    alert "error" "Nightly backup failed: SSH connection to Ironman refused" "backup_ssh_unreachable"
    exit 1
fi
log "SSH connectivity confirmed."

# ─── Step 1: SQLite safe backup ──────────────────────────────────────
STAGING_DIR=$(mktemp -d)
STAGING_DB="${STAGING_DIR}/quailsync-${DATE}.db"
STAGING_GZ="${STAGING_DIR}/${BACKUP_FILENAME}"

log "Starting SQLite backup..."
sqlite3 "$DB_PATH" ".backup '${STAGING_DB}'"

if [[ ! -s "$STAGING_DB" ]]; then
    log "ERROR: SQLite .backup produced empty file"
    alert "error" "Nightly backup failed: sqlite3 .backup produced empty output" "backup_sqlite_empty"
    rm -rf "$STAGING_DIR"
    exit 1
fi

gzip -9 "$STAGING_DB"
FILESIZE=$(stat -c%s "$STAGING_GZ" 2>/dev/null || stat -f%z "$STAGING_GZ")
log "Backup compressed: ${BACKUP_FILENAME} (${FILESIZE} bytes)"

# ─── Step 2: Local copy ──────────────────────────────────────────────
cp "$STAGING_GZ" "$LOCAL_BACKUP_DIR/"
log "Local copy saved to ${LOCAL_BACKUP_DIR}/${BACKUP_FILENAME}"

# ─── Step 3: rsync to Windows via SSH ────────────────────────────────
log "Syncing to ${SSH_HOST}:${REMOTE_DIR}/ ..."
if rsync -avz -e "ssh ${SSH_OPTS}" "$STAGING_GZ" "${SSH_USER}@${SSH_HOST}:${REMOTE_DIR}/"; then
    log "Remote sync complete."
    alert "info" "Nightly backup succeeded: ${BACKUP_FILENAME} (${FILESIZE} bytes)" "backup_success"
else
    log "ERROR: rsync to ${SSH_HOST} failed (exit code $?)"
    alert "error" "Nightly backup failed: rsync to Ironman failed" "backup_rsync_failed"
    rm -rf "$STAGING_DIR"
    exit 1
fi

# ─── Step 4: Trail cam photos ────────────────────────────────────────
# Runs AFTER the DB is safely off-device, so a trail cam problem can never cost
# us the database backup. A failure here is recorded and alerted (every ERROR:
# line pushes) but does not abort the retention cleanup below; the script exits
# non-zero at the end instead.
EXIT_CODE=0

sync_trailcam() {
    if [[ "$TRAILCAM_BACKUP_ENABLED" != "1" ]]; then
        log "Trail cam backup disabled (TRAILCAM_BACKUP_ENABLED=0) — skipping."
        return 0
    fi

    if [[ ! -d "$TRAILCAM_SRC_DIR" ]]; then
        log "ERROR: Trail cam source '${TRAILCAM_SRC_DIR}' does not exist — TRAILCAM_SRC_DIR is wrong, or set TRAILCAM_BACKUP_ENABLED=0 if this Pi has no trail cam"
        alert "error" "Nightly backup: trail cam source directory missing" "backup_trailcam_src_missing"
        return 1
    fi

    # Positively confirm there is something to copy. An empty tree here means
    # the pipeline is writing somewhere else, not that there is nothing to do.
    local file_count
    file_count=$(find "$TRAILCAM_SRC_DIR" -type f \
        -not -path "*/venv/*" -not -path "*/__pycache__/*" 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$file_count" -eq 0 ]]; then
        log "ERROR: Trail cam source '${TRAILCAM_SRC_DIR}' contains no files — almost certainly the wrong path"
        alert "error" "Nightly backup: trail cam source is empty" "backup_trailcam_src_empty"
        return 1
    fi

    # rsync will not create a missing nested destination, so make it first.
    if ! ssh $SSH_OPTS "${SSH_USER}@${SSH_HOST}" \
            "powershell -Command \"New-Item -ItemType Directory -Force -Path 'C:\\QuailSyncSnapshots\\trailcam' | Out-Null\"" \
            >/dev/null 2>&1; then
        log "ERROR: Could not create remote trail cam directory on ${SSH_HOST}"
        alert "error" "Nightly backup: cannot create trail cam dir on Ironman" "backup_trailcam_mkdir_failed"
        return 1
    fi

    # -rltz, not -a: the destination is Windows, where preserving unix owner,
    # group and mode is meaningless and makes rsync exit 23 on a chown it was
    # never going to be able to do. Times and symlinks we do want.
    local rsync_flags=(-rltz --partial --stats)
    if [[ -f "$TRAILCAM_MARKER" ]]; then
        log "Syncing trail cam (${file_count} files, incremental) to ${SSH_HOST}:${REMOTE_TRAILCAM_DIR}/ ..."
    else
        log "Syncing trail cam (${file_count} files, FIRST RUN — full checksum pass, this one is slow) ..."
        rsync_flags+=(--checksum)
    fi

    if rsync "${rsync_flags[@]}" "${TRAILCAM_EXCLUDES[@]}" -e "ssh ${SSH_OPTS}" \
            "${TRAILCAM_SRC_DIR}/" "${SSH_USER}@${SSH_HOST}:${REMOTE_TRAILCAM_DIR}/"; then
        log "Trail cam sync complete (${file_count} files on the Pi)."
        # Only set the marker after a genuinely successful run, so an
        # interrupted first sync still gets its checksum pass next time.
        touch "$TRAILCAM_MARKER" 2>/dev/null || true
        return 0
    fi

    log "ERROR: Trail cam rsync to ${SSH_HOST} failed"
    alert "error" "Nightly backup failed: trail cam rsync to Ironman failed" "backup_trailcam_rsync_failed"
    return 1
}

# NOTE: no prune/delete for trail cam here, deliberately. Retention is a
# separate decision (KAN-55 explicitly defers it); until it is made, Ironman
# accumulates every trail cam file and nothing is ever removed from either end.
sync_trailcam || EXIT_CODE=1

# ─── Step 5: Retention cleanup ────────────────────────────────────────
cleanup_local
cleanup_remote

# ─── Cleanup staging ─────────────────────────────────────────────────
rm -rf "$STAGING_DIR"

if [[ "$EXIT_CODE" -eq 0 ]]; then
    log "Nightly backup complete."
else
    log "Nightly backup finished WITH ERRORS — the database copy succeeded; see the ERROR line(s) above."
fi
exit "$EXIT_CODE"
