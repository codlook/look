#!/bin/bash
# refuse_upgrade() releases the per-IP WebSocket/SSE slot conditionally:
# "if (http_max_conns_per_ip() <= 0) held_ip_release(...)", because under an explicit
# LOOK_HTTP_MAX_CONNS_IP the outer connection-level slot (IpSlot in handle_connection) already
# owns it and releases it on scope exit. If either path leaked or double-released, a flood of
# refused requests from one address would either exhaust its legitimate quota (leak) or let it
# exceed the configured ceiling (double-release/under-count).
#
# Flood N refused (403, no credentials) WS requests from ONE address, in both the DEFAULT mode
# (no LOOK_HTTP_MAX_CONNS_IP) and an explicit LOOK_HTTP_MAX_CONNS_IP, then confirm: (a) a
# legitimate WS connection from that SAME address still upgrades (101) afterward — no leak; and
# (b) under the explicit ceiling, trying one connection MORE than the configured limit at once
# is still refused — no double-release letting the address exceed its ceiling.
#
# (b) only runs under the explicit ceiling: the DEFAULT mode's own ceiling (HELD_DEFAULT_PER_IP,
# http_server.cpp) is 1000, too high for a real "open limit+1 at once" integration test here
# without risking the test's own fd/thread limits rather than the server's. Code reading instead:
# in handle_ws_upgrade(), held_ip_acquire() runs exactly once per attempt; the matching release
# happens exactly once either immediately in refuse_upgrade() (reached only when the handshake
# did not set up a WsConnection, i.e. acquire was never paired with a later close-time release)
# or later, on close, via conn->held_ip (set only once a WsConnection exists). The two release
# sites are mutually exclusive on the same attempt, so there is no path to a double release in
# the default mode either.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7970}"
# Absolute: the launch below first cd's into a temporary directory, so a relative path here
# would resolve against that directory instead of the one this script was invoked from.
case "$FCGI" in /*) ;; *) FCGI="$(pwd)/$FCGI" ;; esac
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }
DIR="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

cat > "$TMP/app.lk" <<'LK'
$auth = function() {
    if ((request::header("Authorization") ?? "") != "Bearer good") {
        response::json(["error" => "forbidden"], 403)
        stop()
    }
}
route("WS", "/admin/live", [$auth], function($ws) { ws::send($ws, "welcome") })
LK
export LOOK_SECRET="${LOOK_SECRET:-look-ci-secret-0123456789abcdef0123456789abcdef}"

fail=0
start_server() {  # <port>
    local port="$1"
    ( cd "$TMP" && exec "$FCGI" --mode http --port "$port" --workers 4 app.lk >"$TMP/srv-$port.log" 2>&1 & echo $! > "$TMP/pid-$port" )
    for i in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep 0.1; done
}
stop_server() {  # <port>
    kill "$(cat "$TMP/pid-$1")" 2>/dev/null; wait "$(cat "$TMP/pid-$1")" 2>/dev/null
}
run_check() {  # <port> <label> <python args...>
    local port="$1" label="$2"; shift 2
    out=$(python3 "$DIR/upgrade_refuse_slot.py" "$port" "$@")
    echo "$out" | sed 's/^/  /'
    if ! echo "$out" | grep -q "^PASS"; then
        echo "  FAIL $label"; fail=1
        tail -5 "$TMP/srv-$port.log"
    else
        echo "  OK   $label"
    fi
}

start_server "$PORT"
run_check "$PORT" "default mode: a flood of refused WS requests does not exhaust the per-IP slot (leak check)" leak 1500
stop_server "$PORT"

LOOK_HTTP_MAX_CONNS_IP=50 start_server "$((PORT+1))"
run_check "$((PORT+1))" "LOOK_HTTP_MAX_CONNS_IP=50: a flood of refused WS requests does not exhaust the per-IP slot (leak check)" leak 1500
stop_server "$((PORT+1))"

# Double-release check: after a flood of refused requests, exactly `limit` legitimate connections
# from the same address must all succeed and the (limit+1)th must still be refused — a
# double-release would have let the address exceed its own configured ceiling.
LOOK_HTTP_MAX_CONNS_IP=50 start_server "$((PORT+2))"
run_check "$((PORT+2))" "LOOK_HTTP_MAX_CONNS_IP=50: a flood does not let this address exceed its own limit (double-release check)" double 50 500
stop_server "$((PORT+2))"

[ "$fail" = 0 ] && echo "PASS: refused WS/SSE requests do not leak or double-release the per-IP slot" \
                || echo "FAIL: per-IP slot accounting"
exit $fail
