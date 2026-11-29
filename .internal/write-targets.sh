# shellcheck shell=bash
#
# write-targets.sh -- enable queuing reviewable changes for configured safe out-of-sandbox targets
#
# The sandboxed command can write patches into per-target slots in the workspace's queue, and
# chopi-review lets the user review and apply them on the host.
#
# Chopi's config is the single source of trust for which slots are real, so it can't be injected
# with patches for non-configured targets.
#
# Sourced (never run directly) by chopi, which creates and grants the workspace queue, and by
# chopi-review, which walks it.

_script_dir="$(dirname "${BASH_SOURCE[0]}")"
. "$_script_dir/util.sh"
unset _script_dir

# Canonical, as the targets compared with it and the paths Seatbelt matches are; validate_queue_root
# refuses a root resolving elsewhere below it.
CHOPI_REAL_HOME="$(realpath_or_self "$HOME")"
CHOPI_PATCH_QUEUE_ROOT="${CHOPI_REAL_HOME%/}/.chopi/patch-queue"

# Print the canonical path of configured target $1, resolving a relative one against workspace $2.
target_real_path() {
    arity 2
    local target_path="$1" workspace="$2"
    case "$target_path" in
        /*) ;;
        *)  target_path="$workspace/$target_path" ;;
    esac
    realpath_or_self "$target_path"
}

# Print the slot under queue $1 that holds the patches for target $2. Composed in one place,
# since chopi creates the slot and the profiles grant write inside exactly it.
#
# A queue and a slot are both named by path_id -- a queue per workspace, a slot per target
# inside it. Each records its own path, in WORKSPACE or TARGET, so it can be checked back
# against the expected name.
slot_dir() {
    arity 2
    local queue_dir="$1" path="$2" id
    id="$(path_id "$path")" || return 1
    printf '%s/%s' "$queue_dir" "$id"
}

# Set array VAR to the slots under queue $2, one per safe write target and in the same order, so
# index i of each names the same target. On failure VAR is left untouched, never a partial list.
#
# usage: queue_slots VAR QUEUE
queue_slots() {
    arity 2
    local _qs_path _qs_slot _qs_all=()
    for _qs_path in "${CHOPI_WRITE_TARGET_PATHS[@]+"${CHOPI_WRITE_TARGET_PATHS[@]}"}"; do
        _qs_slot="$(slot_dir "$2" "$_qs_path")" || return 1
        _qs_all+=("$_qs_slot")
    done
    eval "$1=(\${_qs_all[@]+\"\${_qs_all[@]}\"})"
}

has_dotdot_component() {
    arity 1
    case "/$1/" in */../*) return 0 ;; esac
    return 1
}

has_git_component() {
    arity 1
    case "/$1/" in */.git/*) return 0 ;; esac
    return 1
}

# Handles cases with no visible .git component (bare repo, separate git dir)
is_git_dir() {
    arity 1
    git rev-parse --resolve-git-dir "$1" >/dev/null 2>&1
}

# Prints the git dir (usually .git) that path $1 is in, if there is one: the path itself, or the
# nearest directory above it that is one, up to and including limit $2. Both are absolute, and
# $1 is at or under $2.
enclosing_git_dir() {
    arity 2
    local path="$1" limit="$2"
    if ! is_path_within "$path" "$limit"; then
        printf 'BUG: enclosing_git_dir called with %s outside its limit %s\n' "$path" "$limit" >&2
        exit 2
    fi

    local node="$path"
    while :; do
        if is_git_dir "$node"; then
            printf '%s' "$node"
            return 0
        fi
        [ "$node" = "$limit" ] && return 1
        node="${node%/*}"
        [ -n "$node" ] || node=/    # a top-level path strips to nothing, which is the root
    done
}

# Validates a patch path is safe to write: doesn't try to escape the safe write target bounds
# via '..', and doesn't touch git internals.
validate_write_patch() {
    arity 2
    local target="$1" patch="$2"
    has_dotdot_component "$patch" && return 1
    has_git_component "$patch" && return 1
    enclosing_git_dir "$target/$patch" "$target" >/dev/null && return 1
    return 0
}

# Validates a safe write target in chopi's config
# chopi validates at launch, and chopi-review validates again at review time.
validate_write_target() {
    arity 3
    local path="$1" workspace="$2" prog="$3"

    if [ ! -d "$path" ] && [ ! -f "$path" ]; then
        echo "$prog: safe write target is not a directory or regular file $path" >&2
        return 1
    fi
    case "$path" in
        *$'\n'*)
            echo "$prog: safe write target has a newline in its path: $path" >&2
            return 1 ;;
    esac
    if overlaps_chopi_dir "$path"; then
        echo "$prog: safe write target overlaps chopi's directory $path" >&2
        return 1
    fi
    if overlapping_dirs "$path" "$CHOPI_PATCH_QUEUE_ROOT"; then
        echo "$prog: safe write target overlaps the patch queue: $path" >&2
        return 1
    fi
    # Its ports aim each run's network holes; an approved patch must not be the way to rewrite them.
    if overlaps_proxy_run_dir "$path"; then
        echo "$prog: safe write target overlaps the proxy's run directory: $path" >&2
        return 1
    fi
    # The proxy's config sets the sessions' outgoing limits, which it hot-reloads: an approved patch
    # must not be the way to lift them.
    local config
    overlaps_proxy_config config "$path" || return 1
    if [ -n "$config" ]; then
        echo "$prog: safe write target overlaps the proxy's config $config: $path" >&2
        return 1
    fi
    if has_git_component "$path"; then
        echo "$prog: safe write target has a .git component: $path" >&2
        return 1
    fi
    local git_dir
    if git_dir="$(enclosing_git_dir "$path" /)"; then
        echo "$prog: safe write target reaches the git directory at $git_dir: $path" >&2
        return 1
    fi
    return 0
}

# Validate the safe write targets config. Succeeds and fills CHOPI_WRITE_TARGET_PATHS with
# their canonical paths if they are ALL valid; otherwise fails, empties CHOPI_WRITE_TARGET_PATHS
# and prints the errors.
#
# chopi validates at launch, and chopi-review validates again per workspace queue.
CHOPI_WRITE_TARGET_PATHS=()
validate_write_targets() {
    arity 2
    validate_write_targets_on_missing "$1" "$2" refuse
}

# usage: validate_write_targets_on_missing WORKSPACE PROG refuse|skip
#
# Validate as validate_write_targets does, but with skip, leave out a target that isn't there
# rather than fail, succeeding with the targets that are. For reviewing patches queued earlier,
# whose target may have gone since, e.g. one relative to a removed workspace: its patches can
# only wait, but the other targets' still apply.
validate_write_targets_on_missing() {
    arity 3
    local workspace="$1" prog="$2" on_missing="$3"
    case "$on_missing" in
        refuse|skip) ;;
        *) printf 'BUG: validate_write_targets_on_missing expects refuse or skip, got %s\n' "$on_missing" >&2
           return 1 ;;
    esac

    CHOPI_WRITE_TARGET_PATHS=()
    local configured path paths=() ok=1
    for configured in "${CHOPI_SAFE_WRITE_TARGETS[@]+"${CHOPI_SAFE_WRITE_TARGETS[@]}"}"; do
        if [ -z "$configured" ]; then
            echo "$prog: CHOPI_SAFE_WRITE_TARGETS has an empty entry" >&2
            ok=""; continue
        fi

        # Before the resolve below normalizes the '..' away
        if has_dotdot_component "$configured"; then
            echo "$prog: safe write target has a '..' component: $configured" >&2
            ok=""; continue
        fi
        path="$(target_real_path "$configured" "$workspace")"

        # Compared after resolving, so two spellings of one directory are caught as duplicates
        if is_item_in_list "$path" "${paths[@]+"${paths[@]}"}"; then
            echo "$prog: two safe write targets resolve to the same path: $path" >&2
            ok=""; continue
        fi

        [ "$on_missing" = skip ] && [ ! -e "$path" ] && continue

        # Launching chopi inside a safe write target: its write-deny would cover every file the
        # session writes, so the target is either left unenforced for this run or refused. A
        # target that is exactly the workspace reads as deliberate work on the target itself,
        # where git already gives the review step. One that merely contains the workspace is
        # more likely a mistake, and only the override admits it.
        if is_path_within "$workspace" "$path"; then
            if [ "$path" = "$workspace" ]; then
                echo "$prog: warning: the workspace is the safe write target $path;" >&2
                echo "$prog: not enforcing it for this run" >&2
            elif [ -n "${CHOPI_ALLOW_SAFE_WRITE_TARGET:-}" ]; then
                echo "$prog: warning: safe write target contains the workspace $path;" >&2
                echo "$prog: not enforcing it for this run (CHOPI_ALLOW_SAFE_WRITE_TARGET is set)" >&2
            else
                echo "$prog: safe write target contains the workspace $path" >&2
                echo "$prog: set CHOPI_ALLOW_SAFE_WRITE_TARGET=1 to continue anyway, leaving that target unenforced" >&2
                ok=""
            fi
            continue
        fi

        validate_write_target "$path" "$workspace" "$prog" || { ok=""; continue; }
        paths+=("$path")
    done

    [ -n "$ok" ] || return 1
    CHOPI_WRITE_TARGET_PATHS=("${paths[@]+"${paths[@]}"}")
}

# Create queue or slot dir $1 holding its $2 (WORKSPACE/TARGET) record naming path $3, or check
# the record of one already there.
ensure_recorded_dir() {
    arity 3
    local dir="$1" name="$2" path="$3"
    local record="$dir/$name"

    # Create the dir if doesn't already exist, along with its record
    if mkdir "$dir" 2>/dev/null; then
        printf '%s\0' "$path" > "$record" \
            || { echo "chopi: cannot write the $name record at '$record'" >&2; return 1; }
        return 0
    fi

    check_queue_node "$dir" || return 1
    if [ ! -d "$dir" ]; then
        echo "chopi: cannot create '$dir' in the patch queue" >&2
        return 1
    fi

    if [ -L "$record" ] || { [ -e "$record" ] && [ ! -f "$record" ]; }; then
        echo "chopi: refusing the $name record at '$record': it is not a regular file, and" >&2
        echo "       nothing chopi grants can cause that. To repair, delete the directory it sits in." >&2
        return 1
    fi
    if [ ! -f "$record" ]; then
        echo "chopi: '$dir' has no $name record, and nothing chopi grants can remove one." >&2
        echo "       To repair, delete that directory." >&2
        return 1
    fi
    [ "$(verified_record "$dir" "$name")" = "$path" ] && return 0
    echo "chopi: the $name record at '$record' does not name '$path':" >&2
    echo "       it was likely corrupted. To repair, delete the directory it sits in." >&2
    return 1
}

# Refuse queue node $1 -- a dir chopi makes for the patch queue, there or yet to be made -- unless
# its path is the one Seatbelt matches, which the profiles' rules name: refuse a symlink, which
# hands the grants to what it points at, and a dir spelled in another case on disk, which a
# case-insensitive volume finds all the same, but Seatbelt does not. Either leaves the denies
# naming a path no write goes through, and chopi never makes either.
check_queue_node() {
    arity 1
    local node="$1" dir="${1%/*}" name="${1##*/}" on_disk
    if [ -L "$node" ]; then
        echo "chopi: refusing '$node' in the patch queue: it is a symlink, and nothing chopi" >&2
        echo "       grants can cause that. To repair, delete it." >&2
        return 1
    fi
    disk_name on_disk "$dir" "$name" || return 1
    [ "$on_disk" = "$name" ] && return 0
    echo "chopi: refusing '$node' in the patch queue: it is spelled '$dir/$on_disk'" >&2
    echo "       on disk, which chopi never makes. To repair, rename it as chopi spells it," >&2
    echo "       or delete it." >&2
    return 1
}

