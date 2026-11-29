#!/usr/bin/env bash
#
# test/write-targets.sh -- unit tests for the patch queue's config and grants

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

TMPDIR="$(mktemp -d)"; export TMPDIR
# The sandbox resolves paths through the /var symlink, so canonicalize before comparing.
TMPDIR="$(cd "$TMPDIR" && pwd -P)"
trap 'rm -rf "$TMPDIR"' EXIT
# A run dir of the test's own, not the developer's: util.sh derives PROXY_RUN_DIR from it.
CHOPI_RUN_DIR="$TMPDIR/chopi-run"

. "$repo/.internal/util.sh"
. "$repo/test/lib.sh"

header "test/write-targets.sh -- unit tests for the patch queue's config and grants"

# The queue root is $HOME-derived, so point HOME into the temp dir: the tests must never
# touch the developer's real ~/.chopi. The lib under test is sourced after, for the same reason.
# use_home re-sources it so the HOME-derived roots follow a HOME switched mid-suite.
use_home() {
    HOME="$1"
    . "$repo/.internal/write-targets.sh"
}
export HOME
mkdir -p "$TMPDIR/home"
use_home "$TMPDIR/home"
# A second HOME, reached through a symlink, with no patch queue yet.
mkdir -p "$TMPDIR/fresh-home/.chopi"
ln -s "$TMPDIR/fresh-home" "$TMPDIR/fresh-home-link"

# The dev environment may set the override; the refusal tests need it off.
unset CHOPI_ALLOW_SAFE_WRITE_TARGET

# A git worktree root to stand in for the workspace, with a target dir in it and one outside.
work="$TMPDIR/work"
make_repo "$work"
mkdir -p "$work/docs"
guidelines="$TMPDIR/guidelines"
mkdir -p "$guidelines"

# Captured exit codes below rely on errexit being off.
set +e


# ---------------------------------------------------------------------------
echo "path_id"
# ---------------------------------------------------------------------------
id="$(path_id "$work")"
assert_eq "${#id}" 16 "a path is named by a 16-hex digest of itself"
assert_eq "$(path_id "$work")" "$id" "the id is stable across calls, so a queue persists across runs"
assert_not_eq "$(path_id "$TMPDIR/elsewhere/work")" "$id" \
    "a same-named path elsewhere gets its own id, and so its own queue"


# ---------------------------------------------------------------------------
echo "enclosing_git_dir"
# ---------------------------------------------------------------------------
assert_eq "$(enclosing_git_dir "$work/.git" /)" "$work/.git" "a git dir is answered with itself"
assert_eq "$(enclosing_git_dir "$work/.git/hooks/pre-commit" /)" "$work/.git" \
    "  -> as is a path inside one, whether or not it exists yet"

enclosing_git_dir "$work/README.md" / >/dev/null; st=$?
assert_eq "$st" 1 "a path in a repo's worktree is not in a gitdir (or no target could sit inside a repo)"

git init -q --bare "$work/.git/modules/sub"
assert_eq "$(enclosing_git_dir "$work/.git/modules/sub/hooks" /)" "$work/.git/modules/sub" \
    "nested git dirs answer with the innermost, which is the one the path is in"

assert_eq "$(enclosing_git_dir "$work/.git/hooks" "$work/.git")" "$work/.git" "the limit is walked too"
enclosing_git_dir "$work/.git/hooks/pre-commit" "$work/.git/hooks" >/dev/null; st=$?
assert_eq "$st" 1 "  -> and nothing above it is (even when a gitdir is clearly there)"

out="$(enclosing_git_dir "$work/.git/hooks" "$guidelines" 2>&1)"; st=$?
assert_eq       "$st" 2       "a path outside the limit is a caller bug"
assert_contains "$out" "BUG:" "  -> saying so"


# ---------------------------------------------------------------------------
echo "validate_write_targets"
# ---------------------------------------------------------------------------
accepts() {
    local desc="$1"; shift
    CHOPI_SAFE_WRITE_TARGETS=("$@")
    out="$(validate_write_targets "$work" chopi 2>&1)"; st=$?
    if [ "$st" -eq 0 ] && [ -z "$out" ]; then ok "$desc"; else
        bad "$desc"; printf '         exit %s, said: %q\n' "$st" "$out"
    fi
}

# A target dropped from enforcement: admitted with a warning, the other targets still enforced.
# stderr goes through a file, since a subshell would lose CHOPI_WRITE_TARGET_PATHS.
admits_unenforced() {
    local desc="$1" kept="$2"; shift 2
    CHOPI_SAFE_WRITE_TARGETS=("$@")
    validate_write_targets "$work" chopi 2>"$TMPDIR/warn.err"; st=$?
    out="$(<"$TMPDIR/warn.err")"
    assert_zero     "$st"                  "$desc"
    assert_contains "$out" "warning:"      "  -> with a warning"
    assert_contains "$out" "not enforcing" "  -> that says the target is not enforced"
    assert_eq "${CHOPI_WRITE_TARGET_PATHS[*]-}" "$kept" "  -> and the other targets stay enforced"
}

refuses() {
    local desc="$1" reason="$2"; shift 2
    CHOPI_SAFE_WRITE_TARGETS=("$@")
    out="$(validate_write_targets "$work" chopi 2>&1)"; st=$?
    if [ "$st" -eq 1 ]; then assert_contains "$out" "$reason" "$desc"; else
        bad "$desc"; printf '         exit %s (want 1)\n' "$st"
    fi
}

