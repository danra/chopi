#!/usr/bin/env bash
#
# test/git-preflight.sh -- unit tests for the git refusal checks

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
. "$repo/.internal/util.sh"
. "$repo/test/lib.sh"

header "test/git-preflight.sh -- unit tests for the git refusal checks"

command -v git >/dev/null 2>&1 || { echo "error: git not on PATH" >&2; exit 1; }

git_preflight_sh="$repo/.internal/git-preflight.sh"

# Exported so the scripts under test leave their temporaries here too.
TMPDIR="$(mktemp -d)"; export TMPDIR
trap 'rm -rf "$TMPDIR"; require_finished' EXIT

# Isolate git from the developer's config so the fixtures are reproducible.
isolate_git_config

run_preflight_in_dir() {
    local dir="$1"; shift
    (cd "$dir" && "$git_preflight_sh" "$@" 2>&1)
}


# ---------------------------------------------------------------------------
echo "only a git worktree root is accepted; a supported repo at its root passes"
# ---------------------------------------------------------------------------
plain="$TMPDIR/plain"; mkdir -p "$plain"
assert_fail --desc "a non-git dir is refused" run_preflight_in_dir "$plain"
assert_contains "$out" "not the root of a git worktree" "  -> naming the cause"

repo_with_subdir="$TMPDIR/repo_with_subdir"; make_repo "$repo_with_subdir"
mkdir -p "$repo_with_subdir/sub/deep"
assert_fail --desc "a subdir of a worktree is refused" run_preflight_in_dir "$repo_with_subdir/sub/deep"
assert_has_line "$out" "$(realpath "$repo_with_subdir")" "  -> pointing at the enclosing worktree root"

standard_repo="$TMPDIR/standard_repo"; make_repo "$standard_repo"
gitdir="$(realpath "$standard_repo/.git")"
assert_succeed --desc "a supported repo exits zero" run_preflight_in_dir "$standard_repo"
assert_eq "$out" "" "  -> silently (nothing is printed on success)"


# ---------------------------------------------------------------------------
echo "an inherited git-location env is refused inside a repo, never followed outside"
# ---------------------------------------------------------------------------
GIT_DIR="$gitdir" \
    GIT_COMMON_DIR="$TMPDIR/bogus-common" \
    GIT_REFERENCE_BACKEND="reftable://$TMPDIR/bogus-refs" \
    assert_fail --desc "an inherited git env is refused (non-zero exit)" run_preflight_in_dir "$standard_repo"
assert_contains "$out" "GIT_DIR"               "  -> GIT_DIR is named in the error"
assert_contains "$out" "GIT_COMMON_DIR"        "  -> GIT_COMMON_DIR is named in the error"
assert_contains "$out" "GIT_REFERENCE_BACKEND" "  -> GIT_REFERENCE_BACKEND is named in the error"

# Set-but-empty is refused too: git treats an empty and an unset location var differently
GIT_DIR='' assert_fail --desc "a set-but-empty GIT_DIR is refused too" run_preflight_in_dir "$standard_repo"

# Outside of a repo the location vars are never followed: the worktree-root check scrubs
# them, so the dir is refused as non-root rather than resolved through GIT_DIR.
GIT_DIR="$gitdir" assert_fail --desc "GIT_DIR pointing at a repo from a non-git dir is still refused" \
    run_preflight_in_dir "$plain"
assert_contains "$out" "not the root of a git worktree" "  -> as non-root (GIT_DIR is not followed)"


# ---------------------------------------------------------------------------
echo "repo-file location overrides are refused, not silently skipped"
# ---------------------------------------------------------------------------

# Refuse on main worktree steered by core.worktree config
steer_target="$TMPDIR/steer-target"; mkdir -p "$steer_target"
repo_steered="$TMPDIR/repo_steered"; make_repo "$repo_steered"
steered_wt="$TMPDIR/steered_wt"
git -C "$repo_steered" worktree add -q -b steered_wt "$steered_wt"
git -C "$repo_steered" config core.worktree "$steer_target"
assert_fail --desc "a core.worktree-steered main worktree is refused (non-zero exit)" \
    run_preflight_in_dir "$repo_steered"
