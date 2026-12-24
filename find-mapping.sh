#!/usr/bin/env bash
# find-mapping.sh - derive config.sh's PROFILE_MAP / DEFAULT_PROFILE by cross-hashing.
# Linux twin of find-mapping.ps1. Read-only: hashes save files on both sides and prints
# matching pairs; writes nothing, touches no state, registers nothing. Safe to re-run.
#
# Method = the README's "Deriving the profile mapping" proof, automated: a peanuts save
# set and an eden <profile>/<title> directory whose files hash byte-identical prove that
# pairing. Run it AFTER config.sh points at your two roots and BEFORE the bridge's first
# pass - a set the bridge already copied would match its own copy (circular proof).
#
# Usage: bash find-mapping.sh

set -o pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    echo "find-mapping needs bash 4+ (found $BASH_VERSION)" >&2
    exit 1
fi

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "$HERE/config.sh" ]]; then
    echo "config.sh not found next to find-mapping.sh - run this from the package folder." >&2
    exit 1
fi
. "$HERE/config.sh"
. "$HERE/lib.sh"

[[ -n ${PEANUTS_ROOT:-} && -d $PEANUTS_ROOT ]] || { echo "PeanutsRoot not found: '${PEANUTS_ROOT:-}' - set it in config.sh first." >&2; exit 1; }
[[ -n ${EDEN_SAVE_ROOT:-} && -d $EDEN_SAVE_ROOT ]] || { echo "EdenSaveRoot not found: '${EDEN_SAVE_ROOT:-}' - set it in config.sh first." >&2; exit 1; }

if [[ -t 1 ]]; then G=$'\e[32m'; Y=$'\e[33m'; N=$'\e[0m'; else G=''; Y=''; N=''; fi

echo "peanuts root : $PEANUTS_ROOT"
echo "eden root    : $EDEN_SAVE_ROOT  (profiles = directories directly under it)"
echo

# --- peanuts save sets (same enumeration as the bridge, minus its skip filters:
#     an unmapped user is exactly what this tool exists to resolve) -------------------
declare -a SETNAMES=()
devices=0
while IFS= read -r -d '' d; do
    n="$(basename -- "$d")"
    [[ $n =~ ^[0-9A-Fa-f]{16}(_user_[0-9a-f]+)?(_device)?$ ]] || continue
    is_ignored "$n" && continue
    if [[ $n == *_device ]]; then ((devices++)); continue; fi
    SETNAMES+=("$n")
