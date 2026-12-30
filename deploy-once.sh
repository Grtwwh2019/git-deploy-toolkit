#!/usr/bin/env bash
# One-time deployment of a trusted, extracted Git Deploy Toolkit v2 ZIP.
set -euo pipefail

usage() {
    cat >&2 <<'USAGE'
Usage:
  bash deploy-once.sh plan ROOT [--approve-delete RELPATH] [--approve-overwrite RELPATH]
  bash deploy-once.sh apply ROOT PLAN_SHA [same approval options as plan]
  bash deploy-once.sh rollback-plan ROOT
  bash deploy-once.sh rollback ROOT ROLLBACK_SHA

Copy this script into the extracted release. ROOT must be an absolute path.
An approval option can be repeated. Quote paths containing spaces.
Plan and apply also accept --owner USER:GROUP, --file-mode MODE, and --executable-mode MODE.
USAGE
    exit 2
}

[[ $# -ge 2 ]] || usage
ACTION=$1
ROOT=$2
shift 2
TOKEN=''
case "$ACTION" in
    plan|rollback-plan) ;;
    apply|rollback)
        [[ $# -ge 1 && $1 =~ ^[0-9a-f]{64}$ ]] || usage
        TOKEN=$1
        shift
        ;;
    *) usage ;;
esac
DELETE_APPROVALS=()
OVERWRITE_APPROVALS=()
ATTRIBUTE_OPTIONS=()
while [[ $# -gt 0 ]]; do
    [[ $ACTION == plan || $ACTION == apply ]] || usage
    [[ $# -ge 2 && -n $2 ]] || usage
    case "$1" in
        --approve-delete) DELETE_APPROVALS+=("$2") ;;
        --approve-overwrite) OVERWRITE_APPROVALS+=("$2") ;;
        --owner|--file-mode|--executable-mode) ATTRIBUTE_OPTIONS+=("$1" "$2") ;;
        *) usage ;;
    esac
    shift 2
done

HERE=${BASH_SOURCE[0]%/*}
[[ $HERE != "${BASH_SOURCE[0]}" ]] || HERE=.
HERE=$(cd -P -- "$HERE" && pwd -P)
for dependency in deploy_common.sh check-env.sh file-attributes.sh; do
    if [[ ! -f "$HERE/$dependency" || -L "$HERE/$dependency" ]]; then
        printf 'ERROR: Copy this script beside the extracted v2 release files. Missing or invalid: %s\n' "$dependency" >&2
        exit 1
    fi
done
source "$HERE/deploy_common.sh"
# Older deployment ZIPs do not load the metadata helper on their own.
if ! declare -F read_attribute_option >/dev/null; then source "$HERE/file-attributes.sh"; fi
if [[ ${ATTRIBUTE_OPTIONS[@]+set} ]]; then
    for ((option_index=0; option_index<${#ATTRIBUTE_OPTIONS[@]}; option_index+=2)); do
        read_attribute_option "${ATTRIBUTE_OPTIONS[option_index]}" "${ATTRIBUTE_OPTIONS[option_index+1]}"
    done
fi

# Use the same target lock as the regular deployer.
[[ $ROOT == /* && $ROOT != / && ! $ROOT =~ [[:cntrl:]] ]] || fail 'ROOT must be an absolute path other than /'
ROOT=${ROOT%/}
safe_path / "${ROOT#/}" >/dev/null
TARGET=$(cd -P -- "$ROOT" && pwd -P) || fail 'Target directory does not exist'
case "$HERE/" in "$TARGET/"*) fail 'Release directory must be outside ROOT' ;; esac
case "$TARGET/" in "$HERE/"*) fail 'ROOT must be outside the release directory' ;; esac
STATE="$TARGET/.deployment-state"
JOURNAL="$HERE/once-backup"
LOCKED=0
TEMP_FILE=''
IN_PROGRESS=0

cleanup_once() {
    local status=$?
    trap - EXIT
    if [[ -n $TEMP_FILE ]]; then rm -f -- "$TEMP_FILE" || :; fi
    if (( LOCKED )); then rmdir -- "$STATE/lock" || :; fi
    if (( status != 0 && IN_PROGRESS )); then
        printf 'Interrupted. Keep once-backup/ and run rollback-plan from the same release directory.\n' >&2
    fi
    exit "$status"
}
trap cleanup_once EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_environment || fail 'Required commands are unavailable'
for command_name in cat chown; do
    command -v "$command_name" >/dev/null 2>&1 || fail "Missing command: $command_name"
done
load_manifest
MANIFEST_HASH=$(hash_file "$HERE/manifest.tsv")

hash_text() {
    printf '%s\n' "$1" | hash_file /dev/stdin
}

metadata() {
    local output
    if output=$(stat -c '%u:%g:%h' -- "$1" 2>/dev/null) &&
        [[ $output =~ ^[0-9]+:[0-9]+:[0-9]+$ ]]; then
        printf '%s\n' "$output"
    elif output=$(stat -f '%u:%g:%l' -- "$1" 2>/dev/null) &&
        [[ $output =~ ^[0-9]+:[0-9]+:[0-9]+$ ]]; then
        printf '%s\n' "$output"
    else
        fail "Cannot read owner, group and link count: $1"
    fi
}

safe_target() {
    local path parent
    path=$(safe_path "$TARGET" "$1") || return 1
    parent=${path%/*}
    while [[ $parent != "$TARGET" ]]; do
        [[ ! -e $parent || -d $parent ]] || fail "Non-directory parent: $parent"
        parent=${parent%/*}
    done
    printf '%s\n' "$path"
}

snapshot() {
    local path=$1 meta
    LIVE_HASH=-
    LIVE_MODE=-
    LIVE_OWNER=-
    [[ ! -L $path ]] || fail "Symbolic link refused: $path"
    if [[ -e $path ]]; then
        [[ -f $path ]] || fail "Not a regular file: $path"
        LIVE_HASH=$(hash_file "$path") || fail "Cannot hash file: $path"
        LIVE_MODE=$(file_mode "$path") || fail "Cannot read permissions: $path"
        meta=$(metadata "$path")
        [[ ${meta##*:} == 1 ]] || fail "Hard-linked file refused: $path"
        LIVE_OWNER=${meta%:*}
    fi
}

matches() {
    [[ $LIVE_HASH == "$1" && $LIVE_MODE == "$2" &&
        ( $3 == - || $LIVE_OWNER == "$3" ) ]]
}

check_state() {
    read_state
    STATE_HASH=-
    if [[ -n $CURRENT ]]; then STATE_HASH=$(hash_file "$STATE/current_commit.txt"); fi
    [[ ! -e $STATE/lock && ! -L $STATE/lock || $LOCKED == 1 ]] ||
        fail "Another operation or stale lock: $STATE/lock"
}

approved() {
    local path=$1 entry
    shift
    for entry in "$@"; do
        [[ $entry != "$path" ]] || return 0
    done
    return 1
}

show_needed_approval() {
    local option=$1 path=$2
    printf 'BLOCKED %s %s\n' "$option" "$path"
    BLOCKERS=$((BLOCKERS + 1))
}

build_plan() {
    local show=$1 i rel path payload mode message line records=''
    local -a questionable_deletes questionable_overwrites
    questionable_deletes=()
    questionable_overwrites=()
    check_state
    BLOCKERS=0
    if [[ $show == yes ]]; then
        printf 'Target directory: %s\nPackage Base: %s\nPackage Target: %s\nExisting version record: %s\n' \
            "$TARGET" "$BASE" "$DEST" "${CURRENT:-none}"
    fi
    for ((i=0; i<COUNT; i++)); do
        rel=${PATHS[i]}
        path=$(safe_target "$rel")
        snapshot "$path"
        BEFORE_HASH[i]=$LIVE_HASH
        BEFORE_MODE[i]=$LIVE_MODE
        BEFORE_OWNER[i]=$LIVE_OWNER
        AFTER_HASH[i]=${NEW_HASH[i]}
        AFTER_MODE[i]=-
        AFTER_OWNER[i]=-
        STEP[i]=keep
        if [[ ${OPS[i]} == D ]]; then
            message='already absent'
            if [[ $LIVE_HASH != - ]]; then
                STEP[i]=delete
                message='delete'
                if [[ $LIVE_HASH != "${OLD_HASH[i]}" ]]; then
                    questionable_deletes+=("$rel")
                    message='delete differs from Base'
                    if ! approved "$rel" ${DELETE_APPROVALS[@]+"${DELETE_APPROVALS[@]}"}; then
                        show_needed_approval --approve-delete "$rel"
                    fi
                fi
            fi
        else
            payload=$(safe_path "$HERE/files" "$rel")
            [[ -f $payload && $(hash_file "$payload") == "${NEW_HASH[i]}" ]] ||
                fail "Payload checksum mismatch: $rel"
            mode=${NEW_MODE[i]#100}
            if [[ ${OPS[i]} == M && $LIVE_HASH != - && ${OLD_MODE[i]} == "${NEW_MODE[i]}" ]]; then
                mode=$LIVE_MODE
            fi
            choose_attributes "$mode" "$LIVE_OWNER"
            mode=$CHOSEN_MODE
            AFTER_MODE[i]=$mode
            AFTER_OWNER[i]=$CHOSEN_OWNER
            message='already matches'
            if ! matches "${AFTER_HASH[i]}" "$mode" "${AFTER_OWNER[i]}"; then
                STEP[i]=write
                message='install'
                if [[ $LIVE_HASH != - ]]; then
                    message='replace'
                    if [[ ${OPS[i]} == A ]]; then
                        questionable_overwrites+=("$rel")
                        message='replace existing file on an added path'
                        if ! approved "$rel" ${OVERWRITE_APPROVALS[@]+"${OVERWRITE_APPROVALS[@]}"}; then
                            show_needed_approval --approve-overwrite "$rel"
                        fi
                    elif [[ $LIVE_HASH != "${OLD_HASH[i]}" ]]; then
                        message='replace content that differs from Base'
                    fi
                fi
            fi
        fi
        if [[ $show == yes ]]; then
            printf '%s %-43s %s' "${OPS[i]}" "$message" "$rel"
            if [[ ${AFTER_MODE[i]} != - ]]; then
                printf ' [chmod %04o, owner %s]' "$((8#${AFTER_MODE[i]}))" "${AFTER_OWNER[i]}"
            fi
            printf '\n'
        fi
        printf -v line '%s\t%s\t%s\t%s\t%s\t%s\t%s' "${STEP[i]}" "${BEFORE_HASH[i]}" \
            "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}" "${AFTER_HASH[i]}" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}"
        records+="$line"$'\n'
    done
    local approval
    for approval in ${DELETE_APPROVALS[@]+"${DELETE_APPROVALS[@]}"}; do
        approved "$approval" ${questionable_deletes[@]+"${questionable_deletes[@]}"} ||
            fail "Deletion approval does not match a current conflict: $approval"
    done
    for approval in ${OVERWRITE_APPROVALS[@]+"${OVERWRITE_APPROVALS[@]}"}; do
        approved "$approval" ${questionable_overwrites[@]+"${questionable_overwrites[@]}"} ||
            fail "Overwrite approval does not match a current conflict: $approval"
    done
    PLAN_RECORDS=${records%$'\n'}
    PLAN_HASH=$(hash_text "$TARGET"$'\n'"$MANIFEST_HASH"$'\n'"$STATE_HASH"$'\n'"$PLAN_RECORDS")
}

read_journal_file() {
    [[ -f $JOURNAL/$1 && ! -L $JOURNAL/$1 ]] || fail "Invalid journal file: $1"
    cat -- "$JOURNAL/$1"
}

write_file() {
    local source_file=$1 path=$2 expected_hash=$3 mode=$4 owner=$5 keep_time=$6
    local parent=${2%/*}
    mkdir -p -- "$parent"
    TEMP_FILE=$(mktemp "$parent/.deploy-once.XXXXXX")
    if [[ $keep_time == yes ]]; then
        cp -p -- "$source_file" "$TEMP_FILE"
    else
        cp -- "$source_file" "$TEMP_FILE"
    fi
    [[ $(hash_file "$TEMP_FILE") == "$expected_hash" ]] || fail "Copy checksum mismatch: $path"
    set_attributes "$TEMP_FILE" "$mode" "$owner"
    mv -f -- "$TEMP_FILE" "$path"
    TEMP_FILE=''
}

verify_plan_source() {
    [[ $(hash_file "$HERE/manifest.tsv") == "$MANIFEST_HASH" ]] || fail 'Manifest changed; run a new plan'
}

run_apply() {
    local i path payload
    [[ ! -e $JOURNAL && ! -L $JOURNAL ]] || fail 'once-backup already exists; use rollback or a fresh release directory'
    [[ ! -e $HERE/backup && ! -L $HERE/backup ]] || fail 'This extraction has a regular deployment backup; investigate before using it'
    build_plan yes
    (( BLOCKERS == 0 )) || fail 'Resolve the listed paths and run the plan again'
    printf 'Plan SHA: %s\n' "$PLAN_HASH"
    if [[ $ACTION == plan ]]; then return; fi
    [[ $TOKEN == "$PLAN_HASH" ]] || fail 'Plan SHA changed; review a fresh plan'
    lock_target
    verify_plan_source
    build_plan no
    [[ $TOKEN == "$PLAN_HASH" && $BLOCKERS == 0 ]] || fail 'Production changed; review a fresh plan'
    for ((i=0; i<COUNT; i++)); do
        [[ ${STEP[i]} != keep ]] || continue
        path=$(safe_target "${PATHS[i]}")
        if [[ ${BEFORE_MODE[i]} != - ]]; then probe_attributes "$path" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}"; fi
        if [[ ${AFTER_MODE[i]} != - ]]; then probe_attributes "$path" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}"; fi
    done
    (umask 077; mkdir -- "$JOURNAL")
    mkdir -- "$JOURNAL/files" "$JOURNAL/touched"
    printf '%s\n' "$TARGET" > "$JOURNAL/target"
    printf '%s\n' "$MANIFEST_HASH" > "$JOURNAL/manifest.sha256"
    printf '%s\n' "$STATE_HASH" > "$JOURNAL/state.sha256"
    printf '%s\n' "$PLAN_HASH" > "$JOURNAL/plan.sha256"
    printf '%s\n' "$PLAN_RECORDS" > "$JOURNAL/plan.tsv"
    if [[ $STATE_HASH != - ]]; then
        cp -p -- "$STATE/current_commit.txt" "$JOURNAL/state.before"
        [[ $(hash_file "$JOURNAL/state.before") == "$STATE_HASH" ]] || fail 'Version record changed during backup'
    fi
    for ((i=0; i<COUNT; i++)); do
        if [[ ${STEP[i]} != keep && ${BEFORE_HASH[i]} != - ]]; then
            path=$(safe_target "${PATHS[i]}")
            snapshot "$path"
            matches "${BEFORE_HASH[i]}" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}" ||
                fail "File changed during backup: ${PATHS[i]}"
            cp -p -- "$path" "$JOURNAL/files/$i"
            [[ $(hash_file "$JOURNAL/files/$i") == "${BEFORE_HASH[i]}" ]] ||
                fail "Backup checksum mismatch: ${PATHS[i]}"
        fi
    done
    verify_plan_source
    build_plan no
    [[ $TOKEN == "$PLAN_HASH" && $BLOCKERS == 0 ]] || fail 'Production changed during backup; review a fresh plan'
    atomic_text "$JOURNAL/status" applying
    IN_PROGRESS=1
    for ((i=0; i<COUNT; i++)); do
        [[ ${STEP[i]} != keep ]] || continue
        path=$(safe_target "${PATHS[i]}")
        snapshot "$path"
        matches "${BEFORE_HASH[i]}" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}" ||
            fail "File changed before applying: ${PATHS[i]}"
        : > "$JOURNAL/touched/$i"
        if [[ ${STEP[i]} == delete ]]; then
            rm -- "$path"
        else
            payload=$(safe_path "$HERE/files" "${PATHS[i]}")
            write_file "$payload" "$path" "${AFTER_HASH[i]}" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}" no
        fi
    done
    for ((i=0; i<COUNT; i++)); do
        path=$(safe_target "${PATHS[i]}")
        snapshot "$path"
        matches "${AFTER_HASH[i]}" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}" ||
            fail "Final verification failed: ${PATHS[i]}"
    done
    atomic_text "$JOURNAL/status" deployed
    IN_PROGRESS=0
    printf 'Deployment verified. Backup: %s\nVersion record left as-is. Package Target: %s\n' "$JOURNAL" "$DEST"
}

load_journal() {
    local expected_state saved_plan plan_hash i step old_hash old_mode old_owner new_hash new_mode new_owner
    check_state
    [[ -d $JOURNAL && ! -L $JOURNAL && -d $JOURNAL/files && ! -L $JOURNAL/files &&
        -d $JOURNAL/touched && ! -L $JOURNAL/touched ]] || fail 'No valid once-backup directory'
    [[ $(read_journal_file target) == "$TARGET" ]] || fail 'Backup belongs to a different target'
    [[ $(read_journal_file manifest.sha256) == "$MANIFEST_HASH" ]] || fail 'Manifest differs from the saved release'
    expected_state=$(read_journal_file state.sha256)
    [[ $expected_state == "$STATE_HASH" ]] || fail 'Deployment version record changed after this operation'
    STATUS=$(read_journal_file status)
    [[ $STATUS == applying || $STATUS == deployed || $STATUS == rolling-back ]] ||
        fail "Rollback is unavailable for status: $STATUS"
    saved_plan=$(read_journal_file plan.tsv)
    plan_hash=$(hash_text "$TARGET"$'\n'"$MANIFEST_HASH"$'\n'"$STATE_HASH"$'\n'"$saved_plan")
    [[ $plan_hash == "$(read_journal_file plan.sha256)" ]] || fail 'Backup plan checksum mismatch'
    SAVED_PLAN_HASH=$plan_hash
    i=0
    while IFS=$'\t' read -r step old_hash old_mode old_owner new_hash new_mode new_owner; do
        [[ $step == keep || $step == write || $step == delete ]] || fail 'Invalid backup plan action'
        [[ $i -lt $COUNT && $new_hash == "${NEW_HASH[i]}" ]] || fail 'Backup plan does not match manifest'
        STEP[i]=$step
        BEFORE_HASH[i]=$old_hash
        BEFORE_MODE[i]=$old_mode
        BEFORE_OWNER[i]=$old_owner
        AFTER_HASH[i]=$new_hash
        AFTER_MODE[i]=$new_mode
        AFTER_OWNER[i]=$new_owner
        i=$((i+1))
    done <<< "$saved_plan"
    (( i == COUNT )) || fail 'Backup plan file count mismatch'
}

check_rollback() {
    local show=$1 i path saved details=''
    for ((i=COUNT-1; i>=0; i--)); do
        [[ ! -L $JOURNAL/touched/$i ]] || fail 'Symlink in rollback journal'
        if [[ ! -e $JOURNAL/touched/$i ]]; then
            if [[ $STATUS == deployed && ${STEP[i]} != keep ]]; then fail 'Incomplete rollback journal'; fi
            continue
        fi
        [[ -f $JOURNAL/touched/$i && ${STEP[i]} != keep ]] || fail 'Invalid rollback journal entry'
        path=$(safe_target "${PATHS[i]}")
        snapshot "$path"
        if ! matches "${AFTER_HASH[i]}" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}"; then
            if [[ $STATUS == deployed ]] ||
                ! matches "${BEFORE_HASH[i]}" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}"; then
                fail "File changed since deployment: ${PATHS[i]}"
            fi
        fi
        if [[ ${BEFORE_HASH[i]} != - ]]; then
            saved="$JOURNAL/files/$i"
            [[ -f $saved && ! -L $saved && $(hash_file "$saved") == "${BEFORE_HASH[i]}" ]] ||
                fail "Missing or damaged backup: ${PATHS[i]}"
            if [[ $show == yes ]]; then printf 'RESTORE %s\n' "${PATHS[i]}"; fi
        elif [[ $show == yes ]]; then
            printf 'REMOVE %s\n' "${PATHS[i]}"
        fi
        details+="$i $LIVE_HASH $LIVE_MODE $LIVE_OWNER"$'\n'
    done
    ROLLBACK_HASH=$(hash_text "$SAVED_PLAN_HASH"$'\n'"$STATUS"$'\n'"$details")
}

run_rollback_once() {
    local i path
    load_journal
    check_rollback yes
    printf 'Rollback SHA: %s\n' "$ROLLBACK_HASH"
    if [[ $ACTION == rollback-plan ]]; then return; fi
    [[ $TOKEN == "$ROLLBACK_HASH" ]] || fail 'Rollback SHA changed; review a fresh rollback plan'
    lock_target
    verify_plan_source
    load_journal
    check_rollback no
    [[ $TOKEN == "$ROLLBACK_HASH" ]] || fail 'Production changed; review a fresh rollback plan'
    atomic_text "$JOURNAL/status" rolling-back
    IN_PROGRESS=1
    for ((i=COUNT-1; i>=0; i--)); do
        [[ -f $JOURNAL/touched/$i ]] || continue
        path=$(safe_target "${PATHS[i]}")
        snapshot "$path"
        if ! matches "${BEFORE_HASH[i]}" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}"; then
            matches "${AFTER_HASH[i]}" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}" ||
                fail "File changed before restoring: ${PATHS[i]}"
            if [[ ${BEFORE_HASH[i]} == - ]]; then
                rm -- "$path"
            else
                write_file "$JOURNAL/files/$i" "$path" "${BEFORE_HASH[i]}" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}" yes
            fi
        fi
        snapshot "$path"
        matches "${BEFORE_HASH[i]}" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}" ||
            fail "Restored file failed verification: ${PATHS[i]}"
        rm -- "$JOURNAL/touched/$i"
    done
    atomic_text "$JOURNAL/status" rolled-back
    IN_PROGRESS=0
    printf 'Rollback verified. Original file contents restored. Backup retained at %s\n' "$JOURNAL"
}

case "$ACTION" in
    plan|apply) run_apply ;;
    rollback-plan|rollback) run_rollback_once ;;
esac