outp="$(in_dir "$repo_steered" "$git_preflight_sh" 2>/dev/null)" || true
assert_eq "$outp" "" "  -> and the error goes to stderr, not stdout"

# Linked worktrees are unaffected by the main config's core.worktree entry
got_core_worktree="$(git -C "$steered_wt" config --get core.worktree)"
assert_eq "$got_core_worktree" "$steer_target" "fixture sanity: the steering value IS visible from the linked worktree"
assert_succeed \
    --desc "the steered repo's linked worktree still passes (git ignores the shared core.worktree there)" \
    run_preflight_in_dir "$steered_wt"

repo_bare="$TMPDIR/repo_bare"; make_repo "$repo_bare"
git -C "$repo_bare" config core.bare true
assert_fail --desc "core.bare=true with a worktree is refused" run_preflight_in_dir "$repo_bare"

# With extensions.worktreeConfig, the same steering can hide per-worktree in
# config.worktree
repo_worktree_config="$TMPDIR/repoWC"; make_repo "$repo_worktree_config"
git -C "$repo_worktree_config" config extensions.worktreeConfig true
worktree_with_config="$TMPDIR/worktree_with_config"
git -C "$repo_worktree_config" worktree add -q -b wclink "$worktree_with_config"
git -C "$worktree_with_config" config --worktree core.worktree "$steer_target"
assert_fail --desc "a config.worktree-steered linked worktree is refused" \
    run_preflight_in_dir "$worktree_with_config"
assert_succeed --desc "  -> while the repo's untouched main worktree still passes" \
    run_preflight_in_dir "$repo_worktree_config"

# A .git entry git can't make sense of is refused, whatever the corruption:
# a garbage .git file, a stray non-repo .git dir, a dangling .git symlink.
stray_gitfile="$TMPDIR/stray_gitfile"; mkdir -p "$stray_gitfile"
printf 'not a gitfile\n' > "$stray_gitfile/.git"
assert_fail --desc "a garbage .git file is refused" run_preflight_in_dir "$stray_gitfile"
assert_contains "$out" ".git entry" "  -> naming the .git entry"

stray="$repo_with_subdir/stray"
mkdir -p "$stray/.git"
assert_fail --desc "a stray non-repo .git dir inside a larger repo is refused (not a silent subdir skip)" \
    run_preflight_in_dir "$stray"
rm -rf "$stray"

stray_gitfile_symlink="$TMPDIR/stray_gitfile_symlink"; mkdir -p "$stray_gitfile_symlink"
ln -s "$TMPDIR/nonexistent-gitdir" "$stray_gitfile_symlink/.git"
assert_fail --desc "a dangling .git symlink is refused" run_preflight_in_dir "$stray_gitfile_symlink"


# ---------------------------------------------------------------------------
echo "a non-empty objects/info/alternates is refused; an empty one passes"
# ---------------------------------------------------------------------------
repo_with_alternates="$TMPDIR/repo_with_alternates"; make_repo "$repo_with_alternates"
alternates="$repo_with_alternates/.git/objects/info/alternates"
: > "$alternates"
assert_succeed --desc "an EMPTY alternates file is not refused" run_preflight_in_dir "$repo_with_alternates"
printf '%s\n' "$TMPDIR/external-store/objects" > "$alternates"
assert_fail --desc "a non-empty alternates file is refused" run_preflight_in_dir "$repo_with_alternates"
assert_contains "$out" "alternates" "  -> naming the alternates file"


# ---------------------------------------------------------------------------
echo "a repo with relocated ref storage (extensions.refStorage URI payload) is refused"
# ---------------------------------------------------------------------------
repo_relocated_refs="$TMPDIR/repo_relocated_refs"; make_repo "$repo_relocated_refs" --ref-format reftable
git -C "$repo_relocated_refs" config extensions.refstorage "reftable://$TMPDIR/elsewhere-refs"
assert_fail run_preflight_in_dir "$repo_relocated_refs"
if git -C "$repo_relocated_refs" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ok "a refStorage reftable with URI payload is refused"
else
    # This git predates the payload syntax and cannot open the repo: discovery fails
    # while the .git entry exists, so the steered-root guard refuses (fail closed).
    ok "a refStorage URI payload on a git predating it is refused via the unresolvable .git"