accepts "no targets configured is fine -- the feature is opt-in"
accepts "an absolute path to an existing directory outside the workspace is accepted" "$guidelines"
refuses "an empty entry is refused rather than skipped" "empty" "" "$guidelines"

refuses "the same path twice is refused, since one slot can't hold two targets" \
    "resolve to the same path" "$guidelines" "$guidelines"
ln -s "$guidelines" "$TMPDIR/guidelines-link"
refuses "  -> including two spellings that resolve to the same directory" \
    "resolve to the same path" "$guidelines" "$TMPDIR/guidelines-link"

nl_dir="$TMPDIR/holds"$'\n'"newline"
mkdir -p "$nl_dir"
refuses "a path holding a newline is refused" "newline" "$nl_dir"

# A '..' spelling is refused: what it names shifts with the workspace (from a linked
# worktree it reaches into the containing repo's .worktrees), so the user can't have vetted it.
mkdir -p "$TMPDIR/shared-notes"
refuses "a relative target with a '..' component is refused" "'..'" ../shared-notes
refuses "  -> an absolute spelling too, which resolves fine but reads as a mistake" \
    "'..'" "$TMPDIR/shared-notes/../shared-notes"

refuses "a path that isn't there is refused rather than created" "not a directory" "$TMPDIR/nope"
refuses "  -> and a relative one still has to exist once resolved" "not a directory" "$TMPDIR/no/such/dir"

refuses "chopi's own directory is refused as a target" \
    "overlaps chopi's directory" "$CHOPI_DIR"
refuses "  -> and so is a directory inside it, which is where the sandbox config lives" \
    "overlaps chopi's directory" "$CHOPI_DIR/config"

# The proxy's run dir holds the ports that aim each session's network holes.
mkdir -p "$PROXY_RUN_DIR"
refuses "the proxy's run directory is refused as a target" \
    "overlaps the proxy's run directory" "$PROXY_RUN_DIR"
refuses "  -> and so is a directory holding it" \
    "overlaps the proxy's run directory" "$TMPDIR/chopi-run"
ln -s "$TMPDIR/chopi-run" "$TMPDIR/chopi-run-link"
refuses "  -> and so is the run directory reached through a symlink" \
    "overlaps the proxy's run directory" "$TMPDIR/chopi-run-link/run"

# Custom proxy config, in its own dir outside chopi's, sets the sessions' outgoing limits all the
# same, whichever config each session's proxy was started with.
cfg_dir="$TMPDIR/chopi-home/config"
mkdir -p "$cfg_dir"
touch "$cfg_dir/rules.yaml"
PROXY_CONFIG_DIR="$cfg_dir" refuses "the custom proxy config dir is refused as a target" \
    "overlaps the proxy's config" "$cfg_dir"
PROXY_CONFIG_DIR="$cfg_dir" refuses "  -> as is a file in it" \
    "overlaps the proxy's config" "$cfg_dir/rules.yaml"
PROXY_CONFIG_DIR="$cfg_dir" refuses "  -> and a directory holding it" \
    "overlaps the proxy's config" "$TMPDIR/chopi-home"
# A default file linking elsewhere, as chopi-review sees it: unresolved.
mkdir -p "$TMPDIR/fake-chopi/config" "$TMPDIR/linked-config"
: > "$TMPDIR/linked-config/rules.yaml"
ln -s "$TMPDIR/linked-config/rules.yaml" "$TMPDIR/fake-chopi/config/$DEFAULT_NETWORK_CONFIG"
CHOPI_DIR="$TMPDIR/fake-chopi" refuses \
    "  -> and one holding the default rules, linked from chopi's directory, unresolved" \
    "overlaps the proxy's config" "$TMPDIR/linked-config"
# The profile protects what proxy_config_paths lists: every link on the way to a default file, each
# in its real dir, which chopi follows as a session starts, so repointing one would change the config
# like writing it would. Here the chain has a second link, and a linked dir.
mkdir -p "$TMPDIR/hop" "$TMPDIR/real-config"
: > "$TMPDIR/real-config/rules.yaml"
ln -s "$TMPDIR/real-config" "$TMPDIR/hop/dir-link"
ln -s ../hop/dir-link/rules.yaml "$TMPDIR/linked-config/second-link.yaml"
ln -sf "$TMPDIR/linked-config/second-link.yaml" "$TMPDIR/fake-chopi/config/$DEFAULT_NETWORK_CONFIG"
real_tmp="$(realpath "$TMPDIR")"
CHOPI_DIR="$TMPDIR/fake-chopi" PROXY_RUN_DIR="$TMPDIR/no-run" proxy_config_paths paths
config_paths="$(printf '%s\n' "${paths[@]}")"
assert_has_line "$config_paths" "$real_tmp/fake-chopi/config/$DEFAULT_NETWORK_CONFIG" \
    "  -> the proxy's config paths list a default file's link, in its real dir"
