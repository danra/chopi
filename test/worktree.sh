#!/usr/bin/env bash
#
# test/worktree.sh -- unit tests for the --worktree setup helper

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
. "$repo/.internal/util.sh"
. "$repo/test/lib.sh"

header "test/worktree.sh -- unit tests for the --worktree setup helper"

command -v git >/dev/null 2>&1 || { echo "error: git not on PATH" >&2; exit 1; }

worktree_sh="$repo/.internal/worktree.sh"
default_sandbox_cfg="$repo/config/templates/sandbox.template.sh"

# Exported so the scripts under test leave their temporaries here too.
TMPDIR="$(mktemp -d)"; export TMPDIR
trap 'rm -rf "$TMPDIR"; require_finished' EXIT

# Outputs worktree path after running
run_worktree_in_dir() {
    local dir="$1"; shift
    (cd "$dir" && "$worktree_sh" "$@" 2>/dev/null | tr -d '\0')
}

# Redirect the run's stderr to stdout, discarding its own stdout
run_worktree_in_dir_err() {
    local dir="$1"; shift
    (cd "$dir" && { "$worktree_sh" "$@" >/dev/null; } 2>&1)
}


# ---------------------------------------------------------------------------
echo "NAME validation and the worktree-root requirement"
# ---------------------------------------------------------------------------
repoA="$TMPDIR/repoA"; make_repo "$repoA"

assert_fail --desc "missing NAME is rejected" run_worktree_in_dir_err "$repoA"
assert_contains "$out" "error:" "  -> with an error"

assert_fail --desc "leading-dash NAME is rejected" run_worktree_in_dir_err "$repoA" -x
assert_contains "$out" "must not start with '-'" "  -> saying why"

assert_fail run_worktree_in_dir_err "$repoA" ../escape
assert_contains "$out" "must not contain '..'" "'..'-escaping NAME is rejected"

assert_fail run_worktree_in_dir_err "$repoA" /abs
assert_contains "$out" "must be relative" "absolute NAME is rejected"

assert_fail --desc "'.' NAME is rejected" run_worktree_in_dir_err "$repoA" .
assert_contains "$out" "non-empty NAME" "  -> as effectively empty"

assert_fail run_worktree_in_dir_err "$repoA" ./
assert_contains "$out" "non-empty NAME" "'./' NAME is rejected as effectively empty"

plain="$TMPDIR/plain"; mkdir -p "$plain"
assert_fail --desc "running outside a git repo is rejected" run_worktree_in_dir_err "$plain" foo
assert_contains "$out" "root of a git worktree" "  -> saying why"


# ---------------------------------------------------------------------------
echo "create, reuse, and the stdout contract"
# ---------------------------------------------------------------------------
repoB="$TMPDIR/repoB"; make_repo "$repoB"
root="$(realpath "$repoB")"
feat_wt="$root/.worktrees/feat"

assert_succeed --desc "create exits zero" run_worktree_in_dir "$repoB" feat
assert_eq "$out" "$feat_wt"                       "stdout is the worktree path (NUL-terminated)"
assert_present "$feat_wt" "the worktree dir is created"
assert_eq "$(git -C "$feat_wt" rev-parse --abbrev-ref HEAD)" "feat" \
    "the worktree is checked out on the new branch 'feat'"

assert_succeed --desc "reuse exits zero" run_worktree_in_dir "$repoB" feat
assert_eq "$out" "$feat_wt" "re-running the same NAME reuses it (same worktree path)"


# ---------------------------------------------------------------------------
echo "a manually-deleted worktree (stale registration) is recreated"
# ---------------------------------------------------------------------------
gone_wt="$root/.worktrees/gone"
run_worktree_in_dir "$repoB" gone >/dev/null
rm -rf "$gone_wt"
assert_succeed --desc "re-run after 'rm -rf' of the worktree dir exits zero" run_worktree_in_dir_err "$repoB" gone
assert_contains "$out" "stale registration" "  -> reporting the stale-registration removal"
assert_present "$gone_wt" "  -> and the worktree dir is recreated"
assert_eq "$(git -C "$gone_wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" "gone" \
    "  -> checked out on the pre-existing branch 'gone'"


