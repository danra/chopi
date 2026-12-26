#!/usr/bin/env bash
#
# test/lib-test.sh -- unit tests for lib.sh, the tests' shared utilities

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
. "$repo/.internal/util.sh"
. "$repo/test/lib.sh"

header "test/lib-test.sh -- unit tests for the tests' shared utilities"

TMPDIR="$(mktemp -d)"; export TMPDIR
trap 'rm -rf "$TMPDIR"; require_finished' EXIT

# run_test -- run a test made of the setup lines each test in this dir starts with, then the lines
# on stdin. Leaves its output in `out` and its exit status in `st`.
run_test() {
    arity 0
    local script="$TMPDIR/test.sh"
    {
        cat <<EOF
set -euo pipefail
. "$repo/.internal/util.sh"
. "$repo/test/lib.sh"
TMPDIR="\$(mktemp -d)"; export TMPDIR
trap 'rm -rf "\$TMPDIR"; require_finished' EXIT
EOF
        cat
    } > "$script"
    st=0; out="$(bash "$script" 2>&1)" || st=$?
}


# ---------------------------------------------------------------------------
echo "only a test that reaches its summary passes"
# ---------------------------------------------------------------------------
run_test <<'EOF'
ok "an assertion"
summary
EOF
assert_zero "$st" "a test that reaches its summary passes"

run_test <<'EOF'
echo "$no_such_variable"
summary
EOF
assert_nonzero "$st" "a test that dies of an unset variable before its summary fails"
assert_contains "$out" "no_such_variable: unbound variable" "  -> saying why"
assert_contains "$out" "stopped before it finished, at: echo" "  -> saying where"

run_test <<'EOF'
exit 0
summary
EOF
assert_nonzero "$st" "a test that exits before its summary fails"


# ---------------------------------------------------------------------------
echo "an error inside a command run in a subshell fails its test"
# ---------------------------------------------------------------------------
run_test <<'EOF'
carry_on_past_error() { false; echo "carried on"; }
assert_succeed --desc "the command succeeds" carry_on_past_error
summary
EOF
assert_nonzero "$st" "a test fails when a command that should succeed carries on past an error"
assert_contains "$out" "FAIL the command succeeds: 'carry_on_past_error' exits 1, should succeed" "  -> naming it"


# ---------------------------------------------------------------------------
echo "dying of an unset variable doesn't pass for a refusal"
# ---------------------------------------------------------------------------
run_test <<'EOF'
die_refusing() { echo "error: refusing $no_such_variable" >&2; return 1; }
assert_fail --desc "the command refuses" die_refusing
summary
EOF
assert_nonzero "$st" "a test of a refusal fails when the command dies of an unset variable instead"


# ---------------------------------------------------------------------------
summary
