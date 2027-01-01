#!/usr/bin/env bash
# A CGI body that is shorter than Content-Length must be REFUSED, not padded.
#
# lk-cgi sized the body with resize(Content-Length) and then did one unchecked read(). A client that
# promised 1000 bytes and sent 10 got the application a 1000-byte body, 990 of them NUL, with no way
# to tell (50000/5 gave 49995 NUL bytes). Anything that hashes, parses, stores or length-checks the
# body took attacker-chosen padding for real data. resize() also value-initializes, so the promise
# alone cost up to 10 MB of touched memory per request before a single body byte arrived.
#
# Usage: cgi_body_truncation_test.sh <lk-cgi>
set -u
CGI="$(cd "$(dirname "${1:?usage: $0 <lk-cgi>}")" && pwd)/$(basename "$1")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  OK   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
cat > "$TMP/app.lk" <<'LK'
route("POST", "/e", function() {
    return response::text(request::body())
})
LK
# run <claimed Content-Length> <bytes actually sent> -> the whole CGI response
run() {
    printf "%${2}s" "" | tr ' ' 'x' | env -i PATH="$PATH" APP_ENV=development \
        MSYS2_ENV_CONV_EXCL="PATH_INFO;REQUEST_URI" \
        REQUEST_METHOD=POST SCRIPT_FILENAME="$TMP/app.lk" DOCUMENT_ROOT="$TMP" \
        PATH_INFO=/e REQUEST_URI=/e QUERY_STRING= CONTENT_TYPE=application/octet-stream \
        CONTENT_LENGTH="$1" GATEWAY_INTERFACE=CGI/1.1 \
        LOOK_SECRET=look-test-secret-0123456789abcdef0123456789 "$CGI" 2>/dev/null > "$TMP/out"
    tr -d '\r' < "$TMP/out" > "$TMP/resp"
}
# $( ) drops NUL bytes, so a NUL count taken through a substitution is always 0 -- it would be a
# sub-assertion that can never fail. Count them from the file instead.
nulls() { sed '1,/^$/d' "$TMP/resp" | tr -dc '\0' | wc -c | tr -d ' '; }
resp()  { cat "$TMP/resp"; }
status() { grep -ia '^Status:' "$TMP/resp" | head -1 | awk '{print $2}'; }
payload() { sed '1,/^$/d' "$TMP/resp"; }

run 10 10; b="$(payload)"
[ "$(printf '%s' "$b" | wc -c)" = 10 ] && [ "$(printf '%s' "$b" | tr -dc '\0' | wc -c)" = 0 ] \
    && ok "an honest body (claims 10, sends 10) arrives whole and unpadded" \
    || bad "an honest body was altered: $(printf '%s' "$b" | wc -c) bytes"

for pair in "1000 10" "50000 5" "262145 1"; do
    set -- $pair
    run "$1" "$2"; s="$(status)"; n="$(nulls)"
    [ "$s" = "400" ] && [ "$n" = 0 ] \
        && ok "claims $1, sends $2: refused with 400, no NUL padding" \
        || bad "claims $1, sends $2: status=${s:-200}, $n NUL bytes reached the application"
done

run 12abc 1; s="$(status)"
[ "$s" = "400" ] && ok "a Content-Length that is not a number is refused with 400" \
                 || bad "a non-numeric Content-Length gave status=${s:-200}"

run 20971520 1; s="$(status)"
[ "$s" = "413" ] && ok "a body over the limit is refused with 413" \
                 || bad "an over-limit body gave status=${s:-200}"

[ $fail = 0 ] && echo "PASS: a short CGI body is refused, never padded" \
              || { echo "FAIL: CGI body truncation"; exit 1; }
