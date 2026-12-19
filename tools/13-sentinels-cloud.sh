#!/usr/bin/env bash
# Self-contained Dropbox cloud-save wrapper for 13 Sentinels: Aegis Rim PC (Linux & Steam Deck).
#
# Usage:
#   ./13-sentinels-cloud.sh --setup           Install rclone & authenticate Dropbox (run once in Desktop Mode)
#   ./13-sentinels-cloud.sh [appimage args]   Pull saves -> launch AppImage -> push saves (use as Steam shortcut)
#   ./13-sentinels-cloud.sh --pull            Manually pull newer saves from Dropbox
#   ./13-sentinels-cloud.sh --push            Manually push newer saves to Dropbox
#   ./13-sentinels-cloud.sh --status          Show rclone, config, and remote status
#   ./13-sentinels-cloud.sh --install-rclone  Only download/install the local rclone binary
set -euo pipefail

DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CLOUD_DIR="$DIR/.cloud"
RCLONE_BIN="$CLOUD_DIR/rclone"
RCLONE_CONF="$CLOUD_DIR/rclone.conf"
LOG_FILE="$CLOUD_DIR/sync.log"
BACKUP_DIR="$CLOUD_DIR/backups"

REMOTE_NAME="${TSR_CLOUD_REMOTE:-dropbox}"
REMOTE_ROOT="${TSR_CLOUD_PATH:-13SentinelsSaves}"
USER_DIR="${TSR_PORTABLE_DIR:-$DIR}/user"
SYNC_FOLDERS=(savedata trophy)
MAX_LOCAL_BACKUPS=5

RCLONE_URL="https://downloads.rclone.org/rclone-current-linux-amd64.zip"
RCLONE_NET_FLAGS=(--contimeout 5s --timeout 15s --retries 1 --low-level-retries 1)

mkdir -p "$CLOUD_DIR"

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    printf '[%s] %s\n' "$ts" "$*" | tee -a "$LOG_FILE" >&2
}

# Fast offline check so airplane mode / disconnected Steam Deck skips sync in milliseconds.
is_online() {
    if command -v ip >/dev/null 2>&1; then
        ip route get 1.1.1.1 >/dev/null 2>&1 || return 1
    fi
    curl -sS --connect-timeout 2 --max-time 3 -o /dev/null https://api.dropboxapi.com 2>/dev/null
}

# Runs a command while displaying a GUI progress bar (works in Desktop Mode & Steam Deck Gaming Mode).
with_progress() {
    local message=$1
    shift
    if [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]] && command -v zenity >/dev/null 2>&1; then
        local rc=0
        (
            "$@"
        ) > >(cat >/dev/null) &
        local work_pid=$!
        (
            while kill -0 "$work_pid" 2>/dev/null; do
                echo "# $message"
                sleep 0.2
            done
            echo "100"
        ) | zenity --progress --pulsate --auto-close --no-cancel --width=360 \
            --title="13 Sentinels — Cloud Sync" --text="$message" 2>/dev/null || true
        wait "$work_pid" || rc=$?
        return "$rc"
    elif [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]] && command -v kdialog >/dev/null 2>&1; then
        local dbus_ref rc=0
        dbus_ref=$(kdialog --title "13 Sentinels — Cloud Sync" --progressbar "$message" 0 2>/dev/null || true)
        "$@" || rc=$?
        [[ -n $dbus_ref ]] && qdbus $dbus_ref close >/dev/null 2>&1 || true
        return "$rc"
    else
        "$@"
    fi
}

find_appimage() {
    local candidate
    candidate=$(ls -1t "$DIR"/13SentinelsAegisRimPC-*.AppImage 2>/dev/null | head -n 1 || true)
    if [[ -z $candidate ]]; then
        log "ERROR: No 13SentinelsAegisRimPC-*.AppImage found in $DIR"
        exit 1
    fi
    printf '%s\n' "$candidate"
}

