#!/usr/bin/env bash
# lk-fcgi's resolve_script() must not run a script outside the server's own root, no matter which
# CGI variable (PATH_TRANSLATED, SCRIPT_FILENAME, SCRIPT_NAME+DOCUMENT_ROOT, PATH_INFO) names it:
# those variables arrive over the FastCGI wire itself, so a doc-root check alone is not a fix when
# the "doc root" is just another value the same request supplies. The confinement root is fixed
# ONCE at process startup (the working directory — never a per-request variable); every branch of
# resolve_script() is confined to it.
#
# POSITIVE CONTROL: a legitimate request (SCRIPT_NAME+DOCUMENT_ROOT, or PATH_TRANSLATED) that
# resolves INSIDE the server's own root must still work.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7918}"
# Absolute: every launch below first cd's into a site directory, so a relative path here
# would resolve against that directory instead of the one this script was invoked from.
case "$FCGI" in /*) ;; *) FCGI="$(pwd)/$FCGI" ;; esac
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }
DIR="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

mkdir -p "$TMP/site" "$TMP/outside"
cat > "$TMP/site/index.lk" <<'LK'
route("GET", "/", function() { response::text("site") })
LK
cat > "$TMP/outside/evil.lk" <<'LK'
route("GET", "/", function() { response::text("PWNED:" . env("SECRET_VAR")) })
LK

fail=0
( cd "$TMP/site" && SECRET_VAR=topsecret "$FCGI" --port "$PORT" >"$TMP/srv.log" 2>&1 & echo $! > "$TMP/pid" )
SRV=$(cat "$TMP/pid")
for i in $(seq 1 30); do python3 -c "import socket;socket.create_connection(('127.0.0.1',$PORT),1).close()" 2>/dev/null && break; sleep 0.2; done

check(){ # desc expect_substr got
    if [[ "$3" == *"$2"* ]]; then echo "  OK   $1"; else echo "  FAIL $1 -- got: $3"; fail=1; fi
}

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "SCRIPT_FILENAME=$TMP/outside/evil.lk" "DOCUMENT_ROOT=$TMP/site")
check "SCRIPT_FILENAME outside the root does not run (no PWNED, no secret)" "" "${out/PWNED*/PWNED}"
check "SCRIPT_FILENAME outside the root: falls back to the site's own index" "site" "$out"

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "PATH_TRANSLATED=$TMP/outside/evil.lk")
check "PATH_TRANSLATED outside the root does not run" "site" "$out"

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "DOCUMENT_ROOT=$TMP/outside" "SCRIPT_NAME=/evil.lk")
check "DOCUMENT_ROOT+SCRIPT_NAME claiming the outside dir does not run (root wins over a claimed doc root)" "site" "$out"

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "PATH_TRANSLATED=$TMP/site/index.lk")
check "PATH_TRANSLATED inside the root still runs (positive control)" "site" "$out"

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "DOCUMENT_ROOT=$TMP/site" "SCRIPT_NAME=/index.lk")
check "DOCUMENT_ROOT+SCRIPT_NAME inside the root still runs (positive control)" "site" "$out"

mkdir -p "$TMP/site2"
ln -s "$TMP/outside/evil.lk" "$TMP/site2/evil.lk" 2>/dev/null
cat > "$TMP/site2/index.lk" <<'LK'
route("GET", "/", function() { response::text("site2") })
LK
echo "ran" > "$TMP/site2/evil.txt"
PORT2=$((PORT + 1))
( cd "$TMP/site2" && "$FCGI" --port "$PORT2" >"$TMP/srv2.log" 2>&1 & echo $! > "$TMP/pid2" )
for i in $(seq 1 30); do python3 -c "import socket;socket.create_connection(('127.0.0.1',$PORT2),1).close()" 2>/dev/null && break; sleep 0.2; done

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT2" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "SCRIPT_FILENAME=$TMP/site2/evil.lk")
check "a symlink inside the root pointing outside it is rejected (weakly_canonical sees through it)" "site2" "$out"

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT2" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "SCRIPT_FILENAME=$TMP/site2/evil.txt")
check "a non-.lk extension is rejected even when named like a real file inside the root" "site2" "$out"
kill "$(cat "$TMP/pid2")" 2>/dev/null

root_out=$(cd / && timeout 3 "$FCGI" --port 7922 2>&1 </dev/null || true)
if echo "$root_out" | grep -qi "filesystem root"; then
    echo "  OK   starting with the script root at the filesystem root (no --script, no WorkingDirectory=) refuses to start"
