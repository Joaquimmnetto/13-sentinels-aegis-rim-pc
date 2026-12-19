#!/usr/bin/env bash
# Deploys a Non-Steam Linux game folder to a Steam Deck over SSH and adds/updates its Steam shortcut
# without needing Desktop Mode. Defaults are pre-filled for 13 Sentinels: Aegis Rim.
#
# Usage:
#   ./deploy-to-steamdeck.sh <deck-host-or-ip> [options]
#
# Options:
#   --user USER              SSH user on Steam Deck (default: deck)
#   --src DIR                Local folder to sync (default: directory containing this script)
#   --dest DIR               Remote install folder on Deck (default: /home/<user>/13Sentinels)
#   --name NAME              Steam shortcut display name (default: "13 Sentinels: Aegis Rim")
#   --exe REL_PATH           Executable relative to --dest (default: 13-sentinels-cloud.sh)
#   --launch-options OPTS    Steam Launch Options (default: "")
#   --include-saves          Also sync user/savedata and user/trophy (excluded by default)
#   --skip-sync              Skip rsync (only add/update the Steam shortcut)
#   --skip-shortcut          Only rsync files (do not touch Steam or shortcuts.vdf)
#   -h, --help               Show this help
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

DECK_HOST=""
DECK_USER="deck"
SRC_DIR="$SCRIPT_DIR"
DEST_DIR=""
APP_NAME="13 Sentinels: Aegis Rim"
EXE_REL="13-sentinels-cloud.sh"
LAUNCH_OPTIONS=""
SKIP_SYNC=0
SKIP_SHORTCUT=0
INCLUDE_SAVES=0

usage() {
    sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while (($#)); do
    case $1 in
        --user) DECK_USER=${2:?--user requires a value}; shift ;;
        --src) SRC_DIR=${2:?--src requires a value}; shift ;;
        --dest) DEST_DIR=${2:?--dest requires a value}; shift ;;
        --name) APP_NAME=${2:?--name requires a value}; shift ;;
        --exe) EXE_REL=${2:?--exe requires a value}; shift ;;
        --launch-options) LAUNCH_OPTIONS=${2:-}; shift ;;
        --include-saves) INCLUDE_SAVES=1 ;;
        --skip-sync) SKIP_SYNC=1 ;;
        --skip-shortcut) SKIP_SHORTCUT=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage; exit 2 ;;
        *)
            if [[ -z $DECK_HOST ]]; then
                DECK_HOST=$1
            else
                echo "Unexpected argument: $1" >&2; usage; exit 2
            fi
            ;;
    esac
    shift
done

[[ -n $DECK_HOST ]] || { echo "ERROR: Missing <deck-host-or-ip>." >&2; usage; exit 2; }
[[ -n $DEST_DIR ]] || DEST_DIR="/home/${DECK_USER}/13Sentinels"
TARGET="${DECK_USER}@${DECK_HOST}"
REMOTE_EXE="${DEST_DIR%/}/${EXE_REL#/}"

# Reuse one SSH connection across ssh + rsync so password auth is prompted only once.
CTRL_SOCK="/tmp/deploy-deck-$$.sock"
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$CTRL_SOCK" -o ControlPersist=60 -o ConnectTimeout=8)
cleanup_ssh() {
    ssh -O exit -o "ControlPath=$CTRL_SOCK" "$TARGET" >/dev/null 2>&1 || true
    rm -f -- "$CTRL_SOCK"
}
trap cleanup_ssh EXIT

echo "==> Checking SSH connection to $TARGET"
ssh "${SSH_OPTS[@]}" "$TARGET" 'echo "Connected to $(hostname) ($(whoami))"'