# ---------------------------------------------------------------------------
echo "a nested NAME (subdir under .worktrees/) is supported"
# ---------------------------------------------------------------------------
deep_wt="$root/.worktrees/nested/deep"
assert_succeed --desc "nested-NAME create exits zero" run_worktree_in_dir "$repoB" nested/deep
assert_eq "$out" "$deep_wt" "stdout is the nested worktree path"
assert_present "$deep_wt" "the nested worktree dir is created"
assert_eq "$(git -C "$deep_wt" rev-parse --abbrev-ref HEAD)" "nested/deep" \
    "the worktree is checked out on the new branch 'nested/deep'"


# ---------------------------------------------------------------------------
echo "a subdir invocation is refused"
# ---------------------------------------------------------------------------
mkdir -p "$repoB/sub/deep"
assert_fail --desc "running from a subdir of a worktree is refused" \
    run_worktree_in_dir_err "$repoB/sub/deep" fromsub
assert_contains "$out" "root of a git worktree" "  -> naming the worktree-root requirement"
assert_absent "$root/.worktrees/fromsub" "  -> and no worktree is created"


# ---------------------------------------------------------------------------
echo "existing branches are honored"
# ---------------------------------------------------------------------------
git -C "$repoB" branch preexisting >/dev/null 2>&1
assert_succeed --desc "existing-branch create exits zero" run_worktree_in_dir "$repoB" preexisting
assert_eq "$(git -C "$repoB/.worktrees/preexisting" rev-parse --abbrev-ref HEAD)" "preexisting" \
    "an existing branch NAME is checked out into the worktree"


# ---------------------------------------------------------------------------
echo "from a submodule, the worktree lands under the SUBMODULE root"
# ---------------------------------------------------------------------------
submod_src="$TMPDIR/submod_src"; make_repo "$submod_src"
super="$TMPDIR/super"; make_repo "$super"
env "${allow_git_file_protocol[@]}" git -C "$super" submodule add -q "$submod_src" thesub 2>/dev/null
git -C "$super" commit -q -m 'add submodule'
submod_root="$(realpath "$super/thesub")"

assert_succeed --desc "create from a submodule root exits zero" run_worktree_in_dir "$super/thesub" subfeat
assert_eq "$out" "$submod_root/.worktrees/subfeat" "the worktree lands under the submodule root (not the module gitdir)"
assert_absent "$super/.git/modules/thesub/.worktrees" "nothing is created inside the superproject's .git/modules/"
assert_eq "$(git -C "$super/thesub/.worktrees/subfeat" rev-parse --abbrev-ref HEAD 2>/dev/null)" "subfeat" \
    "the worktree is checked out on the new branch 'subfeat'"


# ---------------------------------------------------------------------------
echo "from a --separate-git-dir repo, the worktree lands under its root"
# ---------------------------------------------------------------------------
sgd_root="$TMPDIR/sgd-root"; sgd_git="$TMPDIR/sgd-git"
make_repo "$sgd_root" --separate-git-dir "$sgd_git"
sgd_root_real="$(realpath "$sgd_root")"

assert_succeed --desc "create from a separate-git-dir root exits zero" run_worktree_in_dir "$sgd_root" sgdfeat
assert_eq "$out" "$sgd_root_real/.worktrees/sgdfeat" "the worktree lands under the repo root (not the detached gitdir)"
assert_absent "$sgd_git/.worktrees" "nothing is created inside the detached gitdir"


# ---------------------------------------------------------------------------
echo "an unresolvable main worktree is refused (nowhere to put .worktrees/)"
# ---------------------------------------------------------------------------
sgdlinked="$TMPDIR/sgdlinked"
git -C "$sgd_root" worktree add -q -b sgdlinked "$sgdlinked" >/dev/null 2>&1
assert_fail --desc "a linked worktree of a separate-git-dir repo is refused" \
    run_worktree_in_dir_err "$sgdlinked" orphan
