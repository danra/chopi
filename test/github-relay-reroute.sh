#!/usr/bin/env bash

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
. "$_test_dir/../.internal/util.sh"
. "$_test_dir/lib.sh"

header "github-relay-reroute"

if ! command -v git >/dev/null 2>&1; then
    bad "github-relay-reroute tests need git on PATH"
    summary
    exit
fi

GITHUB_RELAY_PORT=24761   # any port: a session's is picked when its proxy starts
relay="http://127.0.0.1:$GITHUB_RELAY_PORT"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/chopi-github-relay-reroute.XXXXXX")"
trap 'rm -rf "$WORK"; require_finished' EXIT

echo "-- github_relay_git_config --"
cfg="$(github_relay_git_config "$GITHUB_RELAY_PORT")"
assert_contains "$cfg" "url.$relay/.insteadOf=https://github.com/"   "rewrites the https github prefix to the relay"
assert_contains "$cfg" "url.$relay/.insteadOf=git@github.com:"       "rewrites the scp-style ssh github prefix"
assert_contains "$cfg" "url.$relay/.insteadOf=ssh://git@github.com/" "rewrites the ssh:// github prefix"
# gh builds git remote URLs from GH_HOST=github.localhost (as plaintext http, a gh special
# case for that hostname) in commands that shell out to git, so the alias reroutes too.
assert_contains "$cfg" "url.$relay/.insteadOf=http://github.localhost/"  "rewrites gh's plaintext github.localhost alias"
assert_contains "$cfg" "url.$relay/.insteadOf=https://github.localhost/" "rewrites the https github.localhost alias"
assert_contains "$cfg" "lfs.$relay/.locksverify=true"                "silences git-lfs locksverify for the relay url"
assert_contains "$cfg" "http.$relay/.proxy="                         "has git connect to the relay directly, not through HTTP_PROXY"

# Resolve against a controlled git config: neutralize system scope; GIT_CONFIG_GLOBAL is (re)set
# per case below. chopi's rewrites enter through the command-scope environment, exported exactly
# as the in-sandbox wrapper does -- the check reads only the config in effect.
export GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0
i=0
while IFS= read -r pair; do
    export "GIT_CONFIG_KEY_$i=${pair%%=*}" "GIT_CONFIG_VALUE_$i=${pair#*=}"
    i=$((i + 1))
done < <(github_relay_git_config "$GITHUB_RELAY_PORT")
export GIT_CONFIG_COUNT="$i"

# reroute_in DIR -- run the check from DIR, as the wrapper runs it from the run dir.
reroute_in() {
    arity 1
    local dir="$1"
    ( cd "$dir" && is_github_relay_reroute_effective "$GITHUB_RELAY_PORT" )
}

empty="$WORK/empty"; : > "$empty"
repo="$WORK/repo"; make_repo "$repo" >/dev/null 2>&1

echo "-- effective with no competing config --"
export GIT_CONFIG_GLOBAL="$empty"
assert_succeed --desc "all github remote forms route to the relay" reroute_in "$repo"

echo "-- gh's github.localhost alias resolves to the relay --"
export GIT_CONFIG_GLOBAL="$empty"
resolved="$(cd "$repo" && git ls-remote --get-url http://github.localhost/o/r)"
assert_eq "$resolved" "$relay/o/r" "a gh-built github.localhost url routes to the relay"

echo "-- ineffective against a competing global https->ssh rewrite --"
ssh_global="$WORK/ssh-global"
printf '[url "git@github.com:"]\n\tinsteadOf = https://github.com/\n' > "$ssh_global"
export GIT_CONFIG_GLOBAL="$ssh_global"
assert_fail --desc "a global rewrite that wins the tie is detected (the wrapper would refuse)" reroute_in "$repo"

echo "-- a competing rewrite in the run dir's LOCAL config is detected too --"
local_repo="$WORK/local-repo"; make_repo "$local_repo" >/dev/null 2>&1
git -C "$local_repo" config url."git@github.com:".insteadOf https://github.com/
export GIT_CONFIG_GLOBAL="$empty"
assert_fail --desc "a local insteadOf that wins the tie is detected" reroute_in "$local_repo"

echo "-- an unrelated (non-github) rewrite does not trip the check --"
gl_global="$WORK/gl-global"
printf '[url "git@gitlab.com:"]\n\tinsteadOf = https://gitlab.com/\n' > "$gl_global"
export GIT_CONFIG_GLOBAL="$gl_global"
assert_succeed --desc "a gitlab insteadOf leaves github routing intact" reroute_in "$repo"

summary
