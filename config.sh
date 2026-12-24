# config.sh - site-specific settings for the LINUX variant of peanuts-eden-bridge.
# Twin of config.ps1: same values, same meanings. Edit on the machine that RUNS the
# bridge; the scripts find this file next to themselves, so the package folder can
# live anywhere (no spaces in the path recommended). Requires bash 4+.

# --- where the two save trees live (on the bridge machine) --------------------
# REQUIRED - empty values fail loudly at startup. Examples:
#   Peanuts: wherever syncthing delivers its Saves folder, e.g. "$HOME/Sync/SwitchNative"
#   Eden:    the user-save tree under one user slot, e.g.
#            "$HOME/.local/share/eden/nand/user/save/0000000000000000"
PEANUTS_ROOT=''
EDEN_SAVE_ROOT=''

# --- runtime state (log / state / lock) ---------------------------------------
# Defaults to a subfolder of this package. bridge.log is meant to sync (remote
# visibility); state.txt and bridge.lock are per-machine and excluded by .stignore.
STATE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/state"

# --- trigger -------------------------------------------------------------------
# 'watch' (default): file-change watchers queue a pass after a quiet period, plus a
#   timed verification sweep every $BACKSTOP_SECONDS against silently missed events.
#   Needs inotifywait (package: inotify-tools). Near-zero idle cost.
# 'poll': no watchers; a full pass every $POLL_SECONDS. Most robust where watchers are
#   unreliable - e.g., save trees on network shares. No extra packages.
# 'both': watchers AND a timed sweep every $POLL_SECONDS - event speed, tightest net.
TRIGGER_MODE='watch'
POLL_SECONDS=300    # timed pass interval for 'poll'/'both' (e.g., 60-300)
BACKSTOP_SECONDS=3600  # verification sweep for 'watch'; 0 = event-only, and a
                       # missed event can then stall syncing until the next change
DEBOUNCE_QUIET_SECONDS=5   # quiet after the last event before a pass runs
DEBOUNCE_MAX_SECONDS=60    # hard cap: a pass runs even if events never stop coming

# --- peanuts user -> eden profile mapping --------------------------------------
# Derive with ./find-mapping.sh (see README "Deriving the profile mapping"); it prints
# paste-ready entries. Byte-identical files on both sides are what prove a pairing.
declare -A PROFILE_MAP=(
)
# Peanuts dirs without _user_ suffix (first user) -> this eden profile. ASSUMPTION to
# verify with find-mapping.sh, not a given: eden's all-zeros profile may be wrong.
DEFAULT_PROFILE='00000000000000000000000000000000'

# --- working files --------------------------------------------------------------
# Peanuts' mid-write/working files; keep in parity with the .stignore inside
# Peanuts' Saves folder so syncthing and the bridge skip the same things.
IGNORE_PATTERNS=('*.lock' '*.work' '*.new' '*.re' '*.restore' '*.restore-set' '*.old' '*.pend1' '*.pend2' '.*.copying')

# --- exclusions -------------------------------------------------------------------
# Title ids (first 16 hex chars) the automatic bridge must never copy, in either
# direction. Empty = none. Use while a title's two sides are deliberately diverged.
SKIP_TITLES=()