assert_has_line "$config_paths" "$real_tmp/linked-config/second-link.yaml" "  -> the link it points at"
assert_has_line "$config_paths" "$real_tmp/hop/dir-link" "  -> a linked dir on the way"
assert_has_line "$config_paths" "$real_tmp/real-config/rules.yaml" "  -> and the file they resolve to"
# Each running session's proxy dir lists the files it reads, as resolved when it started: should a
# link have been repointed since, the file it still reads is protected too.
mkdir -p "$TMPDIR/run/$PROXY_SESSION_DIR_PREFIX.a" "$TMPDIR/run/$PROXY_SESSION_DIR_PREFIX.b"
printf '%s\n' "$real_tmp/linked-config/rules.yaml" > "$TMPDIR/run/$PROXY_SESSION_DIR_PREFIX.a/$PROXY_CONFIGS_FILE_NAME"
printf '%s\n' "$real_tmp/real-config/allowlist" > "$TMPDIR/run/$PROXY_SESSION_DIR_PREFIX.b/$PROXY_CONFIGS_FILE_NAME"
# Run proxy_config_paths on the fixture's sessions, into paths.
session_config_paths() {
    CHOPI_DIR="$TMPDIR/fake-chopi" PROXY_RUN_DIR="$TMPDIR/run" proxy_config_paths paths
}
session_config_paths
config_paths="$(printf '%s\n' "${paths[@]}")"
assert_has_line "$config_paths" "$real_tmp/linked-config/rules.yaml" \
    "  -> as is a file a running session's proxy reads"
assert_has_line "$config_paths" "$real_tmp/real-config/allowlist" "  -> and one another session's reads"
# A session closing as the listings are read takes its listing with it: a dangling symlink stands in
# for one. It names no file in use, and mustn't cut the others short.
closed_dir="$TMPDIR/run/$PROXY_SESSION_DIR_PREFIX.0"
mkdir "$closed_dir"
ln -s "$TMPDIR/nowhere" "$closed_dir/$PROXY_CONFIGS_FILE_NAME"
paths=()
session_config_paths; st=$?
config_paths="$(printf '%s\n' "${paths[@]+"${paths[@]}"}")"
assert_zero "$st" "  -> a session closing as it is listed is passed over"
assert_has_line "$config_paths" "$real_tmp/real-config/allowlist" "  -> hiding no other session's files"
rm "$closed_dir/$PROXY_CONFIGS_FILE_NAME"
session_config_paths; st=$?
assert_zero "$st" "  -> as is one yet to list its files"
# With PATH's mode 000, the listing fails, naming what it couldn't read; then PATH gets MODE back.
#
# usage: fails_unreadable PATH MODE DESCRIPTION EXPECTED_ERROR
fails_unreadable() {
    local out st
    chmod 000 "$1"
    out="$(session_config_paths 2>&1)"; st=$?
    chmod "$2" "$1"
    assert_nonzero "$st" "$3"
    assert_contains "$out" "$4" "     naming it"
}
# One that can't be read may name a file in use, so it fails the listing rather than leave it out.
if [ "$EUID" -ne 0 ]; then
    printf '%s\n' "$real_tmp/real-config/allowlist" >"$closed_dir/$PROXY_CONFIGS_FILE_NAME"
    fails_unreadable "$closed_dir/$PROXY_CONFIGS_FILE_NAME" 600 \
        "  -> but a session listing that can't be read fails it" \
        "could not read the proxy config files session '$closed_dir' uses"
    fails_unreadable "$closed_dir" 700 "  -> as does a session dir that can't be searched" \
        "could not read the proxy config files session '$closed_dir' uses"
    fails_unreadable "$TMPDIR/run" 700 "  -> and a run dir whose sessions can't be listed" \
        "could not list the running sessions in '$TMPDIR/run'"
fi
rm -r "$closed_dir"
config=stale
overlaps_proxy_config config "$work"
assert_eq "$config" "" "  -> a path reaching none of them clears the variable naming the config reached"

# Inside the workspace is allowed: the profile denies writing to the target to enforce review
mkdir -p "$work/sub"
accepts "a target inside the workspace is accepted" "$work/sub"
# ...but not git internals
refuses "a target inside the git dir is refused" "has a .git component" "$work/.git/hooks"
refuses "  -> and so is the git dir itself, reached relatively" "has a .git component" .git
# ...and not a parent folder of the workspace: that deny would cover every file the command
# legitimately writes, leaving a session that can't work.
refuses "a directory enclosing the workspace is refused as a target" "contains the workspace" "$TMPDIR"

# The workspace itself is admitted, unenforced: launching in exactly a target is deliberate
# work on it, which git already reviews.
admits_unenforced "a target that is exactly the workspace is admitted" "$guidelines" . "$guidelines"

CHOPI_SAFE_WRITE_TARGETS=("$work")
validate_write_targets "$work" chopi 2>/dev/null; st=$?
assert_zero "$st"                             "  -> named absolutely too"
assert_eq "${#CHOPI_WRITE_TARGET_PATHS[@]}" 0 "  -> enforcing nothing"

# CHOPI_ALLOW_SAFE_WRITE_TARGET admits launching chopi inside a safe write target,
# leaving the containing target unenforced for the run instead of refusing.
CHOPI_ALLOW_SAFE_WRITE_TARGET=1 admits_unenforced \
    "CHOPI_ALLOW_SAFE_WRITE_TARGET admits a target containing the workspace" \
    "$guidelines" "$TMPDIR" "$guidelines"

# A single file in the workspace is a valid safe write target too
printf 'x\n' > "$work/CLAUDE.md"
accepts "a single file is accepted as a target" CLAUDE.md

