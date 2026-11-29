#!/usr/bin/env bash
# Timer, job and SSE callbacks never see or write into another request, while requests are suspended around them.
#
# The request handle (look/request_scope.h) is what request::, cookie::, response:: and print read at the moment they are
# called. Requests suspend (an outgoing HTTP call), callbacks run in between on the same threads. Every request here
# carries its own token in the query, a header and a cookie; around the suspension it arms a timer and queues and runs a
# job whose callbacks print, set a response header and status, and record what request:: shows them. Many clients at
# once. Required: every response is exactly the request's own (no print, header or status of a callback in it, no
# other token); every record of a callback holds either nothing or the token of the request that armed it; every SSE
# stream receives only its own token from its own timer. Run with fibers and with LOOK_FIBER_DISPATCH=0.
# Usage: callback_scope_stress_test.sh <lk-fcgi> [port]     (needs python3)
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [port]}")" && pwd)/$(basename "$1")"
PORT="${2:-7861}"; UP=$((PORT + 1))
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
export LOOK_SECRET="${LOOK_SECRET:-look-test-secret-0123456789abcdef0123456789}"
TMP="$(mktemp -d)"; pid=""; up=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; [ -n "$up" ] && kill "$up" 2>/dev/null; rm -rf "$TMP"' EXIT

cat > "$TMP/app.lk" <<LK
use http
use cache
use db
use jobs
\$c = db::connect("sqlite://$TMP/jobs.db")

function seen() {
    return (request::get("u") ?? "-") . "," . (request::header("X-Tok") ?? "-") . "," . (cookie::get("tok") ?? "-")
}
jobs::worker("scope", function(\$job) {
    cache::set("job_" . \$job["payload"], seen(), 600)
    print("LEAK-JOB")
    response::status(599)
    response::header("X-Leak", "job")
    return true
})

route("GET", "/r", function() {
    \$u = request::get("u")
    print("a:" . \$u . ";")
    timer::after(1, function() use (\$u) {
        cache::set("timer_" . \$u, seen(), 600)
        print("LEAK-TIMER")
        response::status(598)
        response::header("X-Leak", "timer")
    })
    http::get("http://127.0.0.1:$UP/slow")
    jobs::push("scope", \$u)
    jobs::run(0)
    \$resp = http::get("http://127.0.0.1:$UP/slow")
    print("b:" . request::get("u") . ";" . request::header("X-Tok") . ";" . cookie::get("tok") . ";" . \$resp["status"])
})

route("SSE", "/sse", function(\$sse) {
    \$u = request::get("u")
    timer::after(20, function() use (\$sse, \$u) {
        sse::send(\$sse, "own=" . \$u . " seen=" . seen())
        sse::close(\$sse)
    })
})

route("GET", "/record", function() {
    \$u = request::get("of")
    return response::text((cache::get("timer_" . \$u) ?? "none") . "|" . (cache::get("job_" . \$u) ?? "none"))
})
route("GET", "/ok", function() { return response::text("ok") })
LK

cat > "$TMP/up.py" <<'PY'
import sys, time, threading, socketserver
from http.server import BaseHTTPRequestHandler, HTTPServer
class S(socketserver.ThreadingMixIn, HTTPServer):   # ThreadingHTTPServer does not exist before Python 3.7
    daemon_threads = True
    request_queue_size = 256