install_rclone() {
    if [[ -x $RCLONE_BIN ]]; then
        return 0
    fi
    log "Installing self-contained rclone into $RCLONE_BIN ..."
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' RETURN

    if ! curl -fsSL --retry 2 --connect-timeout 10 -o "$tmp/rclone.zip" "$RCLONE_URL"; then
        log "WARNING: Could not download rclone (offline?)."
        return 1
    fi

    if command -v unzip >/dev/null 2>&1; then
        unzip -q "$tmp/rclone.zip" -d "$tmp/unpacked"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -m zipfile -e "$tmp/rclone.zip" "$tmp/unpacked"
    else
        log "ERROR: Neither unzip nor python3 is available to unpack rclone."
        return 1
    fi

    local extracted
    extracted=$(find "$tmp/unpacked" -maxdepth 2 -type f -name rclone | head -n 1 || true)
    if [[ -z $extracted ]]; then
        log "ERROR: rclone binary not found in downloaded archive."
        return 1
    fi

    install -m 755 "$extracted" "$RCLONE_BIN"
    log "Installed $("$RCLONE_BIN" --version | head -n 1)"
}

has_remote_config() {
    [[ -f $RCLONE_CONF ]] && "$RCLONE_BIN" --config "$RCLONE_CONF" listremotes 2>/dev/null | grep -qx "${REMOTE_NAME}:"
}

backup_local_saves() {
    local stamp has_files=0 folder
    for folder in "${SYNC_FOLDERS[@]}"; do
        if [[ -d "$USER_DIR/$folder" ]] && [[ -n $(ls -A "$USER_DIR/$folder" 2>/dev/null) ]]; then
            has_files=1
            break
        fi
    done
    ((has_files)) || return 0

    stamp=$(date '+%Y%m%d-%H%M%S')
    mkdir -p "$BACKUP_DIR/$stamp"
    for folder in "${SYNC_FOLDERS[@]}"; do
        if [[ -d "$USER_DIR/$folder" ]]; then
            cp -a "$USER_DIR/$folder" "$BACKUP_DIR/$stamp/"
        fi
    done

    local old
    while IFS= read -r old; do
        [[ -n $old ]] && rm -rf -- "$BACKUP_DIR/$old"
    done < <(ls -1t "$BACKUP_DIR" 2>/dev/null | tail -n +"$((MAX_LOCAL_BACKUPS + 1))")
}

do_pull_saves() {
    backup_local_saves
    local folder
    for folder in "${SYNC_FOLDERS[@]}"; do
        mkdir -p "$USER_DIR/$folder"
        log "Pulling $REMOTE_NAME:$REMOTE_ROOT/$folder -> $USER_DIR/$folder"
        if ! "$RCLONE_BIN" --config "$RCLONE_CONF" copy --update "${RCLONE_NET_FLAGS[@]}" \
            "$REMOTE_NAME:$REMOTE_ROOT/$folder" "$USER_DIR/$folder" >>"$LOG_FILE" 2>&1; then
            log "WARNING: Pull of $folder failed (offline or remote empty); continuing with local saves."
        fi
    done
}

do_push_saves() {
    local stamp folder
    stamp=$(date '+%Y%m%d-%H%M%S')
    for folder in "${SYNC_FOLDERS[@]}"; do
        [[ -d "$USER_DIR/$folder" ]] || continue
        [[ -n $(ls -A "$USER_DIR/$folder" 2>/dev/null) ]] || continue
        log "Pushing $USER_DIR/$folder -> $REMOTE_NAME:$REMOTE_ROOT/$folder"
        if ! "$RCLONE_BIN" --config "$RCLONE_CONF" copy --update "${RCLONE_NET_FLAGS[@]}" \
            --backup-dir "$REMOTE_NAME:$REMOTE_ROOT/.backups/$stamp/$folder" \
            "$USER_DIR/$folder" "$REMOTE_NAME:$REMOTE_ROOT/$folder" >>"$LOG_FILE" 2>&1; then
            log "WARNING: Push of $folder failed (offline?); local saves are safe and will sync next time."
        fi
    done
}

pull_saves() {
    if ! has_remote_config; then
        log "Cloud sync skipped (not configured yet — run: $0 --setup)"
        return 0
    fi
    if ! is_online; then
        log "Offline: skipping cloud save download; using local saves."
        return 0
    fi
    with_progress "Downloading cloud saves from Dropbox..." do_pull_saves
}