# git internals anywhere are refused, not just in the workspace
mkdir -p "$TMPDIR/unrelated/.git/hooks"
refuses "  -> and a git dir belonging to some other repo entirely" \
    "has a .git component" "$TMPDIR/unrelated/.git/hooks"
# The name has to be the whole component, or every path with 'git' in it would be refused.
mkdir -p "$TMPDIR/workflows/.github"
accepts "a .github directory is not a git directory, and is accepted" "$TMPDIR/workflows/.github"
# The name is only half the rule: a bare repo or a --separate-git-dir gitdir carries no .git
# component, and is recognized by asking git what it is.
mkdir -p "$TMPDIR/mirror.git"
accepts "a directory merely named like a bare repo is accepted -- content decides" "$TMPDIR/mirror.git"
git init -q --bare "$TMPDIR/mirror.git"
refuses "  -> and refused once it is one, no .git component in sight" \
    "git directory" "$TMPDIR/mirror.git"

git init -q --separate-git-dir "$TMPDIR/detached-gitdir" "$TMPDIR/detached-work"
refuses "  -> a --separate-git-dir gitdir the same" "git directory" "$TMPDIR/detached-gitdir"
refuses "  -> and a directory inside one" "git directory" "$TMPDIR/detached-gitdir/hooks"

# Refuse a target that reaches the patch queue, its write-deny would break queueing itself.
mkdir -p "$CHOPI_PATCH_QUEUE_ROOT"
refuses "a target reaching the patch queue is refused" "queue" "$CHOPI_PATCH_QUEUE_ROOT"
refuses "  -> and one enclosing the queue" "queue" "$HOME/.chopi"
# Targets are canonical, so the queue root must be too, even where HOME is reached through a
# symlink, and before the queue exists: validation runs ahead of creating it on first launch.
use_home "$TMPDIR/fresh-home-link"
refuses "  -> also where HOME is a symlink and the queue does not exist yet" \
    "queue" "$TMPDIR/fresh-home/.chopi"
use_home "$TMPDIR/home"


# ---------------------------------------------------------------------------
echo "CHOPI_WRITE_TARGET_PATHS"
# ---------------------------------------------------------------------------
CHOPI_SAFE_WRITE_TARGETS=("$TMPDIR/guidelines-link" docs)
validate_write_targets "$work" chopi; st=$?
assert_zero "$st" "a config with a symlinked and a relative target validates"
assert_eq "${CHOPI_WRITE_TARGET_PATHS[*]}" "$guidelines $work/docs" \
    "  -> leaving each entry canonical and resolved, in the order they were configured"

CHOPI_SAFE_WRITE_TARGETS=("$guidelines" "$TMPDIR/not-there")
validate_write_targets "$work" chopi 2>/dev/null; st=$?
assert_eq "$st" 1 "one unusable entry fails the whole config"
assert_eq "${#CHOPI_WRITE_TARGET_PATHS[@]}" 0 "  -> and leaves no paths behind, not even the good one"


# ---------------------------------------------------------------------------
echo "create_patch_queue"
# ---------------------------------------------------------------------------
# HOME that does not exist has no canonical form to compare targets with or to grant, and creating
# the queue would create HOME as a side effect, hiding it from safehouse's own check.
# Run create_patch_queue in a fresh shell with HOME=$1, PATH prefixed by $2, after running $3
# between sourcing the lib and the call.
create_queue_under_home() {
    CHOPI_RUN_DIR="$CHOPI_RUN_DIR" HOME="$1" PATH="${2:+$2:}$PATH" bash -c \
        '. "$1/.internal/util.sh"; . "$1/.internal/write-targets.sh"; eval "$3"; create_patch_queue "$2"' \
        _ "$repo" "$work" "$3" 2>&1
}
out="$(create_queue_under_home "$TMPDIR/no-home" "" :)"
assert_nonzero $? "a HOME that does not exist is refused"
assert_contains "$out" "$TMPDIR/no-home" "  -> naming it"
assert_absent "$TMPDIR/no-home" "  -> before anything creates it"

# GNU realpath, as Homebrew's coreutils may put ahead of /bin, resolves a path whose last component
# alone is missing, so resolving HOME cannot be what tells a missing one apart.
mkdir -p "$TMPDIR/gnu-bin"
cat >"$TMPDIR/gnu-bin/realpath" <<'EOF'
#!/bin/sh
# GNU realpath's default mode: every component but the last must exist.
[ -e "$1" ] && exec /bin/realpath "$1"
parent="$(/bin/realpath "$(dirname "$1")")" || exit 1
printf '%s/%s\n' "$parent" "$(basename "$1")"
EOF
chmod +x "$TMPDIR/gnu-bin/realpath"
create_queue_under_home "$TMPDIR/no-home" "$TMPDIR/gnu-bin" : >/dev/null
assert_nonzero $? "a HOME that does not exist is refused under GNU realpath too"
assert_absent "$TMPDIR/no-home" "  -> before anything creates it"

# The root is fixed when the lib is sourced: a HOME that only resolves afterwards, through a
# symlink, left it spelled uncanonically.
create_queue_under_home "$TMPDIR/late-home" "" "ln -s '$TMPDIR/fresh-home' '$TMPDIR/late-home'" >/dev/null
assert_nonzero $? "a HOME resolved only after the lib was sourced is refused"
assert_absent "$TMPDIR/fresh-home/.chopi/patch-queue" "  -> before anything creates the queue"
rm "$TMPDIR/late-home"