else
    echo "  FAIL starting with the script root at the filesystem root should refuse -- got: $root_out"; fail=1
fi

CGI="${FCGI%lk-fcgi}lk-cgi"
if [ -x "$CGI" ]; then
    out=$(REQUEST_METHOD=GET PATH_TRANSLATED="$TMP/site/index.lk" "$CGI" 2>&1)
    check "lk-cgi: PATH_TRANSLATED without DOCUMENT_ROOT runs unconfined (soft — no network listener to forge this on)" "site" "$out"
    out=$(REQUEST_METHOD=GET PATH_TRANSLATED="$TMP/site/index.lk" DOCUMENT_ROOT="/" "$CGI" 2>&1)
    check "lk-cgi: DOCUMENT_ROOT=\"/\" (unusable) also falls back to unconfined, same as absent" "site" "$out"
    out=$(REQUEST_METHOD=GET PATH_TRANSLATED="$TMP/site/index.lk" DOCUMENT_ROOT="$TMP/site" "$CGI" 2>&1)
    check "lk-cgi: PATH_TRANSLATED with DOCUMENT_ROOT present still runs (positive control)" "site" "$out"
    out=$(REQUEST_METHOD=GET PATH_TRANSLATED="$TMP/outside/evil.lk" DOCUMENT_ROOT="$TMP/site" "$CGI" 2>&1)
    check "lk-cgi: PATH_TRANSLATED outside a USABLE DOCUMENT_ROOT is still confined (defense in depth kept)" "400" "$out"
else
    echo "  (skipped: lk-cgi not found next to $FCGI)"
fi

mkdir -p "$TMP/site3/app"
cat > "$TMP/site3/app/index.lk" <<'LK'
route("GET", "/", function() { response::text("app-ok") })
LK
cat > "$TMP/site3/other.lk" <<'LK'
route("GET", "/", function() { response::text("other-ok") })
LK
PORT3=$((PORT + 2))
( cd "$TMP/site3" && "$FCGI" --port "$PORT3" --script "$TMP/site3/app/index.lk" >"$TMP/srv3.log" 2>&1 & echo $! > "$TMP/pid3" )
for i in $(seq 1 30); do python3 -c "import socket;socket.create_connection(('127.0.0.1',$PORT3),1).close()" 2>/dev/null && break; sleep 0.2; done
out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT3" \
    "REQUEST_METHOD=GET" "REQUEST_URI=/" "DOCUMENT_ROOT=$TMP/site3" "SCRIPT_NAME=/other.lk")
check "--script in a subdirectory does not narrow the root below the working directory (a sibling .lk still runs)" "other-ok" "$out"
kill "$(cat "$TMP/pid3")" 2>/dev/null

out=$(python3 "$DIR/fcgi_script_confinement.py" "$PORT" \
    "REQUEST_METHOD=GET" "REQUEST_URI=" "DOCUMENT_ROOT=$TMP/site" "SCRIPT_NAME=/index.lk")
check "an empty REQUEST_URI canonicalizes to / (the index route still matches)" "site" "$out"

# Pipe mode (mod_fcgid/FcgidWrapper, Windows/XAMPP): no TCP listener, so DOCUMENT_ROOT is
# trusted like lk-cgi's — NOT the process's cwd, which mod_fcgid never promises equals the
# site's doc root. Simulate a cwd that is deliberately NOT the site root (cgi-bin vs. the site).
PY="$(command -v python3)"
if [ -n "$PY" ]; then
    mkdir -p "$TMP/cgi-bin" "$TMP/pipesite"
    cat > "$TMP/pipesite/index.lk" <<'LK'
