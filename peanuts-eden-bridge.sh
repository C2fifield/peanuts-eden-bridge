#!/usr/bin/env bash
# peanuts-eden-bridge.sh - Linux twin of peanuts-eden-bridge.ps1: two-way save bridge between
# Peanuts Native (Switch ports on Android, e.g. AYN Thor) and Eden, connected through
# an existing syncthing mesh by one designated machine.
#
# Behavior parity with the PowerShell version (field-proven 2026-12-24):
#   - Per-side hash state: a side is copied only when it changed since last observation;
#     the bridge's own writes never echo back as changes.
#   - Both sides changed => CONFLICT logged, nothing copied, resolves itself when one
#     side is played again. First observation with diverged content: same treatment.
#   - Size+mtime stability probe (2 s) before any copy; mid-write saves are skipped.
#   - Working files excluded everywhere ($IGNORE_PATTERNS), same list as the .stignore
#     in Peanuts' Saves folder.
#   - Single instance via flock on state/bridge.lock: kernel-released, so a dead
#     instance's lock is never stale (no PID-takeover logic needed on Linux).
# Requires: bash 4+, rsync, sha256sum, flock; inotifywait (inotify-tools) for
# TRIGGER_MODE watch/both. See README.md "Linux variant".
#
# First run note: sets that exist on both sides with DIFFERENT content at first
# observation are logged and left alone until one side changes (or are resolved with
# --force-from). Manual resolve: ./peanuts-eden-bridge.sh --once --force-from peanuts --force-title 010069401ADB8000

set -o pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    echo "peanuts-eden-bridge needs bash 4+ (found $BASH_VERSION)" >&2
    exit 1
fi

# --- args (parsed before config so --help works on a fresh, unedited package) -------
ONCE=false; FORCE_FROM=''; FORCE_TITLE=''
while (($#)); do
    case "$1" in
        --once)        ONCE=true ;;
        --force-from)  FORCE_FROM="${2:?--force-from needs a value}"; shift ;;
        --force-title) FORCE_TITLE="${2:?--force-title needs a value}"; shift ;;
        -h|--help)
            cat <<'USAGE'
usage: peanuts-eden-bridge.sh [--once] [--force-from peanuts|eden] [--force-title <16-hex>]
  (no flags)                          run the bridge loop forever (what the service does)
  --once                              single pass, then exit (sanity check / manual resolve)
  --force-from + --force-title        manually resolve one title: overwrite every save set
                                      of that title with the named side. The only command
                                      that overwrites without a detected change.
USAGE
            exit 0 ;;
        *) echo "unknown argument: $1 (see --help)" >&2; exit 1 ;;
    esac
    shift
done

# --- config ---------------------------------------------------------------
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "$HERE/config.sh" ]]; then
    echo "config.sh not found next to peanuts-eden-bridge.sh - edit it for your site first (see README.md)." >&2
    exit 1
fi
. "$HERE/config.sh"
. "$HERE/lib.sh"
validate_config

LOG_FILE="$STATE_DIR/bridge.log"
STATE_FILE="$STATE_DIR/state.txt"
LOCK_FILE="$STATE_DIR/bridge.lock"
mkdir -p "$STATE_DIR"

# --- helpers --------------------------------------------------------------
log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S')  $*"
    printf '%s\n' "$line" >> "$LOG_FILE"
    printf '%s\n' "$line"
}

declare -A ST_P=() ST_E=() HP=() HE=()
EDEN_DIR=''; EDEN_KEY=''

# state.txt lines: side|prefix|relativepath|hash  (same flat format as the PS version)
load_state() {
    local side prefix rel hash
    ST_P=(); ST_E=()
    [[ -f $STATE_FILE ]] || return 0
    while IFS='|' read -r side prefix rel hash; do
        [[ -n $side && -n $hash ]] || continue
        case "$side" in
            peanuts) ST_P["$prefix|$rel"]="$hash" ;;
            eden)    ST_E["$prefix|$rel"]="$hash" ;;
        esac
    done < "$STATE_FILE"
}