fi

# A plain reftable is supported
repo_reftable="$TMPDIR/repo_reftable"; make_repo "$repo_reftable" --ref-format reftable
assert_succeed --desc "a plain extensions.refStorage reftable format value is not refused" \
    run_preflight_in_dir "$repo_reftable"


# ---------------------------------------------------------------------------
echo "submodules: the location-override sweeps cover the submodule gitdirs"
# ---------------------------------------------------------------------------
submod="$TMPDIR/submod"; make_repo "$submod"
repo_with_submod="$TMPDIR/repo_with_submod"; make_repo "$repo_with_submod"
env "${allow_git_file_protocol[@]}" git -C "$repo_with_submod" submodule add -q "$submod" thesub 2>/dev/null
git -C "$repo_with_submod" commit -q -m 'add submodule'
submod_gitdir="$(realpath "$(git -C "$repo_with_submod/thesub" rev-parse --absolute-git-dir)")"

sub_alternates="$submod_gitdir/objects/info/alternates"
printf '%s\n' "$TMPDIR/external-store/objects" > "$sub_alternates"
assert_fail --desc "a submodule-gitdir alternates file is refused" run_preflight_in_dir "$repo_with_submod"
assert_contains "$out" "$submod_gitdir" "  -> naming the submodule's alternates file"
rm -f "$sub_alternates"

git config --file "$submod_gitdir/config" core.repositoryformatversion 1
git config --file "$submod_gitdir/config" extensions.refstorage "reftable://$TMPDIR/elsewhere-sub-refs"
assert_fail run_preflight_in_dir "$repo_with_submod"
if git -C "$repo_with_submod/thesub" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ok "a submodule-gitdir refStorage URI payload is refused"
else
    ok "a submodule refStorage URI payload on a git predating it is refused via enumeration"
fi
git config --file "$submod_gitdir/config" --unset extensions.refstorage
git config --file "$submod_gitdir/config" core.repositoryformatversion 0
assert_succeed --desc "with the fixtures reverted, the submodule repo passes again" \
    run_preflight_in_dir "$repo_with_submod"


# ---------------------------------------------------------------------------
echo "a submodule gitdir embedded in its worktree (unabsorbed) is refused"
# ---------------------------------------------------------------------------
embedded_src="$TMPDIR/embedded_src"; make_repo "$embedded_src"
repo_embedded_sub="$TMPDIR/repo_embedded_sub"; make_repo "$repo_embedded_sub"
env "${allow_git_file_protocol[@]}" git -C "$repo_embedded_sub" submodule add -q "$embedded_src" thesub 2>/dev/null
git -C "$repo_embedded_sub" commit -q -m 'add submodule'
# De-absorb the gitdir back into the worktree: the old-style layout absorbgitdirs migrates.
embedded_gitdir="$(realpath "$(git -C "$repo_embedded_sub/thesub" rev-parse --absolute-git-dir)")"
rm "$repo_embedded_sub/thesub/.git"
mv "$embedded_gitdir" "$repo_embedded_sub/thesub/.git"
git config --file "$repo_embedded_sub/thesub/.git/config" --unset core.worktree
assert_fail --desc "an embedded submodule gitdir is refused" run_preflight_in_dir "$repo_embedded_sub"
assert_contains "$out" "embeds its git dir" "  -> naming the cause"
assert_contains "$out" "absorbgitdirs" "  -> and the way out"


# ---------------------------------------------------------------------------
echo "the DIR argument selects the checked worktree (as --worktree runs use)"
# ---------------------------------------------------------------------------
assert_fail --desc "an unsupported repo passed as DIR is refused (the check runs there, not in the cwd)" \
    run_preflight_in_dir "$plain" "$repo_with_alternates"
assert_succeed --desc "a supported repo passed as DIR exits zero (whatever the cwd)" \
    run_preflight_in_dir "$repo_with_alternates" "$standard_repo"


