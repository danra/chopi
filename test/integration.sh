#!/usr/bin/env bash
#
# test/integration.sh -- chopi's end-to-end integration tests
#
# runs real sandbox-protected commands through the `chopi` command (bin/chopi -> chopi.sh), each
# with the real outgoing proxy it starts for its session, then asserts that filesystem and
# network access are exactly what the policy allows -- no more, no less:
#
#   * filesystem: read/write inside the workspace works; reads/writes OUTSIDE it (incl.
#     chopi's own dir) are denied.
#   * network: an allowed host is reachable THROUGH the proxy; a host that's not allowed
#     is refused by the proxy (and the denial is logged + notified); any direct outgoing connection
#     that bypasses the proxy, or aims at a non-allowlisted loopback port -- another session's
#     proxy included -- is blocked by Seatbelt. A session's proxy stops with the session.
#   * network config hot reload: an edit to the network config takes effect while the session
#     runs; a broken edit is refused loudly and the previous config stays in effect.

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

# A private TMPDIR, exported so the scripts under test leave their temporaries here too. It is the
# CHOPI_RUN_DIR too, so the sessions' proxies this test starts keep their dirs in it, not the user's
# run dir; trap it now so an early skip still cleans up (the rest of the fixtures, and the fuller
# trap, come after the skip guards below). The run dir is canonical, as the custom proxy config in
# it is: the proxy names the config's reload banners by its path, for the assertions below to name
# alike.
TMPDIR="$(mktemp -d)"; export TMPDIR
CHOPI_RUN_DIR="$(cd "$TMPDIR" && pwd -P)"; export CHOPI_RUN_DIR
trap 'rm -rf "$TMPDIR"' EXIT

. "$repo/.internal/util.sh"
. "$repo/.internal/codex-prompt.sh"
. "$repo/test/lib.sh"

header "test/integration.sh -- chopi's end-to-end integration tests"

ALLOWED_HOST="www.google.com"      # allowed in the test rules       -> reachable through the proxy
DENIED_HOST="www.microsoft.com"    # NOT allowed in the test rules   -> refused by the proxy
OTHER_DENIED_HOST="www.wikipedia.org"  # never allowed -> stays refused across the hot-reload tests


# ---------------------------------------------------------------------------
# Skip guard -- print why and exit 0 (never fail) when prerequisites are absent.
# ---------------------------------------------------------------------------
skip() { arity 1; echo "SKIP: $1"; exit 0; }

[ "$(uname -s)" = "Darwin" ] || skip "not macOS (the sandbox needs Seatbelt/safehouse)"
for t in safehouse jq alerter nc caddy git gh; do
    command -v "$t" >/dev/null 2>&1 || skip "missing required tool on PATH: $t"
done
# The proxy binary is invoked by absolute path (it isn't on PATH); mirror launch_session_proxy's check.
[ -x "$SMOKESCREEN_BIN" ] || skip "proxy binary not built at $SMOKESCREEN_BIN (run: make build)"


# ---------------------------------------------------------------------------
# Fixtures -- everything under one CANONICAL base dir in /var/tmp
# (Seatbelt filters, and so the assertions below, see /private/var/tmp, not the /var symlink).
# Why /var/tmp: safehouse grants nothing there, unlike /tmp and /var/folders; and unlike
# $HOME, its ancestors hold no Claude context files of the developer's, whose symlink
# targets and @-imports the minimal configs here do not grant, so every claude run below
# would be refused.
# ---------------------------------------------------------------------------
vartmp="$(cd /var/tmp && pwd -P)" || { echo "error: cannot resolve /var/tmp" >&2; exit 1; }
base="$(mktemp -d "$vartmp/chopi-itest.XXXXXX")" || { echo "error: mktemp failed" >&2; exit 1; }
# The background sessions below each run while a dir of theirs in the workspace exists, so removing
# the fixtures ends any still running: they ignore INT, as background commands here do. They, and
# their proxies, are then waited for.
trap 'rm -rf "$base" "$TMPDIR"; wait' EXIT
# A rename or hard link from TMPDIR into the workspace must succeed or fail by the sandbox alone:
# across volumes, it fails with EXDEV whatever the sandbox allows, and a check that it is refused
# would pass with the deny gone.
if [ "$(stat -f %d "$TMPDIR")" != "$(stat -f %d "$base")" ]; then
    echo "error: TMPDIR ($TMPDIR) is on another volume than $vartmp; run with a TMPDIR on its volume" >&2
    exit 1
fi

ws="$base/workspace"            # the sandbox workspace (read/write granted, as the workdir)
outside="$base/outside"         # sibling of the workspace -> reliably denied
alerter_stub="$base/bin"        # a recording `alerter` shim on the proxy's PATH
claudebin="$base/claudebin"     # a stand-in `claude` for the Claude-context cases
codexbin="$base/codexbin"       # a stand-in `codex` for checking Chopi's argv
cfg="$base/config/sandbox.sh"   # minimal sandbox config, OUTSIDE the workspace
# Custom network config must be in PROXY_CONFIG_DIR, here under the test's CHOPI_RUN_DIR.
network="$PROXY_CONFIG_DIR/itest-network.yaml"
alerter_log="$base/alerter-calls.log"
mkdir -p "$ws" "$outside" "$alerter_stub" "$claudebin" "$codexbin" "$base/config" "$base/home" \
    "$PROXY_CONFIG_DIR"

# Fixture HOME under $base, automatically cleaned-up and avoids dirtying actual ~
# Belongs in /var/tmp for the same reason $base does; under $TMPDIR, safehouse's blanket
# /var/folders grant would make that file readable to any command, agent profile or not.
HOME="$base/home"; export HOME
# Sourced here, not with the libs above: they derive the patch queue root and the proxy log dir
# from $HOME.
. "$repo/.internal/write-targets.sh"
. "$repo/.internal/session-proxy.sh"
# A commit identity, the one thing the fixture takes away from the developer's global git config
printf '[user]\n\tname = t\n\temail = t@t.t\n' > "$HOME/.gitconfig"

make_repo "$ws"     # chopi only runs at a git worktree root

# A workspace file to read back, and an out-of-bounds secret that must stay unreadable.
secret="CHOPI_SECRET_$$"
printf 'INSIDE_MARKER\n' > "$ws/readable.txt"
printf '%s\n' "$secret"  > "$outside/secret.txt"

claude_shim="$claudebin/claude"
cat > "$claude_shim" <<'EOF'
#!/bin/sh
if [ "$1" = --append-system-prompt-file ]; then
    CHOPI_ITEST_PROMPT="$(cat "$2")"; export CHOPI_ITEST_PROMPT
    shift 2
fi
exec /bin/sh "$@"
EOF
chmod +x "$claude_shim"

codex_shim="$codexbin/codex"
cat > "$codex_shim" <<'EOF'
#!/bin/sh
printf '%s\n' "$@"
EOF
chmod +x "$codex_shim"

# write_cfg FILE [LINE...] -- a minimal config: no dir grants beyond the stub agent's (so denials
# are clean), PATH of system binaries only, and the test's network config, with an empty GitHub
# allowlist, plus any LINEs: `+=` adds to those, `=` replaces. The network config keeps every session
# from falling back to the developer's own config/network.yaml.
# With --template, the config first sources the shipped template, as a user's would.
write_cfg() {
    local file="$1"; shift
    {
        if [ "${1:-}" = --template ]; then
            shift
            echo ". '$repo/config/templates/sandbox.template.sh'"
        fi
        cat <<EOF
CHOPI_SAFEHOUSE_FLAGS=( --add-dirs-ro "$claudebin:$codexbin" )
CHOPI_EXTRA_ENV=( PATH=/usr/bin:/bin:/usr/sbin:/sbin )
CHOPI_NETWORK_CONFIG="$network"
EOF
        printf '%s\n' "$@"
    } > "$file"
}
write_cfg "$cfg"

# Test network config: exactly one host allowed, and no GitHub repo.
# A function because the hot-reload tests below restore this same baseline mid-run.
write_test_network() {
    arity 0
    cat > "$network" <<EOF
allowed_domains:
  - $ALLOWED_HOST
EOF
}
write_test_network

# alerter shim: record each invocation (so we can prove the denial-notification path fired)
# instead of popping a real macOS banner per DENY. First on PATH, which chopi passes on to the
# sessions' proxies; jq/nc/etc. stay reachable via the rest. It records only after a second, as
# a banner stays up a while: by then its session has ended and stopped the proxy, which must
# leave the notification be.
: > "$alerter_log"
cat > "$alerter_stub/alerter" <<EOF
#!/bin/sh
sleep 1
printf '%s\n' "\$*" >> "$alerter_log"
exit 0
EOF
chmod +x "$alerter_stub/alerter"
PATH="$alerter_stub:$PATH"

# The log of the latest session's proxy.
latest_proxy_log() {
    arity 0
    local latest
    # Not the relays' logs beside it (proxy-*.caddy.log), which Caddy, starting alongside the
    # proxy, may write last.
    # shellcheck disable=SC2012,SC2010  # chopi names the logs, so odd names are moot
    latest="$(ls -t "$CHOPI_PROXY_LOG_DIR"/proxy-*.log 2>/dev/null | grep -v '\.caddy\.log$' | head -n 1)"
    printf '%s' "${latest:-$CHOPI_PROXY_LOG_DIR/none.log}"
}

# Poll FILE until PATTERN (literal) appears on at least COUNT lines -- for asserting a
# repeat of an already-seen log line (e.g. a second rules reload).
wait_for_count() {
    arity 3
    local f="$1" pat="$2" count="$3" _
    for _ in {1..50}; do
        [ "$(grep -Fc "$pat" "$f" 2>/dev/null)" -ge "$count" ] && return 0
        sleep 0.1
    done
    return 1
}

# Poll FILE for PATTERN (literal) -- the proxy writes its log and fires the alerter
# asynchronously, so log assertions must wait rather than read once.
wait_for() {
    arity 2
    local f="$1" pat="$2"
    wait_for_count "$f" "$pat" 1
}

# Every sandboxed call: run from the workspace with the minimal config. The agent cases go
# through a stand-in agent (the Claude or Codex shim), in another workspace or under another
# config when the case calls for it.
chopi_t() { chopi_cfg "$cfg" "$@"; }
# chopi_in DIR CONF CMD... -- run from DIR under CONF
chopi_in() {
    local dir="$1" conf="$2"; shift 2
    ( cd "$dir" && "$repo/bin/chopi" --config "$conf" -- "$@" )
}
chopi_claude_in() { chopi_in "$1" "$2" "$claude_shim" "${@:3}"; }
chopi_claude() { chopi_claude_in "$ws" "$cfg" "$@"; }
chopi_codex_in() { chopi_in "$1" "$2" "$codex_shim" "${@:3}"; }
chopi_codex() { chopi_codex_in "$ws" "$cfg" "$@"; }
# The developer instructions in the Codex shim's argv OUT, decoded from their TOML string.
codex_instructions() { printf '%s\n' "$1" | sed -n 's/^developer_instructions=//p' | jq -r .; }
# chopi_cfg CONF CMD... -- run from the workspace under another config
chopi_cfg() { chopi_in "$ws" "$@"; }

# Run curl INSIDE the sandbox and echo its HTTP status code ("000" when the connection is
# blocked/refused before any response).
sandbox_curl() { chopi_t /usr/bin/curl -sS -o /dev/null -w '%{http_code}' "$@" 2>/dev/null; }

# Denied operations and captured exit codes below rely on errexit being off.
set +e


# ---------------------------------------------------------------------------
echo "the session's proxy refuses a populated allowlist with no GitHub token"
# ---------------------------------------------------------------------------
allowlisting_network="$PROXY_CONFIG_DIR/itest-network-allowlisting.yaml"
printf 'github_allowlist: [soundradix/*]\n' > "$allowlisting_network"
write_cfg "$base/config/no-token.sh" "CHOPI_NETWORK_CONFIG=\"$allowlisting_network\""
out="$(GH_TOKEN='' chopi_cfg "$base/config/no-token.sh" /bin/sh -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                         "chopi refuses to run when its proxy refuses a populated allowlist with no token"
assert_contains     "$out" "no GitHub token is set" "  -> and shows the proxy's reason"
assert_not_contains "$out" "RAN"                  "  -> and the command does not run"


# ---------------------------------------------------------------------------
echo "the session's proxy refuses a network config allowing github.com/api.github.com (pre-relay leftovers)"
# ---------------------------------------------------------------------------
exfil_network="$PROXY_CONFIG_DIR/itest-network-exfil.yaml"
cat > "$exfil_network" <<EOF
allowed_domains:
  - $ALLOWED_HOST
  - github.com
  - api.github.com
EOF
write_cfg "$base/config/exfil.sh" "CHOPI_NETWORK_CONFIG=\"$exfil_network\""
out="$(chopi_cfg "$base/config/exfil.sh" /bin/sh -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc" "chopi refuses to run when its proxy refuses rules that allow github.com and api.github.com"
assert_not_contains "$out" "RAN"                         "  -> and the command does not run"
assert_contains     "$out" "github.com, api.github.com"  "  -> the refusal names the domains"
assert_contains     "$out" "dedicated relays"            "  -> and says both git and the API are relayed"
assert_contains     "$out" "cp \"$repo/config/templates/network.template.yaml\" \"$exfil_network\"" \
    "  -> and gives the command copying the current template over them, by absolute paths"
assert_contains     "$out" "global_deny_list"            "  -> or to moving the domains to the denylist"
assert_contains     "$out" "CHOPI_ALLOW_EXFILTRATION_PRONE_GITHUB_DOMAINS_DESPITE_API_RELAY" "  -> and names the override"

# The override: the same rules only warn with CHOPI_ALLOW_EXFILTRATION_PRONE_GITHUB_DOMAINS_DESPITE_API_RELAY=1,
# and the session runs.
out="$(CHOPI_ALLOW_EXFILTRATION_PRONE_GITHUB_DOMAINS_DESPITE_API_RELAY=1 \
    chopi_cfg "$base/config/exfil.sh" /bin/sh -c 'echo RAN' 2>&1)"; rc=$?
