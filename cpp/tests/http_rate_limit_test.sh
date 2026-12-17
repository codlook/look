#!/bin/bash
# Adversarial round 1, finding web-F5/net-1 — a configured RPM below 120 is not applied.
#
# TokenBucket::init used to compute refill_per_ms = max(1, rpm/60): every rpm from 1 to 119
# floors to 0 and is then clamped back UP to 1 unit/ms, which fills a full token every 1000ms/1
# = 1000ms... in practice this silently gave ~60 requests/minute no matter how low the operator
# set LOOK_RATE_LIMIT_RPM — a login-attempt throttle of 5/minute let roughly 60/minute through.
#
# POSITIVE CONTROL: with RPM=6 BURST=1, over a 10-second window at most burst(1) + ceil(10*6/60)=2
# requests should be accepted (≈3 total, with timing slop); the OLD behaviour would accept close
# to burst(1) + 10*60/60 = 11.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7944}"
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
fail=0
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }

echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"
LOOK_RATE_LIMIT_RPM=6 LOOK_RATE_LIMIT_BURST=1 "$FCGI" --mode http --port "$PORT" "$TMP/app.lk" >"$TMP/srv.log" 2>&1 &
SRV=$!
for i in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null && break; sleep 0.5; done

out=$(python3 - "$PORT" <<'PYEOF'
import socket, sys, time
P = int(sys.argv[1])
ok200 = 0; sent = 0
t0 = time.time()
while time.time() - t0 < 10:
    try:
        s = socket.create_connection(("127.0.0.1", P), timeout=2)
        s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        r = s.recv(64)
        sent += 1
        if r.startswith(b"HTTP/1.1 200"): ok200 += 1
        s.close()
    except Exception:
        pass
print("SENT=%d OK200=%d" % (sent, ok200))
PYEOF
)
echo "  $out"
ok=$(echo "$out" | sed -n 's/.*OK200=\([0-9]*\).*/\1/p')

# Generous upper bound (burst 1 + ~2 refilled over 10s at 6rpm, plus scheduling slop): old bug gave ~11.
if [ -n "$ok" ] && [ "$ok" -le 6 ]; then
  echo "  PASS RPM=6 BURST=1 over 10s admitted $ok (bounded; the old bug admitted ~11, i.e. ~60 RPM)"
else
  echo "  FAIL RPM=6 BURST=1 over 10s admitted ${ok:-?} — rate limit not applied as configured"; fail=1
fi

# One address over its own limit must not use up the GLOBAL budget: another address still gets through.
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null
LOOK_RATE_LIMIT_RPM=5 LOOK_RATE_LIMIT_GLOBAL_RPM=60 LOOK_RATE_LIMIT_GLOBAL_BURST=20 "$FCGI" --mode http --port "$PORT" "$TMP/app.lk" >"$TMP/srv2.log" 2>&1 &
SRV=$!
for i in $(seq 1 40); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.25; done
other=$(python3 - "$PORT" <<'PYEOF'
import socket, sys
P = int(sys.argv[1])
def get(src):
    s = socket.create_connection(("127.0.0.1", P), timeout=2, source_address=(src, 0))
    s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    r = s.recv(64); s.close()
    return r[9:12].decode()
for _ in range(200): get("127.0.0.1")
print(" ".join(get("127.0.0.2") for _ in range(3)))
PYEOF
)
if [ "$other" = "200 200 200" ]; then
  echo "  PASS another address still gets 200 while one address floods"
else
  echo "  FAIL another address got [$other] — the flooding address used up the global budget"; fail=1
fi

[ $fail = 0 ] && echo "PASS: a configured RPM below 120 is actually applied" || echo "FAIL: rate limit arithmetic"
exit $fail
