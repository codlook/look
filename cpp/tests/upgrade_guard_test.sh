#!/bin/bash
# A WebSocket / SSE request goes through before_route, group and route middlewares BEFORE the handshake.
# It used to be answered 101 / 200 first: stop() only skipped the handler, the connection stayed open and in
# the broadcast list, and a client without credentials received every ws::broadcast message.
#
# POSITIVE CONTROL: the same routes with the right Authorization header upgrade, run the handler (with its
# {param}) and receive the broadcast.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7772}"
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

cat > "$TMP/app.lk" <<'LK'
use string
$auth = function() {
    if ((request::header("Authorization") ?? "") != "Bearer good") {
        response::json(["error" => "forbidden"], 403)
        stop()
    }
}
before_route(function() {
    $p = request::path()
    if (string::starts_with($p, "/admin") && (request::header("Authorization") ?? "") != "Bearer good") {
        response::json(["error" => "forbidden"], 403)
        stop()
    }
    if (string::starts_with($p, "/boom")) { throw("guard failed") }
})
route("WS", "/admin/live", function($ws) { ws::send($ws, "welcome") })
route("WS", "/mw/{room}", [$auth], function($ws, $room) { ws::send($ws, "welcome " . $room) })
route::group("/grp", [$auth], function() {
    route("WS", "/live", function($ws) { ws::send($ws, "welcome") })
})
route("WS", "/boom/live", function($ws) { ws::send($ws, "welcome") })
route("SSE", "/admin/events", function($sse) { sse::send($sse, "welcome", "greet") })
route("SSE", "/mw-sse/{room}", [$auth], function($sse, $room) { sse::send($sse, $room, "greet") })
route("GET", "/notify", function() {
    ws::broadcast("SECRET")
    response::text("ws=" . ws::clients() . " sse=" . sse::clients())
})
LK
export LOOK_SECRET="${LOOK_SECRET:-look-ci-secret-0123456789abcdef0123456789abcdef}"
"$FCGI" --mode http --port "$PORT" --workers 4 "$TMP/app.lk" >"$TMP/srv.log" 2>&1 &
SRV=$!
for i in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.1; done

python3 - "$PORT" <<'PYEOF'
import socket, sys, time
P = int(sys.argv[1])
WS = ("Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
      "Sec-WebSocket-Version: 13\r\n")
SSE = "Accept: text/event-stream\r\n"
GOOD = "Authorization: Bearer good\r\n"

def read(s, wait=1.0):
    s.settimeout(wait)
    data, closed = b"", False
    try:
        while True:
            c = s.recv(4096)
            if not c: closed = True; break
            data += c
    except socket.timeout:
        pass
    return data, closed

def open_(path, extra):
    s = socket.create_connection(("127.0.0.1", P), timeout=3)
    s.sendall(("GET %s HTTP/1.1\r\nHost: x\r\n%s\r\n" % (path, extra)).encode())
    return s

fail = 0
def check(ok, what, got):
    global fail
    print("  %s %s" % ("OK  " if ok else "FAIL", what) + ("" if ok else " (got %r)" % (got,)))
    if not ok: fail = 1

def notify():
    s = open_("/notify", "Connection: close\r\n")
    data, _ = read(s)
    s.close()
    return data.split(b"\r\n\r\n", 1)[-1]

refused = []
for path, kind, want in (("/admin/live", WS, b"403"), ("/mw/blue", WS, b"403"), ("/grp/live", WS, b"403"),
                         ("//admin//live/", WS, b"403"), ("/boom/live", WS, b"500"),
                         ("/admin/events", SSE, b"403"), ("/mw-sse/blue", SSE, b"403")):
    s = open_(path, kind)
    data, closed = read(s)
    status = data[9:12]
    check(status == want and closed and b"welcome" not in data and b"text/event-stream" not in data,
          "%s without credentials: %s and closed" % (path, want.decode()), (status, closed, data[-80:]))
    refused.append(s)

check(notify() == b"ws=0 sse=0", "no refused request is in the client lists", notify())
leaked = [s for s in refused if b"SECRET" in read(s, 0.3)[0]]
check(not leaked, "no refused request receives a broadcast", len(leaked))

held = []
for path, hello in (("/admin/live", b"welcome"), ("/mw/blue", b"welcome blue"), ("/grp/live", b"welcome")):
    s = open_(path, WS + GOOD)
    data, closed = read(s)
    check(data[9:12] == b"101" and not closed and hello in data, "%s with credentials upgrades" % path, data)
    held.append(s)
for path, hello in (("/admin/events", b"welcome"), ("/mw-sse/blue", b"blue")):
    s = open_(path, SSE + GOOD)
    data, closed = read(s)
    check(data[9:12] == b"200" and not closed and b"text/event-stream" in data and hello in data,
          "%s with credentials streams" % path, data)
    held.append(s)
check(notify() == b"ws=3 sse=2", "the accepted connections are listed", notify())
check(all(b"SECRET" in read(s, 0.5)[0] for s in held[:3]), "the accepted WebSockets receive the broadcast", "")
sys.exit(fail)
PYEOF
rc=$?
[ $rc = 0 ] || { echo "--- server log"; tail -5 "$TMP/srv.log"; }
[ $rc = 0 ] && echo "PASS: guards run before the handshake" || echo "FAIL: guards run before the handshake"
exit $rc