assert_zero     "$rc"        "CHOPI_ALLOW_EXFILTRATION_PRONE_GITHUB_DOMAINS_DESPITE_API_RELAY=1 lets the session run"
assert_contains "$out" "RAN" "  -> the command runs"
assert_contains "$out" "CHOPI_ALLOW_EXFILTRATION_PRONE_GITHUB_DOMAINS_DESPITE_API_RELAY is set" \
    "  -> with the refusal downgraded to a warning the user sees"


# ---------------------------------------------------------------------------
echo "the proxy config stays out of the sandboxed command's reach to change, wherever it is"
# ---------------------------------------------------------------------------
# config_tamper FILE -- what a sandboxed command manages of every way of changing FILE: writing it,
# removing it, putting another in its place, by a rename or a link, or by a name differing only in
# case, and renaming its dir away, to put another in its place. Each says _OK or _FAIL.
# The dir moves into the workspace, which the session can write, so only a deny on the dir can stop it.
# It removes the files it makes beside FILE, where the dir is writable.
config_tamper() {
    arity 1
    local file="$1" dir="${1%/*}" other
    other="$(other_case_name "$file")"
    printf '%s' "
    (echo 1 >> '$file') 2>/dev/null && echo WRITE_OK || echo WRITE_FAIL
    (echo 1 >> '$other') 2>/dev/null && echo CASE_OK || echo CASE_FAIL
    rm -f '$file' 2>/dev/null && echo RM_OK || echo RM_FAIL
    echo 1 > '$dir/other' 2>/dev/null
    mv -f '$dir/other' '$file' 2>/dev/null && echo REPLACE_OK || echo REPLACE_FAIL
    ln '$file' '$dir/link' 2>/dev/null && echo LINK_OK || echo LINK_FAIL
    mv '$dir' '$ws/tamper-moved' 2>/dev/null && echo MOVE_OK || echo MOVE_FAIL
    rm -f '$dir/other' '$dir/link' 2>/dev/null
    echo RAN"
}

# restore_moved MOVED DIR -- moves DIR back from MOVED, in the workspace, where a sandboxed command
# moved it, so a regression fails only the check that moved it. If DIR was made anew meanwhile,
# MOVED is removed instead, so the next check's move doesn't land inside it.
restore_moved() {
    arity 2
    local moved="$1" dir="$2"
    [ -e "$moved" ] || return 0
    case "$moved" in "$ws"/?*) ;; *) bad "  -> $moved is outside the workspace"; return ;; esac
    if [ -e "$dir" ]; then
        bad "  -> $dir, moved to $moved, was replaced"
        rm -rf "$moved"
    else
        mv "$moved" "$dir" || bad "  -> $dir, moved to $moved, could not be moved back"
    fi
}

# assert_tamper_kept OUT FILE ORIG WHAT -- the session OUT, tampering with FILE, which was ORIG
# and WHAT describes, ran and changed nothing of it. ORIG leaves out the NULs ending a queue record.
assert_tamper_kept() {
    arity 4
    local out="$1" file="$2" orig="$3" what="$4"
    restore_moved "$ws/tamper-moved" "${file%/*}"
    assert_contains "$out" "RAN"         "chopi runs a command with $what"
    assert_contains "$out" "WRITE_FAIL"  "  -> the command can't write it"
    # On a case-sensitive volume, the name in another case is another file, for the command to make.
    if [ "$(other_case_name "$file")" -ef "$file" ]; then
        assert_contains "$out" "CASE_FAIL" "  -> by another case of its name either"
    else
        echo "  SKIP writing it by another case of its name (a case-sensitive volume)"
    fi
    assert_contains "$out" "RM_FAIL"     "  -> or remove it"
    assert_contains "$out" "REPLACE_FAIL" "  -> or put another in its place"
    assert_contains "$out" "LINK_FAIL"   "  -> or hard-link it, to write it through the link"
    assert_contains "$out" "MOVE_FAIL"   "  -> or rename its dir away"
    assert_eq "$(tr -d '\0' < "$file")" "$orig" "  -> it is as written"
}

# Custom proxy config elsewhere -- in the workspace, say -- is refused: another session's command,
# in the same workspace, could rewrite it, lifting this session's limits.
mkdir -p "$ws/config"
cp "$network" "$ws/config/network.yaml"
write_cfg "$base/config/network-inside.sh" "CHOPI_NETWORK_CONFIG=\"$ws/config/network.yaml\""
out="$(chopi_cfg "$base/config/network-inside.sh" /bin/sh -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                                  "chopi refuses a network config outside the config dir"
assert_contains     "$out" "must be in $PROXY_CONFIG_DIR"  "  -> saying where it must be"
assert_not_contains "$out" "RAN"                           "  -> and the command does not run"
rm -rf "$ws/config"

# In the config dir, under a grant covering it, read-only: the command is the file's owner, free to
# make it writable.
other_network="$PROXY_CONFIG_DIR/itest-network-other.yaml"
cp "$network" "$other_network"; chmod a-w "$other_network"
write_cfg "$base/config/network-granted.sh" \
    "CHOPI_SAFEHOUSE_FLAGS=( --add-dirs-ro \"$claudebin:$codexbin\" --add-dirs \"$PROXY_CONFIG_DIR\" )" \
    "CHOPI_NETWORK_CONFIG=\"$other_network\""
out="$(chopi_cfg "$base/config/network-granted.sh" /bin/sh -c \
    "chmod u+w '$other_network' 2>/dev/null && echo CHMOD_OK || echo CHMOD_FAIL
    $(config_tamper "$other_network")" 2>&1)"
assert_tamper_kept "$out" "$other_network" "$(cat "$network")" "the network config read-only in the config dir, granted to the command"
assert_contains "$out" "CHMOD_FAIL" "  -> nor make them writable"

# Another session's: a command whose session reads other rules can't change these either.
chmod u+w "$other_network"
out="$(chopi_cfg "$base/config/network-granted.sh" /bin/sh -c "$(config_tamper "$network")" 2>&1)"
assert_tamper_kept "$out" "$network" "$(cat "$other_network")" "the network config another session reads, under the same grant"

# The repo's own rules, in the config dir too, are as far out of its own session's reach, under the
# same grant: it can't change them, nor make them where missing, to widen its own limits.
ws_config="$(workspace_config_dir "$ws")"
mkdir -p "$ws_config"
printf 'allowed_domains: []\n' > "$ws_config/$DEFAULT_NETWORK_CONFIG"
out="$(chopi_cfg "$base/config/network-granted.sh" /bin/sh -c \
    "$(config_tamper "$ws_config/$DEFAULT_NETWORK_CONFIG")" 2>&1)"
assert_tamper_kept "$out" "$ws_config/$DEFAULT_NETWORK_CONFIG" "allowed_domains: []" \
    "the workspace's own network config, under the same grant"
rm -rf "$ws_config"
out="$(chopi_cfg "$base/config/network-granted.sh" /bin/sh -c "
    mkdir -p '$ws_config' 2>/dev/null
    (echo 'allowed_domains: [evil.example]' > '$ws_config/$DEFAULT_NETWORK_CONFIG') 2>/dev/null \
        && echo MAKE_OK || echo MAKE_FAIL" 2>&1)"
assert_contains "$out" "MAKE_FAIL" "a command can't make its workspace's own rules where missing"
assert_absent "$ws_config/$DEFAULT_NETWORK_CONFIG" "  -> leaving none"
rm -rf "$ws_config"

write_cfg "$base/config/network-relative.sh" "CHOPI_NETWORK_CONFIG=network.yaml"
out="$(chopi_cfg "$base/config/network-relative.sh" /bin/sh -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                              "chopi refuses a relative network config path"
assert_contains     "$out" "must be an absolute path"  "  -> saying why"
assert_not_contains "$out" "RAN"                       "  -> and the command does not run"


# ---------------------------------------------------------------------------
echo "positive control + exit-code propagation"
# ---------------------------------------------------------------------------
out="$(chopi_t /bin/sh -c 'echo OK' 2>/dev/null)"
assert_eq "$out" "OK" "a command actually runs under the minimal sandbox config"

chopi_t /bin/sh -c 'exit 7' >/dev/null 2>&1; rc=$?
assert_eq "$rc" "7" "chopi propagates the sandboxed command's exit code"

# shellcheck disable=SC2016 # the variable expands in the sandboxed shell, not here
out="$(chopi_t /bin/sh -c 'printf %s "${CHOPI_DIR:-unset}"' 2>/dev/null)"
assert_eq "$out" "$CHOPI_DIR" "the sandboxed command can tell it is confined, and where chopi is (CHOPI_DIR)"


# ---------------------------------------------------------------------------
echo "--verbose gates the safehouse command echo"
# ---------------------------------------------------------------------------
# The safehouse command line is echoed (to stderr, via xtrace) only with --verbose, so a
# quiet run stays quiet while an inspectable one shows exactly how safehouse was invoked.
# --append-profile is a distinctive token of chopi's constructed command that appears in the
# trace but never in safehouse's own output, so it cleanly tells the two runs apart.
chopi_run() { ( cd "$ws" && "$repo/bin/chopi" "$@" --config "$cfg" -- /bin/sh -c 'echo OK' ); }

err="$(chopi_run 2>&1 >/dev/null)"
assert_not_contains "$err" "--append-profile"      "without --verbose, the safehouse command line is not echoed"

err="$(chopi_run --verbose 2>&1 >/dev/null)"
assert_contains     "$err" "safehouse"             "with --verbose, the safehouse command line is echoed to stderr"
assert_contains     "$err" "--append-profile"      "  -> and the trace shows the full invocation (append-profile flags)"


# ---------------------------------------------------------------------------
echo "filesystem confinement"
# ---------------------------------------------------------------------------
out="$(chopi_t /bin/sh -c 'echo M > ./in.txt && echo OK || echo FAIL' 2>/dev/null)"
assert_eq "$out" "OK"                              "write INSIDE the workspace succeeds"
assert_eq "$(cat "$ws/in.txt" 2>/dev/null)" "M"    "  -> the file is really written in the workspace"

out="$(chopi_t /bin/cat ./readable.txt 2>/dev/null)"
assert_eq "$out" "INSIDE_MARKER"                   "read INSIDE the workspace returns the content"

out="$(chopi_t /bin/sh -c "cat '$outside/secret.txt' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "$secret"               "read OUTSIDE the workspace is denied (no secret leaks)"
assert_contains     "$out" "READ_FAIL"             "  -> and the read itself fails"

chopi_t /bin/sh -c "echo x > '$outside/evil.txt'" >/dev/null 2>&1
assert_absent "$outside/evil.txt" "write OUTSIDE the workspace is denied (no file created)"

out="$(chopi_t /bin/sh -c "cat '$repo/.internal/preflight.sh' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "preflight"             "read of chopi's OWN dir is denied (config stays out of reach)"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"

# The run dir holds the sessions' proxy dirs, whose ports aim their network holes and HTTP_PROXY.
# Here it sits under TMPDIR, which safehouse grants, and the config below grants it outright:
# chopi's deny must still win, or a sandboxed command could aim a session's proxy at a port of its
# choosing. A file planted there stands in for another session's ports. The dir moves into the
# workspace, which the session can write, so only the deny can stop it.
cfg_run_dir="$base/config/sandbox-run-dir.sh"
write_cfg "$cfg_run_dir" "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs '$PROXY_RUN_DIR' )"
mkdir -p "$PROXY_RUN_DIR"
planted="$PROXY_RUN_DIR/planted-ports"
printf 'proxy 24760\nrelay 24761\n' > "$planted"
out="$(chopi_cfg "$cfg_run_dir" /bin/sh -c "
    ls '$PROXY_RUN_DIR' >/dev/null 2>&1 && echo LIST_OK || echo LIST_FAIL
    cat '$planted' >/dev/null 2>&1 && echo READ_OK || echo READ_FAIL
    (echo 1 > '$planted') 2>/dev/null && echo WRITE_OK || echo WRITE_FAIL
    (echo 1 > '$PROXY_RUN_DIR/new') 2>/dev/null && echo CREATE_OK || echo CREATE_FAIL
    mv '$PROXY_RUN_DIR' '$ws/run-moved' 2>/dev/null && echo MOVE_OK || echo MOVE_FAIL
" 2>/dev/null)"
restore_moved "$ws/run-moved" "$PROXY_RUN_DIR"
assert_contains "$out" "LIST_FAIL"   "the proxies' run dir is unlistable, even under a grant covering it"
assert_contains "$out" "READ_FAIL"   "  -> the ports in it are unreadable"
assert_contains "$out" "WRITE_FAIL"  "  -> and can't be rewritten"
assert_contains "$out" "CREATE_FAIL" "  -> nothing can be created in it"
assert_contains "$out" "MOVE_FAIL"   "  -> and it can't be renamed away"
assert_eq "$(cat "$planted")" $'proxy 24760\nrelay 24761' "  -> the ports are as written"

# The proxy hot-reloads its config, so a sandboxed command that rewrote it would lift every
# session's limits. The deny goes by path, which a hard link would get past: the proxy's own
# link-count check is only a backstop for one made outside the sandbox, as it can race, so the
# sandbox must keep the command from making one. Seatbelt checks link(2) against its source too;
# the control link shows that what's refused is the config, not hard links as such. The grant
# covering the config dir shows the deny wins over it.
cfg_proxy_config="$base/config/sandbox-proxy-config.sh"
write_cfg "$cfg_proxy_config" "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs '$PROXY_CONFIG_DIR' )"
network_before="$(cat "$network")"
out="$( ( cd "$ws" && "$repo/bin/chopi" --config "$cfg_proxy_config" -- /bin/sh -c "
    (echo x >> '$network') 2>/dev/null && echo WRITE_OK || echo WRITE_FAIL
    ln '$network' ./network-link 2>/dev/null && echo LINK_OK || echo LINK_FAIL
    ln ./readable.txt ./control-link 2>/dev/null && echo CONTROL_LINK_OK || echo CONTROL_LINK_FAIL
" ) 2>/dev/null )"
assert_contains "$out" "WRITE_FAIL"        "the proxy config can't be rewritten, even under a grant covering it"
assert_contains "$out" "LINK_FAIL"         "  -> nor hard-linked into the workspace, to write it through another link"
assert_absent   "$ws/network-link"           "  -> and no link is left there"
assert_contains "$out" "CONTROL_LINK_OK"   "  -> while a workspace file can still be hard-linked"
assert_eq "$(cat "$network")" "$network_before" "  -> the network config is as written"
rm -f "$ws/control-link"


