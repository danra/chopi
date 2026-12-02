# shellcheck shell=bash
#
# loopback.sh -- a repo's named loopback ports: the port each session knows a name by, and the
# registrations of the sessions serving them. Source after util.sh.

# The port a session that doesn't serve a name knows it by is LOOPBACK_SESSION_PORT_BASE plus the
# name's place in CHOPI_LOOPBACK_PORTS (loopback_session_ports). Nothing listens on it: the
# session's proxy connects a request for it to the port the name's `--serve` session registered,
# in the session's own repo. So it needs to be neither free nor the repo's alone.
LOOPBACK_SESSION_PORT_BASE=20000
# The range a `--serve` session's port is picked from (register_loopback_server): below macOS's
# ephemeral range (49152-65535), where the system picks ports for outgoing connections, and above
# the usual fixed ports of dev servers.
LOOPBACK_SERVE_PORT_MIN=30000
LOOPBACK_SERVE_PORT_MAX=39999

# Acquire the directory lock LOCK, waiting up to five seconds for another session to release it.
# Fail, saying it couldn't lock LOCK to do PURPOSE, if it isn't released by then.
#
# usage: acquire_loopback_lock LOCK PURPOSE
acquire_loopback_lock() {
    local lock="$1" purpose="$2" tries=0
    until mkdir "$lock" 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge 50 ]; then
            echo "chopi: could not lock '$lock' to $purpose." >&2
            echo "If no chopi is starting, it's left from one that crashed: remove it." >&2
            return 1
        fi
        sleep 0.1
    done
}

# Succeed if nothing listens on PORT on 127.0.0.1, whoever's: nothing accepts a connection to it.
#
# usage: is_loopback_port_free PORT
is_loopback_port_free() {
    arity 1
    ! nc -z -G 1 127.0.0.1 "$1" 2>/dev/null
}

# Print the PID and the port of the registration FILE, if it names a chopi still running.
#
# usage: live_loopback_registration FILE
live_loopback_registration() {
    arity 1
    local pid port
    read -r pid port 2>/dev/null <"$1" || return 1
    if ! [[ "$pid" =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    printf '%s %s\n' "$pid" "$port"
}

# Register this chopi, $$, as serving the loopback port NAME in the repo's serving dir DIR, on a
# port picked for it, and print that port. Every session of the repo connects to it through its
# proxy while this chopi serves it. Fail, saying so, if a chopi still running serves NAME.
#
# The port is picked at random from the serving range, among those no running chopi registered,
# in any repo, and nothing listens on. A lock shared by all repos is held across the check and the
# write, so sessions starting together don't pick the same port. The registration, DIR/NAME,
# holds "PID PORT", this chopi's PID and the port picked. It is renamed into place, so the proxy
# reads a complete one. The proxy compares its timestamp with the process start time to detect a
# PID reused after this chopi exits.
#
# usage: register_loopback_server DIR NAME
register_loopback_server() (
    arity 2
    local dir="$1" name="$2" file lock tmp registration port used=" "
    local size=$((LOOPBACK_SERVE_PORT_MAX - LOOPBACK_SERVE_PORT_MIN + 1)) start i
    file="$dir/$name"
    mkdir -p "$dir" || { echo "chopi: could not create '$dir'" >&2; return 1; }
    lock="${PROXY_CONFIG_DIR%/}/$SERVING_DIR_NAME.lock"
    acquire_loopback_lock "$lock" "register the server for --serve $name" || return 1
    tmp="$lock/registration"
    trap 'rm -f "$tmp"; rmdir "$lock"' EXIT
    if registration="$(live_loopback_registration "$file")"; then
        echo "chopi: --serve $name: chopi process ${registration%% *} already serves it" \
            "(if it doesn't, remove '$file')" >&2
        return 1
    fi
    for registration in "${PROXY_CONFIG_DIR%/}"/workspaces/*/"$SERVING_DIR_NAME"/*; do
        [ -f "$registration" ] || continue
        registration="$(live_loopback_registration "$registration")" || continue
        used+="${registration#* } "
    done
    # From a random start, the first port up the range, wrapping around, that is free.
    start=$((RANDOM % size))
    for ((i = 0; i < size; i++)); do
        port=$((LOOPBACK_SERVE_PORT_MIN + (start + i) % size))
        case "$used" in *" $port "*) continue ;; esac
        is_loopback_port_free "$port" && break
    done
    if [ "$i" -eq "$size" ]; then
        echo "chopi: --serve $name: found no free port to serve it on" >&2
        return 1
    fi
    # Stage the registration inside the lock so its cleanup also removes any unfinished write.
    umask 077
    if ! { printf '%s %s\n' "$$" "$port" >"$tmp" && mv -f "$tmp" "$file"; }; then
        echo "chopi: could not register serving '$name' in '$file'" >&2
        return 1
    fi
    printf '%s\n' "$port"
)

# Remove this chopi's registrations in the serving dir DIR, leaving those of other chopis.
#
# usage: unregister_loopback_servers DIR
unregister_loopback_servers() {
    arity 1
    local registration pid
    for registration in "$1"/*; do
        if read -r pid _ 2>/dev/null <"$registration" && [ "$pid" = "$$" ]; then
            rm -f "$registration"
        fi
    done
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

# Print "NAME PORT" for each distinct NAME, in order: the port a session that doesn't serve it
# knows it by, LOOPBACK_SESSION_PORT_BASE plus its place among them.
#
# usage: loopback_session_ports NAME...
loopback_session_ports() {
    local name names=()
    for name in "$@"; do
        is_item_in_list "$name" "${names[@]+"${names[@]}"}" && continue
        printf '%s %s\n' "$name" "$((LOOPBACK_SESSION_PORT_BASE + ${#names[@]}))"
        names+=("$name")
    done
}