lock, now, peak = threading.Lock(), [0], [0]
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/peak":
            body = str(peak[0]).encode()
        else:
            with lock:
                now[0] += 1; peak[0] = max(peak[0], now[0])
            time.sleep(0.03)
            with lock:
                now[0] -= 1
            body = b"ok"
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
S(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY

cat > "$TMP/client.py" <<'PY'
import http.client, re, sys, threading, time
port, rounds, threads = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
bad, lock = [], threading.Lock()
wrong = {"response": 0, "sse": 0, "timer": 0, "job": 0}   # how often each check saw another request
def note(m):
    with lock:
        kind = m.split()[0]
        if kind in wrong: wrong[kind] += 1
        if len(bad) < 12: bad.append(m)
def get(path, headers=None, timeout=20):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    c.request("GET", path, headers=headers or {})
    r = c.getresponse(); body = r.read().decode("utf-8", "replace"); h = dict((k.lower(), v) for k, v in r.getheaders()); c.close()
    return r.status, h, body
tokens = []
def request_worker(t):
    for i in range(rounds):
        u = "r%dx%d" % (t, i)
        s, h, b = get("/r?u=" + u, {"X-Tok": u, "Cookie": "tok=" + u})
        nl = chr(10)   # print ends each call with a newline
        want = "a:" + u + ";" + nl + "b:" + u + ";" + u + ";" + u + ";200" + nl
        if s != 200 or b != want or "x-leak" in h:
            note("response of %s: status=%d leak-header=%s body=%r" % (u, s, h.get("x-leak"), b[:120]))
        with lock: tokens.append(u)
def sse_worker(t):
    for i in range(rounds):
        u = "s%dx%d" % (t, i)
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
        c.request("GET", "/sse?u=" + u, headers={"X-Tok": u, "Cookie": "tok=" + u, "Accept": "text/event-stream"})
        r = c.getresponse(); body = b""
        try:
            while True:
                part = r.read1(4096)
                if not part: break
                body += part
                if b"\n\n" in body: break
        except Exception as e:
            note("sse %s: %s" % (u, e))
        c.close()
        text = body.decode("utf-8", "replace")
        m = re.search(r"own=(\S+) seen=(\S+)", text)
        others = set(re.findall(r"[rs]\d+x\d+", text)) - {u}
        if not m or m.group(1) != u or others or "LEAK" in text:
            note("sse stream of %s: %r" % (u, text[:160]))
        elif any(x not in ("-", u) for x in m.group(2).split(",")):
            note("sse callback of %s saw another request: %s" % (u, m.group(2)))
ts = [threading.Thread(target=request_worker, args=(t,)) for t in range(threads)]
ts += [threading.Thread(target=sse_worker, args=(t,)) for t in range(max(2, threads // 4))]
[t.start() for t in ts]; [t.join() for t in ts]
time.sleep(1.0)
ran_t = ran_j = 0
for u in tokens:
    s, h, b = get("/record?of=" + u)
    for kind, rec in zip(("timer", "job"), b.split("|")):
        if rec == "none": continue
        if kind == "timer": ran_t += 1
        else: ran_j += 1
        # a job may be run by another request's jobs::run(0): it must still not see ANY request
        allowed = ("-", u) if kind == "timer" else ("-",)
        if any(x not in allowed for x in rec.split(",")):
            note("%s callback armed by %s saw a request: %s" % (kind, u, rec))
print("requests %d, timer callbacks seen %d, job callbacks seen %d" % (len(tokens), ran_t, ran_j))
if not ran_t or not ran_j:
    note("callbacks did not run: timer %d, job %d" % (ran_t, ran_j))
for m in bad: print("  FAIL " + m)
if bad: print("  FAIL checks that saw something wrong: " + ", ".join("%s %d" % kv for kv in sorted(wrong.items())))
sys.exit(1 if bad else 0)
PY

python3 "$TMP/up.py" "$UP" & up=$!
fail=0
for mode in fibers pool; do
  rm -f "$TMP"/jobs.db*
  if [ $mode = pool ]; then export LOOK_FIBER_DISPATCH=0; else unset LOOK_FIBER_DISPATCH; fi
  ( cd "$TMP" && LOOK_ALLOW_SSRF=1 exec "$FCGI" --mode http --port "$PORT" --workers 4 app.lk > "$TMP/log_$mode.txt" 2>&1 ) & pid=$!
  for i in $(seq 1 50); do curl -s -o /dev/null -m 1 "localhost:$PORT/ok" && break; sleep 0.2; done
  echo "== $mode"
  if timeout 240 python3 "$TMP/client.py" "$PORT" "${ROUNDS:-15}" "${THREADS:-24}"; then echo "  OK   $mode: no callback saw or wrote into another request"
    peak="$(curl -s -m 5 "http://127.0.0.1:$UP/peak")"
    if [ "${peak:-0}" -ge 2 ]; then echo "  OK   $mode: requests really overlapped while suspended (peak $peak upstream calls at once)"; else echo "  FAIL $mode: no overlap (peak ${peak:-none}) — the test proved nothing"; fail=1; fi
  else echo "  FAIL $mode"; tail -5 "$TMP/log_$mode.txt"; fail=1; fi
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; pid=""
done
[ $fail = 0 ] && echo "PASS: callbacks and suspended requests do not share a request handle" || { echo "FAIL: callback scope stress"; exit 1; }
