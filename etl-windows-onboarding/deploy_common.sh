#!/usr/bin/env bash
# Trusted program code shared by deploy.sh and rollback.sh. Metadata is never sourced.
source "$HERE/check-env.sh"
export LC_ALL=C

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

source "$HERE/file-attributes.sh"

valid_relative() {
    local rel=$1
    [[ -n $rel && $rel != /* && $rel != *\\* && $rel != *:* && ! $rel =~ [[:cntrl:]] ]] || return 1
    case "/$rel/" in
        *//*|*/./*|*/../*|*/.git/*|*/.deployment-state/*) return 1 ;;
    esac
}

safe_path() {
    local current=$1 rel=$2 part
    local -a parts
    valid_relative "$rel" || fail "Invalid relative path: $rel"
    [[ ! -L $current ]] || fail "Symlink directory: $current"
    IFS=/ read -r -a parts <<< "$rel"
    for part in "${parts[@]}"; do
        current="$current/$part"
        [[ ! -L $current ]] || fail "Symlink in path: $current"
    done
    printf '%s\n' "$current"
}

load_manifest() {
    local line signature schema extra op oldhash newhash oldmode newmode rel j
    [[ -f $HERE/manifest.tsv && ! -L $HERE/manifest.tsv ]] || fail 'Missing/invalid manifest.tsv'
    COUNT=0
    {
        IFS=$'\t' read -r signature schema BASE DEST extra || fail 'Missing manifest header'
        [[ $signature == GIT_DEPLOY_TOOLKIT && $schema == 2 && -z $extra ]] || fail 'Unsupported manifest'
        [[ $BASE =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ && $DEST =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ && $BASE != "$DEST" ]] || fail 'Invalid commit IDs'
        while IFS= read -r line || [[ -n $line ]]; do
            IFS=$'\t' read -r op oldhash newhash oldmode newmode rel <<< "$line"
            valid_relative "$rel" || fail "Invalid manifest path: $rel"
            case $op in
                A) [[ $oldhash == - && $oldmode == - && $newhash =~ ^[0-9a-f]{64}$ && $newmode =~ ^100(644|755)$ ]] || fail 'Invalid added-file record' ;;
                D) [[ $newhash == - && $newmode == - && $oldhash =~ ^[0-9a-f]{64}$ && $oldmode =~ ^100(644|755)$ ]] || fail 'Invalid deleted-file record' ;;
                M) [[ $oldhash =~ ^[0-9a-f]{64}$ && $newhash =~ ^[0-9a-f]{64}$ && $oldmode =~ ^100(644|755)$ && $newmode =~ ^100(644|755)$ ]] || fail 'Invalid modified-file record' ;;
                *) fail 'Unknown change type' ;;
            esac
            for ((j=0; j<COUNT; j++)); do
                [[ $rel != "${PATHS[j]}" && $rel != "${PATHS[j]}/"* && ${PATHS[j]} != "$rel/"* ]] || fail 'Duplicate or file/directory transition in manifest'
            done
            OPS[COUNT]=$op; PATHS[COUNT]=$rel; OLD_HASH[COUNT]=$oldhash; NEW_HASH[COUNT]=$newhash
            OLD_MODE[COUNT]=$oldmode; NEW_MODE[COUNT]=$newmode
            COUNT=$((COUNT+1))
        done
    } < "$HERE/manifest.tsv"
    (( COUNT > 0 )) || fail 'Empty deployment package'
}

read_state() {
    [[ ! -L $STATE && ! -L $STATE/current_commit.txt ]] || fail 'Symlink in deployment state'
    [[ ! -e $STATE || -d $STATE ]] || fail 'Deployment state is not a directory'
    CURRENT=''
    if [[ -e $STATE/current_commit.txt ]]; then
        [[ -f $STATE/current_commit.txt ]] || fail 'Deployment version is not a regular file'
        CURRENT=$(< "$STATE/current_commit.txt")
        [[ $CURRENT =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || fail 'Invalid deployment version file'
    fi
}

cleanup() {
    local code=$?
    trap - EXIT
    if [[ -n ${TEMP_FILE:-} && -f $TEMP_FILE ]]; then rm -f -- "$TEMP_FILE" || :; fi
    if [[ ${LOCKED:-0} == 1 ]]; then rmdir -- "$STATE/lock" || :; fi
    if (( code != 0 )) && [[ ${STARTED:-0} == 1 ]]; then
        printf 'Operation interrupted. Keep this release and backup; run rollback.sh --dry-run before recovery.\n' >&2
    fi
    exit "$code"
}

lock_target() {
    mkdir -p -- "$STATE"
    mkdir -- "$STATE/lock" 2>/dev/null || fail "Another operation or stale lock exists: $STATE/lock"
    LOCKED=1
}

atomic_copy() {
    local src=$1 dest=$2 mode=$3 owner=${4:--} parent=${2%/*}
    mkdir -p -- "$parent"
    TEMP_FILE=$(mktemp "$parent/.git-deploy.XXXXXX")
    cp -- "$src" "$TEMP_FILE"
    set_attributes "$TEMP_FILE" "$mode" "$owner"
    mv -f -- "$TEMP_FILE" "$dest"
    TEMP_FILE=''
}

atomic_text() {
    local dest=$1 value=$2 parent=${1%/*}
    TEMP_FILE=$(mktemp "$parent/.git-deploy.XXXXXX")
    printf '%s\n' "$value" > "$TEMP_FILE"
    mv -f -- "$TEMP_FILE" "$dest"
    TEMP_FILE=''
}

preflight_deploy() {
    local i path src parent mode
    read_state
    [[ -z $CURRENT || $CURRENT == "$BASE" ]] || fail "Deployed version $CURRENT does not match base $BASE"
    [[ ! -e $BACKUP && ! -L $BACKUP ]] || fail 'Backup already exists; use a fresh release extraction'
    [[ ! -e $STATE/lock && ! -L $STATE/lock || $LOCKED == 1 ]] || fail 'Another operation or stale lock exists'
    for ((i=0; i<COUNT; i++)); do
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        [[ ! -e $path || -f $path ]] || fail "Target is not a regular file: $path"
        parent=${path%/*}
        while [[ $parent != "$TARGET" ]]; do
            [[ ! -e $parent || -d $parent ]] || fail "Non-directory parent: $parent"
            parent=${parent%/*}
        done
        BEFORE_MODE[i]=-; BEFORE_OWNER[i]=-; AFTER_MODE[i]=-; AFTER_OWNER[i]=-
        if [[ ${OLD_HASH[i]} == - ]]; then
            [[ ! -e $path ]] || fail "New file would overwrite local data: $path"
        else
            [[ -f $path && $(hash_file "$path") == "${OLD_HASH[i]}" ]] || fail "Old content differs: $path"
            BEFORE_MODE[i]=$(file_mode "$path")
            BEFORE_OWNER[i]=$(file_owner "$path")
        fi
        if [[ ${NEW_HASH[i]} != - ]]; then
            src=$(safe_path "$HERE/files" "${PATHS[i]}")
            [[ -f $src && $(hash_file "$src") == "${NEW_HASH[i]}" ]] || fail "Payload checksum mismatch: $src"
            mode=${NEW_MODE[i]#100}
            if [[ ${OPS[i]} == M && ${OLD_MODE[i]} == "${NEW_MODE[i]}" ]]; then
                mode=${BEFORE_MODE[i]}
            fi
            choose_attributes "$mode" "${BEFORE_OWNER[i]}"
            AFTER_MODE[i]=$CHOSEN_MODE
            AFTER_OWNER[i]=$CHOSEN_OWNER
        fi
    done
}

run_deploy() {
    local i path saved owner
    preflight_deploy
    printf 'Base: %s\nTarget: %s\nRoot: %s\n' "$BASE" "$DEST" "$TARGET"
    [[ -n $CURRENT ]] || printf 'First deployment: assuming the server matches base; all affected old files were checked.\n'
    for ((i=0; i<COUNT; i++)); do
        if [[ ${OPS[i]} == D ]]; then
            printf 'D %s\n' "${PATHS[i]}"
        else
            owner=${AFTER_OWNER[i]}
            [[ $owner != - ]] || owner='deployment user / inherited group'
            printf '%s %s [chmod %04o, owner %s]\n' "${OPS[i]}" "${PATHS[i]}" "$((8#${AFTER_MODE[i]}))" "$owner"
        fi
    done
    if (( DRY )); then printf 'DRY RUN ONLY; no files, state or backups changed.\n'; return; fi
    lock_target
    preflight_deploy
    # Verify both the new attributes and the ability to restore the old ones before replacing files.
    for ((i=0; i<COUNT; i++)); do
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        if [[ ${BEFORE_MODE[i]} != - ]]; then probe_attributes "$path" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}"; fi
        if [[ ${AFTER_MODE[i]} != - ]]; then probe_attributes "$path" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}"; fi
    done
    (umask 077; mkdir -- "$BACKUP")
    mkdir -- "$BACKUP/files" "$BACKUP/touched" "$BACKUP/attributes"
    printf '%s\n' "$TARGET" > "$BACKUP/target.path"
    hash_file "$HERE/manifest.tsv" > "$BACKUP/manifest.sha256"
    if [[ -f $STATE/current_commit.txt ]]; then cp -p -- "$STATE/current_commit.txt" "$BACKUP/state.before"; fi
    # Complete every backup before changing any application file.
    for ((i=0; i<COUNT; i++)); do
        printf '%s %s %s %s\n' "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}" \
            "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}" > "$BACKUP/attributes/$i"
        if [[ ${OLD_HASH[i]} != - ]]; then
            path=$(safe_path "$TARGET" "${PATHS[i]}")
            saved=$(safe_path "$BACKUP/files" "${PATHS[i]}")
            mkdir -p -- "${saved%/*}"
            [[ $(file_mode "$path") == "${BEFORE_MODE[i]}" && $(file_owner "$path") == "${BEFORE_OWNER[i]}" ]] ||
                fail "File permissions or ownership changed during backup: $path"
            cp -- "$path" "$saved"
            [[ $(hash_file "$saved") == "${OLD_HASH[i]}" ]] || fail "Backup checksum mismatch: $saved"
        fi
    done
    atomic_text "$BACKUP/status" deploying
    STARTED=1
    for ((i=0; i<COUNT; i++)); do
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        # Write intent first: rollback accepts either old or new bytes after an interruption.
        : > "$BACKUP/touched/$i"
        if [[ ${OPS[i]} == D ]]; then
            rm -- "$path"
        else
            atomic_copy "$HERE/files/${PATHS[i]}" "$path" "${AFTER_MODE[i]}" "${AFTER_OWNER[i]}"
        fi
    done
    atomic_text "$STATE/current_commit.txt" "$DEST"
    atomic_text "$BACKUP/status" deployed
    STARTED=0
    printf 'DEPLOYMENT COMPLETE: %s\nBackup: %s\n' "$DEST" "$BACKUP"
}

matches_attributes() {
    local path=$1 mode=$2 owner=$3
    [[ $mode == - || $(file_mode "$path") == "$mode" ]] &&
        [[ $owner == - || $(file_owner "$path") == "$owner" ]]
}

preflight_rollback() {
    local i path saved actual expected_target fingerprint prev_mode prev_owner next_mode next_owner extra old_matches new_matches
    read_state
    [[ -d $BACKUP && ! -L $BACKUP && -d $BACKUP/touched && ! -L $BACKUP/touched ]] || fail 'No valid backup found'
    for path in target.path manifest.sha256 status; do
        [[ -f $BACKUP/$path && ! -L $BACKUP/$path ]] || fail "Invalid backup metadata: $path"
    done
    expected_target=$(< "$BACKUP/target.path")
    [[ $expected_target == "$TARGET" ]] || fail 'Backup belongs to a different deployment root'
    fingerprint=$(< "$BACKUP/manifest.sha256")
    [[ $(hash_file "$HERE/manifest.tsv") == "$fingerprint" ]] || fail 'Manifest differs from the backed-up release'
    STATUS=$(< "$BACKUP/status")
    [[ $STATUS == deploying || $STATUS == deployed || $STATUS == rolling_back ]] || fail "Cannot roll back backup status: $STATUS"
    [[ -z $CURRENT || $CURRENT == "$BASE" || $CURRENT == "$DEST" ]] || fail 'A different release is currently deployed'
    if [[ $STATUS == deployed ]]; then [[ $CURRENT == "$DEST" ]] || fail 'Deployment version changed after deployment'; fi
    if [[ -e $BACKUP/state.before || -L $BACKUP/state.before ]]; then
        [[ -f $BACKUP/state.before && ! -L $BACKUP/state.before && $(< "$BACKUP/state.before") == "$BASE" ]] || fail 'Invalid original deployment version'
    fi
    [[ ! -e $STATE/lock && ! -L $STATE/lock || $LOCKED == 1 ]] || fail 'Another operation or stale lock exists'
    [[ ! -L $BACKUP/attributes ]] || fail 'Invalid backup permissions directory'
    for ((i=0; i<COUNT; i++)); do
        [[ ! -L $BACKUP/touched/$i ]] || fail 'Symlink in rollback journal'
        [[ -f $BACKUP/touched/$i ]] || continue
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        [[ ! -e $path || -f $path ]] || fail "Non-file at rollback path: $path"
        actual=-
        if [[ -f $path ]]; then actual=$(hash_file "$path"); fi
        prev_mode=-; prev_owner=-; next_mode=-; next_owner=-
        if [[ -e $BACKUP/attributes ]]; then
            [[ -d $BACKUP/attributes && -f $BACKUP/attributes/$i && ! -L $BACKUP/attributes/$i ]] ||
                fail 'Missing backup file attributes'
            read -r prev_mode prev_owner next_mode next_owner extra < "$BACKUP/attributes/$i" || fail 'Invalid backup file attributes'
            [[ $prev_mode =~ ^(-|[0-7]{1,4})$ && $next_mode =~ ^(-|[0-7]{1,4})$ &&
               $prev_owner =~ ^(-|[0-9]+:[0-9]+)$ && $next_owner =~ ^(-|[0-9]+:[0-9]+)$ && -z $extra ]] ||
                fail 'Invalid backup file attributes'
        fi
        old_matches=0; new_matches=0
        if [[ $actual == "${OLD_HASH[i]}" ]] && matches_attributes "$path" "$prev_mode" "$prev_owner"; then old_matches=1; fi
        if [[ $actual == "${NEW_HASH[i]}" ]] && matches_attributes "$path" "$next_mode" "$next_owner"; then new_matches=1; fi
        if [[ $STATUS == deployed ]]; then
            (( new_matches )) || fail "Deployed file changed: $path"
        else
            (( new_matches || old_matches )) || fail "Unexpected content or attributes during recovery: $path"
        fi
        BEFORE_MODE[i]=$prev_mode; BEFORE_OWNER[i]=$prev_owner
        if [[ ${OLD_HASH[i]} != - ]]; then
            saved=$(safe_path "$BACKUP/files" "${PATHS[i]}")
            [[ -f $saved && $(hash_file "$saved") == "${OLD_HASH[i]}" ]] || fail "Missing/corrupt backup: $saved"
            # v2 backup directories did not have explicit owner or group records.
            if [[ $prev_mode == - ]]; then BEFORE_MODE[i]=$(file_mode "$saved"); fi
        fi
    done
}

run_rollback() {
    local i path saved
    preflight_rollback
    for ((i=COUNT-1; i>=0; i--)); do
        [[ -f $BACKUP/touched/$i ]] || continue
        if [[ ${OLD_HASH[i]} == - ]]; then printf 'REMOVE %s\n' "${PATHS[i]}"; else printf 'RESTORE %s\n' "${PATHS[i]}"; fi
    done
    if (( DRY )); then printf 'DRY RUN ONLY; no files, state or backups changed.\n'; return; fi
    lock_target
    preflight_rollback
    for ((i=0; i<COUNT; i++)); do
        [[ -f $BACKUP/touched/$i && ${OLD_HASH[i]} != - ]] || continue
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        probe_attributes "$path" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}"
    done
    atomic_text "$BACKUP/status" rolling_back
    STARTED=1
    for ((i=COUNT-1; i>=0; i--)); do
        [[ -f $BACKUP/touched/$i ]] || continue
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        if [[ ${OLD_HASH[i]} == - ]]; then
            if [[ -e $path ]]; then rm -- "$path"; fi
        else
            saved=$(safe_path "$BACKUP/files" "${PATHS[i]}")
            atomic_copy "$saved" "$path" "${BEFORE_MODE[i]}" "${BEFORE_OWNER[i]}"
        fi
        rm -- "$BACKUP/touched/$i"
    done
    if [[ -f $BACKUP/state.before ]]; then
        atomic_copy "$BACKUP/state.before" "$STATE/current_commit.txt" 644
    elif [[ -e $STATE/current_commit.txt ]]; then
        rm -- "$STATE/current_commit.txt"
    fi
    atomic_text "$BACKUP/status" rolled_back
    STARTED=0
    printf 'ROLLBACK COMPLETE: %s\n' "$BASE"
}

main() {
    local action=$1 root
    shift
    [[ $# -ge 1 ]] || fail "Usage: bash $action.sh /absolute/target/root [--dry-run]"
    root=$1
    shift
    [[ $root == /* && $root != / && ! $root =~ [[:cntrl:]] ]] || fail 'Use an absolute deployment directory other than /'
    DRY=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY=1; shift ;;
            --owner|--file-mode|--executable-mode)
                [[ $action == deploy && $# -ge 2 ]] || fail "Missing value or invalid option for $action: $1"
                read_attribute_option "$1" "$2"
                shift 2
                ;;
            *) fail "Unknown option: $1" ;;
        esac
    done
    require_environment || fail 'Required commands are unavailable; no deployment files were changed'
    # Check root components before canonicalizing, so symlink traversal cannot be hidden.
    root=${root%/}
    safe_path / "${root#/}" >/dev/null
    TARGET=$(cd -P -- "$root" && pwd -P) || fail 'Target directory does not exist'
    [[ $TARGET != / ]] || fail 'Refusing filesystem root'
    case "$HERE/" in "$TARGET/"*) fail 'Release directory must be outside the deployment root' ;; esac
    case "$TARGET/" in "$HERE/"*) fail 'Deployment root must be outside the release directory' ;; esac
    STATE="$TARGET/.deployment-state"; BACKUP="$HERE/backup"
    LOCKED=0; STARTED=0; TEMP_FILE=''
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    load_manifest
    case $action in deploy) run_deploy ;; rollback) run_rollback ;; *) fail 'Unknown action' ;; esac
}