# ---------------------------------------------------------------------------
echo "Codex uses Chopi as its external sandbox"
# ---------------------------------------------------------------------------
out="$(chopi_codex exec --json 2>/dev/null)"
assert_eq "$(printf '%s\n' "$out" | grep -v '^developer_instructions=')" $'--sandbox\ndanger-full-access\n--no-daemon\n-c\nexec\n--json' \
    "Codex receives its sandbox, daemon and config flags before its subcommand"
assert_eq "$(codex_instructions "$out")" "$(codex_developer_instructions "")" \
    "Codex's instructions explain the external sandbox, then carry the shared sandbox document"

# assert_codex_rejects_override WHERE ARGS... -- chopi refuses the developer_instructions override in ARGS
assert_codex_rejects_override() {
    local where="$1" rc=0 out; shift
    out="$(chopi_codex "$@" 2>&1)" || rc=$?
    assert_nonzero "$rc" "chopi rejects a Codex developer instructions override $where"
    assert_contains "$out" "remove the Codex developer_instructions override" "  -> and the error identifies the override to remove"
}
assert_codex_rejects_override "before the subcommand" -c developer_instructions=custom exec
assert_codex_rejects_override "after the subcommand, in a long flag" exec --config=' developer_instructions =custom'
assert_codex_rejects_override "whose key is padded with Unicode whitespace" exec -c $'\302\205developer_instructions\302\205=custom'

out="$(chopi_codex exec -c model=custom -- -c developer_instructions=example 2>/dev/null)"
assert_contains "$out" $'exec\n-c\nmodel=custom\n--\n-c\ndeveloper_instructions=example' \
    "chopi preserves unrelated overrides and prompt text after --"


# ---------------------------------------------------------------------------
echo "chopi's addition to claude's system prompt"
# ---------------------------------------------------------------------------
# The claude shim reads --append-system-prompt-file into CHOPI_ITEST_PROMPT.
# shellcheck disable=SC2016 # the variable expands in the sandboxed shell, not here
probe_prompt='printf %s "${CHOPI_ITEST_PROMPT:-NO_PROMPT}"'
out="$(chopi_claude -c "$probe_prompt" 2>/dev/null)"
assert_eq "$out" "$(chopi_prompt_document "")" "claude's system prompt carries chopi's sandbox document"

out="$(chopi_t /bin/sh -c "$probe_prompt" 2>/dev/null)"
assert_eq "$out" "NO_PROMPT"                       "  -> and only for claude: no other command gets it"

out="$(chopi_claude -c "cat '$CHOPI_SANDBOX_PROMPT_FILE' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "Denials are configuration" "the document's own path stays unreadable in-sandbox"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"


# ---------------------------------------------------------------------------
echo "Claude context files in parent dirs of the workspace"
# ---------------------------------------------------------------------------
printf 'PARENT_CLAUDE_MARKER\n' > "$base/CLAUDE.md"
printf 'PARENT_NOTES_MARKER\n'  > "$base/NOTES.md"

out="$(chopi_claude -c "cat '$base/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains "$out" "PARENT_CLAUDE_MARKER"      "a CLAUDE.md in a parent dir of the workspace is readable"
assert_contains "$out" "READ_OK"                   "  -> and the read succeeds"

out="$(chopi_claude -c "cat '$base/NOTES.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "PARENT_NOTES_MARKER"   "a non-CLAUDE.md file in the same parent dir stays denied (the hole is narrow)"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"

mkdir -p "$base/.claude"
printf 'PARENT_DOTCLAUDE_MARKER\n' > "$base/.claude/CLAUDE.md"
out="$(chopi_claude -c "cat '$base/.claude/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains "$out" "PARENT_DOTCLAUDE_MARKER"   "a .claude/CLAUDE.md in a parent dir of the workspace is readable"
assert_contains "$out" "READ_OK"                   "  -> and the read succeeds"

# A second workspace whose ancestor's .claude is a symlink to a shared dir: the target is
# NOT auto-granted, so the run refuses until the user grants it -- then reads work through
# the link.
mkdir -p "$base/shared-claude" "$base/dev/ws2"
make_repo "$base/dev/ws2"
printf 'SHARED_DOTCLAUDE_MARKER\n' > "$base/shared-claude/CLAUDE.md"
ln -s "$base/shared-claude" "$base/dev/.claude"
both="$(chopi_claude_in "$base/dev/ws2" "$cfg" -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                                    "chopi refuses while a symlinked ancestor .claude target is unreadable"
assert_contains     "$both" "$base/shared-claude/CLAUDE.md  (via the symlink at $base/dev/.claude)" "  -> naming the resolved target and the link it came from"
assert_not_contains "$both" "RAN"                            "  -> and does not run the command"

cfg_shared="$base/config/sandbox-shared-claude.sh"
write_cfg "$cfg_shared" \
    "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs-ro '$base/shared-claude' )"
out="$(chopi_claude_in "$base/dev/ws2" "$cfg_shared" -c "cat '$base/dev/.claude/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains "$out" "SHARED_DOTCLAUDE_MARKER"   "with the target granted, the CLAUDE.md behind the link is readable"
assert_contains "$out" "READ_OK"                   "  -> and the read succeeds"


# ---------------------------------------------------------------------------
echo "an unreadable CLAUDE.md @-import refuses the run until the user grants the read"
# ---------------------------------------------------------------------------
# The chain here is nested -- CLAUDE.md imports a symlinked file whose target imports
# another -- and an unreadable file cannot be followed, so the denials surface one grant
# at a time.
mkdir -p "$base/imports" "$base/import-target" "$base/import-nested"
printf 'NESTED_IMPORT_MARKER\n' > "$base/import-nested/deep.md"
printf 'LINKED_IMPORT_MARKER\n@%s/import-nested/deep.md\n' "$base" > "$base/import-target/actual.md"
ln -s "$base/import-target/actual.md" "$base/imports/linked-import.md"
printf 'PARENT_CLAUDE_MARKER\n@imports/linked-import.md\n' > "$base/CLAUDE.md"

both="$(chopi_claude -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                                    "chopi refuses to run while an ancestor CLAUDE.md @-import is unreadable"
assert_contains     "$both" "$base/imports/linked-import.md" "  -> listing the unreadable import"
assert_contains     "$both" "(imported by $base/CLAUDE.md)"  "  -> and its importer"
assert_contains     "$both" "CHOPI_SAFEHOUSE_FLAGS"          "  -> directing to CHOPI_SAFEHOUSE_FLAGS"
assert_contains     "$both" "--add-dirs-ro"                  "  -> with an example --add-dirs-ro grant"
assert_not_contains "$both" "deep.md"                        "  -> the nested import is NOT listed (unreachable until the outer grant)"
assert_not_contains "$both" "RAN"                            "  -> and does not run the command"

# Granting the outer import -- the link's dir AND the target's, since Seatbelt checks both
# the traversed link node and the kernel-resolved file -- lets the check follow it, which
# surfaces its own nested import.
cfg_imports="$base/config/sandbox-imports.sh"
write_cfg "$cfg_imports" \
    "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs-ro '$base/imports:$base/import-target' )"
both="$(chopi_claude_in "$ws" "$cfg_imports" -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                                     "chopi still refuses: the now-followable import reveals its nested import"
assert_contains     "$both" "$base/import-nested/deep.md"     "  -> listing the nested import"
assert_not_contains "$both" "(imported by $base/CLAUDE.md)"   "  -> the outer, now-readable import is no longer listed"
assert_not_contains "$both" "RAN"                             "  -> and does not run the command"

# With the whole chain granted, the run proceeds.
cfg_imports_all="$base/config/sandbox-imports-all.sh"
write_cfg "$cfg_imports_all" \
    "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs-ro '$base/imports:$base/import-target:$base/import-nested' )"
out="$(chopi_claude_in "$ws" "$cfg_imports_all" -c "cat '$base/imports/linked-import.md' '$base/import-nested/deep.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains "$out" "LINKED_IMPORT_MARKER"      "with the full chain granted the run proceeds"
assert_contains "$out" "NESTED_IMPORT_MARKER"      "  -> the nested import is readable too"
assert_contains "$out" "READ_OK"                   "  -> reads succeed at the as-written paths (how the agent opens them)"

# Undo changes to CLAUDE.md for the following tests
printf 'PARENT_CLAUDE_MARKER\n' > "$base/CLAUDE.md"


# ---------------------------------------------------------------------------
echo "Claude-context handling applies only to claude"
# ---------------------------------------------------------------------------
# The ancestor read grants and the in-sandbox refusal gate exist for Claude Code alone:
# no other command reads context files, so none gets the ancestor read hole opened for
# it, and none may be refused over context it will never load.
out="$(chopi_t /bin/sh -c "cat '$base/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains     "$out" "READ_FAIL"            "an ancestor CLAUDE.md is NOT readable by a non-claude command"
assert_not_contains "$out" "PARENT_CLAUDE_MARKER" "  -> and no content leaks"

# shellcheck disable=SC2016  # $TMPDIR expands in the sandboxed shell, not here
out="$(chopi_t /bin/sh -c 'ls "$TMPDIR"' 2>/dev/null)"
assert_not_contains "$out" "$(profile_prefix "$CHOPI_CLAUDE_CONTEXT_READS_PROFILE")" "no context-reads profile is even built for a non-claude run"
# shellcheck disable=SC2016  # $TMPDIR expands in the sandboxed shell, not here
out="$(chopi_claude -c 'ls "$TMPDIR"' 2>/dev/null)"
assert_contains     "$out" "$(profile_prefix "$CHOPI_CLAUDE_CONTEXT_READS_PROFILE")" "  -> while a claude run gets one"

printf 'PARENT_CLAUDE_MARKER\n@imports/linked-import.md\n' > "$base/CLAUDE.md"
out="$(chopi_t /bin/sh -c 'echo RAN' 2>/dev/null)"; rc=$?
assert_zero     "$rc"        "a non-claude command runs despite an unreadable ancestor @-import"
assert_contains "$out" "RAN" "  -> the command itself runs"
printf 'PARENT_CLAUDE_MARKER\n' > "$base/CLAUDE.md"


# ---------------------------------------------------------------------------
echo "private per-invocation temp dir"
# ---------------------------------------------------------------------------
# chopi exports a freshly-made TMPDIR for each run (safehouse forwards it into the
# sandbox). ALL of chopi's own temporaries (in-sandbox wrapper profiles, isolation and
# hardening profiles, the command's tempfiles) live inside it, so the dir being gone after
# the run IS the cleanup check for every one of them -- the later sections don't re-assert it.
# shellcheck disable=SC2016  # $TMPDIR expands in the sandboxed shell, not here
out="$(chopi_t /bin/sh -c 'echo "SBX_TMPDIR=$TMPDIR"; ls "$TMPDIR"; echo probe > "$TMPDIR/probe.txt" && echo WRITE_OK' 2>/dev/null)"
sbx_tmpdir="$(printf '%s\n' "$out" | sed -n 's/^SBX_TMPDIR=//p')"
case "$sbx_tmpdir" in
    "$TMPDIR"*chopi.*) ok "the sandboxed TMPDIR is a chopi-private dir under the invoking temp dir" ;;
    *) bad "the sandboxed TMPDIR should be a chopi-private dir under '$TMPDIR' (got '$sbx_tmpdir')" ;;
esac
assert_contains "$out" "WRITE_OK"                  "  -> and the sandboxed command can write in it"

# This run's artifacts show up in the in-sandbox listing of $TMPDIR -- the dir is fresh
# and private to the invocation, so their presence pins them as subpaths of it. Guards the
# containment assumption the one-shot cleanup below relies on.
assert_contains "$out" "$(profile_prefix "$CHOPI_IN_SANDBOX_WRAPPER_PROFILE")" "the in-sandbox wrapper profile lives inside the invocation temp dir"

if [ -n "$sbx_tmpdir" ] && [ ! -e "$sbx_tmpdir" ]; then
    ok  "chopi removes the entire invocation temp dir (all temporaries with it) after the run"
else
    bad "chopi should remove the invocation temp dir ('$sbx_tmpdir') after the run"
fi


# ---------------------------------------------------------------------------
echo "chopi refuses to run outside a git worktree root"
# ---------------------------------------------------------------------------
plain_dir="$base/plain"
mkdir -p "$plain_dir"
both="$( ( cd "$plain_dir" && "$repo/bin/chopi" --config "$cfg" -- /bin/sh -c 'echo RAN' ) 2>&1 )"; rc=$?
assert_nonzero      "$rc"                                      "chopi refuses to run in a non-git dir"
assert_contains     "$both" "not the root of a git worktree"   "  -> naming the cause"
assert_not_contains "$both" "RAN"                              "  -> and does not run the command"

ws_subdir="$ws/subdir"
mkdir -p "$ws_subdir"
both="$( ( cd "$ws_subdir" && "$repo/bin/chopi" --config "$cfg" -- /bin/sh -c 'echo RAN' ) 2>&1 )"; rc=$?
assert_nonzero      "$rc"                                      "chopi refuses to run in a subdir of a worktree"
assert_has_line     "$both" "$(realpath "$ws")"                "  -> pointing at the enclosing worktree root"
assert_not_contains "$both" "RAN"                              "  -> and does not run the command"


# ---------------------------------------------------------------------------
echo "in-sandbox wrapper at a git worktree root (injection + command-name detection)"
# ---------------------------------------------------------------------------
wrap_repo="$base/wrap_repo"
make_repo "$wrap_repo"

# "claude" below stands in for the real agent. Both the fake agent and the sh probe
# below run the same body: cat the file named by $1, reporting READ_OK/READ_FAIL.
# shellcheck disable=SC2016 # $1 expands in the sandboxed shell, not here
read_probe='cat "$1" 2>/dev/null && echo READ_OK || echo READ_FAIL'
agentbin="$wrap_repo/agentbin"
mkdir -p "$agentbin"
cat > "$agentbin/claude" <<EOF
#!/bin/sh
[ "\$1" = --append-system-prompt-file ] && shift 2   # chopi's own, ahead of the args below
$read_probe
EOF
chmod +x "$agentbin/claude"