done < <(find "$PEANUTS_ROOT" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | LC_ALL=C sort -z)
(( devices > 0 )) && echo "skipped $devices _device set(s) - no known eden equivalent"
if (( ${#SETNAMES[@]} == 0 )); then echo "${Y}no peanuts save sets found - nothing to derive.${N}"; exit 0; fi

profiles=()
while IFS= read -r -d '' p; do profiles+=("$(basename -- "$p")"); done < <(find "$EDEN_SAVE_ROOT" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | LC_ALL=C sort -z)
if (( ${#profiles[@]} == 0 )); then
    echo "${Y}no profile directories under $EDEN_SAVE_ROOT - is EdenSaveRoot pointing at the right level?${N}"
    exit 1
fi
echo "scanned ${#SETNAMES[@]} peanuts save set(s) against ${#profiles[@]} eden profile(s): ${profiles[*]}"
echo

# --- comparison helpers (verdict wording mirrors find-mapping.ps1) --------------------
declare -A PH=() EH=() EO=()

fill_ph() { # fill PH from a directory; rc 1 when the listing failed
    local rel h out
    out="$(hash_dir "$1")" || return 1
    PH=()
    while IFS=$'\t' read -r rel h; do
        [[ -n $rel && -n $h ]] || continue
        PH["$rel"]="$h"
    done <<< "$out"
    return 0
}

verdict() { # compares PH vs EH; prints 'match' or why not
    local k onlyP=0 onlyE=0
    if (( ${#PH[@]} == 0 || ${#EH[@]} == 0 )); then printf 'one side has no files'; return 0; fi
    for k in "${!PH[@]}"; do [[ -n ${EH[$k]+x} ]] || ((onlyP++)); done
    for k in "${!EH[@]}"; do [[ -n ${PH[$k]+x} ]] || ((onlyE++)); done
    if (( onlyP > 0 || onlyE > 0 )); then printf 'file lists differ (peanuts-only: %d, eden-only: %d)' "$onlyP" "$onlyE"; return 0; fi
    local -a diff=()
    for k in "${!PH[@]}"; do [[ ${PH[$k]} == "${EH[$k]}" ]] || diff+=("$k"); done
    if (( ${#diff[@]} > 0 )); then
        local IFS=','
        printf 'content differs in %d/%d file(s): %s' "${#diff[@]}" "${#PH[@]}" "${diff[*]:0:3}"
        return 0
    fi
    printf 'match'
}

# --- compare every set against every profile dir with that title ----------------------
declare -A SEEN_UIDS=() UID_PROFS=() UID_TITLES=()
fuCount=0; fuAmbiguous=0; declare -a fuProfiles=() PASTE=()
foundAny=false

for name in "${SETNAMES[@]}"; do
    title="${name:0:16}"
    uid=''
    [[ $name =~ _user_(.+)$ ]] && uid="${BASH_REMATCH[1]}"
    [[ -n $uid ]] && SEEN_UIDS["$uid"]=1

    if ! fill_ph "$PEANUTS_ROOT/$name"; then
        echo "  ${Y}$name: hashing failed - comparison skipped${N}"
        continue
    fi
    if (( ${#PH[@]} == 0 )); then
        echo "  ${Y}$name: NO byte-identical eden candidate${N}"
        echo "      peanuts set is empty - nothing to compare"
        (( uid )) || ((fuCount++))
        continue
    fi

    matched=(); nearmiss=()
    for prof in "${profiles[@]}"; do
        [[ -d "$EDEN_SAVE_ROOT/$prof/$title" ]] || continue   # no such title dir under this profile
        key="$prof|$title"
        if [[ -z ${EO[$key]+x} ]]; then
            if ! EO["$key"]="$(hash_dir "$EDEN_SAVE_ROOT/$prof/$title")"; then
                EO["$key"]="__FAIL__"
                echo "${Y}WARNING: could not hash eden $prof/$title${N}"
            fi
        fi
        [[ ${EO[$key]} == __FAIL__ ]] && continue
        EH=()
        while IFS=$'\t' read -r rel h; do
            [[ -n $rel && -n $h ]] || continue
            EH["$rel"]="$h"
        done <<< "${EO[$key]}"
        v="$(verdict)"
        if [[ $v == match ]]; then matched+=("$prof"); else nearmiss+=("profile $prof: $v"); fi
    done

    if (( ${#matched[@]} > 0 )); then
        echo "  ${G}$name: byte-identical to eden profile(s) ${matched[*]}${N}"
    else
        echo "  ${Y}$name: NO byte-identical eden candidate${N}"
        if (( ${#nearmiss[@]} > 0 )); then
            for m in "${nearmiss[@]}"; do echo "      $m"; done
        else
            echo "      eden has no copy of this title under any profile"
        fi
    fi

    if [[ -z $uid ]]; then
        ((fuCount++))
        if (( ${#matched[@]} == 1 )); then fuProfiles+=("${matched[0]}")
        elif (( ${#matched[@]} > 1 )); then fuAmbiguous=1
        fi
    else
        for prof in "${matched[@]}"; do
            UID_PROFS["$uid"]="${UID_PROFS[$uid]:-} $prof"
            UID_TITLES["$uid|$prof"]="${UID_TITLES[$uid|$prof]:-} $title"
        done
    fi
done

# --- aggregate: peanuts user -> eden profile -------------------------------------------
echo
echo '== derived user mappings =='
declare -a unproven=()
if (( ${#SEEN_UIDS[@]} == 0 )); then
    echo "  (no _user_ sets on the peanuts side - nothing to map)"
fi
if (( ${#SEEN_UIDS[@]} > 0 )); then
for uid in $(printf '%s\n' "${!SEEN_UIDS[@]}" | LC_ALL=C sort); do
    profs=()
    if [[ -n ${UID_PROFS[$uid]:-} ]]; then
        mapfile -t profs < <(printf '%s\n' ${UID_PROFS[$uid]} | LC_ALL=C sort -u)
    fi
    if (( ${#profs[@]} == 0 )); then unproven+=("$uid"); continue; fi
    foundAny=true
    for prof in "${profs[@]}"; do
        echo "  $uid -> $prof   (titles:${UID_TITLES[$uid|$prof]:-})"
    done
    if (( ${#profs[@]} > 1 )); then
        echo "  ${Y}^ this peanuts user matched MULTIPLE profiles (duplicate content on the eden side?) - verify manually.${N}"
    fi
    cur="$(profile_for_uid "$uid")" || cur=''
    if (( ${#profs[@]} == 1 )) && [[ -n $cur ]] && [[ ${cur,,} != ${profs[0],,} ]]; then
        echo "  ${Y}^ config.sh currently maps this user to $cur - contradicts the evidence.${N}"
    fi
    if (( ${#profs[@]} == 1 )); then
        PASTE+=("    ['$uid']='${profs[0]}'")
    else
        PASTE+=("    # AMBIGUOUS user $uid: matched ${profs[*]} - verify, then pick one:")
        for prof in "${profs[@]}"; do PASTE+=("    #   ['$uid']='$prof'"); done
    fi
done
fi
if (( ${#unproven[@]} > 0 )); then
    echo "  ${Y}no byte-identical eden content for peanuts user(s): ${unproven[*]}${N}"
fi
$foundAny || echo "  none proven - see per-set results above."

# --- first-user sets: evidence for DEFAULT_PROFILE --------------------------------------
echo
echo "== first-user sets (evidence for the configured DEFAULT_PROFILE: $DEFAULT_PROFILE) =="
defaultRecommend=''
if (( fuCount == 0 )); then
    echo "  none found - DEFAULT_PROFILE stays an unverified assumption."
else
    distinct=()
    if (( ${#fuProfiles[@]} > 0 )); then
        mapfile -t distinct < <(printf '%s\n' "${fuProfiles[@]}" | LC_ALL=C sort -u)
    fi
    if (( fuAmbiguous )) || (( ${#distinct[@]} > 1 )); then
        echo "  ${Y}evidence inconsistent (a set matched multiple profiles, or sets disagree) - keep the configured value and investigate manually.${N}"
    elif (( ${#distinct[@]} == 1 )); then
        defaultRecommend="${distinct[0]}"
        if [[ ${defaultRecommend,,} == "${DEFAULT_PROFILE,,}" ]]; then
            echo "  ${G}confirms the configured profile: $DEFAULT_PROFILE${N}"
        else
            echo "  ${Y}evidence points to '$defaultRecommend', config says '$DEFAULT_PROFILE' - verify, then update config.sh.${N}"
        fi
    else
        echo "  ${Y}no first-user set matched any eden profile - nothing to confirm; keep configured value.${N}"
    fi
    dirExists=false; [[ -d "$EDEN_SAVE_ROOT/$DEFAULT_PROFILE" ]] && dirExists=true
    echo "  configured DEFAULT_PROFILE directory exists: $dirExists"
fi

# --- paste-ready -------------------------------------------------------------------------
echo
echo '== paste-ready config.sh lines =='
if $foundAny; then
    echo 'declare -A PROFILE_MAP=('
    for line in "${PASTE[@]}"; do echo "$line"; done
    echo ')'
else
    echo '# no user mappings could be proven - see results above'
fi
if [[ -n $defaultRecommend ]]; then
    echo "DEFAULT_PROFILE='$defaultRecommend'"
else
    echo "# DEFAULT_PROFILE: keep '$DEFAULT_PROFILE' (no conclusive evidence)"
fi
echo
echo 'note: nothing was written or modified. Treat matches for sets the bridge already'
echo 'copied as circular - run this before its first pass, or re-derive from untouched titles.'