assert_contains "$out" "cannot resolve the repo's main worktree" "  -> naming the unresolvable main worktree"
assert_absent "$sgdlinked/.worktrees" "  -> and nothing is created in the linked worktree"
assert_absent "$sgd_git/.worktrees"   "  -> nor in the gitdir"

bare_gd="$TMPDIR/bare.git"
git clone -q --bare "$repoA" "$bare_gd"
barelinked="$TMPDIR/barelinked"
git -C "$bare_gd" worktree add -q -b barelinked "$barelinked" >/dev/null 2>&1
assert_fail --desc "a bare repo's linked worktree is refused" run_worktree_in_dir_err "$barelinked" orphan
assert_contains "$out" "cannot resolve the repo's main worktree" "  -> naming the unresolvable main worktree"
assert_absent "$bare_gd/.worktrees" "  -> and nothing is created inside the bare gitdir"


# ---------------------------------------------------------------------------
echo "a pre-existing non-worktree directory is refused"
# ---------------------------------------------------------------------------
mkdir -p "$repoB/.worktrees/bogus"; : > "$repoB/.worktrees/bogus/afile"
assert_fail --desc "refuses a pre-existing dir that isn't a worktree" run_worktree_in_dir_err "$repoB" bogus
assert_contains "$out" "not a worktree of this repo" "  -> saying why"


# ---------------------------------------------------------------------------
echo "a foreign standalone repo planted at .worktrees/NAME is refused"
# ---------------------------------------------------------------------------
git init -q "$repoB/.worktrees/foreign"
assert_fail --desc "refuses a foreign standalone repo planted at .worktrees/NAME" \
    run_worktree_in_dir_err "$repoB" foreign
assert_contains "$out" "not a worktree of this repo" "  -> saying why"


# ---------------------------------------------------------------------------
echo "an inherited git-location env is refused, naming the offenders"
# ---------------------------------------------------------------------------
gitdir="$(realpath "$repoB/.git")"
GIT_DIR="$gitdir" \
    GIT_COMMON_DIR="$TMPDIR/bogus-common" \
    GIT_REFERENCE_BACKEND="reftable://$TMPDIR/bogus-refs" \
    assert_fail --desc "a hostile inherited git env is refused (non-zero exit)" \
        run_worktree_in_dir_err "$repoB" envsafe
assert_contains "$out" "GIT_DIR"               "  -> GIT_DIR is named in the error"
assert_contains "$out" "GIT_COMMON_DIR"        "  -> GIT_COMMON_DIR is named in the error"
assert_contains "$out" "GIT_REFERENCE_BACKEND" "  -> GIT_REFERENCE_BACKEND is named in the error"
assert_absent "$repoB/.worktrees/envsafe" "  -> and no worktree is created"

for v in GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE \
         GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
         GIT_REFERENCE_BACKEND; do
    assert_fail --desc "$v alone is refused" in_dir "$repoB" env "$v=$TMPDIR/bogus" "$worktree_sh" envone
    assert_contains "$out" "$v" "  -> and named in the error"
done

# Set-but-EMPTY is refused too: git treats an empty and an unset location var differently
GIT_DIR='' assert_fail --desc "a set-but-empty GIT_DIR is refused too" run_worktree_in_dir_err "$repoB" envempty


# ---------------------------------------------------------------------------
echo "a repo with relocated ref storage (extensions.refStorage URI payload) is refused"
# ---------------------------------------------------------------------------
repo_relocated_refs="$TMPDIR/repo_relocated_refs"; make_repo "$repo_relocated_refs" --ref-format reftable
git -C "$repo_relocated_refs" config extensions.refstorage "reftable://$TMPDIR/elsewhere-refs"
assert_fail run_worktree_in_dir_err "$repo_relocated_refs" rs
if git -C "$repo_relocated_refs" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ok "a refStorage reftable with URI payload is refused"
else
    # This git predates the payload syntax and cannot open the repo: discovery fails
    # while the .git entry exists, so the steered-root guard refuses (fail closed).
    ok "a refStorage URI payload on a git predating it is refused via the unresolvable .git"
