#!/usr/bin/env bash
# The IMAP server cannot be taken by one client without a password.
#
# OLD (measured): 1000 idle connections from one address filled LOOK_IMAP_MAX_CONN and every other client was told
# "too many connections"; a client sending a byte now and then outlived the idle timeout for good; a client that sent
# commands and never read the answers held its session thread for good. Now:
#   * at most LOOK_IMAP_MAX_CONNS_IP (10) connections per address that have not logged in - logged-in ones do not count;
#   * LOGIN must happen within 180 s of the connection (or LOOK_IMAP_IDLE_TIMEOUT if shorter), whatever is sent,
#     also in the middle of a TLS handshake;
#   * a client that takes no data is dropped within 120 s (send waits of 60 s).
# Usage: imap_dos_test.sh <lk-fcgi> [imap-port]     (needs python3, openssl; Linux; about 3 minutes)
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [imap-port]}")" && pwd)/$(basename "$1")"
IPORT="${2:-7181}"; HPORT=$((IPORT + 700))
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
TMP="$(mktemp -d)"; pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$TMP"' EXIT
echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"
mkdir -p "$TMP/md/u/inbox/new" "$TMP/md/u/inbox/cur"
have_tls=0
if openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -days 1 -subj /CN=localhost >/dev/null 2>&1; then have_tls=1; fi

cat > "$TMP/c.py" <<'PY'
import socket, sys, time
PORT = int(sys.argv[1]); what = sys.argv[2]
fails = 0
def check(name, ok, why=""):
    global fails
    print(("  OK   " if ok else "  FAIL ") + name + ("" if ok else ": " + why)); fails += 0 if ok else 1
def conn(src="127.0.0.1", rcvbuf=None):
    s = socket.socket()
    if rcvbuf: s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    s.bind((src, 0)); s.settimeout(10); s.connect(("127.0.0.1", PORT))
    return s
def line(s):
    b = b""
    try:
        while not b.endswith(b"\n"):
            c = s.recv(1)
            if not c: break
            b += c
    except OSError: pass
    return b.decode("utf-8", "replace").strip()
def login(s):
    s.sendall(b"a LOGIN u s123\r\n"); return line(s)
def closed_within(s, secs):
    s.settimeout(secs); t0 = time.time(); got = b""
    try:
        while True:
            c = s.recv(4096)
            if not c: return True, got
            got += c
            if time.time() - t0 > secs: return False, got
    except socket.timeout: return False, got
    except OSError: return True, got

if what == "limits":      # default limits
    held = [conn() for _ in range(10)]
    check("10 connections without LOGIN from one address are accepted", all(line(s).startswith("* OK") for s in held))
    extra = conn(); g = line(extra)
    check("the 11th is told to go away", g == "* BYE too many connections from your address", g)
    other = conn("127.0.0.2"); g = line(other)
    check("another address is served while the first one is full", g.startswith("* OK"), g)
    answers = [login(s) for s in held[:5]]
    check("LOGIN works", all(a.startswith("a OK") for a in answers), repr(answers[:2]))
    more = [conn() for _ in range(5)]
    check("logged-in connections no longer count", all(line(s).startswith("* OK") for s in more))
    for s in held + more + [other, extra]: s.close()
    time.sleep(1)
    again = [conn() for _ in range(10)]
    check("closing gives the places back", all(line(s).startswith("* OK") for s in again))
    for s in again: s.close()
    # a logged-in client that sends and never reads
    s = conn(rcvbuf=2048); line(s); login(s); s.settimeout(3)
    try:
        for _ in range(5000): s.send(b"a NOOP\r\n" * 500)
    except OSError: pass
    t0 = time.time()
    time.sleep(130)           # read nothing: two send waits of 60 s at most
    done, got = closed_within(s, 15)
    check("a logged-in client that takes no data is dropped within 120 s", done, "still connected after %.0f s" % (time.time() - t0))
elif what == "deadline":  # LOOK_IMAP_IDLE_TIMEOUT=6: the time to log in is 6 s
    s = conn(); line(s); t0 = time.time(); got = b""; alive = True
    s.settimeout(0.1)
    while time.time() - t0 < 15 and alive:
        try:
            s.send(b"a")                      # a byte every 2 s keeps the idle timeout away
        except OSError: alive = False
        time.sleep(2)
        try:
            c = s.recv(200)
            if not c: alive = False
            got += c
        except socket.timeout: pass
        except OSError: alive = False
    took = time.time() - t0
    check("a trickling client that never logs in is closed (took %.0f s)" % took, not alive and took < 11, "alive=%s" % alive)
    check("and told why", b"* BYE login timeout" in got, repr(got[:80]))
    s = conn(); line(s); a = login(s); ok = a.startswith("a OK")
    for i in range(6):
        time.sleep(2)
        s.sendall(b"b NOOP\r\n"); ok = ok and line(s).startswith("b OK")
    check("a logged-in connection outlives the time to log in", ok)
    s.close()
sys.exit(1 if fails else 0)
PY

run() {   # run <name> <env...>
    local what="$1"; shift
    env LOOK_IMAP_PORT="$IPORT" LOOK_MAIL_DIR="$TMP/md" LOOK_MAIL_USER=u LOOK_MAIL_PASS=s123 "$@" \
        "$FCGI" --mode http --port "$HPORT" "$TMP/app.lk" > "$TMP/$what.log" 2>&1 & pid=$!
    for i in $(seq 1 50); do curl -s -o /dev/null -m 1 "localhost:$HPORT/" && break; sleep 0.2; done
    sleep 0.5
}
stop() { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; pid=""; }
fail=0
run limits
python3 "$TMP/c.py" "$IPORT" limits || fail=1
stop
run deadline LOOK_IMAP_IDLE_TIMEOUT=6
python3 "$TMP/c.py" "$IPORT" deadline || fail=1
stop
if [ $have_tls = 1 ]; then
    run tls LOOK_IMAP_IDLE_TIMEOUT=6 LOOK_IMAP_CERT="$TMP/cert.pem" LOOK_IMAP_KEY="$TMP/key.pem"
    # with TLS configured LOGIN needs STARTTLS first, so only the handshake case runs here
    python3 - "$IPORT" <<'PY' || fail=1
import socket, sys, time
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
s.recv(200); s.sendall(b"a STARTTLS\r\n"); a = s.recv(200); t0 = time.time(); alive = True
s.send(b"\x16\x03\x01\x40\x00")     # the header of a 16 KB TLS record that never arrives
while time.time() - t0 < 15 and alive:
    try: s.send(b"\x00")                 # one byte of it a second: the idle timeout never fires
    except OSError: alive = False
    time.sleep(1); s.settimeout(0.1)
    try: alive = alive and s.recv(100) != b""
    except socket.timeout: pass
    except OSError: alive = False
ok = a.startswith(b"a OK") and not alive and time.time() - t0 < 11
print("  %s a client stuck in the TLS handshake is closed too (took %.0f s)" % ("OK  " if ok else "FAIL", time.time() - t0))
sys.exit(0 if ok else 1)
PY
    stop
fi
[ $fail = 0 ] && echo "PASS: one client cannot take the IMAP server without a password" || { echo "FAIL: IMAP DoS limits"; tail -5 "$TMP"/*.log; exit 1; }
