#!/usr/bin/env bash
# Shared metadata policy for regular and one-time ETL deploys.
OVERRIDE_OWNER=''
OVERRIDE_FILE_MODE=''
OVERRIDE_EXEC_MODE=''

file_owner() {
    local value
    if value=$(stat -c '%u:%g' -- "$1" 2>/dev/null) && [[ $value =~ ^[0-9]+:[0-9]+$ ]]; then
        printf '%s\n' "$value"
    elif value=$(stat -f '%u:%g' -- "$1" 2>/dev/null) && [[ $value =~ ^[0-9]+:[0-9]+$ ]]; then
        printf '%s\n' "$value"
    else
        fail "Cannot read file owner/group: $1"
    fi
}

resolve_id() {
    local database=$1 input=$2 line name field number rest
    if [[ $input =~ ^[0-9]+$ ]]; then
        [[ ${#input} -le 10 ]] && (( 10#$input < 4294967295 )) ||
            fail "Invalid $database ID: $input"
        printf '%d\n' "$((10#$input))"
        return
    fi
    [[ $input =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || fail "Invalid $database name: $input"
    command -v getent >/dev/null 2>&1 || fail 'getent is required for names; supply numeric UID:GID instead'
    line=$(getent "$database" "$input") || fail "Unknown $database name: $input"
    IFS=: read -r name field number rest <<< "$line"
    [[ $number =~ ^[0-9]+$ ]] || fail "Cannot resolve $database name: $input"
    printf '%s\n' "$number"
}

read_attribute_option() {
    local option=$1 value=$2 uid gid
    case "$option" in
        --owner)
            [[ $value == *:* && $value != :* && $value != *: && ${value#*:} != *:* ]] ||
                fail 'Use --owner USER:GROUP or --owner UID:GID'
            uid=$(resolve_id passwd "${value%:*}") || exit 1
            gid=$(resolve_id group "${value#*:}") || exit 1
            OVERRIDE_OWNER="$uid:$gid"
            ;;
        --file-mode|--executable-mode)
            [[ $value =~ ^0?[0-7]{3}$ ]] || fail "Use a normal octal permission with $option, such as 0640 or 0750"
            value=$(printf '%o' "$((8#$value))")
            if [[ $option == --file-mode ]]; then OVERRIDE_FILE_MODE=$value; else OVERRIDE_EXEC_MODE=$value; fi
            ;;
    esac
}

choose_attributes() {
    local default_mode=$1 default_owner=$2
    CHOSEN_MODE=$default_mode
    CHOSEN_OWNER=${OVERRIDE_OWNER:-$default_owner}
    if (( (8#$default_mode & 0111) != 0 )); then
        CHOSEN_MODE=${OVERRIDE_EXEC_MODE:-$default_mode}
    else
        CHOSEN_MODE=${OVERRIDE_FILE_MODE:-$default_mode}
    fi
}

set_attributes() {
    local file=$1 mode=$2 owner=$3 actual
    if [[ $owner != - ]]; then
        actual=$(file_owner "$file") || return 1
        if [[ $actual != "$owner" ]]; then
            chown -- "$owner" "$file" || fail "Cannot set owner/group $owner on a temporary file in ${file%/*}"
            [[ $(file_owner "$file") == "$owner" ]] || fail "Owner/group verification failed: $file"
        fi
    fi
    # chown can clear permission bits, so set the mode last.
    chmod "$mode" "$file" || fail "Cannot set file permissions $mode: $file"
    [[ $(file_mode "$file") == "$mode" ]] || fail "Permission verification failed: $file"
}

probe_attributes() {
    local path=$1 mode=$2 owner=$3 parent=${1%/*}
    # Probe on the destination filesystem. A missing child directory is created only during apply.
    while [[ ! -d $parent ]]; do parent=${parent%/*}; done
    TEMP_FILE=$(mktemp "$parent/.git-deploy-permissions.XXXXXX")
    set_attributes "$TEMP_FILE" "$mode" "$owner"
    rm -- "$TEMP_FILE"
    TEMP_FILE=''
}