save_state() {
    local k tmp="$STATE_FILE.tmp"
    {
        for k in "${!ST_P[@]}"; do printf 'peanuts|%s|%s\n' "$k" "${ST_P[$k]}"; done
        for k in "${!ST_E[@]}"; do printf 'eden|%s|%s\n' "$k" "${ST_E[$k]}"; done
    } | LC_ALL=C sort > "$tmp" && mv -- "$tmp" "$STATE_FILE"
}

# replace one side's entries for a set, in place. $3 names the source hash array (HP|HE):
# normal passes record each side from its own array; force records both sides from one.
set_side() {
    local which="$1" prefix="$2" src="$3" rel k
    local -a del=()
    if [[ $which == p ]]; then
        for k in "${!ST_P[@]}"; do [[ $k == "$prefix|"* ]] && del+=("$k"); done
        for k in "${del[@]}"; do unset "ST_P[$k]"; done
        if [[ $src == HP ]]; then
            for rel in "${!HP[@]}"; do ST_P["$prefix|$rel"]="${HP[$rel]}"; done
        else
            for rel in "${!HE[@]}"; do ST_P["$prefix|$rel"]="${HE[$rel]}"; done
        fi
    else
        for k in "${!ST_E[@]}"; do [[ $k == "$prefix|"* ]] && del+=("$k"); done
        for k in "${del[@]}"; do unset "ST_E[$k]"; done
        if [[ $src == HP ]]; then
            for rel in "${!HP[@]}"; do ST_E["$prefix|$rel"]="${HP[$rel]}"; done
        else
            for rel in "${!HE[@]}"; do ST_E["$prefix|$rel"]="${HE[$rel]}"; done
        fi
    fi
}

# fill HP or HE from a directory listing; rc 1 when the listing failed (caller must
# abort the pass rather than record a partial view)
fill_hashes() {
    local dest="$1" dir="$2" rel h out
    out="$(hash_dir "$dir")" || return 1
    if [[ $dest == HP ]]; then HP=(); else HE=(); fi
    while IFS=$'\t' read -r rel h; do
        [[ -n $rel && -n $h ]] || continue
        if [[ $dest == HP ]]; then HP["$rel"]="$h"; else HE["$rel"]="$h"; fi
    done <<< "$out"
    return 0
}

# size+mtime stability probe: catches files a game is mid-writing (parity Test-Stable)
is_stable() {
    local f="$1" a b
    a="$(stat -c '%s|%y' "$f" 2>/dev/null)" || return 1
    sleep 2
    b="$(stat -c '%s|%y' "$f" 2>/dev/null)" || return 1
    [[ "$a" == "$b" ]]
}

# parity Copy-Set: probe stability of every file, then rsync contents (create dest if
# needed), excluding working files. rc 0 = copied, 1 = skipped/failed (nothing logged
# as copied).
copy_set() {
    local from="${1%/}" to="$2" why="$3" f p rc=0
    local -a rex=() fex=()
    for p in "${IGNORE_PATTERNS[@]}"; do rex+=("--exclude=$p"); fex+=(-name "$p" -o); done
    while IFS= read -r -d '' f; do
        if ! is_stable "$f"; then log "skip (unstable, mid-write?) $f"; return 1; fi
    done < <(find "$from" \( "${fex[@]}" -false \) -prune -o -type f -print0 2>/dev/null | LC_ALL=C sort -z)
    mkdir -p -- "$to"
    rsync -rlt "${rex[@]}" "$from"/ "$to"/ || rc=$?
    if (( rc != 0 )); then log "ERROR rsync exit $rc copying $from -> $to"; return 1; fi
    log "copied $(basename -- "$from"): $why"
    return 0
}

