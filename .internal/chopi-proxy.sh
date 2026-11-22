#!/usr/bin/env bash
#
# chopi-proxy.sh -- run a chopi session's outgoing network traffic proxy
#
# Not run directly: chopi starts one per session and stops it when the session ends. Its ports are
# the kernel's picks, which it reports in its --dir. What it says before it is up goes to stderr, so
# chopi's terminal shows why a session couldn't start, or a note the user should see as it starts;
# everything else -- the formatted smokescreen log -- goes to the --log file, and the relays' own
# to a .caddy.log beside it.
#
# usage: chopi-proxy.sh --dir DIR --log FILE --parent PID --network FILE --add-network FILE
#                       [--verbose] [-- PROXY_FLAGS...]
#
# The --network file is the base network config, chopi's. The --add-network file is a workspace's
# own network config (see workspace_config_dir), which adds to the base one. It may be missing.
#
# PROXY_FLAGS go directly to chopi-smokescreen.

set -euo pipefail
# The GitHub token is chopi-smokescreen's alone, which exports it again (see run_smokescreen): kept
# set, for gh_token_source to tell where it comes from, but from no other command we run.
export -n GH_TOKEN GITHUB_TOKEN

SCRIPT_NAME="${BASH_SOURCE[0]##*/}"
SCRIPT_DIR="${BASH_SOURCE[0]%/*}"

PROXY_DIR=""
LOG=""
PARENT_PID=""
NETWORK=""
ADD_NETWORK=""
VERBOSE=false
# The --dir, which chopi made for us, is ours to remove, however we exit: only once what we lead is
# gone, as chopi-smokescreen and Caddy keep their temporaries, and the API relay's socket, in it.
# Set first thing, so a TERM from here on, before lead_group passes it on, removes it too.
trap '[ -z "$PROXY_DIR" ] || rm -rf "$PROXY_DIR"' EXIT
trap 'exit 143' TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dir)              PROXY_DIR="${2:-}" ;;
        --network)          NETWORK="${2:-}" ;;
        --add-network)      ADD_NETWORK="${2:-}" ;;
        --log)              LOG="${2:-}" ;;
        --parent)           PARENT_PID="${2:-}" ;;
        --) shift; break ;;
        --verbose) VERBOSE=true; shift; continue ;;
        *) echo "error: unknown option: $1" >&2; exit 1 ;;
    esac
    # A last option given no value leaves it empty, for the check below to refuse.
    shift 2 || break
done

. "$SCRIPT_DIR/util.sh"

if [ -z "$PROXY_DIR" ] || [ -z "$LOG" ] || [ -z "$PARENT_PID" ] \
    || [ -z "$NETWORK" ] || [ -z "$ADD_NETWORK" ]; then
    echo "error: --dir, --log, --parent, --network and --add-network are required" >&2
    exit 1
fi
# The relays' log sits beside ours, outliving the session as it does: named for chopi's sweep of
# old logs to cover it too, the session's pid still what follows its last dash (see
# launch_session_proxy).
CADDY_LOG="${LOG%.log}.caddy.log"

exec >>"$LOG" || { echo "error: cannot write the proxy log $LOG" >&2; exit 1; }

cd "$CHOPI_DIR"

if ! command -v caddy >/dev/null 2>&1; then
    echo "error: caddy is required for the GitHub relay but was not found." >&2
    echo "Install it with the installer ($CHOPI_DIR/install.sh) or manually:  brew install caddy" >&2
    exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "error: jq is required to format the smokescreen log. Install it with the installer ($CHOPI_DIR/install.sh)" >&2
    echo "or manually:  brew install jq" >&2
    exit 1
fi

if ! command -v alerter >/dev/null 2>&1; then
    echo "error: alerter is required to notify on denied connections. Install it with the installer ($CHOPI_DIR/install.sh)" >&2
    echo "or manually:  brew install vjeantet/tap/alerter" >&2
    exit 1
fi

echo "[$SCRIPT_NAME] using network config: $NETWORK"
echo "[$SCRIPT_NAME] adding the workspace's network config, where present: $ADD_NETWORK"

. "$CHOPI_DIR/.internal/classify-log.sh"
for f in "$CONNECTION_FILTER" "$DENY_HOST_FILTER" "$DENY_KIND_FILTER" \
         "$FORMAT_DENY_FILTER" "$FORMAT_RELOAD_FILTER" "$FORMAT_MISC_FILTER" \
         "$JQ_LIB_DIR/util.jq"; do
    if [ ! -f "$f" ]; then
        echo "error: missing log filter at $f" >&2
        exit 1
    fi
done

