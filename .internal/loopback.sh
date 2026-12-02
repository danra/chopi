# shellcheck shell=bash
#
# loopback.sh -- a repo's named loopback ports: the port each session knows a name by, and the
# registering of the sessions serving them, which the proxy binary does. Source after util.sh.

# The port a session that doesn't serve a name knows it by is LOOPBACK_SESSION_PORT_BASE plus the
# name's place in CHOPI_LOOPBACK_PORTS (setup_loopback_ports). Nothing listens on it: the
# session's proxy connects a request for it to the port the name's `--serve` session registered,
# in the session's own repo. So it needs to be neither free nor the repo's alone, but
# must be outside the range served ports are picked from (newLoopbackRegistrar in
# proxy/loopback_register.go), as a session may have ports of both kinds.
LOOPBACK_SESSION_PORT_BASE=20000

# Where the sessions serving loopback ports register (register_loopback_server): a dir per repo,
# named for it (workspace_name), given to its sessions' proxies as --serving-dir. In the proxy's
# run dir, out of the sandbox's reach.
# shellcheck disable=SC2034 # consumed by chopi.sh
LOOPBACK_SERVING_ROOT="$PROXY_RUN_DIR/serving"

# Set by setup_loopback_ports, for chopi.sh: the loopback ports' environment for the sandboxed
# command, their options for the proxy, the ports this chopi serves, and the files registering it
# as serving them, for teardown to remove (unregister_loopback_servers).
LOOPBACK_ENV=()
LOOPBACK_PROXY_ARGS=()
LOOPBACK_SERVED_PORTS=()
LOOPBACK_REGISTRATIONS=()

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

# Remove this chopi's registrations. Run again, it removes nothing: once they are removed, another
# chopi may register the same names.
#
# usage: unregister_loopback_servers
unregister_loopback_servers() {
    arity 0
    [ "${#LOOPBACK_REGISTRATIONS[@]}" -eq 0 ] || rm -f "${LOOPBACK_REGISTRATIONS[@]}"
    LOOPBACK_REGISTRATIONS=()
}

# Validate the configured names and require each --serve name to be in CHOPI_LOOPBACK_PORTS.
# A configured name starts with a lowercase letter and has at most 31 more lowercase letters,
# digits or underscores, so it can be used in CHOPI_PORT_<NAME>. The proxy checks the same
# grammar, in loopbackPortName in proxy/supervise.go.
#
# usage: validate_loopback_ports SERVE_NAME...
validate_loopback_ports() {
    local name
    for name in "${CHOPI_LOOPBACK_PORTS[@]+"${CHOPI_LOOPBACK_PORTS[@]}"}"; do
        if ! [[ "$name" =~ ^[a-z][a-z0-9_]{0,31}$ ]]; then
            echo "chopi: CHOPI_LOOPBACK_PORTS has '$name', which is not a port name:" \
                "a lowercase letter, then lowercase letters, digits or underscores" >&2
            return 1
        fi
    done
    for name in "$@"; do
        if ! is_item_in_list "$name" "${CHOPI_LOOPBACK_PORTS[@]+"${CHOPI_LOOPBACK_PORTS[@]}"}"; then
            echo "chopi: --serve $name: not a port name in CHOPI_LOOPBACK_PORTS" >&2
            return 1
        fi
    done
}

# Set up the port the session knows each distinct name in CHOPI_LOOPBACK_PORTS by, in the
# LOOPBACK_* variables above: for each SERVE_NAME, the port registered for it in SERVING_DIR,
# picked free; for any other, a fixed one, which the proxy connects to the port registered by the
# session serving it, if any. CHOPI_LOOPBACK_PORTS must not be empty.
#
# usage: setup_loopback_ports SERVING_DIR [SERVE_NAME...]
setup_loopback_ports() {
    arity_min 1
    local serving_dir="$1" name port var serving names=() note=()
    shift
    LOOPBACK_PROXY_ARGS=(--serving-dir "$serving_dir")
    for name in "${CHOPI_LOOPBACK_PORTS[@]}"; do
        is_item_in_list "$name" "${names[@]+"${names[@]}"}" && continue
        port=$((LOOPBACK_SESSION_PORT_BASE + ${#names[@]}))
        names+=("$name")
        serving=""
        if is_item_in_list "$name" "$@"; then
            port="$(register_loopback_server "$serving_dir" "$name")" || return 1
            LOOPBACK_REGISTRATIONS+=("$serving_dir/$name")
            LOOPBACK_SERVED_PORTS+=("$port")
            serving=" (serving)"
        fi
        note+=("$name=$port$serving")
        # Uppercased by tr: macOS's bash 3.2 lacks ${name^^}.
        var="CHOPI_PORT_$(tr '[:lower:]' '[:upper:]' <<<"$name")"
        LOOPBACK_ENV+=("$var=$port")
        LOOPBACK_PROXY_ARGS+=(--loopback-port "$name=$port")
    done
    LOOPBACK_ENV+=("CHOPI_SERVE=$*")
    echo "chopi: ports: ${note[*]}" >&2
}
