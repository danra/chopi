# shellcheck shell=bash
#
# loopback.sh -- registers the sessions serving a repo's named loopback ports, which the proxy
# binary does. Source after util.sh.

# Where the sessions serving loopback ports register (register_loopback_server): a dir per repo,
# named for it (workspace_name), given to its sessions' proxies as --serving-dir. In the proxy's
# run dir, out of the sandbox's reach.
# shellcheck disable=SC2034 # consumed by chopi.sh
LOOPBACK_SERVING_ROOT="$PROXY_RUN_DIR/serving"

# Register this chopi, $$, as serving the loopback port NAME in the repo's serving dir DIR, on a
# port picked for it, and print that port. Every session of the repo connects to it through its
# proxy while this chopi serves it. Fail, saying so, if a chopi still running serves NAME.
#
# usage: register_loopback_server DIR NAME
register_loopback_server() {
    arity 2
    local dir="$1" name="$2"
    require_smokescreen_bin && make_proxy_run_dir || return 1
    "$SMOKESCREEN_BIN" register-loopback --serving-dir "$dir" --name "$name" --pid "$$"
}
