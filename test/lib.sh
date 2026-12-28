# shellcheck shell=bash
#
# test/lib.sh -- shared utilities for chopi's tests

unset CHOPI_ALLOW_SELF  # the tests check the refusals it downgrades

pass=0
fail=0

# header -- announce a test suite. Printed once at the top of each suite so that
# when several run back-to-back (e.g. `make test`) they stay visually separable,
# clearly distinct from the plain-text section sub-headers inside a suite.
header() {
    arity 1
    local title="$1"
    printf '\n'
    printf '════════════════════════════════════════════════════════════════════════════\n'
    printf '  %s\n' "$title"
    printf '════════════════════════════════════════════════════════════════════════════\n'
}

ok()   { arity 1; local desc="$1"; pass=$((pass + 1)); printf '  ok   %s\n' "$desc"; }
bad()  { arity 1; local desc="$1"; fail=$((fail + 1)); printf '  FAIL %s\n' "$desc"; }

assert_eq() {
    arity 3
    local got="$1" want="$2" desc="$3"
    if [ "$got" = "$want" ]; then ok "$desc"; else
        bad "$desc"
        printf '         want: %q\n' "$want"
        printf '         got:  %q\n' "$got"
    fi
}

assert_not_eq() {
    arity 3
    local got="$1" unwanted="$2" desc="$3"
    if [ "$got" != "$unwanted" ]; then ok "$desc"; else
        bad "$desc"
        printf '         unexpectedly equal: %q\n' "$got"
    fi
}

assert_contains() {
    arity 3
    local haystack="$1" needle="$2" desc="$3"
    case "$haystack" in
        *"$needle"*) ok "$desc" ;;
        *)           bad "$desc"; printf '         %q\n         does not contain %q\n' "$haystack" "$needle" ;;
    esac
}

assert_not_contains() {
    arity 3
    local haystack="$1" needle="$2" desc="$3"
    case "$haystack" in
        *"$needle"*) bad "$desc"; printf '         %q\n         unexpectedly contains %q\n' "$haystack" "$needle" ;;
        *)           ok "$desc" ;;
    esac
}

assert_prefix() {
    arity 3
    local string="$1" prefix="$2" desc="$3"
    case "$string" in
        "$prefix"*) ok "$desc" ;;
        *)          bad "$desc"; printf '         %q\n         does not start with %q\n' "$string" "$prefix" ;;
    esac
}

# assert_has_line HAYSTACK LINE DESC -- HAYSTACK has a line reading LINE, ignoring that line's
# surrounding whitespace.
assert_has_line() {
    arity 3
    local haystack="$1" want="$2" desc="$3"
    if file_has_line <(printf '%s\n' "$haystack") "$want"; then ok "$desc"; else
        bad "$desc"; printf '         %q\n         has no line reading %q\n' "$haystack" "$want"
    fi
}

# assert_zero ST DESC / assert_nonzero ST DESC -- assert on a captured exit status
assert_zero() {
    arity 2
    local st="$1" desc="$2"
    if [ "$st" -eq 0 ]; then ok "$desc"; else
        bad "$desc"
        printf '         exit status: %s (want 0)\n' "$st"
    fi
}

assert_nonzero() {
    arity 2
    local st="$1" desc="$2"
    if [ "$st" -ne 0 ]; then ok "$desc"; else
        bad "$desc"
        printf '         exit status: 0 (want non-zero)\n'
    fi
}

# assert_{succeed,fail} [--desc DESC] COMMAND [ARGS...]
# Run COMMAND in a subshell, saving its output (stderr included) in `out`,
# and end the test if COMMAND does the opposite of what's expected.
# assert_fail also leaves its exit status in `st`, and ends the test if COMMAND
# dies of an unset variable, which would otherwise pass for a refusal.
assert_succeed() {
    arity_min 1
    local desc=""
    if [ "$1" = --desc ]; then arity_min 3; desc="$2"; shift 2; fi
    local command_with_args=("$@")
    # Not `|| st=$?`, under which newer bash (e.g. 5.3) ignores the `set -e` inside.
    set +e
    out="$(set -e; "${command_with_args[@]}" 2>&1)"
    st=$?
    set -e
    [ "$st" -eq 0 ] || end_test "${desc:+$desc: }'${command_with_args[*]}' exits $st, should succeed"
    [ -z "$desc" ] || ok "$desc"
}

assert_fail() {
    arity_min 1
    local desc=""
    if [ "$1" = --desc ]; then arity_min 3; desc="$2"; shift 2; fi
    local command_with_args=("$@")
    st=0
    out="$("${command_with_args[@]}" 2>&1)" || st=$?
    [ "$st" -ne 0 ] || end_test "${desc:+$desc: }'${command_with_args[*]}' succeeds, should fail"
    [[ "$out" != *": unbound variable"* ]] \
        || end_test "${desc:+$desc: }'${command_with_args[*]}' dies of an unset variable"
    [ -z "$desc" ] || ok "$desc"
}

