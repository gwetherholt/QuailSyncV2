#!/usr/bin/env bash
# morning-backup-verify.sh — deadman switch for every QuailSync off-device backup
# Cron: 0 7 * * * /home/gwetherholt/QuailSyncV2/scripts/morning-backup-verify.sh
#
# SSHes into Ironman and checks the age of the NEWEST file for each backup type.
# Anything older than MAX_AGE_HOURS is a failure and pushes ntfy.
#
# Why age-of-newest rather than "does today's file exist" (KAN-55): the old
# check only looked for today's DB file, so it said nothing at all about the
# bird-photo or trail-cam backups — one of which had been dead since June and
# the other of which never existed. It also had no push, so its daily ERROR sat
# in a logfile for two weeks. An age threshold catches every backup type with
# one rule, tolerates a single missed night, and cannot be satisfied by a stale
# file that merely happens to be present.

set -euo pipefail

# ─── Configuration ────────────────────────────────────────────────────
LOGFILE="/var/log/quailsync-backup.log"
ALERT_URL="http://localhost:3000/api/alerts"

SSH_USER="Georgia"
# Ironman's LAN address is DHCP and moves; use the stable Tailscale address.
# See the note in nightly-backup.sh (KAN-55).
SSH_HOST="100.102.228.80"   # Ironman, Tailscale — do NOT replace with a LAN IP
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new"
REMOTE_DIR="/cygdrive/c/QuailSyncSnapshots/nightly"
# NOTE: Adjust REMOTE_DIR path format to match nightly-backup.sh
# (see the note there about Cygwin vs Windows OpenSSH paths)

LOCAL_BACKUP_DIR="$HOME/quailsync-local-backups"

# A backup whose newest file is older than this has failed, whatever the reason.
# 48h rather than 24h so one missed night (reboot, brief network outage) doesn't
# cry wolf, while a genuinely stopped backup is caught on its second morning.
MAX_AGE_HOURS="${MAX_AGE_HOURS:-48}"

# Backup types to verify, as "label|Windows directory|file filter".
# Trail cam lands here via nightly-backup.sh; bird photos via the SMB share
# (deploy/backup-bird-photos.sh writes to //IRONMAN/QuailSyncSnapshots/...).
BACKUP_TYPES=(
    "database|C:\\QuailSyncSnapshots\\nightly|*.db.gz"
    "bird photos|C:\\QuailSyncSnapshots\\quailsync-photo-backups|*.zip"
    "trail cam|C:\\QuailSyncSnapshots\\trailcam|*"
)

# ─── Helpers ──────────────────────────────────────────────────────────
DATE=$(date +%Y-%m-%d)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
EXPECTED_FILE="quailsync-${DATE}.db.gz"
HOSTNAME_SHORT="$(hostname 2>/dev/null || echo pi)"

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

# Every line logged at ERROR also pushes to ntfy — see the equivalent note in
# nightly-backup.sh. Structural, so an ERROR added later is covered for free.
log() {
    local msg="$1"
    echo "${TIMESTAMP} [VERIFY] $msg" | tee -a "$LOGFILE"
    case "$msg" in
        ERROR:*)
            ntfy_push urgent "QuailSync backup verify FAILED ($HOSTNAME_SHORT)" \
                "$msg (checked $(date '+%Y-%m-%d %H:%M') from $HOSTNAME_SHORT)." || true
            ;;
    esac
    # Must return 0 — see nightly-backup.sh.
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

# remote_newest_age_hours <windows_dir> <filter>
# Echoes the age in whole hours of the newest matching file, or -1 if the
# directory is missing or holds no match. Recurses, so a backup that writes into
# dated subdirectories still reports correctly.
remote_newest_age_hours() {
    local dir="$1" filter="$2"
    ssh $SSH_OPTS "${SSH_USER}@${SSH_HOST}" \
        "powershell -Command \"\$f = Get-ChildItem -Path '${dir}' -Filter '${filter}' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1; if (\$f) { [int]((Get-Date) - \$f.LastWriteTime).TotalHours } else { Write-Output -1 }\"" \
        2>/dev/null | tr -d '\r' | tr -d '[:space:]'
}

ERRORS=0

# ─── Check 1: SSH reachability ────────────────────────────────────────
# Fatal: without SSH we cannot verify anything, and reporting "all backups
# stale" would be misleading. One clear error instead.
log "Verifying SSH connectivity to ${SSH_HOST}..."
if ! ssh $SSH_OPTS "${SSH_USER}@${SSH_HOST}" "echo ok" > /dev/null 2>&1; then
    log "ERROR: Cannot reach ${SSH_HOST} via SSH — no backup could be verified"
    alert "error" "Backup verify failed: SSH to Ironman unreachable" "verify_ssh_unreachable"
    exit 1
