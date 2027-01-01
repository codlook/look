#!/usr/bin/env bash
# A promised body is not a paid body.
#
# Content-Length says how large the body WILL be. A client can open a connection, send headers
# claiming the maximum body size, and then send nothing. If the server sizes the destination for the
# full promise, each such connection charges it up to LOOK_MAX_BODY_SIZE (10 MB by default) for bytes
# that never arrive -- and because the memory budget counts the allocation rather than the pages
# touched, the server starts refusing legitimate requests with 503 while its RSS is still ~8 MB.
# Measured on 1.1.15, against a 256 MiB limit: 30 such connections, 1,680 bytes of traffic in all,
# and legitimate requests stopped being answered.
#
# This test holds connections open with a large promise and no body, and checks that ordinary
# requests keep being answered.
set -u
FCGI="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
PORT="${PORT:-7869}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; [ -n "${pid:-}" ] && kill $pid 2>/dev/null' EXIT
ulimit -n 4096 2>/dev/null || true
cd "$TMP" || exit 1
echo 'route("GET", "/ok", fn() => response::text("alive"))' > app.lk
# A small limit makes the effect observable without needing thousands of connections; the defect is
# the RATIO between what a client sends and what it charges, which no limit changes.
LOOK_SECRET=look-test-secret-0123456789abcdef0123456789 LOOK_MEMORY_LIMIT=256MiB \
  "$FCGI" --mode http --port "$PORT" app.lk > srv.log 2>&1 & pid=$!
for i in $(seq 1 100); do curl -s -m 1 -o /dev/null "localhost:$PORT/ok" && break; sleep 0.1; done
kill -0 $pid 2>/dev/null || { echo "FAIL: the server did not start"; sed -n 1,5p srv.log; exit 1; }
sleep 1
python3 - "$PORT" <<'PY'
import socket, subprocess, sys, time
port = int(sys.argv[1]); fail = 0
def ok(m): print("  OK   " + m)
def bad(m):
    global fail; fail = 1; print("  FAIL " + m)
def legit():
    r = subprocess.run(["curl","-s","-o","/dev/null","-w","%{http_code}","-m","5",
                        "http://127.0.0.1:%d/ok" % port], stdout=subprocess.PIPE)
    return (r.stdout or b"").decode().strip() or "no response"
held, sent = [], 0
for i in range(60):
    try:
        s = socket.socket(); s.settimeout(10); s.connect(("127.0.0.1", port))
        hdr = b"POST /ok HTTP/1.1\r\nHost: x\r\nContent-Length: 10485760\r\n\r\n"
        s.sendall(hdr); sent += len(hdr); held.append(s)
    except Exception as e:
        bad("could not open connection %d: %s" % (i, e)); break
time.sleep(1)
codes = [legit() for _ in range(3)]
(ok if all(c == "200" for c in codes) else bad)(
    "%d connections promising 10 MB each and sending no body (%d bytes of traffic in all): "
    "ordinary requests are still answered (%s)" % (len(held), sent, ",".join(codes)))
for s in held: s.close()
time.sleep(2)
(ok if legit() == "200" else bad)("the server still answers once they are closed")
sys.exit(fail)
PY
rc=$?
kill -0 "$pid" 2>/dev/null || { echo "  FAIL the server died"; rc=1; }
[ $rc = 0 ] && echo "PASS: a promised body cannot charge the server more than it sends" \
           || { echo "FAIL: a body that never arrives denies service"; exit 1; }