# Refuse a queue root whose path is not the one Seatbelt matches (check_queue_node). HOME, which it
# is built from, must be an existing dir and already canonical, in its case on disk too, which GNU
# realpath does not fix: a missing HOME would be created by the queue's mkdir, slipping it past
# safehouse's own check, and one resolved only after the lib was sourced leaves the root
# uncanonical. Below HOME, chopi makes the root and the dir above it.
validate_queue_root() {
    arity 0
    [ -d "$CHOPI_REAL_HOME" ] \
        && [ "$(resolution_paths "$CHOPI_REAL_HOME" 2>/dev/null)" = "$CHOPI_REAL_HOME" ] \
        || { echo "chopi: cannot resolve HOME '$HOME', which the patch queue lives under" >&2; return 1; }
    check_queue_node "${CHOPI_PATCH_QUEUE_ROOT%/*}" && check_queue_node "$CHOPI_PATCH_QUEUE_ROOT"
}

# Validate the queue root, then make it as chopi spells it, along with the dirs above it, where
# missing. Seatbelt matches a node yet to be made by the name a write gives it, so the root's deny
# and the pins above it would miss a session making one in another case of its name, which a
# case-insensitive volume, and so the next review, finds all the same.
ensure_queue_root() {
    arity 0
    validate_queue_root || return 1
    mkdir -p "$CHOPI_PATCH_QUEUE_ROOT" \
        || { echo "chopi: cannot create the patch queue at '$CHOPI_PATCH_QUEUE_ROOT'" >&2; return 1; }
}

