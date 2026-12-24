# config.ps1 - site-specific settings for peanuts-eden-bridge. Edit these on the machine
# that RUNS the bridge; the scripts find this file next to themselves, so the package
# folder can live anywhere (no spaces in the path recommended).

# --- where the two save trees live (on the bridge machine) --------------------
# REQUIRED - empty values fail loudly at startup. Examples (edit for your machine):
#   $PeanutsRoot  = 'D:\Sync\SwitchNative'                            # syncthing copy of Peanuts' Saves folder
#   $EdenSaveRoot = 'D:\Sync\Switch\nand\user\save\0000000000000000' # eden user-save tree
$PeanutsRoot  = ''
$EdenSaveRoot = ''

# --- runtime state (log / state / lock) ---------------------------------------
# Defaults to a subfolder of this package. bridge.log is meant to sync (remote
# visibility); state.txt and bridge.lock are per-machine and excluded by .stignore.
$StateDir     = Join-Path $PSScriptRoot 'state'
# One-time carryover source from an older deployment; setup-peanuts-task.ps1 copies
# state.txt from here once if the new StateDir has none. Empty string disables it.
$LegacyStateDir = ''

# --- trigger -------------------------------------------------------------------
# 'watch' (default): file-change watchers queue a pass after a quiet period, plus a
#   timed verification sweep every $BackstopSeconds against silently missed events
#   (FSW can drop them under burst load). Near-zero idle cost: no reads, no warming.
# 'poll': no watchers; a full pass every $PollSeconds. Most robust where watchers are
#   unreliable - e.g., save trees on network shares. Costs a sweep per interval.
# 'both': watchers AND a timed sweep every $PollSeconds - event speed, tightest net.
$TriggerMode        = 'watch'
$PollSeconds        = 300   # timed pass interval for 'poll'/'both' (e.g., 60-300)
$BackstopSeconds    = 3600  # verification sweep for 'watch'; 0 = event-only, and a
                            # missed event can then stall syncing until the next change
$DebounceQuietSeconds = 5   # quiet after the last event before a pass runs
$DebounceMaxSeconds   = 60  # hard cap: a pass runs even if events never stop coming

# --- peanuts user -> eden profile mapping --------------------------------------
# Derive per README ("Deriving the profile mapping") or with .\find-mapping.ps1, which
# prints paste-ready entries: hash-compare a save set on both sides; byte-identical
# files prove the pairing.
$ProfileMap   = @{ }
# Peanuts dirs without _user_ suffix (first user) -> this eden profile. ASSUMPTION to
# verify per README, not a given: eden's all-zeros user slot may duplicate profiles.
$DefaultProfile = '00000000000000000000000000000000'

# --- working files --------------------------------------------------------------
# Peanuts' mid-write/working files; keep in parity with the .stignore inside
# Peanuts' Saves folder so syncthing and the bridge skip the same things.
$IgnorePatterns = @('*.lock','*.work','*.new','*.re','*.restore','*.restore-set','*.old','*.pend1','*.pend2','.*.copying')

# --- exclusions -------------------------------------------------------------------
# Title ids (first 16 hex chars) the automatic bridge must never copy, in either
# direction. Empty = none. Use while a title's two sides are deliberately diverged.
$SkipTitles = @()