#!/usr/bin/env bash
# Every status the program chooses goes through WebContext::set_status, and all three request
# modes must agree on what it does.
#
# Two things are pinned here. First, response::text and response::html honour a second argument
# the way response::json, error and redirect already did; it used to be accepted and dropped, so
# a handler written response::text("no", 403) answered 200. Second, a status outside 100-599 is
# a catchable error instead of a status line the wire cannot carry. The engine's own statuses
# (404 for no route, 500 for an uncaught error) do not pass through set_status and are unchanged.
# Usage: response_status_test.sh <lk-fcgi> [port] [lk-cgi]
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [port] [lk-cgi]}")" && pwd)/$(basename "$1")"
PORT="${2:-7762}"
CGI="${3:-$(dirname "$FCGI")/lk-cgi}"
# Resolved like FCGI above: every mode below runs with the site directory as its cwd, and a
# relative path would stop being this binary there.
CGI="$(cd "$(dirname "$CGI")" && pwd)/$(basename "$CGI")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; kill $pid 2>/dev/null' EXIT
pid=""; fail=0
export LOOK_SECRET="${LOOK_SECRET:-0123456789abcdef0123456789abcdef}"

cat > "$TMP/index.lk" <<'LK'
route("GET", "/text_code", function() { return response::text("no", 403) })
route("GET", "/html_code", function() { return response::html("<b>x</b>", 404) })
route("GET", "/text_only", function() { return response::text("plain") })
route("GET", "/json_code", function() { return response::json("d", 201) })
route("GET", "/pick",      function() { response::status(int(request::get("s"))); return response::text("b") })
route("GET", "/caught",    function() { try { response::status(0); return response::text("NOT REACHED") } catch ($e) { return response::text("caught: " . error::message($e)) } })
LK

check() { # check <label> <ok-or-empty> <detail>
    if [ -n "$2" ]; then echo "  OK   $1"; else echo "  FAIL $1 -- $3"; fail=1; fi
}
line1() { curl -s -i -m 5 "http://127.0.0.1:$PORT$1" | head -1 | tr -d '\r'; }
body()  { curl -s -m 5 "http://127.0.0.1:$PORT$1"; }

( cd "$TMP" && exec "$FCGI" --mode http --port "$PORT" index.lk > "$TMP/log.txt" 2>&1 ) & pid=$!
for i in $(seq 1 60); do curl -s -o /dev/null -m 1 "http://127.0.0.1:$PORT/text_only" && break; sleep 0.2; done

echo "== 1) response::text/html honour the status argument (--mode http)"
r="$(line1 /text_code)"; check "text(\"no\", 403) answers 403 ($r)" "$([ "$r" = 'HTTP/1.1 403 Forbidden' ] && echo ok)" "got '$r'"
b="$(body /text_code)";  check "its body is still the first argument" "$([ "$b" = "no" ] && echo ok)" "got '$b'"
r="$(line1 /html_code)"; check "html(\"<b>x</b>\", 404) answers 404 ($r)" "$([ "$r" = 'HTTP/1.1 404 Not Found' ] && echo ok)" "got '$r'"
r="$(line1 /text_only)"; check "one argument still answers 200 ($r)" "$([ "$r" = 'HTTP/1.1 200 OK' ] && echo ok)" "got '$r'"
r="$(line1 /json_code)"; check "json(\$d, 201) is unchanged ($r)" "$([ "$r" = 'HTTP/1.1 201 Created' ] && echo ok)" "got '$r'"

echo "== 2) a status outside 100-599 is an error, not a status line"
for s in 0 -1 7 99999 600 99; do
    r="$(line1 "/pick?s=$s")"
    check "status($s) does not reach the wire ($r)" \
          "$([ "$r" = 'HTTP/1.1 500 Internal Server Error' ] && echo ok)" "got '$r'"
done
check "the error names the range and the value" \
      "$(grep -q 'HTTP status must be between 100 and 599, got 0' "$TMP/log.txt" && echo ok)" \
      "$(grep -i 'status must' "$TMP/log.txt" | tail -1)"
b="$(body /caught)"
check "the error is catchable" "$(case "$b" in "caught: HTTP status must be between 100 and 599, got 0") echo ok;; esac)" "got '$b'"

echo "== 3) the whole range still works"
for s in 100 200 404 503 599; do
    r="$(line1 "/pick?s=$s")"
    check "status($s) is served ($r)" "$(case "$r" in "HTTP/1.1 $s "*) echo ok;; esac)" "got '$r'"
done
check "the server is alive after the refused statuses" "$(kill -0 $pid 2>/dev/null && echo ok)" "it died"
kill $pid 2>/dev/null; pid=""

echo "== 4) --mode fcgi and lk-cgi agree"
( cd "$TMP" && exec "$FCGI" --mode fcgi --port "$PORT" index.lk > "$TMP/fcgi.txt" 2>&1 ) & pid=$!
sleep 1
FG="$(dirname "$0")/fcgi_get.py"
if [ -f "$FG" ]; then
    sed 's|\.split("\\r\\n\\r\\n", 1)\[-1\]||' "$FG" > "$TMP/fg.py"
    for i in $(seq 1 60); do python3 "$TMP/fg.py" "$PORT" /text_only "$TMP/index.lk" 2>/dev/null | grep -q Status && break; sleep 0.2; done
    r="$(python3 "$TMP/fg.py" "$PORT" /text_code "$TMP/index.lk" | head -1 | tr -d '\r')"
    check "fcgi: text(\"no\", 403) answers 403 ($r)" "$([ "$r" = 'Status: 403 Forbidden' ] && echo ok)" "got '$r'"
    r="$(python3 "$TMP/fg.py" "$PORT" "/pick?s=0" "$TMP/index.lk" | head -1 | tr -d '\r')"
    check "fcgi: status(0) is refused ($r)" "$([ "$r" = 'Status: 500 Internal Server Error' ] && echo ok)" "got '$r'"
else
    echo "  SKIP fcgi mode (fcgi_get.py not next to this test)"
fi
kill $pid 2>/dev/null; pid=""

if [ -x "$CGI" ]; then
    cgi() { ( cd "$TMP" && REQUEST_METHOD=GET SCRIPT_FILENAME="$TMP/index.lk" DOCUMENT_ROOT="$TMP" \
        SCRIPT_NAME="$1" PATH_INFO="$1" QUERY_STRING="$2" SERVER_PROTOCOL=HTTP/1.1 \
        REMOTE_ADDR=127.0.0.1 "$CGI" 2>/dev/null | head -1 | tr -d '\r' ) }
    r="$(cgi /text_code '')"; check "cgi: text(\"no\", 403) answers 403 ($r)" "$([ "$r" = 'Status: 403 Forbidden' ] && echo ok)" "got '$r'"
    r="$(cgi /pick 's=0')";   check "cgi: status(0) is refused ($r)" "$([ "$r" = 'Status: 500 Internal Server Error' ] && echo ok)" "got '$r'"
else
    echo "  SKIP lk-cgi (not built)"
fi

[ $fail = 0 ] && echo "PASS: response status" || { echo "FAIL: response status"; exit 1; }