if (( ! SKIP_SYNC )); then
    echo ""
    echo "==> Syncing $SRC_DIR -> $TARGET:$DEST_DIR"
    ssh "${SSH_OPTS[@]}" "$TARGET" "mkdir -p $(printf '%q' "$DEST_DIR")"
    local_save_excludes=()
    if (( ! INCLUDE_SAVES )); then
        local_save_excludes=(--exclude='user/savedata/' --exclude='user/trophy/')
    fi
    rsync -avh --progress -e "ssh ${SSH_OPTS[*]}" \
        "${local_save_excludes[@]}" \
        --exclude='13 Sentinels Aegis Rim/' \
        --exclude='logs/' \
        --exclude='user/cache/' \
        --exclude='user/shader/' \
        --exclude='user/tsr.ini' \
        --exclude='.cloud/sync.log' \
        --exclude='.cloud/backups/' \
        --exclude='deploy-to-steamdeck.sh' \
        --exclude='*.tar' \
        --exclude='*.run' \
        "${SRC_DIR%/}/" "$TARGET:${DEST_DIR%/}/"

    echo "==> Fixing remote permissions"
    ssh "${SSH_OPTS[@]}" "$TARGET" "bash -s -- $(printf '%q ' "$DEST_DIR" "$REMOTE_EXE")" <<'EOF'
set -euo pipefail
dest=$1 exe=$2
chmod 755 "$exe" 2>/dev/null || true
chmod 755 "$dest"/*.AppImage 2>/dev/null || true
chmod 755 "$dest/.cloud/rclone" 2>/dev/null || true
if [[ -f "$dest/.cloud/rclone.conf" ]]; then
    chmod 600 "$dest/.cloud/rclone.conf"
fi
EOF
fi

if (( SKIP_SHORTCUT )); then
    echo "==> Done (--skip-shortcut set)."
    exit 0
fi

echo ""
echo "==> Adding/updating Steam shortcut '$APP_NAME' on $TARGET"
ssh "${SSH_OPTS[@]}" "$TARGET" "bash -s -- $(printf '%q ' "$APP_NAME" "$REMOTE_EXE" "$DEST_DIR" "$LAUNCH_OPTIONS")" <<'REMOTE_EOF'
set -euo pipefail
APP_NAME=$1
REMOTE_EXE=$2
START_DIR=$3
LAUNCH_OPTIONS=$4

# Locate Steam userdata directory (most recently active user if multiple).
USERDATA_BASE="$HOME/.local/share/Steam/userdata"
[[ -d $USERDATA_BASE ]] || { echo "ERROR: $USERDATA_BASE not found." >&2; exit 1; }
USER_DIR=$(find "$USERDATA_BASE" -mindepth 1 -maxdepth 1 -type d -regex '.*/[0-9]+' ! -name '0' \
    -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | awk '{print $2}')
[[ -n $USER_DIR ]] || { echo "ERROR: No Steam user folder found in $USERDATA_BASE." >&2; exit 1; }
VDF="$USER_DIR/config/shortcuts.vdf"
mkdir -p "$(dirname -- "$VDF")"

# Stop Steam cleanly so it does not overwrite shortcuts.vdf from memory.
steam_was_running=0
if pgrep -x steam >/dev/null 2>&1; then
    steam_was_running=1
    echo "Stopping Steam cleanly..."
    steam -shutdown >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
        pgrep -x steam >/dev/null 2>&1 || break
        sleep 0.5
    done
    if pgrep -x steam >/dev/null 2>&1; then
        echo "WARNING: Steam did not exit within 15s; aborting before editing shortcuts.vdf." >&2
        exit 1
    fi
fi

# Back up existing shortcuts.vdf before modifying.
if [[ -f $VDF ]]; then
    cp -a "$VDF" "${VDF}.bak.$(date +%Y%m%d-%H%M%S)"
fi

python3 - "$VDF" "$APP_NAME" "$REMOTE_EXE" "$START_DIR" "$LAUNCH_OPTIONS" <<'PYEOF'
import os, struct, sys, zlib

vdf_path, app_name, exe_path, start_dir, launch_opts = sys.argv[1:6]

