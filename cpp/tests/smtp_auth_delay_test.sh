#!/usr/bin/env bash
# SMTP AUTH: password guessing from one address is slowed, never blocked.
#
# After 3 failed passwords every further AUTH from that address waits 1, 2, 4, 8, then at most 10 seconds
# before the password is checked. The right password still gets in; another address and the other
# commands are not slowed, and guessers who are waiting do not hold up anyone else's login.
# Linux only: the second client uses the source address 127.0.0.2.
# Usage: smtp_auth_delay_test.sh <lk-fcgi> [base port]
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [base port]}")" && pwd)/$(basename "$1")"
BASE="${2:-7910}"
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
TMP="$(mktemp -d)"; pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$TMP"' EXIT
echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"

env LOOK_SMTP_PORT=$((BASE + 1)) LOOK_SMTP_SUB_PORT=$((BASE + 2)) LOOK_SMTP_LOCAL_DOMAINS=localhost \
    LOOK_MAIL_USER=u@localhost LOOK_MAIL_DIR="$TMP/mail" LOOK_SMTP_AUTH_TOKEN=pw-right-1 \
    "$FCGI" --mode http --port $BASE "$TMP/app.lk" >"$TMP/log.txt" 2>&1 & pid=$!
for i in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$BASE/" && break; sleep 0.2; done
sleep 0.5

cat > "$TMP/c.py" <<'PY'
import base64, socket, sys, threading, time
port = int(sys.argv[1])
fail = 0
def check(name, ok, got):
    global fail
    print("  %s %s" % ("OK  " if ok else "FAIL", name) + ("" if ok else " -- got %s" % (got,)))
    if not ok: fail = 1
def reply(f):
    while True:
        r = f.readline().decode()
        if r[3:4] != "-": return r[:3]
def open_(source="127.0.0.1"):
    s = socket.create_connection(("127.0.0.1", port), timeout=60, source_address=(source, 0))
    f = s.makefile("rb"); reply(f); say(s, f, "EHLO t"); return s, f
def say(s, f, line):
    s.sendall((line + "\r\n").encode()); return reply(f)
def auth(pw):
    return "AUTH PLAIN " + base64.b64encode(("\0u@localhost\0" + pw).encode()).decode()
def timed(s, f, line):
    t = time.time(); r = say(s, f, line); return r, round(time.time() - t, 1)

# AUTH without a password in it is not a guess
s, f = open_()
got = [timed(s, f, "AUTH LOGIN") for _ in range(4)]
check("AUTH without a password is refused and not counted", all(r == "535" and t < 0.8 for r, t in got), got)

got = []
for i in range(5):
    s, f = open_()                       # a new connection each time: the count is per address
    got.append(timed(s, f, auth("wrong%d" % i)))
times = [t for _, t in got]
check("the first 3 failures are answered at once", all(t < 0.8 for t in times[:3]), times)
check("then 1 s, then 2 s", 0.9 <= times[3] < 1.8 and 1.9 <= times[4] < 3.0, times)
check("every wrong password is refused", all(r == "535" for r, _ in got), got)

# 6 guessers waiting (4 s and more) hold up neither another address nor the greeting
waiting = []
for i in range(6):
    s, f = open_()
    s.sendall((auth("guess%d" % i) + "\r\n").encode()); waiting.append((s, f))
time.sleep(0.2)
o, of = open_("127.0.0.2")
r, t = timed(o, of, auth("pw-right-1"))
check("another address logs in at once while guessers wait", r == "235" and t < 0.8, (r, t))
s, f = open_()
r, t = timed(s, f, "NOOP")
check("other commands from the slowed address are not delayed", r == "250" and t < 0.8, (r, t))
start = time.time()
got = [reply(f_) for _, f_ in waiting]
check("the waiting guessers are answered", got == ["535"] * 6, got)

# slowed, not blocked
s, f = open_()
r, t = timed(s, f, auth("pw-right-1"))
check("the right password still gets in, after the longest wait", r == "235" and 9.5 <= t < 12, (r, t))
r = say(s, f, "MAIL FROM:<u@localhost>")
check("and the session goes on", r == "250", r)

# a client that leaves while waiting
s, f = open_(); s.sendall((auth("gone") + "\r\n").encode()); s.close()
o, of = open_("127.0.0.2")
check("a client that hangs up while waiting does no harm", say(o, of, "NOOP") == "250", "no reply")
sys.exit(fail)
PY

timeout 120 python3 "$TMP/c.py" $((BASE + 2)); rc=$?
sleep 11   # the abandoned attempt comes due
kill -0 "$pid" 2>/dev/null || { echo "  FAIL the server died"; rc=1; }
[ $rc = 0 ] && echo "PASS: SMTP AUTH guessing is slowed per address" || echo "FAIL: SMTP AUTH delay"
exit $rc