# GNU realpath also keeps a path's case as given, where macOS's fixes it to the case on disk: a HOME
# spelled in another case leaves the root spelled so too, which Seatbelt does not match.
case_home="$(upper_case_name "$TMPDIR/fresh-home")"
if [ "$case_home" -ef "$TMPDIR/fresh-home" ]; then
    mkdir -p "$TMPDIR/case-keeping-bin"
    cat >"$TMPDIR/case-keeping-bin/realpath" <<'EOF'
#!/bin/sh
# GNU realpath, on a path with no symlinks on its way: the path as given, in its case.
[ -e "$1" ] && printf '%s\n' "$1"
EOF
    chmod +x "$TMPDIR/case-keeping-bin/realpath"
    out="$(create_queue_under_home "$case_home" "$TMPDIR/case-keeping-bin" :)"
    assert_nonzero $? "a HOME spelled in another case on disk is refused"
    assert_contains "$out" "HOME '$case_home'" "  -> naming it"
    assert_absent "$TMPDIR/fresh-home/.chopi/patch-queue" "  -> before anything creates the queue"
else
    echo "case-sensitive volume -- skipping the HOME case-on-disk test"
fi

mkdir -p "$TMPDIR/notes"
CHOPI_SAFE_WRITE_TARGETS=("$guidelines" "$TMPDIR/notes" "$work/docs" "$work/CLAUDE.md")
validate_write_targets "$work" chopi
queue="$(create_patch_queue "$work")"
guidelines_slot="$queue/$(path_id "$guidelines")"
notes_slot="$queue/$(path_id "$TMPDIR/notes")"
assert_eq "$queue" "$CHOPI_PATCH_QUEUE_ROOT/$id" "the queue lives under the workspace's own id"
assert_present "$guidelines_slot" "  -> with a slot per target, named by a digest of its path"
assert_present "$notes_slot"      "  -> every configured target"
assert_absent "$queue/$(path_id "$TMPDIR/invented")" "  -> and nothing for a target that isn't configured"
assert_eq "$(slot_target "$guidelines_slot")" "$guidelines" \
    "  -> each recording the path it patches, which its digest name can't say"
assert_eq "$(queue_workspace "$queue")" "$work" "  -> and the queue recording its workspace"

# Creating twice is normal: the queue persists across runs and must survive a reused one.
assert_eq "$(create_patch_queue "$work")" "$queue" "creating an existing queue succeeds, at the same path"
ln -s "$work" "$TMPDIR/work-link"
assert_eq "$(create_patch_queue "$TMPDIR/work-link")" "$queue" \
    "  -> including one reached through a symlink, which is the same workspace"

# A record that disagrees with the name of the directory it sits in is not to be believed: a slot
# is writable by the sandboxed command, so the digest is what ties a record to its directory.
printf '%s\0' "$TMPDIR/notes" > "$guidelines_slot/TARGET"
assert_eq "$(slot_target "$guidelines_slot")" "" "a record naming some other path reads as nothing"
# Nor is it repaired, so it remains untrusted
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1                   "a slot whose record names some other path stops the launch"
assert_contains "$out" "$guidelines_slot" "  -> naming the slot, which is what there is to settle"
assert_eq "$(cat "$guidelines_slot/TARGET")" "$TMPDIR/notes" "  -> the record left as it is, not repaired"
# Missing record is also rejected
rm -f "$guidelines_slot/TARGET"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1                   "a slot whose record is gone stops the launch"
assert_contains "$out" "$guidelines_slot" "  -> naming the slot, which is what there is to delete"
# After removing the slot altogether, it can be recreated
rm -rf "$guidelines_slot"
create_patch_queue "$work" >/dev/null; st=$?
assert_zero "$st" "a slot that isn't there at all is created, with its record"
assert_eq "$(slot_target "$guidelines_slot")" "$guidelines" "  -> naming the target it patches"

# A slot which is a symlink is not chopi's doing. Left alone, the profile grants write to
# whatever path is pointed at.
victim_dir="$TMPDIR/victim-dir"
mkdir -p "$victim_dir"
printf '%s\0' "$guidelines" > "$victim_dir/TARGET"
rm -rf "$guidelines_slot"
ln -s "$victim_dir" "$guidelines_slot"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1                   "a slot that is a symlink stops the launch, record and all"
assert_contains "$out" "$guidelines_slot" "  -> naming the slot, which is what there is to delete"

# Restore normal slot for following tests
rm -f "$guidelines_slot"
create_patch_queue "$work" >/dev/null

# The queue's own WORKSPACE record is similarly validated.
printf '%s\0' "$TMPDIR/notes" > "$queue/WORKSPACE"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1         "a queue whose record names some other path stops the launch"
assert_contains "$out" "$queue" "  -> naming the queue"

: > "$queue/WORKSPACE"
create_patch_queue "$work" >/dev/null 2>&1; st=$?
assert_eq "$st" 1 "  -> and so does one that reads back as nothing at all"

rm -f "$queue/WORKSPACE"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1         "a queue whose record is gone stops the launch too"
assert_contains "$out" "$queue" "  -> naming the queue"