# Creates the workspace's queue, one slot per configured target, and prints its dir.
#
# Both the queue and its slots are named using the digests of their paths, with WORKSPACE and
# TARGET under them spelling out the full paths. The queue is synced to the config on every
# launch, creating any missing slots and removing empty/refusing non-empty existing ones for
# targets that were removed from the config.
create_patch_queue() {
    arity 1
    local run_dir="$1"

    local real_run_dir id queue_dir
    real_run_dir="$(realpath "$run_dir" 2>/dev/null)" \
        || { echo "chopi: cannot resolve the workspace '$run_dir'" >&2; return 1; }
    id="$(path_id "$real_run_dir")" || return 1
    queue_dir="$CHOPI_PATCH_QUEUE_ROOT/$id"

    ensure_queue_root || return 1

    ensure_recorded_dir "$queue_dir" WORKSPACE "$real_run_dir" || return 1

    local i slots=()
    queue_slots slots "$queue_dir" || return 1
    for i in "${!slots[@]}"; do
        ensure_recorded_dir "${slots[i]}" TARGET "${CHOPI_WRITE_TARGET_PATHS[i]}" || return 1
    done

    clear_retired_slots "$queue_dir" "${slots[@]+"${slots[@]}"}" || return 1
    printf '%s' "$queue_dir"
}