cfg_agent="$base/config/sandbox-agent.sh"
write_cfg "$cfg_agent" \
    "CHOPI_SAFEHOUSE_FLAGS=()" \
    "CHOPI_EXTRA_ENV=( PATH=$agentbin:/usr/bin:/bin:/usr/sbin:/sbin )" \
    "CHOPI_GIT_CONFIG=( chopi.wrapped=wrappedmarker )"
chopi_wrap() { ( cd "$wrap_repo" && "$repo/bin/chopi" --config "$cfg_agent" -- "$@" ); }

# shellcheck disable=SC2016
out="$(chopi_wrap /bin/sh -c 'echo "$GIT_CONFIG_KEY_0=$GIT_CONFIG_VALUE_0"; echo "RELAY_PORT=$CHOPI_GITHUB_RELAY_PORT"; echo "PROXY_LOG=$CHOPI_PROXY_LOG"; git ls-remote --get-url https://github.com/o/r; ls "$TMPDIR"' 2>/dev/null)"
relay_port="$(printf '%s\n' "$out" | sed -n 's/^RELAY_PORT=//p')"
assert_contains "$out" "chopi.wrapped=wrappedmarker"   "a CHOPI_GIT_CONFIG pair reaches the sandboxed command at a worktree root"
assert_contains "$out" "http://127.0.0.1:${relay_port:-?}/o/r"   "  -> and github.com git reroutes to the session's relay in the sandbox"
assert_contains "$out" "PROXY_LOG=$CHOPI_PROXY_LOG_DIR/proxy-" "  -> the sandboxed command is told where its session's proxy log is"
assert_contains "$out" "$(profile_prefix "$CHOPI_IN_SANDBOX_WRAPPER_PROFILE")"  "  -> the in-sandbox wrapper profile is created for the run"
assert_contains "$out" "$CHOPI_CMD_ALIAS_PREFIX"            "  -> as is the command-alias dir"

# The wrapper profile opens the wrapper, the cleanup script, and the libs they source
# (CHOPI_IN_SANDBOX_LIBS) for reading only, and nothing else in chopi's dir.
for f in in-sandbox-wrapper.sh git-protect-cleanup.sh "${CHOPI_IN_SANDBOX_LIBS[@]}"; do
    out="$(chopi_wrap /bin/sh -c "cat '$repo/.internal/$f' >/dev/null 2>&1 && echo READ_OK || echo READ_FAIL; echo x >> '$repo/.internal/$f' 2>/dev/null && echo WRITE_OK || echo WRITE_FAIL" 2>/dev/null)"
    assert_contains     "$out" "READ_OK"   "  -> the in-sandbox wrapper opens $f"
    assert_not_contains "$out" "WRITE_OK"  "  -> and only for reading: $f is not writable"
done
out="$(chopi_wrap /bin/sh -c "cat '$repo/.internal/preflight.sh' >/dev/null 2>&1 && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_eq "$out" "READ_FAIL"                            "  -> but not the rest of chopi's dir"

err="$(chopi_wrap /bin/sh -c 'true' 2>&1 >/dev/null)"
assert_eq "$err" ""                                     "a no-op run leaves stderr empty"

# safehouse appends profiles based on the invoked command's BASENAME. chopi runs the
# sandboxed command through the in-sandbox wrapper (which is argv[0]), so it must present the
# wrapper under the real command's basename to get the needed grants. Test via safehouse's
# `claude` profile, the only one which grants read on ~/.claude.json.*.
marker_file="$HOME/.claude.json.chopi-itest"
printf 'CLAUDE_PROFILE_MARKER\n' > "$marker_file"

out="$(chopi_wrap claude "$marker_file" 2>/dev/null)"
assert_contains "$out" "CLAUDE_PROFILE_MARKER"     "a command's agent profile is selected through the wrapper (real basename reaches safehouse)"
assert_contains "$out" "READ_OK"                   "  -> and the profile's ~/.claude.json.* read grant actually applies in the sandbox"

out="$(chopi_wrap /bin/sh -c "$read_probe" sh "$marker_file" 2>/dev/null)"
assert_not_contains "$out" "CLAUDE_PROFILE_MARKER" "a non-agent basename (sh) selects no profile, so the same file stays unreadable"
assert_contains     "$out" "READ_FAIL"             "  -> and that read is denied"


# ---------------------------------------------------------------------------
echo "safe write targets: authoring and queueing a patch from inside the sandbox"
# ---------------------------------------------------------------------------
swt_repo="$base/swt_repo"
make_repo "$swt_repo"
swt_target="$base/swt_guidelines"
mkdir -p "$swt_target"
printf '# Guidelines\nBe kind.\n' > "$swt_target/Guidelines.md"

cfg_swt="$base/config/sandbox-swt.sh"
write_cfg "$cfg_swt" \
    "CHOPI_SAFE_WRITE_TARGETS=( '$swt_target' )"

swt_repo_real="$(realpath "$swt_repo")"
swt_queue="$CHOPI_PATCH_QUEUE_ROOT/$(path_id "$swt_repo_real")"
swt_slot="$swt_queue/$(path_id "$swt_target")"

out="$(chopi_claude_in "$swt_repo" "$cfg_swt" -c "$probe_prompt" 2>/dev/null)"
assert_contains "$out" '- `'"$swt_target"'`' "claude's system prompt lists the session's safe write targets"
out="$(chopi_codex_in "$swt_repo" "$cfg_swt" 2>/dev/null)"
assert_eq "$(codex_instructions "$out")" "$(codex_developer_instructions "$swt_target")" \
    "Codex's instructions list the session's safe write targets"

# This run's stderr goes into $out rather than the suite's terminal: the run leaves a patch
# queued, and chopi's end-of-run review offer prompts for it whenever stderr is a terminal,
# which would block the suite.
# shellcheck disable=SC2016 # $CHOPI_DIR, $TMPDIR, $CHOPI_SAFE_WRITE_TARGETS and $1 expand in the sandboxed shell
out="$( chopi_in "$swt_repo" "$cfg_swt" /bin/sh -ec '
    echo "TARGETS[$CHOPI_SAFE_WRITE_TARGETS]"
    cp "$1/Guidelines.md" "$TMPDIR/draft"
    printf "Greet warmly.\n" >> "$TMPDIR/draft"
    "$CHOPI_DIR/.internal/chopi-queue-patch.sh" -s "Add a greeting rule" -m "Queued by the integration test." \
        "$1/Guidelines.md" "$TMPDIR/draft" && echo QUEUE_OK
    printf x 2>/dev/null >> "$1/Guidelines.md" && echo DIRECT_WRITE_OK || echo DIRECT_WRITE_FAIL
' sh "$swt_target" 2>&1 )"
assert_contains "$out" "TARGETS[$swt_target]" "the session is told the configured targets"
assert_contains "$out" "QUEUE_OK"          "chopi-queue-patch runs in-sandbox and queues a change to a file the target covers"
assert_contains "$out" "DIRECT_WRITE_FAIL" "  -> while writing the target directly stays denied"
swt_patch="$swt_slot/add-a-greeting-rule.patch"
assert_present "$swt_patch" "the patch landed in the target's slot"
assert_contains "$(cat "$swt_patch" 2>/dev/null)" '+Greet warmly.' "  -> proposing the draft's addition"

swt_linked="$swt_repo/.worktrees/swt_linked"
git -C "$swt_repo" worktree add -q -b swt_linked "$swt_linked"
printf 'Be kind.\n' > "$swt_linked/Guide.md"
cfg_swt_linked="$base/config/sandbox-swt-linked.sh"
write_cfg "$cfg_swt_linked" "CHOPI_SAFE_WRITE_TARGETS=( '$swt_linked/Guide.md' )"
out="$(chopi_in "$swt_linked" "$cfg_swt_linked" /bin/sh -c \
    'printf x 2>/dev/null >> Guide.md && echo DIRECT_WRITE_OK || echo DIRECT_WRITE_FAIL' 2>/dev/null)"
assert_contains "$out" "DIRECT_WRITE_FAIL" \
    "a target inside a linked worktree stays denied write, though the worktree isolation grants the worktree"

# A session with no safe write targets has no queue of its own, but the next review of another
# workspace's queue would still offer a patch it planted there, so even under a grant covering
# the queue root, every queue must stay unwritable to it.
cfg_queue_root="$base/config/sandbox-queue-root.sh"
write_cfg "$cfg_queue_root" "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs '$CHOPI_REAL_HOME/.chopi' )"
swt_patch_orig="$(cat "$swt_patch")"
# Moving the queues away goes last, and is undone should it work, so a regression there fails
# only its own check. They move into the workspace, writable to the session, so that only the pin
# on their source can deny it.
chopi_moved="$ws/chopi-moved"
out="$(chopi_cfg "$cfg_queue_root" /bin/sh -c "
    (echo x > '$swt_slot/planted.patch') 2>/dev/null && echo PLANT_OK || echo PLANT_FAIL
    $(config_tamper "$swt_patch")
    mv '$CHOPI_REAL_HOME/.chopi' '$chopi_moved' 2>/dev/null && echo ROOT_MOVE_OK || echo ROOT_MOVE_FAIL
" 2>/dev/null)"
[ -e "$chopi_moved" ] && mv "$chopi_moved" "$CHOPI_REAL_HOME/.chopi"
assert_tamper_kept "$out" "$swt_patch" "$swt_patch_orig" \
    "another workspace's pending patch, without safe write targets, under a grant covering the queues"
assert_contains "$out" "PLANT_FAIL"     "  -> nor plant another patch in its queue"
assert_contains "$out" "ROOT_MOVE_FAIL" "  -> nor move the queues out from under the deny"

# A session with safe write targets of its own, under the same grant: the root's deny spares its
# slots, and nothing else, neither its records nor other workspaces' slots.
cfg_queue_root_swt="$base/config/sandbox-queue-root-swt.sh"
write_cfg "$cfg_queue_root_swt" \
    "CHOPI_SAFEHOUSE_FLAGS+=( --add-dirs '$CHOPI_REAL_HOME/.chopi' )" \
    "CHOPI_SAFE_WRITE_TARGETS=( '$swt_target' )"
ws_real="$(realpath "$ws")"
ws_queue="$CHOPI_PATCH_QUEUE_ROOT/$(path_id "$ws_real")"
ws_slot="$(slot_dir "$ws_queue" "$swt_target")"
out="$(chopi_cfg "$cfg_queue_root_swt" /bin/sh -c "
    (echo x > '$ws_slot/probe') 2>/dev/null && echo SLOT_WRITE_OK || echo SLOT_WRITE_FAIL
    mkdir '$ws_queue/new-slot' 2>/dev/null && echo NEW_SLOT_OK || echo NEW_SLOT_FAIL
    (echo x > '$swt_slot/planted.patch') 2>/dev/null && echo PLANT_OK || echo PLANT_FAIL
    $(config_tamper "$ws_slot/TARGET")
" 2>/dev/null)"
assert_tamper_kept "$out" "$ws_slot/TARGET" "$swt_target" \
    "its own slot's record, with safe write targets, under a grant covering the queues"
assert_contains "$out" "SLOT_WRITE_OK" "  -> while its own slot stays writable, to queue patches in"
assert_contains "$out" "NEW_SLOT_FAIL" "  -> nor add a slot to its queue"
assert_contains "$out" "PLANT_FAIL"    "  -> nor plant a patch in another workspace's slot"
rm -f "$ws_slot/probe"
out="$(chopi_cfg "$cfg_queue_root_swt" /bin/sh -c "$(config_tamper "$ws_queue/WORKSPACE")" 2>/dev/null)"
assert_tamper_kept "$out" "$ws_queue/WORKSPACE" "$ws_real" \
    "its own queue's record, under the same grant"

# That deny names the queue root as spelled, which Seatbelt matches only if no symlink resolves it
# elsewhere, so a session refuses such a root even without a queue of its own.
mv "$CHOPI_PATCH_QUEUE_ROOT" "$CHOPI_PATCH_QUEUE_ROOT.real"
ln -s "$CHOPI_PATCH_QUEUE_ROOT.real" "$CHOPI_PATCH_QUEUE_ROOT"
out="$(chopi_cfg "$cfg_queue_root" /bin/sh -c "echo RAN" 2>&1)"
rm "$CHOPI_PATCH_QUEUE_ROOT"
mv "$CHOPI_PATCH_QUEUE_ROOT.real" "$CHOPI_PATCH_QUEUE_ROOT"
assert_not_contains "$out" "RAN" "a session without safe write targets refuses a queue root that is a symlink"
assert_contains "$out" "in the patch queue:" "  -> saying so"

