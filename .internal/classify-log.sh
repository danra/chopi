# shellcheck shell=bash
#
# classify-log.sh -- the smokescreen-log classifier, shared by the proxy and its tests.
#
# smokescreen's combined output arrives line by line, and each line is routed through a
# cascade of single-purpose jq filters -- each in its own .internal/*.jq file so it can be
# unit-tested in isolation -- rather than one filter that branches internally and packs its
# result into a delimited record for the shell to re-split:
#
#   connection-request.jq  an ACL decision (a connection smokescreen evaluated)?
#     yes -> deny-host.jq   denied? -> name the host, then deny-kind.jq splits the
#                             denials (format-deny.jq renders each flavor):
#                             on the configured denylist -> one plain "deny(known)" line
#                               per host per session, no deny hook
#                             a refused address -> one "deny(address)" line and one run of
#                               the deny hook per host per session
#                             anything else -> run the deny hook, print a loud DENY line
#                           allowed -> nothing to show, drop it
#     no  -> format-reload.jq a hot-reload line of the network config? render
#                           it: plain for a reload, loud for a failed one (the previous
#                           config stays in effect)
#       no  -> format-misc.jq drop the known noise, pass anything else through unchanged
#
# That is a couple of extra jq invocations per line, which is nothing at log volumes, in
# exchange for filters that each do exactly one thing.
#
# Both the live proxy (.internal/chopi-proxy.sh) and the unit tests source this file and call
# classify_log, so the tests exercise the real routing rather than a copy that can drift.

# The filter files sit next to this one in .internal/. Resolve them from this file's own
# location so each path is written once; the proxy checks they exist (a missing one is a
# broken checkout, not user misconfiguration).
_classify_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONNECTION_FILTER="$_classify_dir/connection-request.jq"
DENY_HOST_FILTER="$_classify_dir/deny-host.jq"
DENY_KIND_FILTER="$_classify_dir/deny-kind.jq"
FORMAT_DENY_FILTER="$_classify_dir/format-deny.jq"
FORMAT_RELOAD_FILTER="$_classify_dir/format-reload.jq"
FORMAT_MISC_FILTER="$_classify_dir/format-misc.jq"
JQ_LIB_DIR="$_classify_dir"
unset _classify_dir

# emit the raw line, unless verbose mode already printed it
surface_raw() {
    arity 2
    local verbose="$1" line="$2"
    [ "$verbose" = true ] || printf '%s\n' "$line"
}

# Was DENY, a "<kind> <host>", already logged this session?
deny_seen() {
    arity 1
    local deny="$1"
    is_item_in_list "$deny" "${seen[@]+"${seen[@]}"}"
}

