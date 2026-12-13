#!/usr/bin/env bash
# Place beside the NEW release's deploy.sh. Verify the OLD release's completed
# deploy-once journal and reconcile only the version marker before normal deploy.
set -euo pipefail

usage() {
    printf 'Usage: bash reconcile-once-state.sh TARGET_ROOT PREVIOUS_RELEASE_DIR [--apply]\n' >&2
    exit 2
}

[[ $# -eq 2 || ( $# -eq 3 && $3 == --apply ) ]] || usage
root=${1%/}
previous_arg=${2%/}
apply=${3:-}
HERE=${BASH_SOURCE[0]%/*}
[[ $HERE != "${BASH_SOURCE[0]}" ]] || HERE=.
HERE=$(cd -P -- "$HERE" && pwd -P)

for name in deploy_common.sh check-env.sh file-attributes.sh; do
    if [[ ! -f "$HERE/$name" || -L "$HERE/$name" ]]; then
        printf 'ERROR: Copy this script into the new release directory (missing %s).\n' "$name" >&2
        exit 1
    fi
done
source "$HERE/deploy_common.sh"

canonical_directory() {
    local dir=$1
    [[ $dir == /* && $dir != / && ! $dir =~ [[:cntrl:]] ]] ||
        fail "Use an absolute directory other than /: $dir"
    safe_path / "${dir#/}" >/dev/null || return 1
    (cd -P -- "$dir" && pwd -P) || fail "Directory does not exist: $dir"
}

TARGET=$(canonical_directory "$root")
PREVIOUS=$(canonical_directory "$previous_arg")
[[ $HERE != "$PREVIOUS" ]] || fail 'Use the previous release directory as the second argument'
for release in "$HERE" "$PREVIOUS"; do
    case "$release/" in "$TARGET/"*) fail 'Release directories must be outside the target' ;; esac
    case "$TARGET/" in "$release/"*) fail 'Target must be outside each release directory' ;; esac
done
STATE="$TARGET/.deployment-state"
MARKER="$STATE/current_commit.txt"
BACKUP="$HERE/backup"
JOURNAL="$PREVIOUS/once-backup"
LOCKED=0; STARTED=0; TEMP_FILE=''
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_environment || fail 'Missing deployment requirements'
load_manifest
NEW_MANIFEST_HASH=$(hash_file "$HERE/manifest.tsv")

verify_previous_release() (
    local i path expected old_manifest_hash old_status old_target old_state_hash
    [[ -d $JOURNAL && ! -L $JOURNAL ]] || fail 'Previous release has no valid once-backup directory'
    for name in status target manifest.sha256 state.sha256 state.before; do
        [[ -f $JOURNAL/$name && ! -L $JOURNAL/$name ]] ||
            fail "Missing or invalid previous deployment record: $name"
    done
    old_status=$(< "$JOURNAL/status")
    [[ $old_status == deployed ]] || fail "Previous once-backup is not a completed deployment: $old_status"
    old_target=$(< "$JOURNAL/target")
    [[ $old_target == "$TARGET" ]] || fail 'The previous release was deployed to a different target'
    old_state_hash=$(< "$JOURNAL/state.sha256")
    [[ $old_state_hash =~ ^[a-f0-9]{64}$ && $(hash_file "$JOURNAL/state.before") == "$old_state_hash" &&
        $(hash_file "$MARKER") == "$old_state_hash" ]] ||
        fail 'Current version record differs from the record saved in the previous deployment'
    old_manifest_hash=$(< "$JOURNAL/manifest.sha256")
    [[ -f $PREVIOUS/manifest.tsv && ! -L $PREVIOUS/manifest.tsv &&
        $(hash_file "$PREVIOUS/manifest.tsv") == "$old_manifest_hash" ]] ||
        fail 'Previous manifest does not match its deployment record'
    expected=$BASE
    HERE=$PREVIOUS
    load_manifest
    [[ $DEST == "$expected" ]] || fail "Previous Target $DEST differs from the new package Base $expected"
    for ((i=0; i<COUNT; i++)); do
        path=$(safe_path "$TARGET" "${PATHS[i]}")
        if [[ ${NEW_HASH[i]} == - ]]; then
            [[ ! -e $path ]] || fail "A file deleted in the previous release has reappeared: $path"
        else
            [[ -f $path && $(hash_file "$path") == "${NEW_HASH[i]}" ]] ||
                fail "Production file differs from the previous release Target: $path"
        fi
    done
)

verify_transition() {
    [[ $(hash_file "$HERE/manifest.tsv") == "$NEW_MANIFEST_HASH" ]] ||
        fail 'New manifest changed; run a fresh check'
    read_state
    [[ -n $CURRENT ]] || fail 'Production version record is missing'
    [[ ! -e $STATE/lock && ! -L $STATE/lock || $LOCKED == 1 ]] ||
        fail 'A deployment is running or left a stale lock'
    if [[ $CURRENT == "$BASE" ]]; then
        preflight_deploy
        return
    fi
    verify_previous_release
    # Validate the new package with the normal checks against the reconciled
    # Base in a subshell. Only the state lookup is simulated, and no file is written.
    (
        read_state() { CURRENT=$BASE; }
        preflight_deploy
    )
}

verify_transition
printf 'Recorded version: %s\nVerified package Base: %s\nNew package Target: %s\n' "$CURRENT" "$BASE" "$DEST"
if [[ $CURRENT == "$BASE" ]]; then
    printf 'The version record already matches Base. Run the regular deploy.sh --dry-run.\n'
    exit 0
fi
if [[ -z $apply ]]; then
    printf 'CHECK PASSED. No files were changed. Repeat with --apply to update only the version record.\n'
    exit 0
fi

lock_target
verify_transition
if [[ $CURRENT == "$BASE" ]]; then
    printf 'The version record already matches Base.\n'
    exit 0
fi
mode=$(file_mode "$MARKER")
owner=$(file_owner "$MARKER")
TEMP_FILE=$(mktemp "$STATE/.git-reconcile.XXXXXX")
printf '%s\n' "$BASE" > "$TEMP_FILE"
set_attributes "$TEMP_FILE" "$mode" "$owner"
mv -f -- "$TEMP_FILE" "$MARKER"
TEMP_FILE=''
printf 'Version record updated to Base %s. Run the regular deploy.sh --dry-run next.\n' "$BASE"
