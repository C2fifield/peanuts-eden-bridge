#!/usr/bin/env bash
# uninstall-peanuts-service.sh - remove the systemd user service (Linux twin of
# uninstall-peanuts-task.ps1). Stops the instance, removes the unit, and kills a stray
# bridge process only after verifying its command line. Saves and state/ are untouched.

set -o pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UNIT="$HOME/.config/systemd/user/peanuts-eden-bridge.service"

systemctl --user disable --now peanuts-eden-bridge.service 2>/dev/null \
    && echo "stopped and disabled peanuts-eden-bridge.service" \
    || echo "note: service was not registered/running - continuing"

if rm -f -- "$UNIT"; then echo "removed $UNIT"; fi
systemctl --user daemon-reload 2>/dev/null \
    || echo "note: user manager bus not reachable for daemon-reload - harmless once the unit file is gone"

# Stray instances (e.g., started by hand outside the service): verify the command line
# actually points at THIS package's bridge before killing anything.
for pid in $(pgrep -f -- "$HERE/peanuts-eden-bridge\.sh" 2>/dev/null); do
    prog="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | head -1)" || continue
    case "$prog" in
        *bash|*/peanuts-eden-bridge.sh)
            kill "$pid" 2>/dev/null && echo "killed stray bridge process $pid" ;;
    esac
done

me="$(id -un)"
if [[ "$(loginctl show-user "$me" -p Linger --value 2>/dev/null)" == "yes" ]]; then
    echo "note: linger is still enabled for $me (harmless with no units); undo with: loginctl disable-linger $me"
fi

echo "uninstall done. Saves and $HERE/state are untouched."