#!/usr/bin/env bash
# IMAP password guessing is slowed per address, not blocked.
#
# OLD (measured): 10 connections of 5 attempts each from one address tried 1,200 passwords a minute. Now, after 3 failed
# logins from an address, every further LOGIN from it waits 1, 2, 4, 8, then at most 10 s before the password is checked.
# Checked: far fewer attempts in a minute; no thread is added by the waiting; a user with the right password on the SAME
# address still gets in (after at most about 10 s); another address is not delayed at all.
# Usage: imap_guess_test.sh <lk-fcgi> [imap-port]     (needs python3; Linux; about 80 s)
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [imap-port]}")" && pwd)/$(basename "$1")"
IPORT="${2:-7191}"; HPORT=$((IPORT + 700))
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
TMP="$(mktemp -d)"; pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$TMP"' EXIT
echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"
mkdir -p "$TMP/md/u/inbox/new" "$TMP/md/u/inbox/cur"
LOOK_IMAP_PORT="$IPORT" LOOK_MAIL_DIR="$TMP/md" LOOK_MAIL_USER=u LOOK_MAIL_PASS=s123 \
    "$FCGI" --mode http --port "$HPORT" "$TMP/app.lk" > "$TMP/log.txt" 2>&1 & pid=$!
for i in $(seq 1 50); do curl -s -o /dev/null -m 1 "localhost:$HPORT/" && break; sleep 0.2; done
sleep 0.5

cat > "$TMP/c.py" <<'PY'
import socket, sys, time, threading
PORT, PID = int(sys.argv[1]), int(sys.argv[2])
fails = 0
def check(name, ok, why=""):
    global fails
    print(("  OK   " if ok else "  FAIL ") + name + ("" if ok else ": " + why)); fails += 0 if ok else 1
def threads():
    for l in open("/proc/%d/status" % PID):
        if l.startswith("Threads"): return int(l.split()[1])
def conn(src="127.0.0.1"):
    s = socket.socket(); s.bind((src, 0)); s.settimeout(30); s.connect(("127.0.0.1", PORT))
    return s, s.makefile("rb")
def login(src, password):
    s, f = conn(src); t0 = time.time()
    g = f.readline()
    if not g.startswith(b"* OK"):
        s.close(); return None, g.decode().strip(), 0.0
    s.sendall(b"a LOGIN u " + password.encode() + b"\r\n")
    r = f.readline().decode().strip(); s.close()
    return r.startswith("a OK"), r, time.time() - t0

base = threads()
lock = threading.Lock(); tried = [0]; stop = time.time() + 60; peak = [0]
def attacker():
    while time.time() < stop:
        try:
            s, f = conn()
            if not f.readline().startswith(b"* OK"):
                s.close(); time.sleep(0.05); continue
            for i in range(5):
                if time.time() >= stop: break
                s.sendall(b"a LOGIN u wrong%d\r\n" % i)
                if not f.readline().startswith(b"a NO"): break
                with lock: tried[0] += 1
            s.close()
        except OSError:
            time.sleep(0.05)
ts = [threading.Thread(target=attacker) for _ in range(9)]     # 9: one of the 10 places stays for the real user
[t.start() for t in ts]
time.sleep(30)
peak[0] = threads() - base
ok, r, took = login("127.0.0.1", "s123")
check("the right password from the attacked address gets in (after %.0f s)" % took, ok is True and took < 15, "%r %.1f s" % (r, took))
ok2, r2, took2 = login("127.0.0.2", "s123")
check("another address is not delayed (%.1f s)" % took2, ok2 is True and took2 < 1.5, "%r %.1f s" % (r2, took2))
[t.join() for t in ts]
print("  attempts from one address in 60 s: %d; server threads added while it ran: %d" % (tried[0], peak[0]))
check("far fewer guesses than before (at most 90 in a minute, was 1,200)", 0 < tried[0] <= 90, str(tried[0]))
check("the waiting adds no threads beyond the connections", peak[0] <= 12, str(peak[0]))
sys.exit(1 if fails else 0)
PY
if timeout 150 python3 "$TMP/c.py" "$IPORT" "$pid"; then echo "PASS: IMAP password guessing is slowed, nobody is locked out"
else echo "FAIL: IMAP password guessing"; tail -n 5 "$TMP/log.txt"; exit 1; fi
