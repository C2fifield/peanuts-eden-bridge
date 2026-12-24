#!/usr/bin/env bash
# setup-peanuts-service.sh - install peanuts-eden-bridge as a systemd USER service (Linux twin
# of setup-peanuts-task.ps1). Runs unprivileged: the unit lives in ~/.config/systemd/user,
# and `loginctl enable-linger` makes it start at boot without anyone logged in.
# The bridge runs as your user, so it can only touch files you own - same blast radius
# as running it by hand.

set -o pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    echo "setup needs bash 4+ (found $BASH_VERSION)" >&2
    exit 1
fi

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ $HERE == *[[:space:]]* ]]; then
    echo "WARNING: package path contains spaces ($HERE) - systemd ExecStart does not like them; move the folder." >&2
fi

# Make every sibling script executable (the unit starts peanuts-eden-bridge.sh directly).
for f in "$HERE"/*.sh; do [[ -f $f ]] && chmod +x -- "$f"; done

. "$HERE/config.sh"
. "$HERE/lib.sh"
validate_config

[[ -d $PEANUTS_ROOT ]] || echo "note: PEANUTS_ROOT does not exist yet ($PEANUTS_ROOT) - fine if syncthing hasn't delivered it; the bridge retries until it appears."
[[ -d $EDEN_SAVE_ROOT ]] || echo "note: EDEN_SAVE_ROOT does not exist yet ($EDEN_SAVE_ROOT) - same deal."

# --- dependencies ----------------------------------------------------------------------
missing=()
command -v rsync    >/dev/null 2>&1 || missing+=('rsync (package: rsync)')
command -v sha256sum >/dev/null 2>&1 || missing+=('sha256sum (package: coreutils)')
command -v flock    >/dev/null 2>&1 || missing+=('flock (package: util-linux)')
if [[ $TRIGGER_MODE != poll ]] && ! command -v inotifywait >/dev/null 2>&1; then
    missing+=('inotifywait (package: inotify-tools) - needed for TRIGGER_MODE=watch/both')
fi
if (( ${#missing[@]} > 0 )); then
    echo "Missing required tools:" >&2
    for m in "${missing[@]}"; do echo "  - $m" >&2; done
    if command -v apt-get  >/dev/null 2>&1; then echo "Install with: sudo apt-get install rsync coreutils util-linux inotify-tools" >&2
    elif command -v dnf    >/dev/null 2>&1; then echo "Install with: sudo dnf install rsync coreutils util-linux inotify-tools" >&2
    elif command -v pacman >/dev/null 2>&1; then echo "Install with: sudo pacman -S rsync coreutils util-linux inotify-tools" >&2
    elif command -v zypper >/dev/null 2>&1; then echo "Install with: sudo zypper install rsync coreutils util-linux inotify-tools" >&2
    else echo "Install the listed packages with your distro's package manager." >&2; fi
    exit 1
fi

# --- unit --------------------------------------------------------------------------------
UNIT_DIR="$HOME/.config/systemd/user"
UNIT="$UNIT_DIR/peanuts-eden-bridge.service"
mkdir -p "$UNIT_DIR"
cat > "$UNIT" <<EOF
[Unit]
Description=peanuts-eden-bridge - Peanuts Native <-> Eden save bridge

[Service]
ExecStart=$HERE/peanuts-eden-bridge.sh
Restart=on-failure
RestartSec=30

[Install]
WantedBy=default.target
EOF
echo "wrote $UNIT"

if ! systemctl --user daemon-reload 2>/dev/null; then
    echo "systemctl --user is not reachable from this shell." >&2
    echo "Run setup from a desktop terminal or an SSH login session; if that fails, try:" >&2
    echo "  export XDG_RUNTIME_DIR=/run/user/$(id -u)" >&2
    exit 1
fi
if ! systemctl --user enable --now peanuts-eden-bridge.service; then
    echo "enable/start failed - check: systemctl --user status peanuts-eden-bridge" >&2
    exit 1
fi

# Linger: start the service at boot even when nobody is logged in. Enabling your own
# usually works unprivileged; if not, hand back the exact sudo command.
me="$(id -un)"
if [[ "$(loginctl show-user "$me" -p Linger --value 2>/dev/null)" != "yes" ]]; then
    if loginctl enable-linger "$me" 2>/dev/null; then
        echo "enabled linger for $me (bridge will start at boot without a login)"
    else
        echo "note: could not enable linger automatically - run: sudo loginctl enable-linger $me"
    fi
fi

echo
echo "installed. verifying..."
sleep 3
if [[ -f "$STATE_DIR/bridge.log" ]]; then
    tail -n 20 "$STATE_DIR/bridge.log"
else
    echo "(no log lines yet - check: systemctl --user status peanuts-eden-bridge)"
fi
echo
echo "Success looks like: '=== bridge start ===' + \"trigger mode '$TRIGGER_MODE'\" + a first pass line."
echo "Logs:   journalctl --user -u peanuts-eden-bridge -f   (or tail $STATE_DIR/bridge.log)"
echo "Status: systemctl --user status peanuts-eden-bridge"