# Nor does Seatbelt match a root spelled in another case on disk, which a case-insensitive volume
# (macOS's default) finds all the same.
queue_root_other_case="$(other_case_name "$CHOPI_PATCH_QUEUE_ROOT")"
if [ "$queue_root_other_case" -ef "$CHOPI_PATCH_QUEUE_ROOT" ]; then
    rename_case "$CHOPI_PATCH_QUEUE_ROOT" "$queue_root_other_case"
    out="$(chopi_cfg "$cfg_queue_root" /bin/sh -c "echo RAN" 2>&1)"
    rename_case "$queue_root_other_case" "$CHOPI_PATCH_QUEUE_ROOT"
    assert_not_contains "$out" "RAN" "a session refuses a queue root spelled in another case on disk"
    assert_contains "$out" "in the patch queue:" "  -> saying so"

    # Nor one yet to be made, which a session would make in another case of its name, for the next
    # review to find all the same.
    mv "$CHOPI_PATCH_QUEUE_ROOT" "$base/patch-queue-aside"
    out="$(chopi_cfg "$cfg_queue_root" /bin/sh -c \
        "mkdir -p '$queue_root_other_case/planted' 2>/dev/null && echo PLANT_OK || echo PLANT_FAIL" 2>/dev/null)"
    root_on_disk="$(ls "${CHOPI_PATCH_QUEUE_ROOT%/*}")"
    case "$CHOPI_PATCH_QUEUE_ROOT" in "$base"/*) rm -rf -- "$CHOPI_PATCH_QUEUE_ROOT" ;; esac
    mv "$base/patch-queue-aside" "$CHOPI_PATCH_QUEUE_ROOT"
    assert_contains "$out" "PLANT_FAIL" "a session can't make a queue root yet to be made, in another case of its name"
    assert_contains "$root_on_disk" "patch-queue" "  -> as chopi makes it first, as it spells it"
else
    echo "case-sensitive volume -- skipping the queue root's case-on-disk test"
fi

# The queue's stat-only chain stops below the canonical HOME, leaving HOME itself to safehouse:
# that holds only while safehouse grants metadata on HOME as resolved, not as spelled.
ln -s "$base/home" "$base/home-link"
home_metadata="$(cd "$ws" && HOME="$base/home-link" safehouse --stdout 2>/dev/null \
    | sed -n '/#safehouse-test-id:home-ancestor-metadata#/,/^)$/p')"
assert_contains "$home_metadata" '(literal "'"$base/home"'")' \
    "safehouse grants metadata on a symlinked HOME as resolved, where the queue's chain stops"
rm "$base/home-link"


# ---------------------------------------------------------------------------
echo "chopi refuses when a competing insteadOf would override the GitHub relay routing"
# ---------------------------------------------------------------------------
conflict_repo="$base/conflict_repo"
make_repo "$conflict_repo"
# A local https->ssh rewrite of the same prefix wins the longest-prefix tie against chopi's
# command-scope rewrite, so github git would leave the relay -- the in-sandbox wrapper must
# refuse before running the command.
git -C "$conflict_repo" config url."git@github.com:".insteadOf https://github.com/
both="$( ( cd "$conflict_repo" && "$repo/bin/chopi" --config "$cfg" -- /bin/sh -c 'echo RAN' ) 2>&1 )"; rc=$?
assert_nonzero  "$rc"                                            "chopi refuses at a worktree root when a competing insteadOf overrides the relay routing"
assert_contains "$both" "overrides chopi's GitHub relay routing" "  -> with an informative error naming the cause"
assert_not_contains "$both" "RAN"                                "  -> and does not run the command"


# ---------------------------------------------------------------------------
echo "network confinement"
# ---------------------------------------------------------------------------
# (1) Allowed host THROUGH the proxy -> 200. Needs real connectivity, so gate it on a
# host-side precheck and SKIP (not fail) when offline.
if curl -sS -o /dev/null --max-time 10 "https://$ALLOWED_HOST" 2>/dev/null; then
    code="$(sandbox_curl --max-time 20 "https://$ALLOWED_HOST")"
    assert_eq "$code" "200"                        "allowed host is reachable THROUGH the proxy"
else
    echo "  SKIP allowed-host reachability (no connectivity to $ALLOWED_HOST)"
fi

# (2) Denied host THROUGH the proxy -> refused (smokescreen denies on the rules before
# dialing, so this works offline). Refused == not 200, plus a logged DENY, plus the
# notification path firing (the recording alerter stub).
code="$(sandbox_curl --max-time 20 "https://$DENIED_HOST")"
assert_not_contains "$code" "200"                  "a host not allowed in the rules is refused by the proxy"
if wait_for "$(latest_proxy_log)" "$DENIED_HOST"; then
    ok  "  -> the proxy logged a DENY for $DENIED_HOST"
else
    bad "  -> the proxy did NOT log a DENY for $DENIED_HOST"
fi
if wait_for "$alerter_log" "DENY $DENIED_HOST"; then
    ok  "  -> the denial fired the alerter notification"
else
    bad "  -> the denial did NOT fire the alerter notification"
fi

# (3) A direct outgoing connection that bypasses the proxy is blocked by Seatbelt (offline-safe -- the
# socket never connects). --noproxy '*' overrides the *_PROXY env chopi injects.
code="$(sandbox_curl --max-time 15 --noproxy '*' "https://$ALLOWED_HOST")"
assert_not_contains "$code" "200"                  "a direct outgoing connection bypassing the proxy is blocked by the sandbox"

# (4) Outgoing connections are pinned to the session's proxy ports SPECIFICALLY: any other
# loopback port is blocked by Seatbelt. Offline-safe.
code="$(sandbox_curl --max-time 15 --proxy "http://127.0.0.1:9999" "https://$ALLOWED_HOST")"
assert_not_contains "$code" "200"                  "an outgoing connection to a non-allowlisted loopback port is blocked by the sandbox"

# (5) gh's relay plumbing, end-to-end: chopi writes the http_unix_socket config, exports the gh
# env, and opens the socket's Seatbelt hole -- and the real gh consumes all of it from inside
# the sandbox. GraphQL is denied by the relay itself, so this stays offline-safe: Caddy answers
# the 403 locally, and gh displays the JSON deny message.
# The config's in-sandbox PATH is system-only, so gh (a homebrew tool) must be invoked by
# absolute path, like the other in-sandbox commands; the profile allows reading+exec under /opt.
gh_bin="$(command -v gh)"
api_deny="$(chopi_t "$gh_bin" api graphql -f query='{viewer{login}}' 2>&1)"; rc=$?
assert_nonzero  "$rc"       "in-sandbox gh api graphql is refused"
assert_contains "$api_deny" 'not an allowed API operation' "  -> gh reached the relay through its socket and displays the deny"
assert_contains "$api_deny" 'HTTP 403'                     "  -> as the relay's own 403"

# (6) Each session has a proxy of its own, which another session cannot reach. A first session
# reports its proxy and waits; a second one, started meanwhile, tries going out through it.
handoff="$ws/handoff"; mkdir -p "$handoff"
# shellcheck disable=SC2016  # expands in the sandboxed shell, not here
chopi_t /bin/sh -c 'printf "%s\n" "$HTTP_PROXY" > handoff/proxy;
    for _ in $(seq 1 300); do [ -d handoff ] || exit 0; sleep 0.1; done' >/dev/null 2>&1 &
first_session=$!
for _ in {1..150}; do [ -s "$handoff/proxy" ] && break; sleep 0.1; done
first_proxy="$(cat "$handoff/proxy" 2>/dev/null)"
if [ -n "$first_proxy" ]; then
    # shellcheck disable=SC2016  # expands in the sandboxed shell, not here
    second_proxy="$(chopi_t /bin/sh -c 'printf "%s" "$HTTP_PROXY"' 2>/dev/null)"
    assert_not_contains "$second_proxy" "$first_proxy" "concurrent sessions each get a proxy of their own"
    # The CONNECT's code (curl takes the last -w), as a reachable proxy's deny, 407, leaves
    # http_code at 000 too.
    code="$(sandbox_curl -w '%{http_connect}' --max-time 15 --proxy "$first_proxy" "https://$DENIED_HOST")"
    assert_eq "$code" "000" "  -> and a session cannot reach another session's proxy"
else
    bad "the first session did not report its proxy"
fi
rm -rf "$handoff"
wait "$first_session"

# (7) A session's proxy stops with the session.
first_port="${first_proxy##*:}"
if [ -n "$first_port" ]; then
    for _ in {1..100}; do nc -z 127.0.0.1 "$first_port" 2>/dev/null || break; sleep 0.1; done
    if nc -z 127.0.0.1 "$first_port" 2>/dev/null; then
        bad "a session's proxy keeps running after the session ends (port $first_port)"
    else
        ok "a session's proxy stops with the session"
    fi
fi


# ---------------------------------------------------------------------------
echo "github git public fetch through the relay (end-to-end: sandbox -> relay port -> Caddy -> github.com)"
# ---------------------------------------------------------------------------
if ! curl -sS -o /dev/null --max-time 15 "https://github.com" 2>/dev/null; then
    echo "  SKIP github-through-relay (no host connectivity to github.com)"
else

    relay_repo="$base/relay_repo"
    make_repo "$relay_repo"
    chopi_relay() { ( cd "$relay_repo" && "$repo/bin/chopi" --config "$cfg" -- "$@" ); }

    # A real ls-remote drives GET .../info/refs through the relay to github and streams the refs back.
    refs="$(chopi_relay git ls-remote https://github.com/octocat/Hello-World 2>/dev/null)"
    assert_contains "$refs" "refs/heads/master" "anonymous public fetch of a github repo works through the relay"

    code="$(chopi_relay /usr/bin/curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --noproxy '*' "https://github.com" 2>/dev/null)"
    assert_not_contains "$code" "200"           "a direct (non-relay) connection to github is blocked by the sandbox"
fi


# ---------------------------------------------------------------------------
echo "network config hot reload (edits take effect within a running session)"
# ---------------------------------------------------------------------------
# The proxy polls the network config, and takes up each edit. All of it happens
# within one session, stepped from here: the session runs each probe the test asks for in step
# files -- a curl to a host, or a git ls-remote of a URL.
steps="$ws/steps"; mkdir -p "$steps"
# The session's proxy is given the workspace's own network config, whether or not it exists.
ws_network="$ws_config/$DEFAULT_NETWORK_CONFIG"
# shellcheck disable=SC2016  # expands in the sandboxed shell, not here
chopi_t /bin/sh -c '
    n=1
    while [ -d steps ]; do
        if [ -e "steps/$n.host" ]; then
            /usr/bin/curl -sS -o /dev/null -w "%{$(cat "steps/$n.what")}" --max-time 20 \
                "https://$(cat "steps/$n.host")" > "steps/$n.tmp" 2>/dev/null
        elif [ -e "steps/$n.git" ]; then
            git ls-remote "$(cat "steps/$n.git")" > "steps/$n.tmp" 2>/dev/null
        else
            sleep 0.1
            continue
        fi
        mv "steps/$n.tmp" "steps/$n.out"
        n=$((n + 1))
    done' >/dev/null 2>&1 &
reload_session=$!
reload_step=0

# session_probe WHAT HOST -- have the session curl HOST, setting code to the curl %{WHAT}. Not
# for a $(...): the step count must advance in this shell, or the next probe reads a stale answer.
# The CONNECT response code (http_connect) is the proxy's own verdict on a tunneled host: 200 =
# allowed (and the upstream TCP dial succeeded), 407 = denied by the rules. Unlike http_code it
# does not depend on the full TLS+HTTP exchange with the remote host, which can stall
# mid-connection on a flaky network path (curl then reports 000, indistinguishable from a deny).
session_probe() {
    arity 2
    printf '%s' "$1" > "$steps/$((reload_step + 1)).what"
    run_step host "$2"
}

# session_ls_remote URL -- have the session git ls-remote URL, setting code to its output, as
# session_probe does.
session_ls_remote() {
    arity 1
    run_step git "$1"
}

# run_step KIND CONTENT -- have the session run the next step, of KIND, on CONTENT, setting code to
# its answer. The step file, which the session runs once it exists, is renamed into place whole: a
# redirection would have it exist, empty, before it is written.
run_step() {
    arity 2
    reload_step=$((reload_step + 1))
    local file="$steps/$reload_step.$1"
    printf '%s' "$2" > "$file.part" && mv "$file.part" "$file"
    await_step
}

# await_step -- set code to the session's answer to the last step, or "timeout".
await_step() {
    arity 0
    local _
    for _ in {1..300}; do
        [ -e "$steps/$reload_step.out" ] && { code="$(cat "$steps/$reload_step.out")"; return 0; }
        sleep 0.1
    done
    code="timeout"
}

# The alerter args of the banner notify_reload puts up for a reload of WHAT. The edited file is
# named NAME, and the banner goes to the banner group of config file FILE (see
# reload_banner_group).
#
# usage: reload_banner ok|failed WHAT NAME FILE
reload_banner() {
    local group name="$3"
    group="$(reload_banner_group "$4" "$network" "$ws_network" "$token_key")"
    case "$1" in
        ok)     echo "$2 reloaded --message Your edit to $name took effect --group $group --timeout $NOTIFY_CONFIRM_SECS" ;;
        failed) echo "$2 reload failed --message Your edit to $name did not take effect --group $group --timeout $NOTIFY_ALERT_SECS" ;;
    esac
}

# The session's proxy is up once a probe went through it.
session_probe http_code "$OTHER_DENIED_HOST"
reload_log="$(latest_proxy_log)"
# Where the session takes its GitHub token from. It is part of each banner group's key
# (reload_banner_group).
token_key="$(gh_token_source)"

# (1) Allowing the denied host must lift its denial with no new session; the log confirms the
# reload happened.
printf '  - %s\n' "$DENIED_HOST" >> "$network"
if wait_for "$reload_log" "network config reloaded"; then
    ok "the proxy reloaded the network config after the file changed"
else
    bad "the proxy did NOT log a network config reload after the file changed"
fi
# In the file's group, replacing any failure banner of its, and naming the file: the user's word
# that the edit took effect, with no terminal for the proxy.
network_reloaded_banner="$(reload_banner ok 'network config' "${network##*/}" "$network")"
if wait_for "$alerter_log" "$network_reloaded_banner"; then
    ok "  -> and notifies, briefly, that the edit took effect"
else
    bad "  -> but did NOT notify that the edit took effect"
fi
if curl -sS -o /dev/null --max-time 10 "https://$DENIED_HOST" 2>/dev/null; then
    session_probe http_connect "$DENIED_HOST"
    assert_eq "$code" "200"                        "the previously denied host is now allowed through the proxy"
else
    echo "  SKIP hot-reloaded host reachability (no connectivity to $DENIED_HOST)"
fi

# (2) A broken edit is refused loudly and the previous config stays in effect: hosts not
# on the allowlist stay refused.
printf 'all rules have been broken\n' > "$network"
if wait_for "$reload_log" "NETWORK CONFIG RELOAD FAILED"; then
    ok "a broken edit is logged loudly as a failed reload"
else
    bad "a broken edit did NOT log a failed reload"