fi
assert_absent "$repo_relocated_refs/.worktrees/rs" "  -> and no worktree is created"

# A plain reftable is supported
repo_reftable="$TMPDIR/repo_reftable"; make_repo "$repo_reftable" --ref-format reftable
assert_succeed --desc "a plain extensions.refStorage reftable format value is not refused" \
    run_worktree_in_dir "$repo_reftable" plainfmt


# ---------------------------------------------------------------------------
echo "a repo reading objects through an alternates file is refused (no worktree created)"
# ---------------------------------------------------------------------------
repo_with_alternates="$TMPDIR/repoAW"; make_repo "$repo_with_alternates"
alternates="$repo_with_alternates/.git/objects/info/alternates"
: > "$alternates"
assert_succeed --desc "an EMPTY alternates file is not refused" run_worktree_in_dir "$repo_with_alternates" altok
assert_present "$repo_with_alternates/.worktrees/altok" "  -> and the worktree is created"
printf '%s\n' "$TMPDIR/external-store/objects" > "$alternates"
assert_fail --desc "a non-empty alternates file is refused" run_worktree_in_dir_err "$repo_with_alternates" altbad
assert_contains "$out" "alternates" "  -> naming the alternates file"
assert_absent "$repo_with_alternates/.worktrees/altbad" "  -> and no worktree is created"


# ---------------------------------------------------------------------------
echo "a .worktrees occupied by a regular file is refused"
# ---------------------------------------------------------------------------
repoC="$TMPDIR/repoC"; make_repo "$repoC"
: > "$repoC/.worktrees"   # occupy the parent path with a plain file so mkdir -p can't create it
assert_fail --desc "refuses when .worktrees is a regular file" run_worktree_in_dir_err "$repoC" feat
assert_contains "$out" "could not create worktree parent dir" "  -> saying why"


# ---------------------------------------------------------------------------
echo "a symlinked .worktrees emits the canonical (physical) worktree path"
# ---------------------------------------------------------------------------
repoD="$TMPDIR/repoD"; make_repo "$repoD"
storage="$TMPDIR/wt-storage"; mkdir -p "$storage"
ln -s "$storage" "$repoD/.worktrees"
symlinked_wt="$(realpath "$storage")/symlinked"
assert_succeed --desc "create through a symlinked .worktrees exits zero" run_worktree_in_dir "$repoD" symlinked
assert_eq "$out" "$symlinked_wt" "the emitted path is the physical location, not the symlink"

assert_succeed --desc "reuse through a symlinked .worktrees exits zero" run_worktree_in_dir "$repoD" symlinked
assert_eq "$out" "$symlinked_wt" "reuse emits the same physical path"


# ---------------------------------------------------------------------------
echo "a manually-deleted worktree is recreated through a symlinked .worktrees"
# ---------------------------------------------------------------------------
gone_symlinked="$(realpath "$storage")/gonesym"
run_worktree_in_dir "$repoD" gonesym >/dev/null
rm -rf "$gone_symlinked"
assert_succeed --desc "recreate after 'rm -rf' through a symlinked .worktrees exits zero" \
    run_worktree_in_dir_err "$repoD" gonesym
assert_contains "$out" "stale registration" "  -> reporting the stale-registration removal"
assert_present "$gone_symlinked" "  -> and the worktree dir is recreated"
assert_eq "$(git -C "$gone_symlinked" rev-parse --abbrev-ref HEAD 2>/dev/null)" "gonesym" \
    "  -> checked out on the pre-existing branch 'gonesym'"


# ---------------------------------------------------------------------------
echo "the branch upstream is pre-recorded from the repo's remotes"
# ---------------------------------------------------------------------------
nonexistent_origin="$TMPDIR/nonexistent-origin.git"
repoE="$TMPDIR/repoE"; make_repo "$repoE"
git -C "$repoE" remote add origin "$nonexistent_origin"
assert_succeed --desc "create with an origin remote exits zero" \
    run_worktree_in_dir "$repoE" --config "$default_sandbox_cfg" up
