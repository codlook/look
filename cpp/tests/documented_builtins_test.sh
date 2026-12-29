#!/usr/bin/env bash
# Four things the documentation promised and the engine did not do:
#   * const { A = iota * 10  B  C } was a compile error (only a bare iota worked)
#   * route::matched() always returned false; it returns the matched route's pattern
#   * is_int($x) ... is_function($x) stopped with "unavailable (not linked)" / "Undefined variable"
#   * lk --check (and look::check) said OK for names that do not exist when the program runs
# The last part runs every bare name, so a built-in that is listed but not linked goes red.
# Usage: documented_builtins_test.sh <lk> <lk-fcgi>
LK="$(cd "$(dirname "${1:?usage: $0 <lk> <lk-fcgi>}")" && pwd)/$(basename "$1")"
FCGI="$(cd "$(dirname "${2:?usage: $0 <lk> <lk-fcgi>}")" && pwd)/$(basename "$2")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; [ -n "${pid:-}" ] && kill "$pid" 2>/dev/null' EXIT
PORT="${PORT:-7761}"
cd "$TMP" || exit 1
fail=0
eq() { [ "$2" = "$3" ] && echo "  OK   $1" || { echo "  FAIL $1: got [$2] want [$3]"; fail=1; }; }
run() { cat > t.lk; "$LK" t.lk 2>&1 | tr -d '\r' | tr '\n' ' ' | sed 's/ *$//'; }

echo "iota:"
eq "expression repeats with the next value" "$(run <<'LK'
const {
    SMALL = iota * 10
    MEDIUM
    LARGE
}
print(SMALL, MEDIUM, LARGE)
LK
)" "0 10 20"
eq "iota inside a larger expression, a call and a string" "$(run <<'LK'
const { A = (iota + 1) * (iota + 1), B, C }
const { P = "p" . iota, Q }
const { X = max(iota, 1), Y, Z }
print(A, B, C, P, Q, X, Y, Z)
LK
)" "1 4 9 p0 p1 1 1 2"
eq "a second block starts again at 0" "$(run <<'LK'
const { A = iota * 2, B }
const { C = iota * 3, D }
print(A, B, C, D)
LK
)" "0 2 0 3"
eq "a new expression replaces the repeated one" "$(run <<'LK'
const { A = iota * 10, B, C = iota + 100, D }
print(A, B, C, D)
LK
)" "0 10 102 103"
# These compiled before: their values must not move.
eq "bare iota and plain values keep their values" "$(run <<'LK'
const { A = iota, B, C }
const { D = iota, E = 200, F }
const { G = 100, H }
const { I = "x", J = iota, K }
const { L = 1 + 2, M }
print(A, B, C, D, E, F, G, H, I, J, K, L, M)
LK
)" "0 1 2 0 200 1 100 0 x 0 1 3 0"
eq "iota outside a const block is named in the error" "$(run <<'LK' | grep -c 'iota can only be used inside a const block'
print(iota)
LK
)" "1"
eq "iota in a function inside a const block too" "$(run <<'LK' | grep -c 'iota can only be used inside a const block'
const { A = fn() => iota }
LK
)" "1"

echo "is_*:"
PRED='$values = [1, 1.5, "s", true, [1], null, fn() => 1]
$out = ""
foreach ($values as $v) {
    $row = [is_int($v), is_float($v), is_string($v), is_bool($v), is_array($v), is_null($v), is_function($v)]
    $same = [type::is_int($v), type::is_float($v), type::is_string($v), type::is_bool($v), type::is_array($v), type::is_null($v), type::is_function($v)]
    foreach ($row as $i => $b) {
        if ($b != $same[$i]) { $out = $out . "DIFFERS " }
        $out = $out . ($b ? "1" : "0")
    }
    $out = $out . " "
}'
WANT="1000000 0100000 0010000 0001000 0000100 0000010 0000001"
eq "global and type:: forms agree (command line)" "$(printf 'use type\n%s\nprint($out)\n' "$PRED" | run)" "$WANT"
eq "no use needed for the global form" "$(echo 'print(is_int(1), is_function(1))' | run)" "true false"