# Stream smokescreen's combined output through the shared classifier:
# - Denied connections show as "DENY host @ time" and trigger a notification,
#   once per host until the network config reloads (deny_banners)
# - Denials of hosts matching the configured denylist show as a plain "deny(known)" line,
#   once per host per session -- no notification, repeats dropped
# - Denials of an allowed host that resolved to a refused address, as on a network with no internet
#   access, show as a "deny(address)" line and trigger a notification, once per host per session
# - Network config hot-reloads show as a plain "network config reloaded" line.
# - A failed reload, whose edit did NOT take effect, shows as a loud "NETWORK CONFIG RELOAD FAILED"
#   line and triggers a notification. The next successful reload replaces that notification with a
#   brief confirmation.
# - Allowed connections and the known noise are dropped
# - Every other line passes through. notify_deny and notify_reload manage the macOS banners.
format_smokescreen_log() {
    # A formatter that fails takes the rest of the log with it, while the proxy keeps serving: the
    # log says so where it ends, rather than just going quiet.
    trap 'report_formatter_failure $?' EXIT
    # Work out the reload banners' groups (see notify_reload) here, off the proxy's startup path.
    # Each group is keyed by the network config files and by where the token comes from.
    local token_source
    token_source="$(gh_token_source)"
    NETWORK_GROUP="$(reload_banner_group "$NETWORK" "$NETWORK" "$ADD_NETWORK" "$token_source")"
    ADD_NETWORK_GROUP="$(reload_banner_group "$ADD_NETWORK" "$NETWORK" "$ADD_NETWORK" "$token_source")"
    # The banners' process ends once fd 5 closes, with us.
    exec 5> >(deny_banners)
    classify_log "$SCRIPT_NAME" notify_deny notify_reload "$VERBOSE"
}

report_formatter_failure() {
    arity 1
    local status="$1"
    [ "$status" -eq 0 ] && return
    echo "[$SCRIPT_NAME] BUG: the log formatter failed (status $status); the proxy keeps serving," \
         "but logs nothing more, and notifies of no more denials"
}

# The banners: a click on one opens the session's log, which has the event in context. Each kind
# has its own group, lest a frequent kind (denials) bury a rare one.
#
# An address deny says so, since the fix differs: the host is already allowed, and the network it
# resolved on is the one to look at.
#
# usage: notify_deny KIND HOST
notify_deny() {
    arity 2
    local kind="$1" host="${2//$'\n'/ }"
    [ "$kind" != address ] || host="$host (resolved to a refused address)"
    to_deny_banners "deny $host"
}

# Write LINE to deny_banners. In a subshell, so that if deny_banners is gone, the SIGPIPE doesn't end
# the log formatter.
#
# usage: to_deny_banners LINE
to_deny_banners() {
    arity 1
    local line="$1"
    ( printf '%s\n' "$line" >&5 ) || :
}

# Seconds a denial banner stays up before another may replace it, so that it can be read.
DENY_HOLD_SECS=5

# Pop the banners of the denied hosts read from stdin, until it ends. Each line is "deny HOST", or
# "reload" once a network config edit takes effect.
#
# A host gets a banner once until a reload. A banner after that tells the user that the edit didn't
# allow the host.
#
# A banner goes up at once, unless the last one is still held. The hosts denied during the hold
# share the next banner, at its end. A banner replaces the session's last one, but not another
# session's.
#
# A reload drops the hosts held so far: denied before the edit took effect, their banner would
# follow its confirmation, and tell the user that the edit didn't allow them.
deny_banners() {
    arity 0
    local line hosts left hold_end=0
    # The hosts denied since the last reload, and those of them due a banner.
    local -a seen=() due=()
    while IFS= read -r line; do
        take_deny_line "$line"
        # Gather more until the hold is over, or stdin ends.
        while left=$((hold_end - SECONDS)); [ "$left" -gt 0 ] && IFS= read -r -t "$left" line; do
            take_deny_line "$line"
        done
        [ "${#due[@]}" -gt 0 ] || continue
        printf -v hosts '%s, ' "${due[@]}"
        due=()
        notify "chopi-proxy-deny-$PARENT_PID" "$LOG" 'connection denied' \
            "DENY ${hosts%, }" "$NOTIFY_ALERT_SECS"
        hold_end=$((SECONDS + DENY_HOLD_SECS))
    done
}

# Take a LINE of deny_banners' input into its seen and due hosts.
#
# usage: take_deny_line LINE
take_deny_line() {
    arity 1
    local line="$1"
    if [ "$line" = reload ]; then seen=() due=(); return; fi
    local host="${line#deny }"
    if is_item_in_list "$host" "${seen[@]+"${seen[@]}"}"; then return; fi
    seen+=("$host") due+=("$host")
}