assert_eq "$(git -C "$repoE" config branch.up.remote 2>/dev/null)" "origin"        "branch.NAME.remote is pre-recorded"
assert_eq "$(git -C "$repoE" config branch.up.merge  2>/dev/null)" "refs/heads/up" "branch.NAME.merge is pre-recorded"

# A branch that already tracks something keeps its upstream.
git -C "$repoE" branch tracked
git -C "$repoE" config branch.tracked.remote elsewhere
git -C "$repoE" config branch.tracked.merge  refs/heads/other
assert_succeed run_worktree_in_dir "$repoE" --config "$default_sandbox_cfg" tracked
assert_eq "$(git -C "$repoE" config branch.tracked.remote 2>/dev/null)" "elsewhere" "a pre-existing upstream is not clobbered"

# no upstream pre-recorded when there are no remotes
assert_succeed run_worktree_in_dir "$repoB" --config "$default_sandbox_cfg" feat
assert_eq "$(git -C "$repoB" config branch.feat.remote 2>/dev/null)" "" \
    "no upstream is recorded when the repo has no remotes"

# A single remote is the only candidate, so it's recorded even when it isn't 'origin'.
repoE2="$TMPDIR/repoE2"; make_repo "$repoE2"
git -C "$repoE2" remote add fork "$TMPDIR/nonexistent-fork.git"
assert_succeed --desc "create with a single non-origin remote exits zero" \
    run_worktree_in_dir "$repoE2" --config "$default_sandbox_cfg" solo
assert_eq "$(git -C "$repoE2" config branch.solo.remote 2>/dev/null)" "fork" "the sole remote is recorded even when it isn't 'origin'"
assert_eq "$(git -C "$repoE2" config branch.solo.merge  2>/dev/null)" "refs/heads/solo" "  -> along with branch.NAME.merge"

# Among multiple remotes, 'origin' wins when present.
git -C "$repoE2" remote add origin "$nonexistent_origin"
assert_succeed --desc "create with multiple remotes including 'origin' exits zero" \
    run_worktree_in_dir "$repoE2" --config "$default_sandbox_cfg" multi
assert_eq "$(git -C "$repoE2" config branch.multi.remote 2>/dev/null)" "origin" "'origin' is picked from among multiple remotes"

# Multiple remotes and none is 'origin': the choice can't be deduced, refuse
repoE3="$TMPDIR/repoE3"; make_repo "$repoE3"
git -C "$repoE3" remote add alpha "$TMPDIR/nonexistent-alpha.git"
git -C "$repoE3" remote add beta  "$TMPDIR/nonexistent-beta.git"
assert_fail --desc "multiple remotes without 'origin' exit non-zero" \
    run_worktree_in_dir_err "$repoE3" --config "$default_sandbox_cfg" torn
assert_contains "$out" "cannot deduce"                 "  -> the error says the remote couldn't be deduced"
assert_contains "$out" "alpha beta"                    "  -> and names the candidate remotes"
assert_eq "$(git -C "$repoE3" config branch.torn.remote 2>/dev/null)" "" "  -> and no upstream is recorded"

# ...once the upstream is recorded manually as instructed, the re-run succeeds.
git -C "$repoE3" config branch.torn.remote alpha
git -C "$repoE3" config branch.torn.merge  refs/heads/torn
assert_succeed --desc "re-run after manually recording the upstream exits zero" \
    run_worktree_in_dir "$repoE3" --config "$default_sandbox_cfg" torn
assert_eq "$(git -C "$repoE3" config branch.torn.remote 2>/dev/null)" "alpha" "  -> and the manual choice is kept"


# ---------------------------------------------------------------------------
echo "a reused worktree records the upstream for the CHECKED-OUT branch"
# ---------------------------------------------------------------------------
# A pre-existing worktree may have switched branches since it was created, so the
# worktree name and the checked-out branch need not agree.
repoH="$TMPDIR/repoH"; make_repo "$repoH"
git -C "$repoH" remote add origin "$nonexistent_origin"
git -C "$repoH" worktree add -q -b sidebranch "$repoH/.worktrees/wtname" >/dev/null 2>&1
assert_succeed --desc "reuse with a differing checked-out branch exits zero" \
    run_worktree_in_dir "$repoH" --config "$default_sandbox_cfg" wtname