cat > web.lk <<LK
use type
use look
\$at_setup = is_int(1) ? "yes" : "no"
before_route(function() { response::header("X-Before", is_null(route::matched()) ? "null" : "set") })
function guard() { response::header("X-Guard", route::matched()) }
route("GET", "/product/{id}", [guard], fn(\$id) => response::text(\$id . " " . route::matched()))
route("GET", "/product/new", fn() => response::text(route::matched()))
route("*", "/any/{x}", fn(\$x) => response::text(route::matched()))
route::group("/api", [], function() {
    route("GET", "/item/{id}", fn(\$id) => response::text(route::matched()))
})
route("GET", "/setup", function() use (\$at_setup) { return response::text(\$at_setup) })
route("GET", "/pred", function() {
$PRED
    return response::text(\$out)
})
route("GET", "/check", fn() => response::json([look::check("print(map(1))"), look::check("print(is_int(1), args())")]))
route("404", fn() => response::text(is_null(route::matched()) ? "null" : "set"))
LK
( exec "$FCGI" --mode http --port "$PORT" --workers 1 web.lk > web.log 2>&1 ) & pid=$!
for i in $(seq 1 60); do curl -s -o /dev/null -m 1 "localhost:$PORT/setup" && break; sleep 0.05; done
get() { curl -s -m 3 "localhost:$PORT$1" | sed 's/ *$//'; }
eq "is_* agree in a web route"    "$(get /pred)" "$WANT"
eq "is_* at the top level (web)"  "$(get /setup)" "yes"
echo "route::matched:"
eq "pattern of a route with a parameter" "$(get /product/42)" "42 /product/{id}"
eq "pattern of a fixed route"            "$(get /product/new)" "/product/new"
eq "route for every method"              "$(get /any/1)" "/any/{x}"
eq "route in a group has the full pattern" "$(get /api/item/3)" "/api/item/{id}"
eq "null when no route matched"          "$(get /none)" "null"
H="$(curl -s -m 3 -D - -o /dev/null "localhost:$PORT/product/42" | tr -d '\r')"
eq "route middleware sees the pattern"   "$(echo "$H" | sed -n 's/^X-Guard: //ip')" "/product/{id}"
eq "null in before_route"                "$(echo "$H" | sed -n 's/^X-Before: //ip')" "null"
echo "check:"
C="$(get /check)"
eq "look::check rejects a name that does not exist" "$(echo "$C" | grep -c 'Undefined function: map')" "1"
eq "look::check accepts is_int and args"            "$(echo "$C" | grep -o '"ok":true' | wc -l | tr -d ' ')" "1"
kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; pid=""

# Every bare name: --check says OK exactly when running it finds the name.
names="$("$LK" --builtins | tr -d '\r' | grep -v :: | grep -vxE 'print|write')
len intval floatval strval boolval json header redirect parallel is_function
map filter reduce sort reverse slice contains keys values range isset unset type response
jwt_sign jwt_verify jwt_decode no_such_function"
n=0; wrong=""
for name in $names; do
    n=$((n+1)); echo "\$r = $name(1)" > n.lk
    found=yes; timeout 5 "$LK" n.lk 2>&1 < /dev/null | grep -qE "not linked|Undefined variable: $name" && found=no
    checked=yes; "$LK" --check n.lk 2>&1 | grep -q "Undefined function: $name" && checked=no
    [ $found = $checked ] || wrong="$wrong $name(run:$found,check:$checked)"
done
[ "$n" -gt 60 ] || { echo "  FAIL only $n names were tried"; fail=1; }
eq "--check agrees with running, for $n names" "$wrong" ""

[ $fail = 0 ] && echo "PASS: documented built-ins" || { echo "FAIL: documented built-ins"; exit 1; }