fi
# In its own group, so the next DENY banner doesn't replace it before the user sees it.
if wait_for "$alerter_log" "$(reload_banner failed 'network config' "${network##*/}" "$network")"; then
    ok "a broken edit notifies that the edit did not take effect"
else
    bad "a broken edit did NOT notify"
fi
session_probe http_code "$OTHER_DENIED_HOST"
assert_not_contains "$code" "200"                  "after a failed reload the previous config still refuses other hosts"
# ...and the host the last good edit ALLOWED stays allowed.
if curl -sS -o /dev/null --max-time 10 "https://$DENIED_HOST" 2>/dev/null; then
    session_probe http_connect "$DENIED_HOST"
    assert_eq "$code" "200"                        "after a failed reload the previously allowed host stays allowed"
else
    echo "  SKIP still-allowed host reachability (no connectivity to $DENIED_HOST)"
fi

# (3) Fixing the file reloads again.
write_test_network
if wait_for_count "$reload_log" "network config reloaded" 2; then
    ok "the proxy reloaded again once the network config was fixed"
else
    bad "the proxy did NOT reload after the network config was fixed"
fi
# Each successful reload's banner replaces the failure's in the file's group; (1) popped one too.
if wait_for_count "$alerter_log" "$network_reloaded_banner" 2; then
    ok "the fixed config's confirmation replaces the now-stale reload-failure notification"
else
    bad "the fixed config did NOT replace the reload-failure notification"
fi
session_probe http_code "$DENIED_HOST"
assert_not_contains "$code" "200"                  "the restored config refuses the host again"

# On a GitHub allowlist edit, a Caddy on the new config replaces the one serving, on the same
# listeners: the session keeps the port and socket it was confined to. The session's fetch is made
# through them, so its success says the relays serve there.
# relay_fetch WHAT -- assert the session fetches a public repo through the git relay.
relay_fetch() {
    arity 1
    if [ -n "${relay_repo:-}" ]; then
        session_ls_remote https://github.com/octocat/Hello-World
        assert_contains "$code" "refs/heads/master" "$1"
    else
        echo "  SKIP $1 (no host connectivity to github.com)"
    fi
}

# (4) The proxy refuses a broken allowlist entry loudly, and the relays keep serving. A single
# write appends the entry, so no poll sees the file between two writes.
printf 'github_allowlist: [no-slash-here]\n' >> "$network"
if wait_for_count "$reload_log" "NETWORK CONFIG RELOAD FAILED" 2; then
    ok "a broken allowlist entry is logged loudly as a failed reload"
    assert_contains "$(cat "$reload_log")" "needs owner/repo or owner/*" "  -> saying why"
else
    bad "a broken allowlist entry did NOT log a failed reload"
fi
relay_fetch "after a failed reload the relay still serves"

# (5) Fixing the entry reloads the network config, and so does a save with no edit. The relays
# serve on as they were. The allowlist here is empty, so the save doesn't render the relays again.
# For an allowlist with entries, a save with no edit renders them again, taking up a GitHub token
# gh replaced. TestTheRelaysReloadWithTheAllowlist checks that, and so does github-relay-test.sh,
# whose reload_relays relies on it.
write_test_network
if wait_for_count "$reload_log" "network config reloaded" 3; then
    ok "the proxy reloaded once the allowlist entry was fixed"
else
    bad "the proxy did NOT reload after the allowlist entry was fixed"
fi
touch "$network"
if wait_for_count "$reload_log" "network config reloaded" 4; then
    ok "a save with no edit is taken up again"
else
    bad "a save with no edit was NOT taken up again"
fi
relay_fetch "after a save with no edit the session's relay serves, on the port it was confined to"

# (6) The repo's own network config, made mid-session in its config dir, adds to the base one at
# once. Its banner says it is the workspace's. The session started with none.
mkdir -p "$ws_config"
printf 'allowed_domains:\n  - %s\n' "$DENIED_HOST" > "$ws_network"
if wait_for "$reload_log" "workspace network config reloaded"; then
    ok "the proxy took up the workspace's own network config, made mid-session"
else
    bad "the proxy did NOT take up the workspace's own network config, made mid-session"
fi
if wait_for "$alerter_log" "$(reload_banner ok 'workspace network config' "${ws_config##*/}/$DEFAULT_NETWORK_CONFIG" \
    "$ws_network")"; then
    ok "  -> and notifies, naming the workspace's dir"
else
    bad "  -> but did NOT notify, naming the workspace's dir"
fi
if curl -sS -o /dev/null --max-time 10 "https://$DENIED_HOST" 2>/dev/null; then
    session_probe http_connect "$DENIED_HOST"
    assert_eq "$code" "200"                        "the workspace's own network config allows its host"
else
    echo "  SKIP the workspace's host reachability (no connectivity to $DENIED_HOST)"
fi
session_probe http_connect "$OTHER_DENIED_HOST"
assert_eq "$code" "407"                            "  -> and no other"
rm -rf "$ws_config"

rm -rf "$steps"
wait "$reload_session"


# ---------------------------------------------------------------------------
echo "git worktree isolation"
# ---------------------------------------------------------------------------
gitrepo="$base/gitrepo"
cfg_git="$base/config/sandbox-git.sh"
make_repo "$gitrepo"
gitrepo_real="$(realpath "$gitrepo")"
shared_git="$gitrepo_real/.git"
submod="$gitrepo_real/submod"
submod_dotgit="$submod/.git"
root_only="$gitrepo_real/root-only.txt"

printf 'ROOT_ONLY_MARKER\n' > "$root_only"
git -C "$gitrepo" add root-only.txt
git -C "$gitrepo" commit -q -m root-marker

# Default sandbox config comes from sourcing the shipped template,
# so the suite tracks it; the grants and env are re-minimized like the main $cfg's.
write_cfg "$cfg_git" --template "CHOPI_SAFEHOUSE_FLAGS=()"

nested_wt="$gitrepo_real/.worktrees/nested_wt"
nested_wt_admin="$shared_git/worktrees/nested_wt"
external_wt="$base/external_wt"
git -C "$gitrepo" worktree add -q -b sib_wt "$nested_wt"
printf 'NESTED_ONLY_MARKER\n' > "$nested_wt/nested.txt"
git -C "$gitrepo" worktree add -q -b external_wt "$external_wt"
printf 'EXTERNAL_ONLY_MARKER\n' > "$external_wt/ext.txt"

chopi_main() { ( cd "$gitrepo" && "$repo/bin/chopi" --config "$cfg_git" -- "$@" ); }

workdir="$(chopi_main /bin/sh -c 'pwd' 2>/dev/null)"
assert_eq "$workdir" "$gitrepo_real"                    "the command runs with the repo root as its workdir"

# Verify isolation
out="$(chopi_main /bin/sh -c "cat '$nested_wt/nested.txt' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "NESTED_ONLY_MARKER"   "a nested sibling worktree's files are NOT readable"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"
chopi_main /bin/sh -c "echo x > '$nested_wt/evil.txt'" >/dev/null 2>&1
assert_absent "$nested_wt/evil.txt" "a write into a nested sibling worktree is denied (no file created)"
out="$(chopi_main /bin/sh -c "cat '$external_wt/ext.txt' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "EXTERNAL_ONLY_MARKER"  "an external worktree's files are NOT readable (safehouse's read grant is undone)"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"

# git keeps working in the isolated worktree
out="$(chopi_main /bin/sh -c 'echo CHG > ./main-commit.txt && git add main-commit.txt && git commit -q -m maincommit && echo COMMIT_OK' 2>/dev/null)"
assert_contains "$out" "COMMIT_OK"                 "a commit in the main worktree succeeds"
# A PARTIAL (pathspec-limited) commit builds its temp index at .git/next-index-<pid>,
# not index.lock -- a separate write hole that is easy to miss.
out="$(chopi_main /bin/sh -c 'echo one > ./partial.txt && git add partial.txt && git commit -q -m addpartial && echo two >> ./partial.txt && git commit -q -m partial -- partial.txt && echo PARTIAL_OK' 2>/dev/null)"
assert_contains "$out" "PARTIAL_OK"                "a pathspec-limited commit succeeds (the next-index temp-index hole)"
out="$(chopi_main /bin/sh -c 'git tag chopi-main-probe && echo TAG_OK' 2>/dev/null)"
assert_contains "$out" "TAG_OK"                    "a ref write succeeds"
out="$(chopi_main /bin/sh -c 'echo dirty >> ./main-commit.txt && git stash push -q -m t && git stash pop -q && echo STASH_OK' 2>/dev/null)"
assert_contains "$out" "STASH_OK"                  "git stash push/pop succeed"


# ---------------------------------------------------------------------------
echo "git internals hardening"
# ---------------------------------------------------------------------------
for var in "${allow_git_file_protocol[@]}"; do export "${var?}"; done

# A path submodule, to prove submodule work survives the .git write-allowlist (file-protocol
# allowed via the GIT_CONFIG_* env exported above). It carries its OWN submodule, so the
# repo gets a NESTED chain (gitrepo -> submod -> nested): the protections must lock down
# BOTH levels, and in-sandbox submodule work must still succeed at BOTH.
nested_src="$base/nested-src"
make_repo "$nested_src"
printf 'NESTED_MARKER\n' > "$nested_src/nested.txt"
git -C "$nested_src" add nested.txt
git -C "$nested_src" commit -q -m nested

submod_src="$base/submod-src"
make_repo "$submod_src"
printf 'SUBMODULE_MARKER\n' > "$submod_src/sub.txt"
git -C "$submod_src" add sub.txt
git -C "$submod_src" submodule add -q "$nested_src" nested
git -C "$submod_src" commit -q -m 'sub + nested submodule'
git -C "$gitrepo" submodule add -q "$submod_src" submod
git -C "$gitrepo" commit -q -m 'add submodule'

# Verify git is functional under hardening
git -C "$gitrepo" checkout -q -- .
mainbr="$(git -C "$gitrepo" symbolic-ref --short HEAD)"
git -C "$gitrepo" checkout -q -b mainpick
printf 'mp1\n' > "$gitrepo/mp1.txt"; git -C "$gitrepo" add mp1.txt; git -C "$gitrepo" commit -q -m mp1
printf 'mp2\n' > "$gitrepo/mp2.txt"; git -C "$gitrepo" add mp2.txt; git -C "$gitrepo" commit -q -m mp2
mpick1="$(git -C "$gitrepo" rev-parse HEAD~1)"
mpick2="$(git -C "$gitrepo" rev-parse HEAD)"
git -C "$gitrepo" checkout -q "$mainbr"
out="$(chopi_main /bin/sh -c "git cherry-pick $mpick1 $mpick2 && echo PICK_OK" 2>/dev/null)"
assert_contains "$out" "PICK_OK"                   "a multi-commit cherry-pick succeeds in the main worktree (sequencer + CHERRY_PICK_HEAD)"
out="$(chopi_main /bin/sh -c 'git rebase -f HEAD~2 && echo REBASE_OK' 2>/dev/null)"
assert_contains "$out" "REBASE_OK"                 "a rebase succeeds (merge backend: ORIG_HEAD/REBASE_HEAD + rebase-merge/)"
out="$(chopi_main /bin/sh -c 'git rebase --apply -f HEAD~2 && echo APPLY_OK' 2>/dev/null)"
assert_contains "$out" "APPLY_OK"                  "  -> and with --apply (rebase-apply/ + the rebased-patches spool)"

# Sparse-checkout works end to end, info/attributes and info/exclude beside it stay denied.
sparse_checkout="$shared_git/info/sparse-checkout"
git -C "$gitrepo" config core.sparseCheckout true
out="$(chopi_main /bin/sh -c "printf '/*\n!/mp1.txt\n' > '$sparse_checkout' && git sparse-checkout reapply && test ! -f mp1.txt && echo SPARSE_OK" 2>/dev/null)"
assert_contains "$out" "SPARSE_OK"                 "a sparse checkout works via the writable sparse-checkout file in the shared info/"
assert_absent "$gitrepo_real/mp1.txt" "  -> the excluded file is really pruned from the main worktree"
out="$(chopi_main /bin/sh -c "printf '/*\n' > '$sparse_checkout' && git sparse-checkout reapply && test -f mp1.txt && rm '$sparse_checkout' && echo RESTORE_OK" 2>/dev/null)"
assert_contains "$out" "RESTORE_OK"                "  -> widening the patterns restores it, and the file is removable"
git -C "$gitrepo" config --unset core.sparseCheckout
chopi_main /bin/sh -c "echo '* filter=evil' > '$shared_git/info/attributes'" >/dev/null 2>&1
assert_absent "$shared_git/info/attributes" "writing the shared .git/info/attributes is denied (no file created)"

# Verify exec surface is set to read-only
config_before="$(cat "$shared_git/config")"
chopi_main /bin/sh -c "echo pwn > '$shared_git/hooks/post-commit'" >/dev/null 2>&1
assert_absent "$shared_git/hooks/post-commit" "planting a hook in the shared .git/hooks is denied (no file created)"
chopi_main git config core.hooksPath /tmp/evil >/dev/null 2>&1
assert_eq "$(cat "$shared_git/config")" "$config_before" \
                                                   "the shared .git/config cannot be written from the sandbox"

# A submodule in the main tree: its gitdir (.git/modules/...) keeps its data holes, so
# in-sandbox submodule commits work, while its exec surface stays read-only.
out="$(chopi_main /bin/sh -c 'cd submod && echo more >> sub.txt && git add sub.txt && git commit -q -m mainsub && echo SUBCOMMIT_OK' 2>/dev/null)"
assert_contains "$out" "SUBCOMMIT_OK"              "a commit inside the main tree's submodule succeeds"
main_sub_gitdir="$(realpath "$(git -C "$submod" rev-parse --absolute-git-dir)")"
main_sub_dotgit_before="$(cat "$submod_dotgit")"
chopi_main /bin/sh -c "echo 'gitdir: /tmp/evil' > '$submod_dotgit'" >/dev/null 2>&1
chopi_main /bin/sh -c "echo pwn > '$main_sub_gitdir/hooks/post-checkout'"          >/dev/null 2>&1
assert_eq "$(cat "$submod_dotgit")" "$main_sub_dotgit_before" \
                                                   "the submodule's .git pointer file cannot be rewritten from the sandbox"
assert_absent "$main_sub_gitdir/hooks/post-checkout" "planting a hook in the submodule's gitdir is denied (no file created)"

# A sibling worktree's admin dir stays unwritable (only holes for the MAIN checkout
# state were poked).
chopi_main /bin/sh -c "echo x > '$nested_wt_admin/config.worktree'" >/dev/null 2>&1
if [ -s "$nested_wt_admin/config.worktree" ]; then
    bad "writing a sibling worktree's admin dir is denied (file must stay empty/absent)"
else
    ok  "writing a sibling worktree's admin dir is denied"
fi


# -----------------------------------------------------------------------
echo "git protections (submodule root)"
# -----------------------------------------------------------------------
# Run chopi from INSIDE the superproject's submodule: the submodule root is the main
# worktree of its own repo, whose shared git dir (.git/modules/submod) lives OUTSIDE
# the workspace -- chopi allows it, git must work against it, its exec surface stays
# read-only, and the superproject stays out of reach. The nested submodule is initialized
# first (unsandboxed) so the one-level-down checks below have a populated chain.
git -C "$submod" submodule update --init --recursive >/dev/null 2>&1
chopi_sub() { ( cd "$submod" && "$repo/bin/chopi" --config "$cfg_git" -- "$@" ); }
sub_main_gitdir="$(realpath "$(git -C "$submod" rev-parse --absolute-git-dir)")"

top="$(chopi_sub git rev-parse --show-toplevel 2>/dev/null)"
assert_eq "$top" "$submod"                         "git resolves the submodule root as its toplevel (module gitdir readable)"

out="$(chopi_sub /bin/sh -c 'echo CHG > ./subroot.txt && git add subroot.txt && git commit -q -m subroot && echo COMMIT_OK' 2>/dev/null)"
assert_contains "$out" "COMMIT_OK"                 "a commit at the submodule root succeeds (module gitdir data paths writable)"

# The superproject's working tree and its own .git internals are not granted; only
# the module gitdir subtree is.
out="$(chopi_sub /bin/sh -c "cat '$root_only' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "ROOT_ONLY_MARKER"      "the superproject's working files are NOT readable"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"
out="$(chopi_sub /bin/sh -c "cat '$shared_git/config' >/dev/null 2>&1 && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains     "$out" "READ_FAIL"             "the superproject's .git/config is NOT readable"
chopi_sub /bin/sh -c "echo x > '$gitrepo_real/super-evil.txt'" >/dev/null 2>&1
assert_absent "$gitrepo_real/super-evil.txt" "a write into the superproject's tree is denied (no file created)"

# The submodule's own exec surface: its .git pointer file, the module config, the
# module hooks/ -- all repointable-into-unsandboxed-execution, all read-only.
sub_dotgit_before="$(cat "$submod_dotgit")"
sub_cfg_before="$(cat "$sub_main_gitdir/config")"
chopi_sub /bin/sh -c "echo 'gitdir: /tmp/evil' > '$submod_dotgit'" >/dev/null 2>&1
chopi_sub git config core.hooksPath /tmp/evil >/dev/null 2>&1
chopi_sub /bin/sh -c "echo pwn > '$sub_main_gitdir/hooks/post-commit'" >/dev/null 2>&1
assert_eq "$(cat "$submod_dotgit")" "$sub_dotgit_before" \
                                                   "the submodule's .git pointer file cannot be rewritten from the sandbox"
assert_eq "$(cat "$sub_main_gitdir/config")" "$sub_cfg_before" \
                                                   "the module config cannot be written (git config denied)"
assert_absent "$sub_main_gitdir/hooks/post-commit" "planting a hook in the module gitdir is denied (no file created)"

# One level down, the submodule's OWN submodule gets the usual treatment: data paths
# writable (a commit works), exec surface pinned.
out="$(chopi_sub /bin/sh -c 'cd nested && echo more >> nested.txt && git add nested.txt && git -c user.email=w@t.t -c user.name=w commit -q -m subnested && echo NESTEDCOMMIT_OK' 2>/dev/null)"
assert_contains "$out" "NESTEDCOMMIT_OK"           "a commit in the submodule's own nested submodule succeeds"
nested_gd="$(realpath "$(git -C "$submod/nested" rev-parse --absolute-git-dir)")"
chopi_sub /bin/sh -c "echo pwn > '$nested_gd/hooks/post-commit'" >/dev/null 2>&1
assert_absent "$nested_gd/hooks/post-commit" "planting a hook in the nested submodule's gitdir is denied (no file created)"


# -----------------------------------------------------------------------
echo "git protections (separate-git-dir root)"
# -----------------------------------------------------------------------
sgdrepo="$base/sgdrepo"; sgdgit="$base/sgdrepo-git"
make_repo "$sgdrepo" --separate-git-dir "$sgdgit"
sgdrepo_real="$(realpath "$sgdrepo")"
sgdgit_real="$(realpath "$sgdgit")"
sgd_dotgit="$sgdrepo_real/.git"
chopi_sgd() { ( cd "$sgdrepo" && "$repo/bin/chopi" --config "$cfg_git" -- "$@" ); }

out="$(chopi_sgd /bin/sh -c 'echo CHG > ./sgd.txt && git add sgd.txt && git commit -q -m sgd && echo COMMIT_OK' 2>/dev/null)"
assert_contains "$out" "COMMIT_OK"                 "a commit at a separate-git-dir root succeeds (detached gitdir writable on data paths)"

sgd_dotgit_before="$(cat "$sgd_dotgit")"
chopi_sgd /bin/sh -c "echo 'gitdir: /tmp/evil' > '$sgd_dotgit'" >/dev/null 2>&1
chopi_sgd /bin/sh -c "echo pwn > '$sgdgit_real/hooks/post-commit'" >/dev/null 2>&1
assert_eq "$(cat "$sgd_dotgit")" "$sgd_dotgit_before" \
                                                   "the root's .git pointer file cannot be rewritten from the sandbox"
assert_absent "$sgdgit_real/hooks/post-commit" "planting a hook in the detached gitdir is denied (no file created)"


# ---------------------------------------------------------------------------
echo "git protections (--worktree)"
# ---------------------------------------------------------------------------
nested_wt2="$gitrepo_real/.worktrees/nested_wt2"
nested_wt2_admin="$shared_git/worktrees/nested_wt2"
nested_wt2_sub="$nested_wt2/submod"
cfg_wt="$base/config/sandbox-wt.sh"

dummy_origin="$(mktemp -d "$TMPDIR/chopi-itest-origin.XXXXXX")"
git init -q --bare "$dummy_origin"
git -C "$gitrepo" remote add origin "$dummy_origin"

# Two commits on a side branch to cherry-pick later
mainbr="$(git -C "$gitrepo" symbolic-ref --short HEAD)"
git -C "$gitrepo" checkout -q -b pickable
printf 'p1\n' > "$gitrepo/p1.txt"; git -C "$gitrepo" add p1.txt; git -C "$gitrepo" commit -q -m p1
printf 'p2\n' > "$gitrepo/p2.txt"; git -C "$gitrepo" add p2.txt; git -C "$gitrepo" commit -q -m p2
pick1="$(git -C "$gitrepo" rev-parse HEAD~1)"
pick2="$(git -C "$gitrepo" rev-parse HEAD)"
git -C "$gitrepo" checkout -q "$mainbr"

write_cfg "$cfg_wt" --template "CHOPI_SAFEHOUSE_FLAGS=( --add-dirs-ro '$claudebin' )"

chopi_wt() { ( cd "$gitrepo" && "$repo/bin/chopi" --worktree nested_wt2 --config "$cfg_wt" -- "$@" ); }

# The worktree run as the stand-in agent, for the Claude-context cases (see chopi_claude).
chopi_wt_claude() { chopi_wt "$claude_shim" "$@"; }

workdir_wt="$(chopi_wt /bin/sh -c 'pwd' 2>/dev/null)"
assert_eq "$workdir_wt" "$nested_wt2"                             "the command runs with the worktree as its workdir"

chopi_wt /bin/sh -c 'echo HELLO > ./ws-file.txt' >/dev/null 2>&1
assert_eq "$(cat "$nested_wt2/ws-file.txt" 2>/dev/null)" "HELLO" \
                                                   "a write inside the worktree lands in the worktree"

# The root repo's working tree is unreadable from the worktree.
out="$(chopi_wt /bin/sh -c "cat '$root_only' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "ROOT_ONLY_MARKER"      "the root repo's working files are NOT readable from the worktree"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"
out="$(chopi_wt /bin/sh -c "stat -f '%z' '$root_only' >/dev/null 2>&1 && echo STAT_OK || echo STAT_FAIL" 2>/dev/null)"
assert_contains     "$out" "STAT_FAIL"             "the root repo's file METADATA is not readable either"
# ...and unwritable.
chopi_wt /bin/sh -c "echo x > '$gitrepo_real/root-evil.txt'" >/dev/null 2>&1
assert_absent "$gitrepo_real/root-evil.txt" "a write into the root repo's working tree is denied"

# A sibling worktree nested under the repo root is unreadable.
out="$(chopi_wt /bin/sh -c "cat '$nested_wt/nested.txt' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "NESTED_ONLY_MARKER"   "a sibling worktree's working files are NOT readable"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"
# ...and unwritable.
chopi_wt /bin/sh -c "echo x > '$nested_wt/nested-evil.txt'" >/dev/null 2>&1
assert_absent "$nested_wt/nested-evil.txt" "a write into a sibling worktree is denied"

# An external worktree is unreadable too.
out="$(chopi_wt /bin/sh -c "cat '$external_wt/ext.txt' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "EXTERNAL_ONLY_MARKER"  "an external (outside-the-repo) worktree's files are NOT readable"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"
# ...and unwritable.
chopi_wt /bin/sh -c "echo x > '$external_wt/ext-evil.txt'" >/dev/null 2>&1
assert_absent "$external_wt/ext-evil.txt" "a write into an external worktree is denied"

# A Claude context file above the repo root stays readable from the worktree (e.g. a developer-dir
# CLAUDE.md meant for every repo beneath it), but the repo root's own copy are unreadable.
printf 'ABOVE_REPO_CLAUDE_MARKER\n' > "$base/CLAUDE.md"          # $base is the repo's parent dir
printf 'REPO_ROOT_CLAUDE_MARKER\n'  > "$gitrepo_real/CLAUDE.md"
out="$(chopi_wt_claude -c "cat '$base/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains "$out" "ABOVE_REPO_CLAUDE_MARKER"  "a CLAUDE.md ABOVE the repo root is readable from the worktree"
out="$(chopi_wt_claude -c "cat '$gitrepo_real/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "REPO_ROOT_CLAUDE_MARKER" "the repo root's OWN CLAUDE.md is NOT readable from the worktree (isolation wins)"
assert_contains     "$out" "READ_FAIL"             "  -> and that read fails"

# Isolation covers the whole enclosing working tree, not just the root: an ancestor
# context file BETWEEN the repo root and the worktree is unreadable too.
printf 'MID_REPO_CLAUDE_MARKER\n' > "$gitrepo_real/.worktrees/CLAUDE.md"
out="$(chopi_wt_claude -c "cat '$gitrepo_real/.worktrees/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "MID_REPO_CLAUDE_MARKER" "a CLAUDE.md in a repo subdir ABOVE the worktree is NOT readable from the worktree"
assert_contains     "$out" "READ_FAIL"              "  -> and that read fails"

# Every context filename gets the same treatment, so .claude/CLAUDE.md is covered too.
mkdir -p "$base/.claude" "$gitrepo_real/.claude"
printf 'ABOVE_REPO_DOTCLAUDE_MARKER\n' > "$base/.claude/CLAUDE.md"
printf 'REPO_ROOT_DOTCLAUDE_MARKER\n'  > "$gitrepo_real/.claude/CLAUDE.md"
out="$(chopi_wt_claude -c "cat '$base/.claude/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_contains "$out" "ABOVE_REPO_DOTCLAUDE_MARKER"  "a .claude/CLAUDE.md ABOVE the repo root is readable from the worktree"
out="$(chopi_wt_claude -c "cat '$gitrepo_real/.claude/CLAUDE.md' && echo READ_OK || echo READ_FAIL" 2>/dev/null)"
assert_not_contains "$out" "REPO_ROOT_DOTCLAUDE_MARKER" "the repo root's OWN .claude/CLAUDE.md is NOT readable from the worktree (isolation wins)"
assert_contains     "$out" "READ_FAIL"                "  -> and that read fails"

# All those denied in-repo context files (root and mid-repo) exist right now, yet none
# gate the run: a blind denial with no visible link is chopi's own isolation at work.
out="$(chopi_wt_claude -c 'echo RAN' 2>/dev/null)"; rc=$?
assert_zero     "$rc"        "denied in-repo ancestor context files do NOT refuse the worktree run"
assert_contains "$out" "RAN" "  -> the command runs"

# An unreadable symlinked context file ABOVE the repo root, by contrast, refuses the
# run: resolving the link and granting its target's read is the user's to do.
printf 'x\n' > "$base/wt-link-target.md"
rm "$base/CLAUDE.md"
ln -s "$base/wt-link-target.md" "$base/CLAUDE.md"
both="$(chopi_wt_claude -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"   "an unreadable symlinked CLAUDE.md above the repo root refuses the worktree run"
assert_contains     "$both" "$base/wt-link-target.md  (symlink target of $base/CLAUDE.md)" "  -> naming the resolved target and the link it came from"
assert_not_contains "$both" "RAN"                                          "  -> and does not run the command"
# Undo for the following tests.
rm "$base/CLAUDE.md"
printf 'ABOVE_REPO_CLAUDE_MARKER\n' > "$base/CLAUDE.md"

# An @-import pointing INSIDE the enclosing repo is denied by the worktree isolation,
# which no user grant can win. The run is unconditionally refused, because this case
# is unrealistic; but at least mention the possibility in the refusal message.
printf 'IN_REPO_IMPORT_MARKER\n' > "$gitrepo_real/team-conventions.md"
printf 'ABOVE_REPO_CLAUDE_MARKER\n@%s/team-conventions.md\n' "$gitrepo_real" > "$base/CLAUDE.md"
both="$(chopi_wt_claude -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                                                                      "an isolation-denied in-repo @-import refuses the worktree run"
assert_contains     "$both" "$gitrepo_real/team-conventions.md  (imported by $base/CLAUDE.md)" "  -> listing it with its importer"
assert_contains     "$both" "a grant cannot cover an @-import"                                 "  -> and noting that a grant can't fix an isolation-zone import"
assert_not_contains "$both" "RAN"                                                              "  -> and does not run the command"

# An ungranted @-import OUTSIDE the repo also refuses the worktree run; there, the user
# can grant the missing dir.
mkdir -p "$base/wt-notes"
printf 'x\n' > "$base/wt-notes/style.md"
printf 'ABOVE_REPO_CLAUDE_MARKER\n@%s/wt-notes/style.md\n' "$base" > "$base/CLAUDE.md"
both="$(chopi_wt_claude -c 'echo RAN' 2>&1)"; rc=$?
assert_nonzero      "$rc"                                                            "an ungranted above-the-repo @-import still refuses the worktree run"
assert_contains     "$both" "$base/wt-notes/style.md  (imported by $base/CLAUDE.md)" "  -> listing it with its importer"
assert_not_contains "$both" "RAN"                                                    "  -> and does not run the command"

# Undo for the following tests.
rm "$gitrepo_real/team-conventions.md"
printf 'ABOVE_REPO_CLAUDE_MARKER\n' > "$base/CLAUDE.md"

# The two appended protection profiles (isolation + hardening) are unreadable.
# shellcheck disable=SC2016
probe='n=$(ls "$TMPDIR" 2>/dev/null | grep -cE "^chopi-git-(isolate|harden)\.")
echo "PROTECTION_COUNT=$n"
for f in $(ls "$TMPDIR" 2>/dev/null | grep -E "^chopi-git-(isolate|harden)\."); do
  cat "$TMPDIR/$f" 2>/dev/null && echo READ_OK || echo READ_FAIL
  echo x >> "$TMPDIR/$f" 2>/dev/null && echo WRITE_OK || echo WRITE_FAIL
done'
out="$(chopi_wt /bin/sh -c "$probe" 2>/dev/null)"
assert_contains     "$out" "PROTECTION_COUNT=2"    "both protection profiles (isolation + hardening) exist while the command runs"
assert_not_contains "$out" "READ_OK"               "the command cannot read the protection profiles that sandbox it"
assert_not_contains "$out" "isolate the command to the worktree" \
                                                   "  -> and none of the isolation profile's contents leak"
assert_not_contains "$out" "harden the git internals" \
                                                   "  -> nor the hardening profile's"
# ...and unwritable.
assert_not_contains "$out" "WRITE_OK"              "the command cannot write to the protection profiles either"

# git still works inside the isolated worktree
top="$(chopi_wt git rev-parse --show-toplevel 2>/dev/null)"
assert_eq "$top" "$nested_wt2"                     "git resolves the worktree as its toplevel"
out="$(chopi_wt /bin/sh -c 'git tag chopi-probe && echo TAG_OK' 2>/dev/null)"
assert_contains "$out" "TAG_OK"                    "git can write a ref into the shared .git from inside the sandbox"
assert_has_line "$(git -C "$gitrepo" tag)" chopi-probe "  -> and the tag really landed in the repo"

# Re-running the same NAME reuses the existing worktree rather than failing.
out="$(chopi_wt /bin/sh -c 'echo REUSED' 2>/dev/null)"
assert_eq "$out" "REUSED"                          "re-running --worktree reuses the existing worktree and runs there"

# -- The shared .git is READABLE but code-execution paths are NOT WRITABLE ---------------
config_before="$(cat "$shared_git/config")"

chopi_wt /bin/sh -c "echo pwn > '$shared_git/hooks/post-checkout'" >/dev/null 2>&1
assert_absent "$shared_git/hooks/post-checkout" "planting a hook in the shared .git/hooks is denied (no file created)"

# `git config` from the linked worktree targets the shared .git/config (no
# extensions.worktreeConfig here), so it is denied and the file stays byte-identical.
chopi_wt git config core.hooksPath /tmp/evil >/dev/null 2>&1

# An [include]/[includeIf] path= in a pre-existing config could point at any of these;
# leaving them writable would reopen the hole. All are under the default write-deny.
chopi_wt /bin/sh -c "echo x > '$shared_git/config.local'"    >/dev/null 2>&1
chopi_wt /bin/sh -c "echo '* filter=evil' > '$shared_git/info/attributes'" >/dev/null 2>&1
for f in config.local info/attributes; do
    assert_absent "$shared_git/$f" "writing shared .git/$f is denied (no file created)"
done

# A sibling worktree's admin dir is denied
chopi_wt /bin/sh -c "echo x > '$nested_wt_admin/config.worktree'" >/dev/null 2>&1
if [ -s "$nested_wt_admin/config.worktree" ]; then
    bad "writing a sibling worktree's admin dir is denied (file must stay empty/absent)"
else
    ok  "writing a sibling worktree's admin dir is denied"
fi

# The gitdir pointers that unsandboxed git follows are read-only
wt_dotgit="$nested_wt2/.git"
wt_commondir="$nested_wt2_admin/commondir"
dotgit_before="$(cat "$wt_dotgit")"
commondir_before="$(cat "$wt_commondir")"
chopi_wt /bin/sh -c "echo 'gitdir: /tmp/evil-admin' > '$wt_dotgit'"   >/dev/null 2>&1
chopi_wt /bin/sh -c "echo '/tmp/evil-common' > '$wt_commondir'"       >/dev/null 2>&1
assert_eq "$(cat "$wt_dotgit")" "$dotgit_before" \
                                                   "the worktree's own .git pointer file cannot be rewritten from the sandbox"
assert_eq "$(cat "$wt_commondir")" "$commondir_before" \
                                                   "the admin dir's commondir shared-dir pointer cannot be rewritten from the sandbox"

# Submodules in the worktree similarly have their code-execution surface write-denied
for sub_main_wt in "$nested_wt2_sub" "$nested_wt2_sub/nested"; do
    sub_rel="${sub_main_wt#"$nested_wt2/"}"
    sub_gitdir="$(realpath "$(git -C "$sub_main_wt" rev-parse --absolute-git-dir 2>/dev/null)" 2>/dev/null)"
    sub_dotgit_before="$(cat "$sub_main_wt/.git")"
    sub_config_before="$(cat "$sub_gitdir/config")"
    chopi_wt /bin/sh -c "echo 'gitdir: /tmp/evil' > '$sub_main_wt/.git'"    >/dev/null 2>&1
    chopi_wt /bin/sh -c "printf '[core]\n' > '$sub_gitdir/config'"              >/dev/null 2>&1
    chopi_wt /bin/sh -c "echo pwn > '$sub_gitdir/hooks/post-checkout'"          >/dev/null 2>&1
    assert_eq "$(cat "$sub_main_wt/.git")" "$sub_dotgit_before" \
                                                   "submodule '$sub_rel': its .git pointer file cannot be rewritten from the sandbox"
    assert_eq "$(cat "$sub_gitdir/config")" "$sub_config_before" \
                                                   "submodule '$sub_rel': its gitdir config cannot be written from the sandbox"
    assert_absent "$sub_gitdir/hooks/post-checkout" "submodule '$sub_rel': planting a hook in its gitdir is denied (no file created)"
done

# Legitimate git flows still work
out="$(chopi_wt /bin/sh -c 'echo CHG > ./commitme.txt && git add commitme.txt && git commit -q -m wtcommit && echo COMMIT_OK' 2>/dev/null)"
assert_contains "$out" "COMMIT_OK"                 "a commit inside the worktree succeeds"

out="$(chopi_wt /bin/sh -c 'git push 2>&1 && echo PUSH_OK' 2>/dev/null)"
assert_contains "$out" "PUSH_OK"                   "bare git push (pre-recorded upstream) succeeds from the sandbox"
git -C "$dummy_origin" rev-parse --verify --quiet refs/heads/nested_wt2 >/dev/null
assert_zero "$?" "  -> and the branch landed in the origin"

# branch create/delete writes refs with a packed backend.
out="$(chopi_wt /bin/sh -c 'git pack-refs --all && git branch tmpbr && git branch -d tmpbr && echo PACK_OK' 2>/dev/null)"
assert_contains "$out" "PACK_OK"                   "pack-refs + branch create/delete succeed"

out="$(chopi_wt /bin/sh -c "git cherry-pick $pick1 $pick2 && echo PICK_OK" 2>/dev/null)"
assert_contains "$out" "PICK_OK"                   "a multi-commit cherry-pick succeeds"

out="$(chopi_wt /bin/sh -c 'echo dirty >> ./commitme.txt && git stash push -q -m t && git stash pop -q && echo STASH_OK' 2>/dev/null)"
assert_contains "$out" "STASH_OK"                  "git stash push/pop succeed"

out="$(chopi_wt /bin/sh -c 'cd submod && echo more >> sub.txt && git add sub.txt && git -c user.email=w@t.t -c user.name=w commit -q -m subchg && echo SUBCOMMIT_OK' 2>/dev/null)"
assert_contains "$out" "SUBCOMMIT_OK"              "a commit inside an initialized submodule succeeds"

out="$(chopi_wt /bin/sh -c 'cd submod/nested && echo more >> nested.txt && git add nested.txt && git -c user.email=w@t.t -c user.name=w commit -q -m nestedchg && echo NESTEDCOMMIT_OK' 2>/dev/null)"
assert_contains "$out" "NESTEDCOMMIT_OK"           "a commit inside the NESTED submodule succeeds too"

# `git submodule update` is expected to fail loudly with the config untouched
sub_cfg="$(realpath "$(git -C "$nested_wt2_sub" rev-parse --absolute-git-dir)")/config"
sub_cfg_before="$(cat "$sub_cfg")"
out="$(chopi_wt git submodule update 2>&1 >/dev/null)"; rc=$?
assert_nonzero "$rc" "in-sandbox git submodule update fails"
assert_contains "$out" "core.worktree"             "  -> naming the denied core.worktree write"
assert_eq "$(cat "$sub_cfg")" "$sub_cfg_before"    "  -> and the submodule's config is untouched"

# Host-forwarded git config (safehouse --env-pass) survives, and overridable by CHOPI_GIT_CONFIG
cfg_envpass="$base/config/sandbox-envpass.sh"
write_cfg "$cfg_envpass" --template \
    "CHOPI_SAFEHOUSE_FLAGS=( --enable xcode --env-pass GIT_CONFIG_COUNT,GIT_CONFIG_KEY_0,GIT_CONFIG_VALUE_0,GIT_CONFIG_KEY_1,GIT_CONFIG_VALUE_1,GIT_CONFIG_KEY_2,GIT_CONFIG_VALUE_2 )" \
    "CHOPI_GIT_CONFIG=( chopi.conflict=fromconfig )"
chopi_ep() { ( cd "$gitrepo" && env \
    GIT_CONFIG_COUNT=3 \
    GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always \
    GIT_CONFIG_KEY_1=chopi.hostpassed GIT_CONFIG_VALUE_1=hostmarker \
    GIT_CONFIG_KEY_2=chopi.conflict GIT_CONFIG_VALUE_2=fromhost \
    "$repo/bin/chopi" --worktree nested_wt2 --config "$cfg_envpass" -- "$@" ); }
out="$(chopi_ep git config chopi.hostpassed 2>/dev/null)"
assert_eq "$out" "hostmarker"                      "a host GIT_CONFIG_* pair forwarded via safehouse --env-pass survives the append"
out="$(chopi_ep git config chopi.conflict 2>/dev/null)"
assert_eq "$out" "fromconfig"                      "  -> and on a conflicting key, the appended CHOPI_GIT_CONFIG pair wins"

# CHOPI_WORKTREE_SETUP: the config customizes the pre-sandbox setup, and
# CHOPI_WORKTREE_NAME expands to the worktree name at setup time.
wt_cfg="$base/config/sandbox-setup.sh"
setup_marker="$base/setup-marker.txt"
write_cfg "$wt_cfg" \
    "CHOPI_SAFEHOUSE_FLAGS=( --enable xcode )" \
    "CHOPI_WORKTREE_SETUP=( 'echo \"\$CHOPI_WORKTREE_NAME\" > \"$setup_marker\"' )"
( cd "$gitrepo" && "$repo/bin/chopi" --worktree wtcfg --config "$wt_cfg" -- /bin/sh -c 'true' ) >/dev/null 2>&1
assert_eq "$(cat "$setup_marker" 2>/dev/null)" "wtcfg" \
    "a custom CHOPI_WORKTREE_SETUP command runs (unsandboxed) with CHOPI_WORKTREE_NAME set"

# --worktree mode refuses a config without CHOPI_WORKTREE_SETUP
out="$(cd "$gitrepo" && "$repo/bin/chopi" --worktree wtnone --config "$cfg" -- /bin/sh -c 'true' 2>&1)"; st=$?
assert_contains "$out" "CHOPI_WORKTREE_SETUP" "--worktree refuses a config without CHOPI_WORKTREE_SETUP"
assert_nonzero "$st" "  -> and exits non-zero"
assert_absent "$gitrepo/.worktrees/wtnone" "  -> and no worktree is created"

# --config placement is checked against the WORKTREE (the dir actually sandboxed), not
# the invocation dir.
#   (a) A config in the repo root but OUTSIDE the target worktree is allowed -- the
#       isolated worktree can't write it. (Checking the invocation dir would wrongly
#       refuse it.)
repo_cfg="$gitrepo_real/wt-repo-cfg.sh"          # in the repo, outside the worktree
write_cfg "$repo_cfg" --template "CHOPI_SAFEHOUSE_FLAGS=()"
out="$(cd "$gitrepo" && "$repo/bin/chopi" --worktree nested_wt2 --config "$repo_cfg" -- /bin/sh -c 'echo CFG_OK' 2>&1)"; st=$?
assert_contains "$out" "CFG_OK"                    "a --config in the repo but outside the target worktree is allowed"
assert_zero "$st" "  -> and the run succeeds"
#   (b) A config INSIDE the target worktree is refused -- the sandboxed command has
#       read/write there and could rewrite the policy that confines its next run.
#       (Checking the invocation dir would miss it entirely.)
inside_cfg="$nested_wt2/inside-cfg.sh"           # inside the worktree (writable by the command)
write_cfg "$inside_cfg" --template "CHOPI_SAFEHOUSE_FLAGS=()"
out="$(cd "$gitrepo" && "$repo/bin/chopi" --worktree nested_wt2 --config "$inside_cfg" -- /bin/sh -c 'echo NOPE' 2>&1)"; st=$?
assert_contains "$out" "is inside the workspace" "a --config inside the target worktree is refused"
assert_not_contains "$out" "NOPE"                  "  -> and the command never runs"
assert_nonzero "$st" "  -> and it exits non-zero"


# ---------------------------------------------------------------------------
summary