# classify_log <script> <on_deny_cmd> <on_reload_cmd> <verbose>
#
# Read smokescreen log lines on stdin; write the display output to stdout, one line in to
# zero-or-one line out (empty == the line is dropped) -- or, in verbose mode, one-or-two.
#
#   <script>          name shown in the "[<script>] DENY host @ time" prefix.
#   <on_deny_cmd>     called as `<on_deny_cmd> <kind> <host>` once per denied connection -- never
#                     for known denies, and once per host for address denies, see below -- or ""
#                     for none. <kind> is "address" for an address deny, and empty otherwise.
#                     The proxy passes notify_deny (pops a macOS banner); the tests pass "" so a
#                     test run never fires real notifications.
#   <on_reload_cmd>   or "" for none. classify_log calls it as `<on_reload_cmd> failed <line>`
#                     once per failed reload, and as `<on_reload_cmd> ok <line>` once per
#                     successful one. <line> is the raw log line, which names the file.
#                     A failure means the user's edit did NOT take effect, which they must hear
#                     about as surely as a DENY; a success makes any earlier failure of that
#                     file's stale. The proxy passes notify_reload (pops a macOS banner, a
#                     success's replacing the file's failure).
#   <verbose>         true/false -- when true, nothing is dropped or replaced: every raw
#                     smokescreen line is passed through as-is, interleaved with the proxy's
#                     own output. Normally-dropped lines (allowed connections, known noise)
#                     become visible, and a DENY's formatted line is emitted *after* its raw
#                     line rather than in place of it.
#
# Denials of hosts matching the configured denylist (smokescreen's global_deny_list, recognized
# by deny-kind.jq) are *known* denies -- the user listed the host precisely because its
# blocked traffic is expected -- so they stay quiet: no <on_deny_cmd>, and a
# single plain "deny(known)" line per host per session, with the repeats dropped (their
# raw lines still show in verbose mode). The classification errs loud: only a line
# deny-kind.jq is certain about takes the quiet route.
#
# Denials of an allowed host that resolved to a refused address (recognized by deny-kind.jq)
# are *address* denies. A network with no internet access often answers DNS with a private
# address, and the client retries, so each host gets one "deny(address)" line and one
# <on_deny_cmd> per session, with the repeats dropped.
#
# The `|| [ -n "$line" ]` tail flushes a final line that arrives without a trailing newline.
#
# Every per-line jq pipeline is guarded so a single line's failure surfaces the raw line and the
# loop continues, rather than aborting. The live proxy runs this in a background job reading a
# FIFO, under its own `set -euo pipefail`, so an unguarded jq that exits non-zero (a .internal/*.jq
# filter edited or removed while the long-lived proxy runs, a SIGPIPE, an OOM-kill) would trip
# errexit and kill the consumer for good -- silencing every later DENY. Degraded formatting on a
# broken line is fine; a silently dropped DENY is not, so a failed classifier always errs toward
# surfacing the raw line.
classify_log() {
    arity 4
    local script="$1" on_deny="$2" on_reload="$3" verbose="$4" line host kind reload_line status
    # "<kind> <host>" of the known and address denies already logged this session (read by
    # deny_seen)
    local -a seen=()
    while IFS= read -r line || [ -n "$line" ]; do
        [ "$verbose" = true ] && printf '%s\n' "$line"
        # Matched on the raw text, ahead of any jq, so a failing filter can't swallow the alert.
        if [ -n "$on_reload" ]; then
            status=""
            case "$line" in
                *'"msg":"network config reload failed'*) status=failed ;;
                *'"msg":"network config reloaded"'*) status=ok ;;
            esac
            [ -z "$status" ] || "$on_reload" "$status" "$line"
        fi
        if [ -n "$(printf '%s\n' "$line" | jq -R -r -f "$CONNECTION_FILTER")" ]; then
            # deny-host.jq decides deny-or-allow; if it fails we can't tell, so surface the
            # raw line (fail-safe) rather than guessing ALLOW and dropping a possible DENY.
            if ! host=$(printf '%s\n' "$line" | jq -R -r -f "$DENY_HOST_FILTER"); then
                surface_raw "$verbose" "$line"
                continue
            fi
            if [ -n "$host" ]; then
                # deny-kind.jq decides the deny's kind; if it fails we can't tell, so take the
                # loud path (fail-safe) rather than guessing and swallowing an alert.
                kind=$(printf '%s\n' "$line" | jq -R -r -f "$DENY_KIND_FILTER") || kind=""
                if [ -n "$kind" ]; then
                    if deny_seen "$kind $host"; then continue; fi
                    seen+=("$kind $host")
                fi
                if [ "$kind" != known ] && [ -n "$on_deny" ]; then
                    "$on_deny" "$kind" "$host"
                fi
                printf '%s\n' "$line" | jq -R -r -L "$JQ_LIB_DIR" \
                    --arg script "$script" \
                    --arg host "$host" --arg kind "$kind" \
                    -f "$FORMAT_DENY_FILTER" || surface_raw "$verbose" "$line"
            fi
        elif [[ "$line" == *'"msg":"network config reload'* ]] && \
             reload_line=$(printf '%s\n' "$line" | jq -R -r -L "$JQ_LIB_DIR" \
                --arg script "$script" \
                -f "$FORMAT_RELOAD_FILTER") && [ -n "$reload_line" ]; then
            printf '%s\n' "$reload_line"
        elif [ "$verbose" != true ]; then
            printf '%s\n' "$line" | jq -R -r -f "$FORMAT_MISC_FILTER" || surface_raw "$verbose" "$line"
        fi
    done
}