def read_cstr(buf, pos):
    end = buf.index(0, pos)
    return buf[pos:end].decode("utf-8", "replace"), end + 1

def parse_map(buf, pos):
    items = []
    while pos < len(buf):
        t = buf[pos]
        pos += 1
        if t == 0x08:
            return items, pos
        key, pos = read_cstr(buf, pos)
        if t == 0x00:
            val, pos = parse_map(buf, pos)
        elif t == 0x01:
            val, pos = read_cstr(buf, pos)
        elif t == 0x02:
            val = struct.unpack_from("<I", buf, pos)[0]
            pos += 4
        else:
            raise ValueError(f"Unsupported binary VDF type {t:#x} at {pos-1}")
        items.append((t, key, val))
    return items, pos

def write_map(items):
    out = bytearray()
    for t, key, val in items:
        out.append(t)
        out.extend(key.encode("utf-8") + b"\x00")
        if t == 0x00:
            out.extend(write_map(val))
        elif t == 0x01:
            out.extend(val.encode("utf-8") + b"\x00")
        elif t == 0x02:
            out.extend(struct.pack("<I", val & 0xFFFFFFFF))
    out.append(0x08)
    return bytes(out)

if os.path.exists(vdf_path) and os.path.getsize(vdf_path) > 0:
    raw = open(vdf_path, "rb").read()
    root, _ = parse_map(raw, 0)
else:
    root = [(0x00, "shortcuts", [])]

shortcuts = None
for t, k, v in root:
    if t == 0x00 and k.lower() == "shortcuts":
        shortcuts = v
        break
if shortcuts is None:
    shortcuts = []
    root.append((0x00, "shortcuts", shortcuts))

quoted_exe = f'"{exe_path}"'
quoted_dir = f'"{start_dir}"'
appid = (zlib.crc32((quoted_exe + app_name).encode("utf-8")) | 0x80000000) & 0xFFFFFFFF

new_entry = [
    (0x02, "appid", appid),
    (0x01, "AppName", app_name),
    (0x01, "Exe", quoted_exe),
    (0x01, "StartDir", quoted_dir),
    (0x01, "icon", ""),
    (0x01, "ShortcutPath", ""),
    (0x01, "LaunchOptions", launch_opts),
    (0x02, "IsHidden", 0),
    (0x02, "AllowDesktopConfig", 1),
    (0x02, "AllowOverlay", 1),
    (0x02, "OpenVR", 0),
    (0x02, "Devkit", 0),
    (0x01, "DevkitGameID", ""),
    (0x02, "DevkitOverrideAppID", 0),
    (0x02, "LastPlayTime", 0),
    (0x01, "FlatpakAppID", ""),
    (0x00, "tags", []),
]

def entry_field(entry, name):
    for _, k, v in entry:
        if k.lower() == name.lower():
            return v
    return ""

updated = False
for idx, (t, k, entry) in enumerate(shortcuts):
    if t == 0x00 and (entry_field(entry, "AppName") == app_name or entry_field(entry, "Exe") == quoted_exe):
        shortcuts[idx] = (0x00, k, new_entry)
        updated = True
        break

if not updated:
    next_index = str(len(shortcuts))
    shortcuts.append((0x00, next_index, new_entry))

tmp_path = vdf_path + ".tmp"
with open(tmp_path, "wb") as f:
    f.write(write_map(root))
os.replace(tmp_path, vdf_path)
print(f"{'Updated' if updated else 'Added'} shortcut '{app_name}' (appid={appid:#x}) in {vdf_path}")
PYEOF

# Restart Steam if we stopped it (in Gaming Mode, gamescope-session may already restart it).
if (( steam_was_running )); then
    sleep 1
    if ! pgrep -x steam >/dev/null 2>&1; then
        echo "Restarting Steam..."
        nohup steam >/dev/null 2>&1 &
    fi
fi
REMOTE_EOF

echo ""
echo "Deploy complete! '$APP_NAME' is ready in your Steam Deck's Non-Steam library."