assert_eq "$(git -C "$repoH" config branch.sidebranch.remote 2>/dev/null)" "origin" \
    "the upstream is recorded for the checked-out branch, not the worktree name"
assert_eq "$(git -C "$repoH" config branch.sidebranch.merge 2>/dev/null)" "refs/heads/sidebranch" \
    "  -> along with branch.BRANCH.merge for the checked-out branch"
assert_eq "$(git -C "$repoH" config branch.wtname.remote 2>/dev/null)" "" \
    "  -> and nothing is recorded under the worktree name"


# ---------------------------------------------------------------------------
echo "a detached-HEAD worktree records no upstream and consults no remote state"
# ---------------------------------------------------------------------------
repoI="$TMPDIR/repoI"; make_repo "$repoI"
git -C "$repoI" remote add alpha "$TMPDIR/nonexistent-alpha.git"
git -C "$repoI" remote add beta  "$TMPDIR/nonexistent-beta.git"
git -C "$repoI" worktree add -q --detach "$repoI/.worktrees/loose" >/dev/null 2>&1
assert_succeed --desc "reuse with a detached checkout exits zero (even with undeducible remotes)" \
    run_worktree_in_dir "$repoI" --config "$default_sandbox_cfg" loose
assert_eq "$(git -C "$repoI" config branch.loose.remote 2>/dev/null)" "" \
    "  -> and no upstream is recorded under the worktree name"


# ---------------------------------------------------------------------------
echo "submodules (including nested) come up initialized in the worktree"
# ---------------------------------------------------------------------------
leaf="$TMPDIR/leafmod"; make_repo "$leaf"
printf 'LEAF_MARKER\n' > "$leaf/leaf-file.txt"
git -C "$leaf" add leaf-file.txt
git -C "$leaf" commit -q -m leaf

sub="$TMPDIR/submod"; make_repo "$sub"
printf 'SUB_MARKER\n' > "$sub/sub-file.txt"
git -C "$sub" add sub-file.txt
env "${allow_git_file_protocol[@]}" git -C "$sub" submodule add -q "$leaf" leafsub 2>/dev/null
git -C "$sub" commit -q -m 'sub + nested submodule'

repoF="$TMPDIR/repoF"; make_repo "$repoF"
env "${allow_git_file_protocol[@]}" git -C "$repoF" submodule add -q "$sub" thesub 2>/dev/null
git -C "$repoF" commit -q -m 'add submodule'

out="$(in_dir "$repoF" env "${allow_git_file_protocol[@]}" "$worktree_sh" --config "$default_sandbox_cfg" feat 2>/dev/null | tr -d '\0')"; st=$?
assert_zero "$st" "create with a nested submodule exits zero"
sub_wt="$repoF/.worktrees/feat"
assert_eq "$(cat "$sub_wt/thesub/sub-file.txt" 2>/dev/null)" "SUB_MARKER" \
    "the submodule working dir is populated in the worktree"
assert_eq "$(cat "$sub_wt/thesub/leafsub/leaf-file.txt" 2>/dev/null)" "LEAF_MARKER" \
    "the NESTED submodule working dir is populated too"

sub_gitdir="$(git -C "$sub_wt/thesub" rev-parse --absolute-git-dir 2>/dev/null)"
leaf_gitdir="$(git -C "$sub_wt/thesub/leafsub" rev-parse --absolute-git-dir 2>/dev/null)"
own_admin="$(realpath "$repoF/.git/worktrees/feat")"
assert_prefix "$(realpath "$sub_gitdir" 2>/dev/null || echo MISSING)" "$own_admin" \
    "the submodule's gitdir lives under the worktree's own admin dir"
assert_prefix "$(realpath "$leaf_gitdir" 2>/dev/null || echo MISSING)" "$own_admin" \
    "the nested submodule's gitdir also lives under the worktree's own admin dir"


