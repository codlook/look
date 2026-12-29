#!/usr/bin/env bash
# Adversarial round 1, finding web-F2 — before_route() guards written the documented way
# (string::starts_with(request::path(), "/admin"), or an exact request::path() == "/export")
# could be bypassed with "//admin/..." or a trailing "/", because VM::route_match() already
# drops empty segments (so the ROUTE matches "//admin/users", "/admin/users/", etc. the same as
# "/admin/users") while request::path() used to hand back the raw, uncanonicalized string the
# guard compared against.
#
# POSITIVE CONTROL: the SAME app with the SAME guard — /admin/x, //admin/x, /admin/x/, and
# ///admin//x must ALL be refused the same way a plain /admin/x is; a query string must NOT be
# touched by the canonicalization.
set -u
FCGI="$(cd "$(dirname "${1:?usage: before_route_path_canon_test.sh <lk-fcgi> [port]}")" && pwd)/$(basename "$1")"
PORT="${2:-7916}"
command -v curl >/dev/null 2>&1 || { echo "  (skipped: curl required)"; exit 0; }
T="$(mktemp -d)"; pid=""; trap '[ -n "$pid" ] && kill $pid 2>/dev/null; rm -rf "$T"' EXIT
fail=0

cat > "$T/app.lk" <<'LK'
use string
before_route(function() {
    if (string::starts_with(request::path(), "/admin")) {
        response::json(["error" => "forbidden"], 403); stop()
    }
})
route("GET", "/admin/x", function() { response::text("ADMIN") })
route("GET", "/export", function() { response::text("EXPORT") })
before_route(function() {
    if (request::path() == "/export") { response::json(["error" => "forbidden"], 403); stop() }
})
route("GET", "/echo", function() { response::text(request::path() . "?" . request::query_string()) })
LK
# a second before_route() would overwrite the first in some engines; keep both guards inside one
# handler instead, so a change in before_route() semantics elsewhere can't quietly disable this test.
cat > "$T/app.lk" <<'LK'
use string
before_route(function() {
    if (string::starts_with(request::path(), "/admin")) { response::json(["error" => "forbidden"], 403); stop() }
    if (request::path() == "/export") { response::json(["error" => "forbidden"], 403); stop() }
})
route("GET", "/admin/x", function() { response::text("ADMIN") })
route("GET", "/export", function() { response::text("EXPORT") })
route("GET", "/echo", function() { response::text(request::path()) })
LK

( cd "$T" && exec "$FCGI" --mode http --port "$PORT" --workers 1 app.lk > "$T/log.txt" 2>&1 ) & pid=$!
for i in $(seq 1 50); do curl -s -o /dev/null -m 1 "localhost:$PORT/admin/x" && break; sleep 0.1; done
B="http://127.0.0.1:$PORT"
code(){ curl -s -o /dev/null -w "%{http_code}" "$B$1"; }
chk(){ if [ "$2" = "$3" ]; then echo "  OK   $1 -> $2"; else echo "  FAIL $1: got $2, want $3"; fail=1; fi; }

chk "/admin/x"          "$(code /admin/x)"          403
chk "//admin/x"         "$(code //admin/x)"         403
chk "/admin/x/"         "$(code /admin/x/)"         403
chk "///admin//x"       "$(code ///admin//x)"       403
chk "/export"           "$(code /export)"           403
chk "/export/"          "$(code /export/)"          403
chk "//export"          "$(code //export)"          403

# The same rule for percent-encoding: request::path() is decoded to a fixed point, so a literal
# route segment spelled with escapes reaches the same guard. A double-encoded spelling must NOT
# decode (one layer only), which is what the 404 row below pins down.
chk "/%61dmin/x"              "$(code /%61dmin/x)"              403
chk "/%%36%31dmin/x"          "$(code /%%36%31dmin/x)"          403
chk "/%%%33%36%%33%31dmin/x"  "$(code /%%%33%36%%33%31dmin/x)"  403
chk "/%65xport"               "$(code /%65xport)"               403
chk "/%2561dmin/x (stays encoded)" "$(code /%2561dmin/x)"       404