rm -rf "$queue"
create_patch_queue "$work" >/dev/null; st=$?
assert_zero "$st" "a queue that isn't there at all is created, with its record"
assert_eq "$(queue_workspace "$queue")" "$work" "  -> naming this workspace"

# Neither record is written through a symlink: the contents would land on whatever it points to,
# outside the queue and unsandboxed.
victim="$TMPDIR/victim"
rm -f "$queue/WORKSPACE"
ln -s "$victim" "$queue/WORKSPACE"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1                     "a record that is a symlink stops the launch"
assert_absent   "$victim"                   "  -> with nothing written where it pointed"
assert_contains "$out" "not a regular file" "  -> named for what it is, not read as corrupted"
rm -f "$queue/WORKSPACE"

mkdir "$queue/WORKSPACE"
create_patch_queue "$work" >/dev/null 2>&1; st=$?
assert_eq "$st" 1 "  -> as does one that is a directory"

# Restore to normal for following tests
rm -rf "$queue"
create_patch_queue "$work" >/dev/null

# Reject unexpected symlinks in the queue root as well
elsewhere="$TMPDIR/elsewhere-queue"
mkdir -p "$elsewhere"
linked_queue="$elsewhere/$(path_id "$work")"
mv "$CHOPI_PATCH_QUEUE_ROOT" "$TMPDIR/real-root"
ln -s "$elsewhere" "$CHOPI_PATCH_QUEUE_ROOT"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1                          "a patch queue root that is a symlink stops the launch"
assert_contains "$out" "$CHOPI_PATCH_QUEUE_ROOT" "  -> naming it"
assert_absent   "$linked_queue"                  "  -> with no queue made through it"
rm -f "$CHOPI_PATCH_QUEUE_ROOT"
mv "$TMPDIR/real-root" "$CHOPI_PATCH_QUEUE_ROOT"

# And also in its parent dir ~/.chopi
mv "$HOME/.chopi" "$TMPDIR/real-chopi"
ln -s "$TMPDIR/real-chopi" "$HOME/.chopi"
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq       "$st" 1               "  -> as does one at the dir above it, which chopi makes too"
assert_contains "$out" "$HOME/.chopi" "  -> naming the node that is the link, not just the root"
rm -f "$HOME/.chopi"
mv "$TMPDIR/real-chopi" "$HOME/.chopi"

# A case-insensitive volume (macOS's default) finds the queue's dirs in any case, but Seatbelt
# matches the case on disk, so the queue's rules, which name them as chopi spells them -- the queue
# and its slots by hex digests in lower case -- miss where they are spelled otherwise.
if [ "$(upper_case_name "$HOME/.chopi")" -ef "$HOME/.chopi" ]; then
    for node in "$CHOPI_PATCH_QUEUE_ROOT" "$HOME/.chopi" "$queue" "$guidelines_slot"; do
        upper="$(upper_case_name "$node")"
        rename_case "$node" "$upper"
        out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
        assert_eq       "$st" 1         "a patch queue dir spelled '${upper##*/}' on disk stops the launch"
        assert_contains "$out" "$upper" "  -> naming it as spelled on disk"
        case "$node" in
            "$CHOPI_PATCH_QUEUE_ROOT" | "$HOME/.chopi")
                ensure_queue_root >/dev/null 2>&1; st=$?
                assert_eq "$st" 1 "  -> as it does a session without a queue of its own"
                ;;
        esac
        rename_case "$upper" "$node"
    done
else
    echo "case-sensitive volume -- skipping the queue's case-on-disk tests"
fi


# ---------------------------------------------------------------------------
echo "clear_retired_slots"
# ---------------------------------------------------------------------------
CHOPI_SAFE_WRITE_TARGETS=("$guidelines")
validate_write_targets "$work" chopi
create_patch_queue "$work" >/dev/null; st=$?
assert_zero "$st"                 "a target dropped from the config takes its empty slot with it"
assert_absent  "$notes_slot"      "  -> the slot gone"
assert_present "$guidelines_slot" "  -> and the configured one left alone"

CHOPI_SAFE_WRITE_TARGETS=("$guidelines" "$TMPDIR/notes")
validate_write_targets "$work" chopi
create_patch_queue "$work" >/dev/null
printf 'x\n' > "$notes_slot/stranded.patch"
# Drop a safe target
CHOPI_SAFE_WRITE_TARGETS=("$guidelines")
validate_write_targets "$work" chopi
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq "$st" 1 "a slot still holding patches of dropped targets stops the launch rather than losing them"
assert_present "$notes_slot/stranded.patch" "  -> the patch left where it is"
assert_contains "$out" "$notes_slot"   "  -> the slot named, which is what there is to delete"
assert_contains "$out" "$TMPDIR/notes" "  -> and the target it was proposed for, which is what there is to restore"
# Restore it along with a couple more
CHOPI_SAFE_WRITE_TARGETS=("$guidelines" "$TMPDIR/notes" "$work/docs" "$work/CLAUDE.md")
validate_write_targets "$work" chopi
queue="$(create_patch_queue "$work")"; st=$?
assert_zero "$st" "putting the target back in the config lets the launch through"
assert_present "$notes_slot/stranded.patch" "  -> with what was queued for it still there"
rm -f "$notes_slot/stranded.patch"

