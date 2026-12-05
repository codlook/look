#!/bin/bash
# Adversarial round 1, finding web-F5-suspected/net-2 — `Accept: text/event-stream` used to
# upgrade ANY method to a held SSE connection BEFORE the route handler (and the rate limiter) ran.
# A POST with that header got a free, rate-limit-exempt open connection; a login-attempt endpoint
# could be hammered this way with no throttling at all.
#
# POSITIVE CONTROL: a GET with the header still gets the real SSE stream (not broken by the fix).
# A POST with the header is now an ORDINARY request: it does not stay open, and it is subject to
# the configured rate limit exactly like a POST without the header would be.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7769}"
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }
fail=0

cat > "$TMP/app.lk" <<'LK'
route("SSE", "/events", function($sse) { sse::send($sse, "hi", "greet") })
route("POST", "/events", function() { response::text("posted") })
LK
LOOK_RATE_LIMIT_RPM=6 LOOK_RATE_LIMIT_BURST=1 "$FCGI" --mode http --port "$PORT" "$TMP/app.lk" >"$TMP/srv.log" 2>&1 &
SRV=$!
for i in $(seq 1 40); do curl -s -o /dev/null -H 'Accept: text/event-stream' "http://127.0.0.1:$PORT/events" --max-time 1 2>/dev/null; break; done
sleep 1

out=$(python3 - "$PORT" <<'PYEOF'
import socket, sys, time
P = int(sys.argv[1])

def req(method, extra_hdr=""):
    s = socket.create_connection(("127.0.0.1", P), timeout=3)
    s.sendall(("%s /events HTTP/1.1\r\nHost: x\r\nConnection: close\r\n%s\r\n" % (method, extra_hdr)).encode())
    s.settimeout(2)
    t0 = time.time()
    data = b""
    try:
        while True:
            c = s.recv(4096)
            if not c: break
            data += c
    except socket.timeout:
        pass
    dt = time.time() - t0
    s.close()
    return data, dt

# 1) GET with the SSE accept header: still a real, held stream (greet arrives, socket doesn't
#    close itself instantly — recv loop above will time out at ~2s since the SSE stream stays open).
sse_data, sse_dt = req("GET", "Accept: text/event-stream\r\n")
sse_ok = b"greet" in sse_data and sse_dt > 1.5   # stayed open until our own timeout, as an SSE stream should

# 2) POST with the SAME header: must NOT upgrade — ordinary response, connection closes promptly.
post_data, post_dt = req("POST", "Accept: text/event-stream\r\n")
post_ok = b"posted" in post_data and post_dt < 1.0

# 3) Rate limiting applies to that POST (RPM=6 BURST=1): a quick second POST should be throttled.
_, _ = req("POST", "Accept: text/event-stream\r\n")
third, _ = req("POST", "Accept: text/event-stream\r\n")
throttled = b"429" in third.split(b"\r\n")[0] if third else False

print("SSE_OK=%s POST_OK=%s POST_DT=%.2f THROTTLED=%s" % (sse_ok, post_ok, post_dt, throttled))
PYEOF
)
echo "  $out"

echo "$out" | grep -q "SSE_OK=True"      && echo "  OK   GET + Accept:text/event-stream still opens a real SSE stream" \
                                          || { echo "  FAIL GET SSE upgrade broken"; fail=1; }
echo "$out" | grep -q "POST_OK=True"     && echo "  OK   POST + Accept:text/event-stream is an ordinary request (no upgrade, closes promptly)" \
                                          || { echo "  FAIL POST was upgraded to SSE, or did not get the route's own reply"; fail=1; }
echo "$out" | grep -q "THROTTLED=True"   && echo "  OK   that POST is rate-limited like any other request (RPM=6 BURST=1)" \
                                          || { echo "  FAIL the SSE-accept header still bypasses the rate limiter on POST"; fail=1; }

[ $fail = 0 ] && echo "PASS: SSE upgrade is GET-only" || echo "FAIL: SSE upgrade is GET-only"
exit $fail