push_saves() {
    local headless=${1:-0}
    if ! has_remote_config; then
        return 0
    fi
    if ! is_online; then
        log "Offline: skipping cloud save upload; local saves are safe and will sync when online."
        return 0
    fi
    if (( headless )); then
        do_push_saves
    else
        with_progress "Uploading cloud saves to Dropbox..." do_push_saves
    fi
}

run_setup() {
    install_rclone
    echo ""
    echo "== Dropbox authentication =="
    echo "Your browser will open so you can sign in to Dropbox and authorize rclone."
    echo ""
    "$RCLONE_BIN" --config "$RCLONE_CONF" config create "$REMOTE_NAME" dropbox
    chmod 600 "$RCLONE_CONF"

    log "Creating remote folder $REMOTE_NAME:$REMOTE_ROOT ..."
    "$RCLONE_BIN" --config "$RCLONE_CONF" mkdir "$REMOTE_NAME:$REMOTE_ROOT"
    for folder in "${SYNC_FOLDERS[@]}"; do
        "$RCLONE_BIN" --config "$RCLONE_CONF" mkdir "$REMOTE_NAME:$REMOTE_ROOT/$folder"
    done

    echo ""
    echo "Setup complete!"
    echo "  Config: $RCLONE_CONF (contains your OAuth refresh token — keep it private)"
    echo "  Remote: $REMOTE_NAME:$REMOTE_ROOT"
    echo ""
    echo "To set up your Steam Deck without signing in again:"
    echo "  Copy 13-sentinels-cloud.sh and .cloud/rclone.conf into the same folder as the AppImage on your Deck."
}

run_status() {
    echo "App directory : $DIR"
    echo "User directory: $USER_DIR"
    if [[ -x $RCLONE_BIN ]]; then
        echo "rclone        : $("$RCLONE_BIN" --version | head -n 1) ($RCLONE_BIN)"
    else
        echo "rclone        : not installed (run --install-rclone or --setup)"
    fi
    if [[ -x $RCLONE_BIN ]] && has_remote_config; then
        echo "Remote        : $REMOTE_NAME:$REMOTE_ROOT (configured)"
        echo "Remote files  :"
        "$RCLONE_BIN" --config "$RCLONE_CONF" ls "$REMOTE_NAME:$REMOTE_ROOT" "${RCLONE_NET_FLAGS[@]}" 2>&1 | sed 's/^/  /' || true
    else
        echo "Remote        : not configured (run --setup)"
    fi
}

case "${1:-}" in
    --setup)
        run_setup
        exit 0
        ;;
    --install-rclone)
        install_rclone
        exit 0
        ;;
    --pull)
        install_rclone && pull_saves
        exit 0
        ;;
    --push)
        install_rclone && push_saves
        exit 0
        ;;
    --status)
        run_status
        exit 0
        ;;
esac

install_rclone || true
if [[ -x $RCLONE_BIN ]]; then
    pull_saves
fi

SYNCED_ON_EXIT=0
APP_PID=""

finish_and_push() {
    local sig=${1:-}
    if [[ -n $sig && -n $APP_PID ]] && kill -0 "$APP_PID" 2>/dev/null; then
        log "Received $sig (Steam Exit Game); stopping game and uploading saves..."
        kill -TERM "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
    fi
    APP_PID=""
    if (( ! SYNCED_ON_EXIT )) && [[ -x $RCLONE_BIN ]]; then
        SYNCED_ON_EXIT=1
        if [[ -n $sig ]]; then
            # Steam Exit Game gives a short grace window before SIGKILL: skip GUI dialog and push immediately.
            push_saves 1
        else
            push_saves 0
        fi
    fi
}

trap 'finish_and_push SIGTERM; exit 143' TERM
trap 'finish_and_push SIGINT; exit 130' INT
trap 'finish_and_push SIGHUP; exit 129' HUP

appimage=$(find_appimage)
log "Launching $(basename -- "$appimage") $*"
status=0
"$appimage" "$@" &
APP_PID=$!
wait "$APP_PID" || status=$?
log "Game exited with status $status"

finish_and_push ""
exit "$status"
