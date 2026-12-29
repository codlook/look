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

[ $fail = 0 ] && echo "PASS: before_route() guards see the same path the router matches" \
              || { echo "FAIL: before_route() path canonicalization"; exit 1; }
