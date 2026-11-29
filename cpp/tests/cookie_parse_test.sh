#!/usr/bin/env bash
# The Cookie header is read as Go's net/http reads it: for a repeated name the FIRST value wins (a cookie planted from a
# sibling subdomain must not replace the session or CSRF cookie), also across two Cookie lines; the name is trimmed, one
# pair of quotes is removed, a part without '=' is the name with an empty value. Values with '"', '\' or non-ASCII bytes
# are kept (Go drops them; LOOK deliberately does not), and cookie::get percent-decodes (cookie::set encodes).
# Usage: cookie_parse_test.sh <lk-fcgi> [port]
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [port]}")" && pwd)/$(basename "$1")"
PORT="${2:-7603}"
TMP="$(mktemp -d)"; pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$TMP"' EXIT
export LOOK_SECRET="${LOOK_SECRET:-look-test-secret-0123456789abcdef0123456789}"
cat > "$TMP/app.lk" <<'LK'
route("GET", "/c", function() {
    $v = cookie::get("a")
    if ($v == null) { return response::text("[none]") }
    return response::text("[" . $v . "]")
})
LK
"$FCGI" --mode http --port "$PORT" "$TMP/app.lk" > "$TMP/log" 2>&1 & pid=$!
for i in $(seq 1 50); do curl -s -o /dev/null -m 1 "localhost:$PORT/c" && break; sleep 0.2; done
fail=0
is() { local got; got="$(curl -s -m 5 "${@:3}" "localhost:$PORT/c")"; if [ "$got" = "$2" ]; then echo "  OK   $1"; else echo "  FAIL $1: got $got, want $2"; fail=1; fi; }
is "repeated name: the first value"            "[1]"    -H 'Cookie: a=1; a=2'
is "two Cookie lines: the first value"         "[1]"    -H 'Cookie: a=1' -H 'Cookie: a=2'
is "a later line still holds other names"      "[3]"    -H 'Cookie: b=1' -H 'Cookie: a=3'
is "space before '=' belongs to the separator" "[1]"    -H 'Cookie: a =1'
is "one pair of quotes is removed"             "[x y]"  -H 'Cookie: a="x y"'
is "a part without '=' is an empty value"      "[]"     -H 'Cookie: a'
is "trailing tab trimmed"                      "[1]"    -H "$(printf 'Cookie: a=1\t; b=2')"
is "empty parts skipped"                       "[1]"    -H 'Cookie: ;;a=1;;'
is "quote inside a value is kept"              '[x"y]'  -H 'Cookie: a=x"y'
is "non-ASCII value is kept"                   "[ümit]" -H 'Cookie: a=ümit'
is "percent-encoded value is decoded"          "[A]"    -H 'Cookie: a=%41'
is "missing cookie"                            "[none]" -H 'Cookie: b=1'
[ $fail = 0 ] && echo "PASS: cookies are read like Go's net/http (first value wins)" || { echo "FAIL: cookie parsing"; cat "$TMP/log" | tail -5; exit 1; }
