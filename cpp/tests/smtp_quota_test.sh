#!/usr/bin/env bash
# A mailbox has a size limit (LOOK_MAIL_QUOTA_MB): a full one is refused with 552.
#
# The mailbox ends up over the limit by one message at most, also when many sessions deliver at once.
# Usage: smtp_quota_test.sh <lk-fcgi> [base port]     (needs python3; Linux; about 40 s)
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [base port]}")" && pwd)/$(basename "$1")"
BASE="${2:-7940}"
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
TMP="$(mktemp -d)"; pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$TMP"' EXIT
echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"

start() {   # start <env assignments...>
    [ -n "$pid" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }
    rm -rf "$TMP/mail"
    env "$@" LOOK_SMTP_PORT=$((BASE + 1)) LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_MAIL_USER=u@localhost \
        LOOK_MAIL_DIR="$TMP/mail" LOOK_SMTP_MAX_CONNS_IP=40 \
        "$FCGI" --mode http --port $BASE "$TMP/app.lk" >"$TMP/log.txt" 2>&1 & pid=$!
    for i in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$BASE/" && break; sleep 0.2; done
    sleep 0.5
}

cat > "$TMP/c.py" <<'PY'
import os, socket, sys, threading, time
port, box, what = int(sys.argv[1]), sys.argv[2], sys.argv[3]
def reply(f):
    while True:
        r = f.readline().decode()
        if r[3:4] != "-": return r[:3]
def say(s, f, line):
    s.sendall((line + "\r\n").encode()); return reply(f)
def open_():
    s = socket.create_connection(("127.0.0.1", port), timeout=30); f = s.makefile("rb"); reply(f); say(s, f, "EHLO t"); return s, f
def envelope(s, f):
    say(s, f, "MAIL FROM:<a@example.org>")
    r = say(s, f, "RCPT TO:<u@localhost>")
    if r == "250": say(s, f, "DATA")
    return r
BODY = "Subject: x\r\n\r\n" + ("y" * 998 + "\r\n") * 300          # about 300 KB
def finish(s, f):
    s.sendall((BODY + ".\r\n").encode()); return reply(f)
def send():
    s, f = open_()
    r = envelope(s, f)
    if r != "250": return "rcpt " + r
    return "data " + finish(s, f)
def stored():
    return sum(os.path.getsize(os.path.join(d, n)) for d, _, ns in os.walk(box) for n in ns)

if what == "fill":                      # one after another until refused
    got = [send() for _ in range(6)]
    print(got.count("data 250"), got.count("rcpt 552"), stored() <= 1048576 + len(BODY) + 200)
elif what == "race":                    # 20 sessions past RCPT TO while the box is empty, then all send
    sessions = [open_() for _ in range(20)]
    rc = [envelope(s, f) for s, f in sessions]
    out = []
    ts = [threading.Thread(target=lambda p=p: out.append(finish(*p))) for p in sessions]
    for t in ts: t.start()
    for t in ts: t.join()
    print(rc.count("250"), out.count("250"), out.count("552"), stored() <= 1048576 + len(BODY) + 200)
elif what == "one":
    print(send())
elif what == "free":                    # room freed by deleting mail is seen after the size is measured again
    for _ in range(10):
        if send() != "data 250": break
    else:
        print("never full"); sys.exit()
    for d, _, ns in os.walk(box):
        for n in ns: os.remove(os.path.join(d, n))
    time.sleep(31)
    print(send())
PY

fail=0
check() { if [ "$2" = "$3" ]; then echo "  OK   $1"; else echo "  FAIL $1 -- got [$2] expected [$3]"; fail=1; fi; }
run() { timeout 90 python3 "$TMP/c.py" $((BASE + 1)) "$TMP/mail/u@localhost" "$1" 2>&1 | tail -1; }

start LOOK_MAIL_QUOTA_MB=1
check "a mailbox takes mail until it reaches the limit, then RCPT TO answers 552" "$(run fill)" "4 2 True"
start LOOK_MAIL_QUOTA_MB=1
check "20 sessions at once: the mailbox goes over by one message at most, the rest get 552" "$(run race)" "20 4 16 True"
start LOOK_MAIL_QUOTA_MB=1
check "room freed by deleting mail is used again" "$(run free)" "data 250"
start LOOK_MAIL_QUOTA_MB=0
check "0 means no limit" "$(run fill)" "6 0 False"
# 2 GB already in the box (a sparse file takes no disk space)
start LOOK_MAIL_USER_UNUSED=1
mkdir -p "$TMP/mail/u@localhost/inbox/cur"; truncate -s 2G "$TMP/mail/u@localhost/inbox/cur/old"
check "without a setting the limit is 1 GB" "$(run one)" "rcpt 552"
start LOOK_MAIL_QUOTA_MB=lots
mkdir -p "$TMP/mail/u@localhost/inbox/cur"; truncate -s 2G "$TMP/mail/u@localhost/inbox/cur/old"
check "a setting that is not a number: the default applies" "$(run one)" "rcpt 552"
check "and the server says so" "$(grep -c 'is not a number of megabytes' "$TMP/log.txt")" "1"

[ $fail = 0 ] && echo "PASS: a mailbox has a size limit" || echo "FAIL: mailbox size limit"
exit $fail