body="$(curl -s "$B//echo?a=1&b=2")"
[ "$body" = "/echo" ] && echo "  OK   //echo canonicalizes to /echo" || { echo "  FAIL //echo: got [$body]"; fail=1; }
body2="$(curl -s "$B/echo?a=//b")"
[ "$body2" = "/echo" ] && echo "  OK   a query string with // is left alone (path-only canonicalization)" \
                        || { echo "  FAIL query string was touched: got [$body2]"; fail=1; }

# The same rule in the other two modes: the guard must see the canonical path whatever delivers the request.
CGI="$(dirname "$FCGI")/lk-cgi"
cgi_status(){  # <env name> <value>
    ( cd "$T" && env -i PATH="$PATH" LOOK_SECRET="${LOOK_SECRET:-look-ci-secret-0123456789abcdef0123456789abcdef}" \
        GATEWAY_INTERFACE=CGI/1.1 REQUEST_METHOD=GET SCRIPT_NAME=/app.lk SCRIPT_FILENAME="$T/app.lk" "$1=$2" \
        "$CGI" "$T/app.lk" 2>/dev/null | tr -d '\r' | sed -n 's/^Status: \([0-9]*\).*/\1/p' | head -1 )
}
for u in /admin/x //admin/x ///admin//x /export/ //export /app.lk//admin/x /%61dmin/x /%%36%31dmin/x; do
    chk "CGI REQUEST_URI=$u" "$(cgi_status REQUEST_URI "$u")" 403
done
for u in /app.lk/admin/x /app.lk//admin/x /app.lk/export/ /app.lk//export /app.lk/%61dmin/x; do
    chk "CGI PATH_INFO=$u" "$(cgi_status PATH_INFO "$u")" 403
done

if command -v python3 >/dev/null 2>&1; then
    kill $pid 2>/dev/null; wait $pid 2>/dev/null
    FPORT=$((PORT + 1))
    ( cd "$T" && exec "$FCGI" --port "$FPORT" app.lk > "$T/fcgi.log" 2>&1 ) & pid=$!
    for i in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$FPORT") 2>/dev/null && break; sleep 0.1; done
    python3 - "$FPORT" "$T/app.lk" <<'PY' || fail=1
import os, socket, struct, sys
port, script = int(sys.argv[1]), sys.argv[2]
def rec(t, c): return struct.pack("!BBHHBx", 1, t, 1, len(c), 0) + c
def nv(k, v):
    k, v = k.encode(), v.encode()
    return bytes([len(k), len(v)]) + k + v
bad = 0
for uri in ("/admin/x", "//admin/x", "///admin//x", "/export/", "//export", "/app.lk//admin/x",
            "/%61dmin/x", "/%%36%31dmin/x"):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    params = dict(REQUEST_METHOD="GET", REQUEST_URI=uri, SCRIPT_NAME="/app.lk", SCRIPT_FILENAME=script,
                  DOCUMENT_ROOT=os.path.dirname(script), HTTP_HOST="x", REMOTE_ADDR="127.0.0.1")
    s.sendall(rec(1, struct.pack("!HB5x", 1, 0)) + rec(4, b"".join(nv(k, v) for k, v in params.items()))
              + rec(4, b"") + rec(5, b""))
    out = b""
    while True:
        h = s.recv(8, socket.MSG_WAITALL)
        if len(h) < 8: break
        _, t, _, cl, pl = struct.unpack("!BBHHB", h[:7])
        body = s.recv(cl + pl, socket.MSG_WAITALL)[:cl] if cl + pl else b""
        if t == 6: out += body
        if t == 3: break
    s.close()
    ok = b"403" in out.split(b"\r\n", 1)[0]
    print("  %s FastCGI REQUEST_URI=%s" % ("OK  " if ok else "FAIL", uri))
    bad |= not ok
sys.exit(bad)
PY
fi

[ $fail = 0 ] && echo "PASS: before_route() guards see the same path the router matches" \
              || { echo "FAIL: before_route() path canonicalization"; exit 1; }