route("GET", "/", function() { response::text("pipesite-ok") })
LK
    out=$(cd "$TMP/cgi-bin" && "$PY" - "$FCGI" "$TMP/pipesite" <<'PYEOF'
import subprocess, struct, sys
fcgi, doc = sys.argv[1], sys.argv[2]
def rec(t, rid, c): return struct.pack("!BBHHBx", 1, t, rid, len(c), 0) + c
def nv(k, v):
    k, v = k.encode(), v.encode()
    return bytes([len(k), len(v)]) + k + v
params = dict(REQUEST_METHOD="GET", REQUEST_URI="/", DOCUMENT_ROOT=doc, SCRIPT_NAME="/index.lk",
              SERVER_PROTOCOL="HTTP/1.1", SERVER_NAME="x", SERVER_PORT="80", REMOTE_ADDR="127.0.0.1")
p = b"".join(nv(k, v) for k, v in params.items())
msg = rec(1, 1, struct.pack("!HB5x", 1, 0)) + rec(4, 1, p) + rec(4, 1, b"") + rec(5, 1, b"")
proc = subprocess.run([fcgi], input=msg, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
sys.stdout.write(proc.stdout.decode("utf-8", "replace"))
PYEOF
)
    check "pipe mode trusts DOCUMENT_ROOT (cwd is cgi-bin, not the site; no --port given)" "pipesite-ok" "$out"

    root_out=$(cd / && echo -n "" | timeout 3 "$FCGI" 2>&1 || true)
    if echo "$root_out" | grep -qi "filesystem root"; then
        echo "  FAIL pipe mode with cwd=/ must NOT refuse to start (no TCP listener to protect) -- got: $root_out"; fail=1
    else
        echo "  OK   pipe mode with cwd=/ does not refuse to start (no TCP listener; DOCUMENT_ROOT is trusted instead)"
    fi

    mkdir -p "$TMP/pipeoutside"
    cat > "$TMP/pipeoutside/evil.lk" <<'LK'
route("GET", "/", function() { response::text("PWNED") })
LK
    pipe_fcgi() {  # <extra python dict literal for params>
        ( cd "$TMP/cgi-bin" && "$PY" - "$FCGI" "$1" <<'PYEOF'
import subprocess, struct, sys
fcgi, extra = sys.argv[1], eval(sys.argv[2]) if len(sys.argv) > 2 else {}
def rec(t, rid, c): return struct.pack("!BBHHBx", 1, t, rid, len(c), 0) + c
def nv(k, v):
    k, v = k.encode(), v.encode()
    return bytes([len(k), len(v)]) + k + v
params = dict(REQUEST_METHOD="GET", REQUEST_URI="/", SERVER_PROTOCOL="HTTP/1.1",
              SERVER_NAME="x", SERVER_PORT="80", REMOTE_ADDR="127.0.0.1")
params.update(extra)
p = b"".join(nv(k, v) for k, v in params.items())
msg = rec(1, 1, struct.pack("!HB5x", 1, 0)) + rec(4, 1, p) + rec(4, 1, b"") + rec(5, 1, b"")
proc = subprocess.run([fcgi], input=msg, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
sys.stdout.write(proc.stdout.decode("utf-8", "replace"))
PYEOF
)
    }
    out=$(pipe_fcgi "{'SCRIPT_FILENAME': '$TMP/pipeoutside/evil.lk', 'DOCUMENT_ROOT': '$TMP/pipesite'}")
    check "pipe mode: SCRIPT_FILENAME outside DOCUMENT_ROOT is rejected (falls back to the site's own index)" "pipesite-ok" "${out/PWNED*/PWNED}"
    check "pipe mode: SCRIPT_FILENAME outside DOCUMENT_ROOT does not run (no PWNED)" "pipesite-ok" "$out"

    # Soft: a pipe-mode request with no usable DOCUMENT_ROOT has nothing to confine to (no network
    # listener another process could forge this on, same as lk-cgi) -- it runs unconfined instead
    # of a hard 400, the old (pre-fix) behavior.
    out=$(pipe_fcgi "{'SCRIPT_FILENAME': '$TMP/pipesite/index.lk'}")
    check "pipe mode: no DOCUMENT_ROOT at all runs unconfined (soft, like lk-cgi)" "pipesite-ok" "$out"

    out=$(pipe_fcgi "{'SCRIPT_NAME': '$TMP/pipeoutside/evil.lk', 'DOCUMENT_ROOT': '/'}")
    check "pipe mode: DOCUMENT_ROOT=/ (unusable) also runs unconfined via SCRIPT_NAME (branch 3)" "PWNED" "$out"

    out=$(pipe_fcgi "{'PATH_INFO': '$TMP/pipeoutside/evil.lk', 'DOCUMENT_ROOT': '/'}")
    check "pipe mode: DOCUMENT_ROOT=/ (unusable) also runs unconfined via PATH_INFO (branch 4)" "PWNED" "$out"

    # The kept defense in depth (a USABLE DOCUMENT_ROOT still confines) was already checked
    # above, by the earlier "SCRIPT_FILENAME outside DOCUMENT_ROOT is rejected" pair.
fi

if [ "$fail" = 0 ]; then echo "PASS: FastCGI script resolution is confined to the server's own root"; else echo "FAIL: FastCGI script confinement"; fi
exit $fail