# ---------------------------------------------------------------------------
echo "an in-progress rebase or cherry-pick/revert sequence is refused up front (non-interactive)"
# ---------------------------------------------------------------------------
repo_rebasing="$TMPDIR/repo_rebasing"; make_repo "$repo_rebasing"
stop_a_rebase_in "$repo_rebasing"
assert_eq "$(in_progress "$repo_rebasing")" "rebase" "fixture: a rebase is in progress"
assert_fail --desc "an in-progress rebase is refused" run_preflight_in_dir "$repo_rebasing"
assert_contains "$out" "a git rebase is already in progress" "  -> naming the operation"
git -C "$repo_rebasing" rebase --abort >/dev/null 2>&1
assert_succeed --desc "  -> and once it's aborted, the repo passes again" run_preflight_in_dir "$repo_rebasing"

repo_sequencing="$TMPDIR/repo_sequencing"; make_repo "$repo_sequencing"
stop_a_cherry_pick_in "$repo_sequencing"
assert_eq "$(in_progress "$repo_sequencing")" "sequencer" "fixture: a cherry-pick sequence is in progress"
assert_fail --desc "an in-progress cherry-pick sequence is refused" run_preflight_in_dir "$repo_sequencing"
assert_contains "$out" "a git cherry-pick/revert sequence is already in progress" "  -> naming the operation"

repo_reverting="$TMPDIR/repo_reverting"; make_repo "$repo_reverting"
stop_a_revert_in "$repo_reverting"
assert_eq "$(in_progress "$repo_reverting")" "sequencer" "fixture: a revert sequence is in progress"
assert_fail --desc "an in-progress revert sequence is refused" run_preflight_in_dir "$repo_reverting"
assert_contains "$out" "a git cherry-pick/revert sequence is already in progress" "  -> naming the operation"

stop_a_rebase_in "$repo_with_submod/thesub"
assert_eq "$(in_progress "$repo_with_submod/thesub")" "rebase" "fixture: a rebase is in progress in the submodule"
assert_fail --desc "an in-progress rebase inside a submodule is refused" run_preflight_in_dir "$repo_with_submod"
git -C "$repo_with_submod/thesub" rebase --abort >/dev/null 2>&1
assert_succeed --desc "  -> and with it aborted, the submodule repo passes again" \
    run_preflight_in_dir "$repo_with_submod"


# ---------------------------------------------------------------------------
echo "interactively, the in-progress refusal becomes a [y/N] prompt"
# ---------------------------------------------------------------------------

# Run the preflight in DIR under a pty (so it sees a terminal and prompts), typing ANSWER
# at any prompt; the answer repeats forever so the pty never runs dry mid-ask. The
# preflight's exit status comes back as a "pty-status=N" line in the output: the
# pipeline's own status is useless (`yes` dies of SIGPIPE under pipefail).
preflight_under_pty() {
    arity 2
    local dir="$1" answer="$2"
    # shellcheck disable=SC2016  # $1/$2/$? are for the inner sh, not this shell
    { yes "$answer" 2>/dev/null || true; } \
        | { script -q /dev/null sh -c 'cd "$1" && "$2"; echo "pty-status=$?"' pty "$dir" "$git_preflight_sh" 2>&1 || true; } \
        | tr -d '\r'
}

repo_prompting="$TMPDIR/repo_prompting"; make_repo "$repo_prompting"
stop_a_rebase_in "$repo_prompting"

out="$(preflight_under_pty "$repo_prompting" y)"
assert_contains "$out" "a git rebase is already in progress" "an interactive run states the situation"
assert_contains "$out" "[y/N]" "  -> and asks instead of refusing outright"
assert_contains "$out" "pty-status=0" "  -> answering y lets the run proceed"

out="$(preflight_under_pty "$repo_prompting" n)"
assert_contains "$out" "pty-status=1" "answering n refuses"
assert_contains "$out" "error: refusing to run" "  -> saying so"
assert_eq "$(printf '%s\n' "$out" | grep -c 'chopi aborts an in-progress')" 1 \
    "  -> without repeating the rationale the prompt already gave"

out="$(preflight_under_pty "$repo_prompting" '')"
assert_contains "$out" "pty-status=1" "a bare return takes the default and refuses"

out="$(preflight_under_pty "$standard_repo" y)"
assert_contains "$out" "pty-status=0" "a repo with nothing in progress never prompts"
assert_not_contains "$out" "[y/N]" "  -> no prompt appears"


# ---------------------------------------------------------------------------
summary
