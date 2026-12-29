#!/usr/bin/env bash
# fd 0 as a FastCGI LISTENING socket -- the real mod_fcgid / FcgidWrapper contract.
#
# The spec hands the application FCGI_LISTENSOCK_FILENO (fd 0) as a listening socket and the
# application accepts on it itself. lk-fcgi used to read fd 0 as if it were already a connected
# stream, which only holds when something feeds it a plain pipe: under real mod_fcgid the first
# read hit a listening socket, the process exited in a millisecond, and Apache served 500 with
# "End of script output before headers" -- so LOOK did not run under FcgidWrapper at all, while
# the pipe-mode tests stayed green because they feed a real pipe. This test feeds a listening
# socket, and takes TWO separate connections: one request would also pass if the process served
# a single connection and then died, which is not what mod_fcgid needs.
set -u
FCGI="${1:?usage: fcgi_listen_sock_test.sh <lk-fcgi>}"
PY=$(command -v python3 || command -v python) || { echo "SKIP: no python"; exit 0; }
HERE=$(cd "$(dirname "$0")" && pwd)
FCGI=$(cd "$(dirname "$FCGI")" && pwd)/$(basename "$FCGI")

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/site" "$W/outside"
cat > "$W/site/index.lk" <<'LK'
route("GET", "/", function() { response::text("listen-sock-ok") })
route("GET", "/again", function() { response::text("second-connection-ok") })
LK
cat > "$W/outside/evil.lk" <<'LK'
route("GET", "/", function() { response::text("OUTSIDE-RAN") })
LK

PORT=$(( 20000 + RANDOM % 20000 ))
"$PY" "$HERE/fcgi_listen_sock.py" "$FCGI" "$W/site/index.lk" "$PORT" "$W/server.log" > "$W/pid" 2>"$W/launch.err" &
LAUNCHER=$!
for _ in $(seq 60); do [ -s "$W/pid" ] && break; sleep 0.2; done
CHILD=$(cat "$W/pid" 2>/dev/null)
stop() { [ -n "${CHILD:-}" ] && kill "$CHILD" 2>/dev/null; kill "$LAUNCHER" 2>/dev/null; wait "$LAUNCHER" 2>/dev/null; }

fail=0
if [ -z "$CHILD" ]; then
    echo "  FAIL the launcher did not start lk-fcgi"; cat "$W/launch.err"; stop; exit 1
fi
sleep 0.5

one=$("$PY" "$HERE/fcgi_get.py" "$PORT" "/" "$W/site/index.lk" 2>&1)
case "$one" in
    *listen-sock-ok*) echo "  OK   fd 0 as a listening socket is accepted and the request is served" ;;
    *) echo "  FAIL fd 0 as a listening socket was not served -- got: $one"; fail=1 ;;
esac

two=$("$PY" "$HERE/fcgi_get.py" "$PORT" "/again" "$W/site/index.lk" 2>&1)
case "$two" in
    *second-connection-ok*) echo "  OK   the process accepts a SECOND connection (mod_fcgid reuses the process)" ;;
    *) echo "  FAIL the process did not survive the first connection -- got: $two"; fail=1 ;;
esac

# ── Which script this mode will run, and what bounds it ──────────────────────────────────────
# Accepting on fd 0 does not change WHERE the script may come from: the peer on that socket is the
# web server, so this mode uses the same contract as the pipe it replaces -- DOCUMENT_ROOT is taken
# from the request (mod_fcgid does not promise the process's working directory equals the document
# root), instead of the fixed startup root that --port mode confines to.
#
# So the three rows below state the contract exactly: a single forged value gets a request nowhere,
# and the thing that keeps an untrusted peer off this socket is the socket's own permissions -- real
# mod_fcgid creates it 0700, owned by the user the server runs as, and that user can already run
# lk-fcgi directly. The third row therefore asserts that a peer who forges DOCUMENT_ROOT *and*
# SCRIPT_FILENAME together IS served: that is the documented behaviour, not an oversight. Tighten
# this mode and that row is the one to change deliberately -- it is here so the change cannot be
# silent.
forged() { "$PY" "$HERE/fcgi_script_confinement.py" "$PORT" "REQUEST_METHOD=GET" "REQUEST_URI=/" "$@" 2>&1; }

out=$(forged "SCRIPT_FILENAME=$W/outside/evil.lk" "DOCUMENT_ROOT=$W/site")
case "$out" in
    *OUTSIDE-RAN*) echo "  FAIL a forged SCRIPT_FILENAME alone ran a script outside the document root"; fail=1 ;;
    *listen-sock-ok*) echo "  OK   a forged SCRIPT_FILENAME alone is refused (the document root still bounds it)" ;;
    *) echo "  FAIL a forged SCRIPT_FILENAME alone: neither refused nor served -- got: $out"; fail=1 ;;
esac

out=$(forged "DOCUMENT_ROOT=$W/site" "SCRIPT_NAME=/../outside/evil.lk")
case "$out" in
    *OUTSIDE-RAN*) echo "  FAIL a traversal in SCRIPT_NAME escaped the document root"; fail=1 ;;
    *) echo "  OK   a traversal in SCRIPT_NAME is refused" ;;
esac

out=$(forged "SCRIPT_FILENAME=$W/outside/evil.lk" "DOCUMENT_ROOT=$W/outside")
case "$out" in
    *OUTSIDE-RAN*) echo "  OK   DOCUMENT_ROOT+SCRIPT_FILENAME together are followed (documented: the peer on this socket is the web server; the socket's permissions are the boundary)" ;;
    *) echo "  FAIL the documented pipe contract changed: a self-consistent DOCUMENT_ROOT+SCRIPT_FILENAME was refused -- got: $out"; fail=1 ;;
esac

if grep -q "accepting on fd 0" "$W/server.log" 2>/dev/null; then
    echo "  OK   the server reports FastCGI socket mode, not pipe mode"
else
    echo "  FAIL the server did not report FastCGI socket mode -- log:"; sed -n '1,10p' "$W/server.log"; fail=1
fi

stop
[ $fail -eq 0 ] && echo "PASS: lk-fcgi accepts on fd 0 when the web server hands it a listening socket" \
                || echo "FAIL: fd 0 listening-socket mode"
exit $fail
