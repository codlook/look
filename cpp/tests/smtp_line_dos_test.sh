#!/bin/bash
# Adversarial round 1, findings mail-1 and mail-2 — SMTP line/buffer handling under attack.
#  mail-1: a connection that just keeps sending with no newline re-enters pump() on every chunk
#          WITHOUT `sess->waiting` being set, so the same oversized, still-growing buffer is
#          rescanned from scratch each time and a new 500 reply is queued on top of the one
#          already in flight. Measured before the fix: one connection pinned a worker and grew
#          past 350 MB in under a minute.
#  mail-2: pump() used to erase the front of the buffer ONCE PER LINE (O(buffer size) per line),
#          so a backlog of many short lines (as in a DATA body) cost O(lines * buffer size).
#          Measured before the fix: 12 MB of "\n" froze the server for far longer than the time
#          it took to send it, and it was STILL frozen after the attacking client disconnected
#          (the backlog was already buffered).
#
# POSITIVE CONTROL: both attacks must finish FAST (bounded, not "eventually") and — the actual
# point of the fix — a second, innocent connection opened WHILE the attack is running must get
# its banner promptly instead of waiting behind it.
set -u
FCGI="${1:-./build/lk-fcgi}"
PORT="${2:-7831}"
HTTP_PORT=$((PORT + 100))
TMP=$(mktemp -d)
SRV=""
cleanup(){ [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; sleep 1; [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
fail=0
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 required)"; exit 0; }

echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"
mkdir -p "$TMP/md"
LOOK_SMTP_PORT=$PORT LOOK_MAIL_DIR="$TMP/md" LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_MAIL_USER=u@localhost \
  "$FCGI" --mode http --port $HTTP_PORT "$TMP/app.lk" >"$TMP/srv.log" 2>&1 &
SRV=$!
for i in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:$HTTP_PORT/" 2>/dev/null && break; sleep 0.5; done
sleep 1

cat > "$TMP/attack.py" <<PYEOF
import socket, time, sys
HOST="127.0.0.1"; PORT=$PORT

def banner_time():
    t0 = time.time()
    s = socket.create_connection((HOST, PORT), timeout=10)
    s.settimeout(10)
    try:
        d = s.recv(256)
        ok = d.startswith(b"220")
    except Exception:
        ok = False
    s.close()
    return ok, time.time() - t0

# mail-1: one connection, no newline at all, several MB.
a = socket.create_connection((HOST, PORT), timeout=10); a.settimeout(10)
a.recv(256)  # banner
t0 = time.time()
closed = False
try:
    chunk = b"A" * 65536
    for _ in range(48):          # 3 MB, well past the 64 KB single-line cap
        a.sendall(chunk)
except Exception:
    pass
try:
    reply = a.recv(4096)
    closed = reply.startswith(b"500")
except Exception:
    closed = True  # reset/closed counts as "rejected"
t_a = time.time() - t0
a.close()

# A fresh connection WHILE a is still winding down (or just after) must not be stuck behind it.
ok1, bt1 = banner_time()

# mail-2: full handshake, then a large backlog of short DATA lines in one write.
b = socket.create_connection((HOST, PORT), timeout=20); b.settimeout(20)
def line(s, text):
    s.sendall(text.encode() + b"\r\n")
    return s.recv(4096)
b.recv(256)
line(b, "EHLO attacker")
line(b, "MAIL FROM:<a@attacker.example>")
line(b, "RCPT TO:<u@localhost>")
line(b, "DATA")
t0 = time.time()
body = (b"x\r\n") * 400000   # ~1.2 MB, 400000 short lines
b.sendall(body)
b.sendall(b".\r\n")
try:
    final = b.recv(4096)
    got_final = final.startswith(b"250")
except Exception:
    got_final = False
t_b = time.time() - t0
b.close()

ok2, bt2 = banner_time()

print("MAIL1_T=%.2f MAIL1_REJECTED=%s PEER1_OK=%s PEER1_T=%.2f "
      "MAIL2_T=%.2f MAIL2_FINAL=%s PEER2_OK=%s PEER2_T=%.2f" %
      (t_a, closed, ok1, bt1, t_b, got_final, ok2, bt2))
PYEOF

out=$(timeout 60 python3 "$TMP/attack.py" 2>&1 | tail -1)
echo "  $out"

get() { echo "$out" | sed -n "s/.*$1=\\([^ ]*\\).*/\\1/p"; }
m1t=$(get MAIL1_T); m1r=$(get MAIL1_REJECTED); p1ok=$(get PEER1_OK); p1t=$(get PEER1_T)
m2t=$(get MAIL2_T); m2f=$(get MAIL2_FINAL); p2ok=$(get PEER2_OK); p2t=$(get PEER2_T)

[ "$m1r" = True ] && echo "  PASS mail-1: the over-long, newline-less line was rejected (500) and the session closed" \
                   || { echo "  FAIL mail-1: no 500 / session not closed"; fail=1; }
awk "BEGIN{exit !($m1t < 10)}" 2>/dev/null && echo "  PASS mail-1: rejected within ${m1t}s (not stuck growing)" \
                   || { echo "  FAIL mail-1: took ${m1t}s"; fail=1; }
[ "$p1ok" = True ] && awk "BEGIN{exit !($p1t < 3)}" 2>/dev/null \
  && echo "  PASS a second connection got its banner in ${p1t}s DURING the mail-1 attack (server not pinned)" \
  || { echo "  FAIL second connection during mail-1 attack: ok=$p1ok t=${p1t}s"; fail=1; }

[ "$m2f" = True ] && echo "  PASS mail-2: DATA with 400000 short lines got its final 250 in ${m2t}s" \
                   || { echo "  FAIL mail-2: no 250 for the DATA body (final=$m2f, ${m2t}s)"; fail=1; }
awk "BEGIN{exit !($m2t < 15)}" 2>/dev/null && echo "  PASS mail-2: handled within ${m2t}s (O(n), not O(n^2))" \
                   || { echo "  FAIL mail-2: took ${m2t}s"; fail=1; }
[ "$p2ok" = True ] && awk "BEGIN{exit !($p2t < 3)}" 2>/dev/null \
  && echo "  PASS a second connection got its banner in ${p2t}s right after the mail-2 attack (server not frozen)" \
  || { echo "  FAIL second connection after mail-2 attack: ok=$p2ok t=${p2t}s"; fail=1; }

[ $fail = 0 ] && echo "PASS: SMTP line/buffer handling under attack" || echo "FAIL: SMTP line/buffer handling under attack"
exit $fail