# Each network config file's reloads have a banner group of their own, since a reload of one file
# says nothing of another file's last edit.
#
# The sessions whose reloads of the file go alike share its group (reload_banner_group): those that
# take the file up with the same base and workspace files, and take the token from the same place.
# So a base edit shows once per workspace, and a base edit refused for what a workspace's file holds
# shows only in that workspace's sessions.
#
# A reload's banner replaces its group's last one. A failure stays up until the user fixes it, and
# the fix's confirmation then takes its place, briefly. The proxy has no terminal, so the
# confirmation is how the user learns that an edit took effect before they retry what it allows.
# Without one, they learn that the edit went to a file the session doesn't read.
#
# The banner says what reloaded and names the file as the proxy's log LINE does. It may outlive us,
# so it gets no fd 5, which would keep deny_banners running.
#
# usage: notify_reload ok|failed LINE
notify_reload() {
    arity 2
    local status="$1" line="$2"
    local group="$NETWORK_GROUP" what name added
    # A jq of its own, not a filter file: one edited as the proxy runs can't swallow the banner.
    { IFS= read -r what && IFS= read -r name && IFS= read -r added; } \
        < <(printf '%s\n' "$line" | jq -r '(.what // "network config"), (.name // "the network config"),
                                        (.added == true)' 2>/dev/null) \
        || { what='network config' name='the network config' added=false; }
    [ "$added" = true ] && group="$ADD_NETWORK_GROUP"
    # Ahead of the banner, so deny_banners drops what it holds first.
    [ "$status" != ok ] || to_deny_banners reload
    case "$status" in
        failed) notify "$group" "$LOG" "$what reload failed" \
                    "Your edit to $name did NOT take effect" "$NOTIFY_ALERT_SECS" ;;
        ok)     notify "$group" "$LOG" "$what reloaded" \
                    "Your edit to $name took effect" "$NOTIFY_CONFIRM_SECS" ;;
    esac 5>&-
}

echo "[$SCRIPT_NAME] relay log: $CADDY_LOG"
echo "[$SCRIPT_NAME] starting the outgoing proxy and the GitHub relays"
# Run chopi-smokescreen with fd 4 for its stderr, which the call below sets aside for it, and the
# GitHub token, if set, in its environment, which it takes out of what Caddy gets. A background job,
# so the export goes no further.
run_smokescreen() {
    export GH_TOKEN GITHUB_TOKEN
    run_chopi_smokescreen "$@" 2>&4 4>&-
}

# chopi-smokescreen opens the listeners, serves the proxy, and starts Caddy on the relays' config.
# It renders that config from the network config's GitHub allowlist, and again on each edit to the
# allowlist, and on a save with no edit, which takes up a GitHub token gh replaced.
#
# chopi-smokescreen reports its ports in DIR/ports once up. Until then, its stderr is still the one
# chopi started us with, where chopi shows why it couldn't start. Its log output, on stdout, goes
# through the formatter.
#
# lead_group's stderr goes to the log, as does the formatter's. Both outlive the startup, and chopi
# reads the startup's stderr only during the startup, so the shell's report of how
# chopi-smokescreen ended, such as a crash, would be lost there. What we print once lead_group
# returns still goes to the startup's stderr, where nothing reads it.
#
# We stay running, so that Caddy goes with chopi-smokescreen however chopi-smokescreen ends.
# An INT, TERM or HUP sent to chopi reaches chopi-smokescreen as a TERM from us.
# chopi-smokescreen's temporaries, Caddy's among them, go in our private dir, which we remove once
# chopi-smokescreen is gone (see the EXIT trap above).
#
# chopi-smokescreen's output goes through this to the formatter: a background job of ours, unlike a
# process substitution, which bash 3.2 gives no pid to wait for. Waiting for it, rather than
# exiting while it still writes chopi-smokescreen's last words, lets them reach the log.
LOG_FIFO="$PROXY_DIR/log.fifo"
mkfifo "$LOG_FIFO"
# Opened to read and write, which never blocks, unlike opening one end and waiting for the other:
# no signal sent to us here is in danger of leaving the formatter blocked on its end, so none need
# be held off until lead_group traps it. Should one end us, our end closes with us, and the
# formatter ends with it.
exec 3<>"$LOG_FIFO"
format_smokescreen_log 2>&1 <"$LOG_FIFO" 3>&- &
formatter=$!
status=0
TMPDIR="$PROXY_DIR" lead_group run_smokescreen "$PROXY_DIR" "$PARENT_PID" "$NETWORK" \
    "$CHOPI_DIR/.internal/github-relays-config.sh" "$CADDY_LOG" "$ADD_NETWORK" \
    "$@" 4>&2 2>&1 >&3 3>&- || status=$?
exec 3>&-
# Our end of the FIFO closed, the formatter ends once it reads the rest. A second TERM while it
# does stops us waiting.
wait "$formatter" || :
# Not a plain `exit "$status"`: shellcheck would take every function only traps and lead_group
# call for unreachable (SC2329).
[ "$status" -eq 0 ] || exit "$status"