clear_retired_slots() {
    local queue_dir="$1"; shift    # the rest: the slots the config names
    # An empty queue would glob to the root's own directories, and the removal below is real.
    if [ -z "$queue_dir" ]; then
        printf 'BUG: clear_retired_slots called with an empty queue\n' >&2
        exit 2
    fi
    local slot stranded=()
    for slot in "$queue_dir"/*/; do
        slot="${slot%/}"
        [ -d "$slot" ] || continue    # a queue with no slots at all, the glob left unexpanded
        is_item_in_list "$slot" "$@" && continue
        collect_pending_patches "$slot"
        if [ "${#PENDING_PATCHES[@]}" -gt 0 ]; then
            stranded+=("$slot")
        else
            rm -rf "$slot"
        fi
    done
    [ "${#stranded[@]}" -eq 0 ] && return 0

    # Minor note: refusal on patched queued for missing safe targets means switching between
    # configs naming different safe targets is not supported
    local target count
    echo "chopi: patches are queued for safe write targets the config no longer names:" >&2
    for slot in "${stranded[@]}"; do
        collect_pending_patches "$slot"
        count="${#PENDING_PATCHES[@]}"
        target="$(slot_target "$slot")"
        printf '   - %s patch(es) in %s\n' "$count" "$slot" >&2
        [ -n "$target" ] && printf '     proposed for %s\n' "$target" >&2
    done
    echo "chopi: put the safe write target back in CHOPI_SAFE_WRITE_TARGETS and run chopi-review to" >&2
    echo "       apply or reject them, or delete the slot to discard them." >&2
    return 1
}

# Print the path recorded in WORKSPACE/TARGET, file $2 of queue or slot directory $1,
# or nothing when there is no record or it doesn't belong to that directory.
#
# Every such directory is named using a digest of the path it represents, and that's verified
# against the path in WORKSPACE/TARGET.
#
# Checked rather than trusted as defense-in-depth (the profile denies writing these records in
# the sandbox).
#
# Even verified, only the config decides which records are real.
verified_record() {
    arity 2
    local dir="$1" name="$2"
    local record="$dir/$name" line
    [ -r "$record" ] || return 0
    IFS= read -r -d '' line < "$record" || return 0
    [ -n "$line" ] || return 0

    local recorded_id expected_id
    recorded_id="$(path_id "$line" 2>/dev/null)" || return 0
    expected_id="$(basename "$dir")"
    [ "$recorded_id" = "$expected_id" ] || return 0
    printf '%s' "$line"
}

# The workspace a queue belongs to, and the target a slot patches.
queue_workspace() { arity 1; verified_record "$1" WORKSPACE; }
slot_target()     { arity 1; verified_record "$1" TARGET; }

# Print a Seatbelt rule of ACTION on target PATH: a file target gets a literal one, as subpath
# would also match a descendant of a directory later swapped in at the same path. Not-a-file can
# only mean directory: validate_write_target admits nothing else.
#
# usage: target_rule ACTION PATH
target_rule() {
    arity 2
    local scope=subpath
    [ -f "$2" ] && scope=literal
    rule "$1" "$scope" "$2"
}

# Seatbelt profile granting the session's queue $2 and safe write targets read, the queue's slots
# write, and the in-session queueing helper script.
write_patch_queue_grant_profile() {
    arity 2
    local profile_path="$1" queue_dir="$2" path slot slots=()
    queue_slots slots "$queue_dir" || return 1
    {
        echo ";; chopi: the workspace patch queue, readable to find a target's slot"
        rule 'allow file-read*' subpath "$queue_dir"
        echo ";; chopi: stat-only on the queue's dir chain below HOME"
        ancestry_rules 'allow file-read-metadata' "$CHOPI_REAL_HOME" "${queue_dir%/*}"
        echo ";; chopi: the safe write target slots, writable to queue patches in"
        for slot in "${slots[@]+"${slots[@]}"}"; do
            rule 'allow file-write*' subpath "$slot"
        done
        echo ";; chopi: the safe write targets, readable to diff a patch against"
        for path in "${CHOPI_WRITE_TARGET_PATHS[@]+"${CHOPI_WRITE_TARGET_PATHS[@]}"}"; do
            target_rule 'allow file-read*' "$path"
        done
        echo ";; chopi: chopi-queue-patch.sh, so the session can author and queue patches with it"
        rule 'allow file-read* process-exec' literal "$CHOPI_DIR/.internal/chopi-queue-patch.sh"
        echo ";; chopi: the lib it sources beyond the wrapper's"
        rule 'allow file-read*' literal "$CHOPI_DIR/.internal/write-targets.sh"
    } > "$profile_path"
}

# Seatbelt profile denying writes to every workspace's patch queue, save for the slots of the
# session's own queue $2 (empty without one), to those slots' records, and to the session's safe
# write targets. Every session gets it: one without a queue of its own, or under another config, could
# otherwise queue patches in other workspaces' names or change their records, where a broader
# grant covers the queue root. Appended after every file grant, so its denies outrank them all.
# The root's deny spares the slots rather than being followed by grants for them, which would
# also override any deny appended in between. The dirs above the root, the slots and the targets
# are pinned, so that nothing can be carried out from under a deny. The root is to be made first,
# by ensure_queue_root, as its deny holds only for the path Seatbelt matches.
write_patch_queue_deny_profile() {
    arity 2
    local profile_path="$1" queue_dir="$2" path slot slots=() parents=("${CHOPI_PATCH_QUEUE_ROOT%/*}")
    queue_slots slots "$queue_dir" || return 1
    {
        echo ";; chopi: every workspace's patch queue, but for the session's safe write target slots"
        rule_except 'deny file-write*' subpath "$CHOPI_PATCH_QUEUE_ROOT" "${slots[@]+"${slots[@]}"}"
        echo ";; chopi: the slots' records, and the slots themselves pinned"
        for slot in "${slots[@]+"${slots[@]}"}"; do
            rule 'deny file-write*' literal "$slot/TARGET"
        done
        pin_ancestries "$queue_dir" "${slots[@]+"${slots[@]}"}"

        echo ";; chopi: the safe write targets: read-only so the review is the only way to write"
        for path in "${CHOPI_WRITE_TARGET_PATHS[@]+"${CHOPI_WRITE_TARGET_PATHS[@]}"}"; do
            target_rule 'deny file-write*' "$path"
            parents+=("${path%/*}")
        done
        pin_ancestries / "${parents[@]}"
    } > "$profile_path"
}

# Collect the pending patches under queue or slot dir $1 into PENDING_PATCHES, oldest first.
PENDING_PATCHES=()
collect_pending_patches() {
    arity 1
    local dir="$1" entry
    PENDING_PATCHES=()
    [ -d "$dir" ] || return 0
    while IFS= read -r -d '' entry; do
        PENDING_PATCHES+=("${entry#* }")
    done < <(
        find "$dir" -type f -name '*.patch' -print0 2>/dev/null \
            | while IFS= read -r -d '' patch; do
                  mtime="$(stat -f '%Fm' "$patch" 2>/dev/null)" || continue
                  printf '%s %s\0' "$mtime" "$patch"
              done \
            | sort -zn
    )
}

# collect_pending_patches on workspace queue $1, refusing it, as validate_queue_root does the root,
# if it or any slot in it has a path other than the one Seatbelt matches (check_queue_node):
# collect_pending_patches does not follow symlinks, and would read a symlinked queue or slot as
# empty. A symlink is refused even when dangling: later writes would follow it. Globbed slot names
# are spelled as on disk, so only the queue, which the exit offer names as chopi spells it, needs
# its case checked.
collect_queue_patches() {
    arity 1
    local slot
    check_queue_node "$1" || return 1
    for slot in "$1"/*; do
        [ ! -L "$slot" ] || check_queue_node "$slot" || return 1
    done
    collect_pending_patches "$1"
}

# Offer to review the patches queue for the workspace the sandboxed command ran in, succeeding
# if the user accepted.
# Asked once the command has exited, while the session it came out of is still in view and the
# terminal is chopi's again.
offer_reviewing_queued_workspace_patches() {
    arity 1
    local queue_dir="$1"
    [ -z "$queue_dir" ] && return 1
    # Must be an interactive terminal
    { [ -t 0 ] && [ -t 2 ]; } || return 1

    collect_queue_patches "$queue_dir" || return 1
    local pending="${#PENDING_PATCHES[@]}"
    [ "$pending" -eq 0 ] && return 1

    local answer
    {
        echo
        printf 'chopi: %s patch(es) for review. Review now? [Y/n] ' "$pending"
    } >&2
    answer="$(prompt_read_key)" || return 1
    case "$answer" in
        '' | y | Y) return 0 ;;
    esac
    echo "chopi: left for later; apply them with chopi-review" >&2
    return 1
}
