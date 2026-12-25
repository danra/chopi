#!/usr/bin/env bash
#
# test/install.sh -- unit tests for install.sh's option parsing

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
. "$repo/.internal/util.sh"
. "$repo/test/lib.sh"

header "test/install.sh -- unit tests for install.sh's option parsing"

install_sh="$repo/install.sh"

TMPDIR="$(mktemp -d)"; export TMPDIR
trap 'rm -rf "$TMPDIR"; require_finished' EXIT

fixture_home="$TMPDIR/home"; mkdir -p "$fixture_home"

run_install() {
    HOME="$fixture_home" "$install_sh" "$@" </dev/null 2>&1
}


# ---------------------------------------------------------------------------
echo "the help flags print the usage"
# ---------------------------------------------------------------------------
assert_succeed --desc "-h exits zero" run_install -h
assert_contains "$out" "usage: ./install.sh" "  -> printing the usage"

assert_succeed --desc "--help exits zero" run_install --help
assert_contains "$out" "usage: ./install.sh" "  -> printing the usage"


# ---------------------------------------------------------------------------
echo "an unknown option is refused"
# ---------------------------------------------------------------------------
assert_fail --desc "an unknown option is refused" run_install --bogus
assert_contains "$out" "unknown option: --bogus" "  -> naming it"

assert_fail --desc "an unknown option ahead of -h is refused" run_install -hh -h
assert_contains "$out" "unknown option: -hh" "  -> naming it"

assert_fail --desc "an unknown option behind -h is refused" run_install -h -hh
assert_contains "$out" "unknown option: -hh" "  -> naming it"


# ---------------------------------------------------------------------------
echo "at most one option is accepted"
# ---------------------------------------------------------------------------
assert_fail --desc "a repeated --uninstall is refused" run_install --uninstall --uninstall
assert_contains "$out" "usage: ./install.sh" "  -> printing the usage"

assert_fail --desc "a repeated -h is refused" run_install -h -h
assert_contains "$out" "usage: ./install.sh" "  -> printing the usage"

assert_fail --desc "--uninstall together with -h is refused" run_install --uninstall -h
assert_contains "$out" "usage: ./install.sh" "  -> printing the usage"


# ---------------------------------------------------------------------------
summary