# eden dir + state key for a peanuts save-set name (parity Get-EdenDir): the key
# carries the profile so two sets of one title never share state.
resolve_eden() {
    local set="$1" prof="$DEFAULT_PROFILE" uid='' mapped
    if [[ $set =~ _user_(.+)$ ]]; then
        uid="${BASH_REMATCH[1]}"
        if mapped="$(profile_for_uid "$uid")"; then prof="$mapped"; fi
    fi
    EDEN_DIR="${EDEN_SAVE_ROOT%/}/$prof/${set:0:16}"
    EDEN_KEY="$prof@${set:0:16}"
}

# --- manual resolve mode ---------------------------------------------------
invoke_force() {
    local from="$FORCE_FROM" d set
    case "$from" in
        peanuts|eden) ;;
        *) log "force: --force-from must be 'peanuts' or 'eden' (got '$FORCE_FROM')"; return ;;
    esac
    if [[ ! -d $PEANUTS_ROOT ]]; then log "ERROR peanuts root missing: $PEANUTS_ROOT"; return 1; fi
    load_state
    while IFS= read -r -d '' d; do
        set="$(basename -- "$d")"
        [[ $set == "$FORCE_TITLE"* ]] || continue
        is_ignored "$set" && continue
        if [[ $set == *_device ]]; then log "force: skip device set $set"; continue; fi
        resolve_eden "$set"
        if [[ $from == peanuts ]]; then
            if copy_set "$d" "$EDEN_DIR" "FORCED peanuts->eden $set"; then
                fill_hashes HP "$d" || { log "ERROR force: re-hash failed $d"; return 1; }
                set_side p "$set" HP
                set_side e "$EDEN_KEY" HP
            fi
        else
            if copy_set "$EDEN_DIR" "$d" "FORCED eden->peanuts $set"; then
                fill_hashes HE "$EDEN_DIR" || { log "ERROR force: re-hash failed $EDEN_DIR"; return 1; }
                set_side e "$EDEN_KEY" HE
                set_side p "$set" HE
            fi
        fi
    done < <(find "$PEANUTS_ROOT" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | LC_ALL=C sort -z)
    save_state
    log "force resolve done ($FORCE_FROM $FORCE_TITLE)"
}