# end_test FINDING -- for assert_{succeed,fail}: report FINDING, with the line calling them
# and COMMAND's output, and end the test.
end_test() {
    arity 1
    local finding="$1"
    # BASH_SOURCE[2] and BASH_LINENO[1] are where assert_{succeed,fail} was called.
    bad "$finding (${BASH_SOURCE[2]}:${BASH_LINENO[1]})"
    printf '%s\n' "$out"
    exit 1
}

# in_dir DIR COMMAND [ARGS...] -- run COMMAND from DIR
in_dir() {
    arity_min 2
    local dir="$1"; shift
    local command_with_args=("$@")
    ( cd "$dir" && "${command_with_args[@]}" )
}

# assert_pid_exits PID MSG -- assert PID exits within ~3s, killing it if not, so a failure leaves no
# stray behind.
assert_pid_exits() {
    arity 2
    local pid="$1" msg="$2"
    local _ st
    case "$pid" in
        ''|*[!0-9]*) bad "$msg (no PID to watch: '$pid')"; return ;;
    esac
    for _ in {1..30}; do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    st=0; kill -0 "$pid" 2>/dev/null || st=$?
    assert_nonzero "$st" "$msg"
    [ "$st" -ne 0 ] || kill "$pid"
}

# assert_absent PATH DESC -- nothing exists at PATH (a denied write left no trace)
assert_absent() {
    arity 2
    local path="$1" desc="$2"
    if [ -e "$path" ]; then
        bad "$desc"
        printf '         unexpectedly exists: %q\n' "$path"
    else
        ok "$desc"
    fi
}

# assert_present PATH DESC -- something exists at PATH (an allowed write landed)
assert_present() {
    arity 2
    local path="$1" desc="$2"
    if [ -e "$path" ]; then
        ok "$desc"
    else
        bad "$desc"
        printf '         missing: %q\n' "$path"
    fi
}

# rule_line FILE RULE -- 1-based line of RULE's first occurrence in FILE; empty when absent
rule_line() {
    arity 2
    local file="$1" pattern="$2"
    grep -nF "$pattern" "$file" | head -n 1 | cut -d: -f1
}

# assert_rule_order FILE EARLIER LATER DESC -- both rules present, with EARLIER's first
# occurrence before LATER's. Profiles are last-match-wins, so rule order carries semantics.
assert_rule_order() {
    arity 4
    local file="$1" earlier="$2" later="$3" desc="$4"
    local earlier_ln later_ln
    earlier_ln="$(rule_line "$file" "$earlier")"
    later_ln="$(rule_line "$file" "$later")"
    if [ -n "$earlier_ln" ] && [ -n "$later_ln" ] && [ "$earlier_ln" -lt "$later_ln" ]; then ok "$desc"; else
        bad "$desc"
        printf '         %s (line %s)\n         must precede %s (line %s)\n' \
            "$earlier" "${earlier_ln:-missing}" "$later" "${later_ln:-missing}"
    fi
}

# make_repo DIR [GIT-INIT-ARG...] -- a repo with an initial commit; extra args go to git init
make_repo() {
    local dir="$1"; shift
    local git_init_args=("$@")
    git init -q "${git_init_args[@]+"${git_init_args[@]}"}" "$dir"
    git -C "$dir" config user.email t@t.t
    git -C "$dir" config user.name  t
    git -C "$dir" commit -q --allow-empty -m init
}

# make_workspace NAME -- a nested workspace fixture under $TMPDIR/NAME, setting globals:
# work ($TMPDIR/NAME/mono/pkg), work_real (its physical path), mono_real (its parent).
# Shared by the Claude-context suites so both halves of the mechanism (the granting profile
# and the in-sandbox check) test the same topology.
# shellcheck disable=SC2034  # the fixture globals are consumed by the sourcing suites
make_workspace() {
    arity 1
    local name="$1"
    work="$TMPDIR/$name/mono/pkg"; mkdir -p "$work"
    work_real="$(realpath "$work")"
    mono_real="$(dirname "$work_real")"
}

# in_progress DIR -- print the exec-capable op git sees in worktree DIR ('rebase'|'sequencer'),
# else nothing. Kept independent of the production inflight_exec_sequencing it mirrors, so tests
# don't lean on the code they exercise.
in_progress() {
    arity 1
    local dir="$1"
    ( cd "$dir" || exit 0
      [ -d "$(git rev-parse --git-path rebase-merge)" ] && { printf 'rebase'; exit 0; }
      [ -d "$(git rev-parse --git-path sequencer)" ]    && { printf 'sequencer'; exit 0; }
      exit 0 )
}

