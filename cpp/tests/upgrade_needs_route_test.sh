#!/bin/bash
# An `Accept: text/event-stream` or `Upgrade: websocket` header used to turn a request for ANY path into
# a held connection, before the HTTP handler and so before the rate limiter. Behind a proxy that rewrites
# a refused POST into a GET for its error page, that was a way past the limit.
# Now only a path with an SSE / WS route is upgraded; any other path answers as an ordinary request.
#
# POSITIVE CONTROL: the SSE route still streams (also with a {param} in the path) and the WS route still
# answers 101.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7771}"
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }

cat > "$TMP/app.lk" <<'LK'
route("SSE", "/events/{room}", function($sse, $room) { sse::send($sse, $room, "greet") })
route("WS", "/chat", function($ws) { })
route("GET", "/page", function() { response::text("page") })
LK
export LOOK_SECRET="${LOOK_SECRET:-look-ci-secret-0123456789abcdef0123456789abcdef}"
LOOK_RATE_LIMIT_RPM=6 LOOK_RATE_LIMIT_BURST=4 "$FCGI" --mode http --port "$PORT" "$TMP/app.lk" >"$TMP/srv.log" 2>&1 &
SRV=$!
for i in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.1; done

python3 - "$PORT" <<'PYEOF'
import socket, sys
P = int(sys.argv[1])
SSE = "Accept: text/event-stream\r\n"
WS = ("Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
      "Sec-WebSocket-Version: 13\r\n")

def req(path, extra):
    """-> (status code, reply bytes, did the connection stay open)"""
    s = socket.create_connection(("127.0.0.1", P), timeout=3)
    close = "" if "Connection:" in extra else "Connection: close\r\n"
    s.sendall(("GET %s HTTP/1.1\r\nHost: x\r\n%s%s\r\n" % (path, close, extra)).encode())
    s.settimeout(1.5)
    data, held = b"", False
    try:
        while True:
            c = s.recv(4096)
            if not c: break
            data += c
    except socket.timeout:
        held = True
    s.close()
    return (data[9:12].decode() if data else ""), data, held

fail = 0
def check(ok, what, got):
    global fail
    print("  %s %s" % ("OK  " if ok else "FAIL", what) + ("" if ok else " (got %r)" % (got,)))
    if not ok: fail = 1

# the routes themselves are not rate limited and must keep working
code, data, held = req("/events/blue", SSE)
check(code == "200" and held and b"blue" in data, "SSE route still streams", (code, held, data[-60:]))
code, data, held = req("/chat", WS)
check(code == "101" and held, "WS route still upgrades", (code, held))

# no such route: ordinary replies, connection closed
code, data, held = req("/nothing", SSE)
check(code == "404" and not held, "SSE header, unknown path: plain 404, not held open", (code, held))
code, data, held = req("/page", SSE)
check(code == "200" and not held and data.endswith(b"page"), "SSE header, GET route: the route's own reply", (code, held))
# (a 404 for an upgrade request stays open as ordinary HTTP keep-alive; what matters is that it is no 101)
code, data, held = req("/nothing", WS)
check(code == "404", "WS upgrade, unknown path: plain 404, no upgrade", (code, held))
code, data, held = req("/events/blue", WS)
check(code == "404", "WS upgrade on an SSE-only path: plain 404", (code, held))

# and they are rate limited like any request (RPM=6 BURST=4: a few more and the limit answers)
codes = [req("/nothing", SSE)[0] for _ in range(5)]
check(codes[-1] == "429" and "200" not in codes, "SSE header does not get past the rate limit", codes)
codes = [req("/nothing", WS)[0] for _ in range(2)]
check(codes == ["429", "429"], "WS upgrade does not get past the rate limit", codes)
sys.exit(fail)
PYEOF
rc=$?
[ $rc = 0 ] && echo "PASS: a held connection needs a route" || echo "FAIL: a held connection needs a route"
exit $rc