# --- one bridge pass -------------------------------------------------------
run_pass() {
    if [[ ! -d $PEANUTS_ROOT ]]; then log "ERROR peanuts root missing: $PEANUTS_ROOT"; return 0; fi
    if [[ ! -d $EDEN_SAVE_ROOT ]]; then log "ERROR eden save root missing: $EDEN_SAVE_ROOT"; return 0; fi

    local -a sets=()
    local d n title uid t skip set pDir chP chE k rel
    while IFS= read -r -d '' d; do
        n="$(basename -- "$d")"
        [[ $n =~ ^[0-9A-Fa-f]{16}(_user_[0-9a-f]+)?(_device)?$ ]] || continue
        is_ignored "$n" && continue
        title="${n:0:16}"
        skip=false
        for t in "${SKIP_TITLES[@]}"; do [[ $title == "$t" ]] && { skip=true; break; }; done
        $skip && continue
        if [[ $n == *_device ]]; then log "skip device-save set $n (no known eden equivalent)"; continue; fi
        if [[ $n =~ _user_(.+)$ ]] && ! profile_for_uid "${BASH_REMATCH[1]}" >/dev/null; then
            log "skip $n : unmapped peanuts user ${BASH_REMATCH[1]} (add to PROFILE_MAP)"
            continue
        fi
        sets+=("$n")
    done < <(find "$PEANUTS_ROOT" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | LC_ALL=C sort -z)

    for set in "${sets[@]}"; do
        pDir="$PEANUTS_ROOT/$set"
        resolve_eden "$set"
        fill_hashes HP "$pDir" || { log "ERROR pass failed: could not hash $pDir"; return 1; }
        fill_hashes HE "$EDEN_DIR" || { log "ERROR pass failed: could not hash $EDEN_DIR"; return 1; }

        # changed = any current file missing/differing vs state, or any recorded file gone
        chP=0; chE=0
        for k in "${!HP[@]}"; do
            if [[ -z ${ST_P["$set|$k"]+x} || ${ST_P["$set|$k"]} != "${HP[$k]}" ]]; then chP=1; fi
        done
        for k in "${!ST_P[@]}"; do
            [[ $k == "$set|"* ]] || continue
            rel="${k#$set|}"
            [[ -n ${HP[$rel]+x} ]] || chP=1
        done
        for k in "${!HE[@]}"; do
            if [[ -z ${ST_E["$EDEN_KEY|$k"]+x} || ${ST_E["$EDEN_KEY|$k"]} != "${HE[$k]}" ]]; then chE=1; fi
        done
        for k in "${!ST_E[@]}"; do
            [[ $k == "$EDEN_KEY|"* ]] || continue
            rel="${k#$EDEN_KEY|}"
            [[ -n ${HE[$rel]+x} ]] || chE=1
        done

        (( chP == 0 && chE == 0 )) && continue

        # State after a copy: destination gets its fresh post-copy re-hash, source keeps
        # its pre-copy snapshot. If syncthing was still writing the source mid-copy, the
        # next pass then sees one side changed and re-copies instead of a false
        # both-changed CONFLICT. (Same fix as the PS version's 2026-12-24 lesson.)
        if (( ${#HP[@]} == 0 && ${#HE[@]} > 0 )); then
            if copy_set "$EDEN_DIR" "$pDir" "only eden side has data ($set)"; then
                set_side e "$EDEN_KEY" HE
                fill_hashes HP "$pDir" || { log "ERROR pass failed: re-hash $pDir"; return 1; }
                set_side p "$set" HP
            fi
        elif (( ${#HE[@]} == 0 && ${#HP[@]} > 0 )); then
            if copy_set "$pDir" "$EDEN_DIR" "only peanuts side has data ($set)"; then
                set_side p "$set" HP
                fill_hashes HE "$EDEN_DIR" || { log "ERROR pass failed: re-hash $EDEN_DIR"; return 1; }
                set_side e "$EDEN_KEY" HE
            fi
        elif (( chP == 1 && chE == 0 )); then
            if copy_set "$pDir" "$EDEN_DIR" "peanuts changed ($set)"; then
                set_side p "$set" HP
                fill_hashes HE "$EDEN_DIR" || { log "ERROR pass failed: re-hash $EDEN_DIR"; return 1; }
                set_side e "$EDEN_KEY" HE
            fi
        elif (( chE == 1 && chP == 0 )); then
            if copy_set "$EDEN_DIR" "$pDir" "eden changed ($set)"; then
                set_side e "$EDEN_KEY" HE
                fill_hashes HP "$pDir" || { log "ERROR pass failed: re-hash $pDir"; return 1; }
                set_side p "$set" HP
            fi
        else
            log "CONFLICT $set: both sides changed since last observation - not copying. Play one side, or resolve with --once --force-from peanuts|eden --force-title ${set:0:16}"
            set_side p "$set" HP
            set_side e "$EDEN_KEY" HE
        fi
    done
    return 0
}

# One pass: fresh state from disk, hash/diff/copy/gate, save. A hashing failure aborts
# the whole pass WITHOUT saving (same all-or-nothing semantics as the PS try/catch).
pass_once() {
    load_state
    run_pass && save_state
}

# --- single-instance guard ---------------------------------------------------
# Two concurrent bridges race on state.txt and can interleave copies of one save set.
# flock is kernel-released, so a crashed instance's lock frees itself - the PID-stale
# takeover dance the PS version needs simply doesn't exist here.
exec 9> "$LOCK_FILE"
if ! flock -n 9; then
    log "another peanuts-eden-bridge instance is already running (lock: $LOCK_FILE) - exiting"
    exit 0
fi
printf '%s\n' "$$" >&9

# --- main -----------------------------------------------------------------
log "=== bridge start (once=$ONCE force=$FORCE_FROM/$FORCE_TITLE) ==="
if [[ -n $FORCE_FROM || -n $FORCE_TITLE ]]; then
    invoke_force
    log "=== bridge stop ==="
    exit 0
fi
if $ONCE; then
    pass_once
    log "=== bridge stop ==="
    exit 0
fi

# Trigger modes (config.sh): 'poll' = timed passes only; 'watch' = watchers plus a slow
# verification sweep; 'both' = watchers plus a timed sweep at $POLL_SECONDS.
USE_WATCH=false; [[ $TRIGGER_MODE != poll ]] && USE_WATCH=true
SWEEP_SECONDS=$POLL_SECONDS
[[ $TRIGGER_MODE == watch ]] && SWEEP_SECONDS=$BACKSTOP_SECONDS

if $USE_WATCH; then
    if ! command -v inotifywait >/dev/null 2>&1; then
        log "ERROR TRIGGER_MODE '$TRIGGER_MODE' needs inotifywait - install the inotify-tools package (see README)"
        exit 1
    fi
    # Watchers need both roots to exist; at boot they may not (drive mount / syncthing race).
    while [[ ! -d $PEANUTS_ROOT || ! -d $EDEN_SAVE_ROOT ]]; do
        pReady=false; eReady=false
        [[ -d $PEANUTS_ROOT ]] && pReady=true
        [[ -d $EDEN_SAVE_ROOT ]] && eReady=true
        log "roots not ready (peanuts=$pReady, eden=$eReady) - retry in 30s"
        sleep 30
    done
    # Events on fd 3; the loop's 1 s read timeout is the tick (parity WaitForChanged).
    # grep drops inotifywait's startup banner (stdout on some versions) so it can't be
    # mistaken for a file event; real events pass through line-buffered.
    exec 3< <(inotifywait -m -r --format '%e' "$PEANUTS_ROOT" "$EDEN_SAVE_ROOT" 2>/dev/null |
        grep --line-buffered -vE '^(Setting up watches|Watches established)')
fi
log "trigger mode '$TRIGGER_MODE': timed=${SWEEP_SECONDS}s quiet=${DEBOUNCE_QUIET_SECONDS}s cap=${DEBOUNCE_MAX_SECONDS}s"

PENDING=false; FIRST_EVENT=0; LAST_EVENT=0; LAST_PASS=0
trap 'log "=== bridge stop (signal) ==="; pkill -P $$ -x inotifywait 2>/dev/null; exit 0' TERM INT
while true; do
    trigger=''
    if $USE_WATCH; then
        line=''
        if IFS= read -r -t 1 line <&3; then
            now="$(date +%s)"
            (( PENDING )) || FIRST_EVENT="$now"
            PENDING=true; LAST_EVENT="$now"
        else
            rc=$?
            if (( rc <= 128 )); then
                # EOF on the event stream: the watcher died. Exit so the service policy
                # (Restart=on-failure) starts a fresh one; a manual run just reports it.
                log "ERROR watcher stream ended - exiting"
                exit 1
            fi
        fi
    else
        sleep 1
    fi
    now="$(date +%s)"
    if $PENDING; then
        if (( now - LAST_EVENT >= DEBOUNCE_QUIET_SECONDS || now - FIRST_EVENT >= DEBOUNCE_MAX_SECONDS )); then
            trigger=change
        fi
    elif (( SWEEP_SECONDS > 0 )) && (( now - LAST_PASS >= SWEEP_SECONDS )); then
        trigger=timed
    fi
    if [[ -n $trigger ]]; then
        log "pass ($trigger)"
        pass_once
        LAST_PASS="$(date +%s)"
        PENDING=false; FIRST_EVENT=0; LAST_EVENT=0
    fi
done