#!/usr/bin/env bash
# An SMTP AUTH check does not hold up the other connections.
#
# The check queries the user database and derives a password hash. Here the database accepts the
# connection and answers nothing for a while, so an AUTH is pending: another client must still be
# served at once, and the pending one must get its reply, in order, when the database gives up.
# Usage: smtp_auth_stall_test.sh <lk-fcgi> [base port]
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [base port]}")" && pwd)/$(basename "$1")"
BASE="${2:-7900}"
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
TMP="$(mktemp -d)"; pid=""; db=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; [ -n "$db" ] && kill "$db" 2>/dev/null; rm -rf "$TMP"' EXIT
echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"
fail=0
check() { if [ "$2" = "$3" ]; then echo "  OK   $1"; else echo "  FAIL $1 -- got [$2] expected [$3]"; fail=1; fi; }

# a "database" that holds every connection open for 6 seconds and says nothing
python3 -c '
import socket, sys, threading, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(64)
def hold(c): time.sleep(6); c.close()
while True: threading.Thread(target=hold, args=(s.accept()[0],), daemon=True).start()
' $((BASE + 3)) & db=$!

start() {   # start <env assignments...>
    [ -n "$pid" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }
    env "$@" LOOK_SMTP_PORT=$((BASE + 1)) LOOK_SMTP_SUB_PORT=$((BASE + 2)) LOOK_SMTP_LOCAL_DOMAINS=localhost \
        LOOK_MAIL_USER=u@localhost LOOK_MAIL_DIR="$TMP/mail" \
        "$FCGI" --mode http --port $BASE "$TMP/app.lk" >"$TMP/log.txt" 2>&1 & pid=$!
    for i in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$BASE/" && break; sleep 0.2; done
    sleep 0.5
}

cat > "$TMP/c.py" <<'PY'
import base64, socket, sys, time
port, what = int(sys.argv[1]), sys.argv[2]
def open_():
    s = socket.create_connection(("127.0.0.1", port), timeout=30); f = s.makefile("rb"); reply(f); return s, f
def reply(f):
    while True:
        r = f.readline().decode()
        if r[3:4] != "-": return r[:3]
def say(s, f, line):
    s.sendall((line + "\r\n").encode()); return reply(f)
auth = "AUTH PLAIN " + base64.b64encode(b"\0u@localhost\0pw-secret-1").decode()
s, f = open_(); say(s, f, "EHLO a")
if what == "stall":
    s.sendall((auth + "\r\nNOOP\r\n").encode())       # pipelined: NOOP must wait for the AUTH reply
    time.sleep(1)
    t = time.time(); s2, f2 = open_(); r = say(s2, f2, "EHLO b"); fast = time.time() - t < 2
    gone, gf = open_(); say(gone, gf, "EHLO c"); gone.sendall((auth + "\r\n").encode()); gone.close()
    print(r, "fast" if fast else "slow", reply(f), reply(f), say(s2, f2, "NOOP"))
else:
    print(say(s, f, auth), say(s, f, "MAIL FROM:<u@localhost>"))
PY

start LOOK_SMTP_USER_DB="mysql://u:p@127.0.0.1:$((BASE + 3))/mail"
out="$(timeout 60 python3 "$TMP/c.py" $((BASE + 2)) stall 2>&1 | tail -1)"
check "another client is served while an AUTH is pending, and the pending one is answered in order" "$out" "250 fast 535 250 250"

start LOOK_SMTP_AUTH_TOKEN=pw-secret-1
check "a right password is accepted and the session goes on" "$(timeout 30 python3 "$TMP/c.py" $((BASE + 2)) ok 2>&1 | tail -1)" "235 250"
start LOOK_SMTP_AUTH_TOKEN=another
check "a wrong password is refused" "$(timeout 30 python3 "$TMP/c.py" $((BASE + 2)) ok 2>&1 | tail -1 | cut -c1-3)" "535"

[ $fail = 0 ] && echo "PASS: SMTP AUTH does not hold up other connections" || echo "FAIL: SMTP AUTH checks"
exit $fail