# isolate_git_config -- ignore the developer's global/system git config so the real-git fixtures
# (stop_a_rebase_in and friends) build the same state everywhere: it pins the default rebase
# backend so a stopped rebase lands in rebase-merge (what the code under test detects), and keeps
# rerere / merge drivers from auto-resolving the conflict the fixture needs to pause on. Opt-in,
# not global: other suites keep the developer's config (e.g. init.defaultBranch) that they assume.
isolate_git_config() {
    arity 0
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0
}

# stop_a_rebase_in DIR -- leave worktree DIR paused mid-rebase on a conflict. Needs a repo with
# at least one commit; builds two branches whose same-region edits collide on rebase.
stop_a_rebase_in() {
    arity 1
    local dir="$1"
    git -C "$dir" checkout -q -b _sideA
    printf 'base\n' > "$dir/_c.txt"; git -C "$dir" add _c.txt; git -C "$dir" commit -qm _cbase
    printf 'A\n'    >> "$dir/_c.txt"; git -C "$dir" commit -qam _ca
    git -C "$dir" checkout -q -b _sideB HEAD~1
    printf 'B\n'    >> "$dir/_c.txt"; git -C "$dir" commit -qam _cb
    git -C "$dir" rebase _sideA >/dev/null 2>&1 || true
}

# stop_a_cherry_pick_in DIR -- leave worktree DIR paused mid cherry-pick sequence on a conflict.
stop_a_cherry_pick_in() {
    arity 1
    local dir="$1"
    git -C "$dir" checkout -q -b _base
    printf 'base\n'   > "$dir/_q.txt"; git -C "$dir" add _q.txt; git -C "$dir" commit -qm _qbase
    git -C "$dir" checkout -q -b _topic
    printf 'topicA\n' >> "$dir/_q.txt"; git -C "$dir" commit -qam _tA
    printf 'z\n'       > "$dir/_z.txt"; git -C "$dir" add _z.txt; git -C "$dir" commit -qam _tB
    git -C "$dir" checkout -q _base
    printf 'baseX\n'  >> "$dir/_q.txt"; git -C "$dir" commit -qam _bx
    git -C "$dir" cherry-pick _topic~1 _topic >/dev/null 2>&1 || true
}

# stop_a_revert_in DIR -- leave worktree DIR paused mid revert sequence on a conflict. Reverting
# the file's creation collides with its later edit, and two args make it a `sequencer` sequence.
stop_a_revert_in() {
    arity 1
    local dir="$1"
    git -C "$dir" checkout -q -b _revbranch
    printf 'A\n' > "$dir/_v.txt"; git -C "$dir" add _v.txt; git -C "$dir" commit -qm _rA
    printf 'B\n' > "$dir/_v.txt"; git -C "$dir" commit -qam _rB
    git -C "$dir" revert --no-edit HEAD~1 HEAD >/dev/null 2>&1 || true
}

# Print the N'th (1-based) NUL-terminated record from stdin; prints nothing when there
# are fewer records. Reads stdin to the end and always exits zero.
nul_record() {
    arity 1
    local index="$1"
    local i=1 record wanted=""
    while IFS= read -r -d '' record || [ -n "$record" ]; do
        [ "$i" -eq "$index" ] && wanted="$record"
        i=$((i + 1))
    done
    printf '%s' "$wanted"
}

# upper_case_name FILE -- FILE, its name in upper case: the same file on a case-insensitive volume.
upper_case_name() {
    arity 1
    local file="$1"
    printf '%s/%s' "${file%/*}" "$(basename "$file" | tr '[:lower:]' '[:upper:]')"
}

summary() {
    finished=yes
    echo
    echo "$pass passed, $fail failed"
    [ "$fail" -eq 0 ]
}

# skip REASON -- end a test that can't run here, as passed
skip() { arity 1; local reason="$1"; echo "SKIP: $reason"; finished=yes; exit 0; }

# require_finished -- fail a test that stops before it finished, saying where; for its EXIT trap.
# Without it, errexit ends a test without a word, and bash 3.2 even exits 0 when, with errexit on, a
# script that has an EXIT trap dies of an unset variable or of a file it can't source.
require_finished() {
    arity 0
    [ -z "${finished:-}" ] || return 0
    echo "the test stopped before it finished, at: $BASH_COMMAND" >&2
    exit 1
}

# git >= 2.38 refuses file-protocol submodules by default; allow for test
export allow_git_file_protocol=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always)
