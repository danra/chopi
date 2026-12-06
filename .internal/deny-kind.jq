# deny-kind.jq -- does this DENY's decision_reason make it one of the deduplicated kinds?
#
# Runs only on lines deny-host.jq has already surfaced as a DENY, and names its kind from the
# rule smokescreen names in "decision_reason":
#
#   known     the host matched the global_deny_list: the user listed it, so its denial is
#             expected.
#   address   smokescreen refused the address an allowed host resolved to, a private or otherwise
#             reserved one. A network with no internet access often answers DNS that way.
#
# Emits nothing for every other deny, which stays loud.

(try (fromjson | .decision_reason) catch null) | strings
| if . == "host matched rule in global deny list"
  then "known"
  elif startswith("no valid IP found among resolved addresses")
  then "address"
  else empty
  end