fi
log "SSH connectivity confirmed."

# ─── Check 2: age of the newest file, per backup type ─────────────────
# This is the check that would have caught all three failures on day two.
for entry in "${BACKUP_TYPES[@]}"; do
    IFS='|' read -r label wdir filter <<< "$entry"

    age="$(remote_newest_age_hours "$wdir" "$filter")"

    # A non-numeric result means the SSH/PowerShell call itself misbehaved;
    # treat it as a failure rather than assuming the backup is fine.
    if ! [[ "$age" =~ ^-?[0-9]+$ ]]; then
        log "ERROR: ${label} backup — could not determine age of newest file in ${wdir} (unexpected response: '${age}')"
        alert "error" "Backup verify failed: cannot read ${label} backup age on Ironman" "verify_${label// /_}_unreadable"
        ERRORS=$((ERRORS + 1))
        continue
    fi

    if [[ "$age" -lt 0 ]]; then
        log "ERROR: ${label} backup — NO files at all in ${wdir}. This backup has never run, or is writing somewhere else."
        alert "error" "Backup verify failed: no ${label} backups on Ironman" "verify_${label// /_}_absent"
        ERRORS=$((ERRORS + 1))
    elif [[ "$age" -gt "$MAX_AGE_HOURS" ]]; then
        log "ERROR: ${label} backup is STALE — newest file in ${wdir} is ${age}h old (limit ${MAX_AGE_HOURS}h)"
        alert "error" "Backup verify failed: ${label} backup ${age}h old" "verify_${label// /_}_stale"
        ERRORS=$((ERRORS + 1))
    else
        log "OK: ${label} backup is current — newest file ${age}h old (limit ${MAX_AGE_HOURS}h)"
    fi
done

# ─── Check 3: local DB copy exists ────────────────────────────────────
# Belt-and-braces on the Pi side; a warning, not an error, because the
# off-device copy verified above is the one that matters.
LOCAL_FILE="${LOCAL_BACKUP_DIR}/${EXPECTED_FILE}"
LOCAL_SIZE=0
if [[ -s "$LOCAL_FILE" ]]; then
    LOCAL_SIZE=$(stat -c%s "$LOCAL_FILE" 2>/dev/null || stat -f%z "$LOCAL_FILE")
    log "Local backup confirmed: ${LOCAL_FILE} (${LOCAL_SIZE} bytes)"
else
    log "WARNING: Local backup missing or empty: ${LOCAL_FILE}"
    alert "warning" "Local backup copy missing: ${EXPECTED_FILE}" "verify_local_missing"
    ntfy_push default "QuailSync backup verify warning ($HOSTNAME_SHORT)" \
        "Local Pi-side copy ${EXPECTED_FILE} is missing or empty. Off-device copies were checked separately." || true
fi

# ─── Check 4: today's DB copies agree in size ─────────────────────────
# Only meaningful when both copies of today's file exist; a mismatch means one
# of them is truncated. Skipped silently otherwise (Check 2 already covers
# "is there a recent backup at all").
if [[ "$LOCAL_SIZE" -gt 0 ]]; then
    REMOTE_SIZE=$(ssh $SSH_OPTS "${SSH_USER}@${SSH_HOST}" \
        "powershell -Command \"if (Test-Path 'C:\\QuailSyncSnapshots\\nightly\\${EXPECTED_FILE}') { (Get-Item 'C:\\QuailSyncSnapshots\\nightly\\${EXPECTED_FILE}').Length } else { Write-Output 0 }\"" \
        2>/dev/null | tr -d '\r' | tr -d '[:space:]')
    if [[ "$REMOTE_SIZE" =~ ^[0-9]+$ ]] && [[ "$REMOTE_SIZE" -gt 0 ]]; then
        if [[ "$REMOTE_SIZE" -ne "$LOCAL_SIZE" ]]; then
            log "ERROR: Size mismatch on ${EXPECTED_FILE} — remote=${REMOTE_SIZE} local=${LOCAL_SIZE}"
            alert "error" "Backup size mismatch: remote=${REMOTE_SIZE} vs local=${LOCAL_SIZE}" "verify_size_mismatch"
            ERRORS=$((ERRORS + 1))
        else
            log "Size match confirmed on ${EXPECTED_FILE}: ${REMOTE_SIZE} bytes"
        fi
    fi
fi

# ─── Summary ──────────────────────────────────────────────────────────
if [[ "$ERRORS" -eq 0 ]]; then
    log "Morning verification passed — all backup types current."
    alert "info" "Backup verification passed: all types current" "verify_success"
else
    log "Morning verification completed with ${ERRORS} issue(s)."
fi

exit "$ERRORS"
