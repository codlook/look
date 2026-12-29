#!/usr/bin/env bash
# before_route() behaves the same in --mode http, FastCGI and CGI: it runs on every request
# (unmatched paths too), in registration order, wherever it is declared, stop() ends the request,
# and a throwing guard never lets the handler run.
set -u
FCGI="${1:-./build/lk-fcgi}"
CGI="${2:-./build/lk-cgi}"
SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail=0
T="$(mktemp -d)"
check() { if [[ "$2" == "$3"* ]]; then echo "  OK   $1"; else echo "  FAIL $1: got '$2', want '$3'"; fail=1; fi; }
# app <name>: the script is read from stdin; the three servers are started on it.
app() {
    cat > "$T/$1.lk"
    source "$SELFDIR/three_modes.sh" "$FCGI" "$CGI" "$T/$1.lk"
}
up() { tm_start || { echo "  FAIL the servers did not start"; exit 1; }; }
body() { cat "$TM/b" 2>/dev/null; }
header() { grep -i "^$1:" "$TM/h" 2>/dev/null | head -1 | sed 's/^[^:]*: *//'; }

GUARD='use string
before_route(function() {
    if (string::starts_with(request::path(), "/admin")) {
        response::json(["error" => "blocked"], 403)
        stop()
    }
})'

app basic <<EOF2
$GUARD
route("GET", "/admin/x", function() { response::text("ADMIN-OK") })
route("GET", "/public", function() { response::text("PUBLIC-OK") })
EOF2
up
for mode in http fcgi cgi; do
    for p in /admin/x //admin/x /admin/x/ /%61dmin/x /%%36%31dmin/x; do
        st=$(tm_req "$mode" GET "$p"); check "[$mode] guard stops $p" "$st $(body)" '403 {"error":"blocked"}'
    done
    st=$(tm_req "$mode" GET /public); check "[$mode] other paths pass" "$st $(body)" "200 PUBLIC-OK"
done
tm_cleanup

app late <<EOF2
route("GET", "/admin/late", function() { response::text("LATE-ADMIN-OK") })
$GUARD
EOF2
up
for mode in http fcgi cgi; do
    st=$(tm_req "$mode" GET /admin/late); check "[$mode] a guard declared after the route still applies" "$st" "403"
done
tm_cleanup

app seen <<'EOF2'
before_route(function() { response::header("X-Guard-Ran", "yes") })
route("GET", "/known", function() { response::text("KNOWN-OK") })
EOF2
up
for mode in http fcgi cgi; do
    st=$(tm_req "$mode" GET /unknown-path); check "[$mode] guard runs on an unmatched path" "$st $(header x-guard-ran)" "404 yes"
done
tm_cleanup

app throwing <<'EOF2'
before_route(function() { throw("guard failed") })
route("GET", "/x", function() { response::text("X-OK") })
EOF2
up
for mode in http fcgi cgi; do
    st=$(tm_req "$mode" GET /x); check "[$mode] a throwing guard answers 500" "$st" "500"
    [[ "$(body)" == *X-OK* ]] && { echo "  FAIL [$mode] the handler ran after a throwing guard"; fail=1; }
done
tm_cleanup

app order <<'EOF2'
before_route(function() { response::header("X-MW1", "ran") })
before_route(function() { response::header("X-MW2", "ran") })
before_route(function() { response::json(["error" => "third"], 403); stop() })
route("GET", "/x", function() { response::text("X-OK") })
EOF2
up
for mode in http fcgi cgi; do
    st=$(tm_req "$mode" GET /x); check "[$mode] guards run in order" "$st $(header x-mw1) $(header x-mw2)" "403 ran ran"
done
tm_cleanup

app group <<'EOF2'
before_route(function() { response::header("X-Guard-Ran", "yes") })
$deny = function() { response::json(["error" => "group"], 403); stop() };
route::group("/g", [$deny], function() {
    route("GET", "/x", function() { response::text("GROUP-OK") })
})
EOF2
up
for mode in http fcgi cgi; do
    st=$(tm_req "$mode" GET /g/x); check "[$mode] before_route and a group middleware" "$st $(header x-guard-ran)" "403 yes"
done
tm_cleanup

# The guard lives only in a `use` module; the main script never names before_route.
app module <<'EOF2'
use "guard_mod.lk"
route("GET", "/admin/x", function() { response::text("ADMIN-OK") })
EOF2
printf '%s\n' "$GUARD" > "$TM/guard_mod.lk"
up
for mode in http fcgi cgi; do
    st=$(tm_req "$mode" GET /admin/x); check "[$mode] a guard from a module applies" "$st" "403"
done
tm_cleanup

# Without before_route(), lk-cgi answers as before: the script ends at the matched route.
app plain <<'EOF2'
route("GET", "/x", function() { response::text("X-OK") })
print("AFTER-ROUTE")
EOF2
up
st=$(tm_req cgi GET /x); check "[cgi] without a guard the script still ends at the matched route" "$st $(body)" "200 X-OK"
[[ "$(body)" == *AFTER-ROUTE* ]] && { echo "  FAIL [cgi] code after the matched route ran"; fail=1; }
tm_cleanup

rm -rf "$T"
if [ "$fail" = 0 ]; then echo "PASS: before_route() behaves the same across http, FastCGI and CGI"
else echo "FAIL: before_route() mode parity"; exit 1; fi