# ---------------------------------------------------------------------------
echo "CHOPI_WORKTREE_SETUP (--config) customizes the pre-sandbox setup"
# ---------------------------------------------------------------------------
repoG="$TMPDIR/repoG"; make_repo "$repoG"
git -C "$repoG" remote add origin "$nonexistent_origin"
rootG="$(realpath "$repoG")"

cfg_custom="$TMPDIR/cfg-custom.sh"
cat > "$cfg_custom" <<'EOF'
CHOPI_WORKTREE_SETUP=(
    'pwd > setup-pwd.txt'
    'echo "$CHOPI_WORKTREE_NAME" > setup-name.txt'
)
EOF
custom_wt="$rootG/.worktrees/custom"
assert_succeed --desc "create with a custom setup exits zero" \
    run_worktree_in_dir "$repoG" --config "$cfg_custom" custom
assert_eq "$(cat "$custom_wt/setup-pwd.txt" 2>/dev/null)" "$custom_wt" \
    "setup commands run with the worktree as the working directory"
assert_eq "$(cat "$custom_wt/setup-name.txt" 2>/dev/null)" "custom" \
    "setup commands see CHOPI_WORKTREE_NAME"
assert_eq "$(git -C "$repoG" config branch.custom.remote 2>/dev/null)" "" \
    "only the configured commands run (no upstream gets recorded)"

# A config that doesn't mention CHOPI_WORKTREE_SETUP is refused rather than silently skipped
cfg_plain="$TMPDIR/cfg-plain.sh"
cat > "$cfg_plain" <<'EOF'
CHOPI_SAFEHOUSE_FLAGS=( --enable xcode )
CHOPI_EXTRA_ENV=( PATH=/usr/bin:/bin )
EOF
assert_fail --desc "a config without CHOPI_WORKTREE_SETUP is refused" \
    run_worktree_in_dir_err "$repoG" --config "$cfg_plain" plain
assert_contains "$out" "does not define" "  -> saying why"
assert_contains "$out" "sandbox.template.sh" "  -> and the error points at the template default"
assert_contains "$out" "CHOPI_WORKTREE_SETUP=()" "  -> and shows the empty-array opt-out"
assert_absent "$repoG/.worktrees/plain" "  -> and no worktree is created"

# An explicitly empty CHOPI_WORKTREE_SETUP is OK
cfg_empty="$TMPDIR/cfg-empty.sh"
printf 'CHOPI_WORKTREE_SETUP=()\n' > "$cfg_empty"
assert_succeed --desc "an explicitly empty setup array exits zero" \
    run_worktree_in_dir "$repoG" --config "$cfg_empty" bare
assert_eq "$(git -C "$repoG" config branch.bare.remote 2>/dev/null)" "" \
    "  -> and runs no setup at all (no upstream recorded)"

# The chopi_record_upstream helper stays callable from a custom setup.
cfg_helper="$TMPDIR/cfg-helper.sh"
printf "CHOPI_WORKTREE_SETUP=( 'chopi_record_upstream' )\n" > "$cfg_helper"
assert_succeed --desc "a custom setup can call the chopi_record_upstream helper" \
    run_worktree_in_dir "$repoG" --config "$cfg_helper" helped
assert_eq "$(git -C "$repoG" config branch.helped.remote 2>/dev/null)" "origin" \
    "  -> and it records the upstream"

# A failing setup command aborts the run and names the command.
cfg_fail="$TMPDIR/cfg-fail.sh"
printf "CHOPI_WORKTREE_SETUP=( 'true' 'false' )\n" > "$cfg_fail"
assert_fail --desc "a failing setup command fails the run" \
    run_worktree_in_dir_err "$repoG" --config "$cfg_fail" failing
assert_contains "$out" "worktree setup command failed: false" "  -> reporting which command failed"

# An unreadable --config is refused
assert_fail --desc "an unreadable --config is refused" \
    run_worktree_in_dir_err "$repoG" --config "$TMPDIR/no-such-config.sh" nope
assert_contains "$out" "cannot read sandbox config" "  -> saying why"


# ---------------------------------------------------------------------------
summary
