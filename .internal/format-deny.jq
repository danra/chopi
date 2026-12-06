# format-deny.jq -- format one DENIED connection for display, loud or of a named kind:
#
#   loud (default)   "[script] DENY  host  @ time"
#   <kind>           "[script] deny(<kind>)  host  @ time" -- one of the deduplicated kinds
#                    deny-kind.jq names, such as deny(known).
#
# Runs only on lines already classified as a deny (see deny-host.jq), so there is no
# classification here, only presentation.
#
# Inputs:
#   $script         (string) the proxy script's name, tagging the synthesized line
#   $host           (string) the host already resolved by deny-host.jq (a name or the "?" placeholder)
#   $kind           (string) deny-kind.jq's verdict, or "" for a loud DENY

include "util";

def marker: if $kind == "" then "DENY" else "deny(" + $kind + ")" end;

(try fromjson catch null) as $entry
| "[" + $script + "] " + marker
  + "  " + $host
  + "  @ " + field($entry.time)
