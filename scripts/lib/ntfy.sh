#!/usr/bin/env bash
# ntfy.sh — shared ntfy push helper for the QuailSync backup scripts.
# =============================================================================
# SOURCED, never executed:   . "$(dirname "$0")/lib/ntfy.sh"
#
# Exists because the three backup scripts each grew their own alerting (or, in
# nightly-backup.sh's case, none at all — it logged ERROR to a file nobody read
# for two weeks). One implementation, one place to fix (KAN-55).
#
# Provides exactly one function:
#
#   ntfy_push <priority> <title> <message>
#       priority: min | low | default | high | urgent
#       Returns 0 if the push was accepted, 1 otherwise. NEVER aborts the
#       caller — a failed alert must not also break the backup that was trying
#       to report. Undeliverable alerts are written to the log instead, so
#       there is always a local trace.
#
# Configuration, in precedence order:
#   1. NTFY_SERVER / NTFY_TOPIC already in the environment (systemd
#      EnvironmentFile=, or an explicit export in a test run)
#   2. QS_ENV_FILE, default /etc/quailsync/photo-backup.env
#
# NTFY_TOPIC is the secret (anyone who knows a topic can read its alerts) and
# so is deliberately absent from the repo. See deploy/photo-backup.env.example.
# =============================================================================

# --- Configuration -----------------------------------------------------------

# The env file is named for the photo backup for historical reasons; it is now
# the single place alerting config lives for all the backup scripts. Only read
# it if the topic isn't already set, so systemd's EnvironmentFile= and a manual
# `NTFY_TOPIC=... ./script.sh` both still win.
QS_ENV_FILE="${QS_ENV_FILE:-/etc/quailsync/photo-backup.env}"
if [[ -z "${NTFY_TOPIC:-}" && -r "$QS_ENV_FILE" ]]; then
    # `set -a` exports each assignment; the subshell-free source is intentional
    # so the values land in this shell. The file is root-owned and chmod 600.
    set -a
    # shellcheck disable=SC1090
    . "$QS_ENV_FILE"
    set +a
fi

QS_NTFY_SERVER="${NTFY_SERVER:-https://ntfy.sh}"
QS_NTFY_HOST="$(hostname 2>/dev/null || echo pi)"

# --- Internal logging --------------------------------------------------------

# Undeliverable alerts still get written somewhere. Prefers the caller's
# $LOGFILE; always echoes to stderr so cron mail and journald catch it too.
_qs_ntfy_trace() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [ntfy] $*"
    echo "$line" >&2
    if [[ -n "${LOGFILE:-}" ]]; then
        echo "$line" >>"$LOGFILE" 2>/dev/null || true
    fi
}

# --- Public API --------------------------------------------------------------

ntfy_push() {
    local priority="${1:-high}" title="${2:-QuailSync}" message="${3:-}"

    if [[ -z "${NTFY_TOPIC:-}" ]]; then
        _qs_ntfy_trace "NTFY_TOPIC is not set (looked in the environment and $QS_ENV_FILE)."
        _qs_ntfy_trace "UNDELIVERED ALERT: [$title] $message"
        return 1
    fi

    # Body only — never file contents, paths to secrets, or credentials: the
    # message transits ntfy's public server.
    if curl -fsS -m 15 \
            -H "Title: $title" \
            -H "Priority: $priority" \
            -H "Tags: rotating_light" \
            -d "$message" \
            "${QS_NTFY_SERVER%/}/${NTFY_TOPIC}" >/dev/null 2>&1; then
        return 0
    fi

    _qs_ntfy_trace "NTFY SEND FAILED (no network, or bad server/topic)."
    _qs_ntfy_trace "UNDELIVERED ALERT: [$title] $message"
    return 1
}

# Sourced under `set -e`: the last command above must not leave a non-zero
# status behind or it would abort the caller at the source line itself.
true