# Robust against a patch with a newline in its name
printf 'x\n' > "$notes_slot/two"$'\n'"lines.patch"
CHOPI_SAFE_WRITE_TARGETS=("$guidelines" "$work/docs" "$work/CLAUDE.md")
validate_write_targets "$work" chopi
out="$(create_patch_queue "$work" 2>&1 >/dev/null)"; st=$?
assert_eq "$st" 1 "a slot holding only a patch whose name holds a newline strands it too"
assert_present "$notes_slot/two"$'\n'"lines.patch" "  -> the patch left where it is"
assert_contains "$out" "1 patch(es)" "  -> and counted in what the message reports"
rm -rf "$notes_slot"

# Restore to normal for following tests
CHOPI_SAFE_WRITE_TARGETS=("$guidelines" "$TMPDIR/notes" "$work/docs" "$work/CLAUDE.md")
validate_write_targets "$work" chopi
queue="$(create_patch_queue "$work")"


# ---------------------------------------------------------------------------
echo "queue_slots"
# ---------------------------------------------------------------------------
slots=()
queue_slots slots "$queue"
assert_eq "${#slots[@]}" "${#CHOPI_WRITE_TARGET_PATHS[@]}" "a slot per target"
assert_eq "${slots[0]}" "$guidelines_slot" "  -> in the targets' order"
assert_eq "${slots[1]}" "$notes_slot" "  -> throughout"
assert_eq "$(CHOPI_WRITE_TARGET_PATHS=(); queue_slots slots "$queue"; echo "${#slots[@]}")" 0 \
    "no targets give no slots, not one empty one"


# ---------------------------------------------------------------------------
echo "write_patch_queue_deny_profile"
# ---------------------------------------------------------------------------
( CHOPI_WRITE_TARGET_PATHS=(); write_patch_queue_deny_profile "$TMPDIR/queue-root.sb" "" )
root_profile="$(cat "$TMPDIR/queue-root.sb")"
assert_contains "$root_profile" '(deny file-write* (subpath "'"$CHOPI_PATCH_QUEUE_ROOT"'"))' \
    "without a queue of its own, the queue root is denied write, so every queue's records hold against a broader grant"
assert_contains "$root_profile" '(deny file-write* (literal "'"$CHOPI_REAL_HOME/.chopi"'"))' \
    "  -> and the dirs above it are pinned, so no record can be carried out from under it"
assert_contains "$root_profile" '(deny file-write* (literal "'"$CHOPI_REAL_HOME"'"))' \
    "  -> HOME itself included"
assert_not_contains "$root_profile" 'allow' "  -> and nothing is granted"

# Seatbelt matches a node yet to be made by the name a write gives it, which a session could spell
# in another case: so the root is made before the session starts.
mv "$CHOPI_PATCH_QUEUE_ROOT" "$TMPDIR/real-root"
ensure_queue_root
assert_present "$CHOPI_PATCH_QUEUE_ROOT" "  -> a queue root yet to be made is made, so the deny names a dir on disk"
rmdir "$CHOPI_PATCH_QUEUE_ROOT"
mv "$TMPDIR/real-root" "$CHOPI_PATCH_QUEUE_ROOT"

deny_profile_path="$TMPDIR/queue-deny.sb"
write_patch_queue_deny_profile "$deny_profile_path" "$queue"
deny_profile="$(cat "$deny_profile_path")"
assert_contains "$deny_profile" '(deny file-write* (require-all (subpath "'"$CHOPI_PATCH_QUEUE_ROOT"'") (require-not (subpath "'"$guidelines_slot"'"))' \
    "with a queue, the root's deny spares its slots, which the grants appended earlier make writable"
assert_contains "$deny_profile" '(require-not (subpath "'"$notes_slot"'"))' "  -> every slot"
assert_not_contains "$deny_profile" '(require-not (subpath "'"$queue"'"))' \
    "  -> but not the queue itself, so a sandboxed command can't invent a slot"
assert_not_contains "$deny_profile" 'allow' \
    "nothing is granted, which would override any deny appended between the grants and this profile"
assert_contains "$deny_profile" '(deny file-write* (literal "'"$guidelines_slot"'/TARGET"))' \
    "a slot's own record is denied write, so it stays what chopi wrote"
assert_contains "$deny_profile" '(deny file-write* (literal "'"$guidelines_slot"'"))' \
    "the slot node itself is pinned, so the record can't be carried out from under its deny"

assert_contains "$deny_profile" '(deny file-write* (subpath "'"$guidelines"'"))' \
    "a directory target is denied write outright"
assert_contains "$deny_profile" '(deny file-write* (subpath "'"$work/docs"'"))' \
    "  -> including a target inside the workspace, which the workspace grant would otherwise cover"
assert_contains "$deny_profile" '(deny file-write* (literal "'"$work/CLAUDE.md"'"))' \
    "a file target is denied write as a literal"
assert_not_contains "$deny_profile" '(deny file-write* (subpath "'"$work"'"))' \
    "the workspace is never write-denied as a whole, which would deny the session itself"

# Every node above a target is pinned, preventing bypassing the Seatbelt policy by moving a parent,
# writing, and moving the parent back.
assert_contains "$deny_profile" '(deny file-write* (literal "'"$work"'"))' \
    "the nodes above an in-workspace target are pinned, the workspace's own included"
assert_contains "$deny_profile" '(deny file-write* (literal "'"$TMPDIR"'"))' "  -> all the way up"
assert_not_contains "$deny_profile" '(deny file-write* (literal "/"))' "  -> stopping short of the root"
assert_eq "$(printf '%s\n' "$deny_profile" | grep -cF '(deny file-write* (literal "'"$TMPDIR"'"))')" 1 \
    "  -> each node once, however many targets share it"

# ---------------------------------------------------------------------------
echo "write_patch_queue_grant_profile"
# ---------------------------------------------------------------------------
grant_profile_path="$TMPDIR/queue-grant.sb"
write_patch_queue_grant_profile "$grant_profile_path" "$queue"
grant_profile="$(cat "$grant_profile_path")"

assert_contains "$grant_profile" '(allow file-read* (subpath "'"$queue"'"))' \
    "the queue is granted read, so the command can find the slot of a target it wants to change"
assert_contains "$grant_profile" '(allow file-write* (subpath "'"$guidelines_slot"'"))' \
    "every slot is granted write, so the command can queue patches in it"
assert_contains "$grant_profile" '(allow file-write* (subpath "'"$notes_slot"'"))' "  -> for every target"
assert_not_contains "$grant_profile" '(allow file-write* (subpath "'"$queue"'"))' \
    "the queue itself is not writable, so a sandboxed command can't invent a slot"
assert_not_contains "$grant_profile" 'deny' "nothing is denied, which comes later"

assert_contains "$grant_profile" '(allow file-read-metadata (literal "'"$CHOPI_PATCH_QUEUE_ROOT"'"))' \
    "the queue root is granted stat"
assert_contains "$grant_profile" '(allow file-read-metadata (literal "'"$HOME/.chopi"'"))' "  -> and so is its parent dir"
assert_not_contains "$grant_profile" '(allow file-read-metadata (literal "'"$HOME"'"))' \
    "  -> No-need to grant HOME, already granted by safehouse, as resolved"
use_home "$TMPDIR/fresh-home-link"
write_patch_queue_grant_profile "$TMPDIR/linked-home.sb" "$CHOPI_PATCH_QUEUE_ROOT/$(path_id "$work")"
linked_profile="$(cat "$TMPDIR/linked-home.sb")"
assert_contains "$linked_profile" '(allow file-read-metadata (literal "'"$TMPDIR/fresh-home/.chopi"'"))' \
    "  -> where HOME is a symlink, the chain is granted as resolved"
assert_not_contains "$linked_profile" '(allow file-read-metadata (literal "'"$TMPDIR/fresh-home"'"))' \
    "  -> and still stops below HOME"
use_home "$TMPDIR/home"

assert_contains "$grant_profile" '(allow file-read* (subpath "'"$guidelines"'"))' \
    "a directory target is granted read, so a patch can be diffed against it"
assert_contains "$grant_profile" '(allow file-read* (literal "'"$work/CLAUDE.md"'"))' \
    "a file target is granted read as a literal"

assert_contains "$grant_profile" '(allow file-read* process-exec (literal "'"$CHOPI_DIR"'/.internal/chopi-queue-patch.sh"))' \
    "chopi-queue-patch.sh is granted, so the session can author and queue patches with it"
assert_contains "$grant_profile" '(allow file-read* (literal "'"$CHOPI_DIR"'/.internal/write-targets.sh"))' \
    "  -> and the lib it sources beyond those the wrapper profile grants"
assert_not_contains "$grant_profile" "$CHOPI_DIR/config" \
    "nothing of chopi's configuration is granted"


# ---------------------------------------------------------------------------
echo "collect_pending_patches"
# ---------------------------------------------------------------------------
PENDING_PATCHES=(stale)
collect_pending_patches "$queue"
assert_eq "${#PENDING_PATCHES[@]}" 0 "a fresh queue has nothing pending, clearing what a previous collect left"

printf 'x\n' > "$guidelines_slot/first.patch"
printf 'x\n' > "$guidelines_slot/second.patch"
collect_pending_patches "$queue"
assert_eq "${#PENDING_PATCHES[@]}" 2 "queued patches are collected"
assert_eq "${PENDING_PATCHES[0]-}" "$guidelines_slot/first.patch" \
    "  -> oldest first, so review order matches the order they were queued"

printf 'x\n' > "$guidelines_slot/notes.txt"
collect_pending_patches "$queue"
assert_eq "${#PENDING_PATCHES[@]}" 2 "a file that isn't a .patch is not a patch"

# Robust to newlines in the patch name (which an evil sandboxed command might introduce)
printf 'x\n' > "$guidelines_slot/two"$'\n'"lines.patch"
collect_pending_patches "$queue"
assert_eq "${#PENDING_PATCHES[@]}" 3 "a name holding a newline is a patch like any other"
assert_eq "${PENDING_PATCHES[2]-}" "$guidelines_slot/two"$'\n'"lines.patch" "  -> carried whole"


# ---------------------------------------------------------------------------
echo "paths holding a newline"
# ---------------------------------------------------------------------------
# Robust to newlines in the path of the workspace
nl_work="$TMPDIR/nl"$'\n'"work"
mkdir -p "$nl_work"
CHOPI_SAFE_WRITE_TARGETS=("$guidelines")
validate_write_targets "$nl_work" chopi
nl_queue="$(create_patch_queue "$nl_work")"
assert_eq "$(queue_workspace "$nl_queue")" "$nl_work" \
    "a workspace holding a newline records and reads back whole"


# ---------------------------------------------------------------------------
summary
