# lib.sh - shared helpers for the Linux bridge scripts (sourced, never run directly).
# Requires config.sh to have been sourced first (IGNORE_PATTERNS / validation values).

# Glob-match a name against $IGNORE_PATTERNS (parity: Is-Ignored in peanuts-eden-bridge.ps1)
is_ignored() {
    local n="$1" p
    for p in "${IGNORE_PATTERNS[@]}"; do [[ $n == $p ]] && return 0; done
    return 1
}

# Case-insensitive PROFILE_MAP lookup (PS hashtables were case-insensitive; bash arrays are not)
# Prints the mapped profile id; rc 1 when unmapped.
profile_for_uid() {
    local k
    for k in "${!PROFILE_MAP[@]}"; do
        [[ ${k,,} == "${1,,}" ]] && { printf '%s' "${PROFILE_MAP[$k]}"; return 0; }
    done
    return 1
}

# relative-path<TAB>sha256 for every real save file under $dir (ignored names pruned
# anywhere in the tree). Returns find's exit status: non-zero means the listing is
# incomplete and the caller must not trust the output.
hash_dir() {
    local dir="${1%/}" f p
    local -a fex=()
    [[ -d $dir ]] || return 0   # missing dir = empty listing (parity: Get-SaveHashes Test-Path guard)
    local pre="$dir/"
    for p in "${IGNORE_PATTERNS[@]}"; do fex+=(-name "$p" -o); done
    find "$dir" \( "${fex[@]}" -false \) -prune -o -type f -print0 2>/dev/null |
        while IFS= read -r -d '' f; do
            printf '%s\t%s\n' "${f:$(( ${#pre} ))}" "$(sha256sum "$f" | cut -d' ' -f1)"
        done
    return "${PIPESTATUS[0]}"
}

# Same checks peanuts-eden-bridge.ps1 runs on config.ps1, adapted to the Linux names.
validate_config() {
    [[ -n ${PEANUTS_ROOT:-} ]] || { echo "config: PEANUTS_ROOT is empty - set it in config.sh first (see README.md)." >&2; exit 1; }
    [[ -n ${EDEN_SAVE_ROOT:-} ]] || { echo "config: EDEN_SAVE_ROOT is empty - set it in config.sh first (see README.md)." >&2; exit 1; }
    case "${TRIGGER_MODE:-}" in
        poll|watch|both) ;;
        *) echo "config: TRIGGER_MODE must be 'poll', 'watch' or 'both' (got '${TRIGGER_MODE:-}')." >&2; exit 1 ;;
    esac
    if [[ ${TRIGGER_MODE:-} != watch ]] && (( ${POLL_SECONDS:-0} <= 0 )); then
        echo "config: POLL_SECONDS must be greater than 0 in '$TRIGGER_MODE' mode." >&2; exit 1
    fi
    if (( ${BACKSTOP_SECONDS:-1} < 0 || ${DEBOUNCE_QUIET_SECONDS:-0} <= 0 || ${DEBOUNCE_MAX_SECONDS:-0} <= 0 )); then
        echo 'config: BACKSTOP_SECONDS must be >= 0; debounce intervals must be > 0.' >&2; exit 1
    fi
}