#!/usr/bin/env bash
# lk-cgi's request::path() must return the same canonical form as the other modes.
set -u
CGI="${1:-./build/lk-cgi}"
TMP=$(mktemp -d)
fail=0
check() { if [[ "$3" == *"$2"* ]]; then echo "  OK   $1"; else echo "  FAIL $1: got '$3'"; fail=1; fi; }

cat > "$TMP/index.lk" <<'LK'
use string
$guard = function() {
    $p = request::path()
    if (string::starts_with($p, "/admin")) {
        response::json(["error" => "forbidden"], 403)
        stop()
    }
}
route("GET", "/admin", [$guard], function() { response::text("ADMIN-OK") })
route("GET", "/public", function() { response::text("PUBLIC-OK") })
LK

for path in "/index.lk/admin" "/index.lk//admin/" "/index.lk/admin/" "/index.lk/%61dmin" "/index.lk/%%36%31dmin"; do
    out=$(REQUEST_METHOD=GET PATH_TRANSLATED="$TMP/index.lk" PATH_INFO="$path" "$CGI" < /dev/null 2>&1)
    check "PATH_INFO=$path is canonicalized before the route-level guard sees it (403)" "403" "$out"
done

# Positive control: an unprotected path still runs normally.
out=$(REQUEST_METHOD=GET PATH_TRANSLATED="$TMP/index.lk" PATH_INFO="/index.lk/public" "$CGI" < /dev/null 2>&1)
check "PATH_INFO=/index.lk/public (unprotected) still runs (positive control)" "PUBLIC-OK" "$out"

rm -rf "$TMP"
if [ "$fail" = 0 ]; then echo "PASS: lk-cgi request::path() is canonicalized the same way as the other modes"
else echo "FAIL: lk-cgi path canonicalization"; exit 1; fi
