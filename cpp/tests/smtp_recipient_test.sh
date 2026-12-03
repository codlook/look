#!/usr/bin/env bash
# The built-in SMTP server takes mail only for defined mail users.
#
# Checked: a defined user is accepted (any letter case) and delivered into the user's own
# directory; every other name gets 550 and creates nothing; with no user defined, no local
# domain, or a LOOK_MAIL_USER that cannot match, the server says so at start; an unreachable
# user database is a temporary 451, never a permanent refusal.
# With a live MySQL/MariaDB (second and third argument) the mail_users table is checked too:
# only active addresses, delivery and IMAP LOGIN use the address as the table has it.
# Usage: smtp_recipient_test.sh <lk-fcgi> [base port] [lk mysql-dsn]
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [base port] [lk mysql-dsn]}")" && pwd)/$(basename "$1")"
BASE="${2:-7890}"; LK="${3:-}"; DSN="${4:-}"
[ -n "$LK" ] && LK="$(cd "$(dirname "$LK")" && pwd)/$(basename "$LK")"
command -v python3 >/dev/null 2>&1 || { echo "  (skipped: python3 is required)"; exit 0; }
TMP="$(mktemp -d)"; pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$TMP"' EXIT
echo 'route("GET","/",function(){ return response::text("ok") })' > "$TMP/app.lk"
fail=0

cat > "$TMP/smtp.py" <<'PY'
# smtp.py <port> <cmd>...   one session: EHLO, MAIL FROM:<>, then each argument; prints the reply codes
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=20); f = s.makefile("rb")
def reply():
    while True:
        l = f.readline()
        if not l: return "closed"
        if l[3:4] != b"-": return l.decode("utf-8", "replace").strip()
reply()
s.sendall(b"EHLO t\r\n"); reply(); s.sendall(b"MAIL FROM:<>\r\n"); reply()
out = []
for a in sys.argv[2:]:
    if a == "PIPE":                       # MAIL + two recipients + DATA in one packet
        s.sendall(b"RSET\r\n"); reply()
        s.sendall(b"MAIL FROM:<>\r\nRCPT TO:<info@localhost>\r\nRCPT TO:<nobody@localhost>\r\nDATA\r\n")
        out += [reply()[:3] for _ in range(4)]
        s.sendall(b"Subject: PIPED\r\n\r\nx\r\n.\r\n"); out.append(reply()[:3])
        continue
    if a.startswith("DATA:"):
        s.sendall(b"DATA\r\n"); r = reply()
        if r.startswith("354"):
            s.sendall(("Subject: %s\r\n\r\nx\r\n.\r\n" % a[5:]).encode()); r = reply()
        out.append(r[:3]); continue
    s.sendall(b"RCPT TO:<" + a.encode("utf-8", "surrogateescape") + b">\r\n")
    r = reply(); out.append(r[:9] if r[:1] in "45" else r[:3])
print("|".join(out))
PY

# start <name> VAR=value...    a server with its own mail directory ($TMP/<name>/md) and log
start() {
    name="$1"; shift
    D="$TMP/$name"; mkdir -p "$D/md"
    ( cd "$TMP" && exec env -u LOOK_MAIL_USER -u LOOK_MAIL_PASS -u LOOK_MAIL_USER_DB -u LOOK_SMTP_USER_DB \
        -u LOOK_SMTP_LOCAL_DOMAINS -u LOOK_MAIL_DOMAIN \
        LOOK_SMTP_PORT=$BASE LOOK_MAIL_DIR="$D/md" "$@" "$FCGI" --mode http --port $((BASE + 100)) app.lk > "$D/log.txt" 2>&1 ) & pid=$!
    for i in $(seq 1 50); do curl -s -o /dev/null -m 1 "localhost:$((BASE + 100))/" && break; sleep 0.2; done; sleep 0.7
}
stop() { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; pid=""; sleep 0.3; }
smtp() { timeout 120 python3 "$TMP/smtp.py" $BASE "$@" 2>&1 | tail -1; }
check() { if [ "$2" = "$3" ]; then echo "  OK   $1"; else echo "  FAIL $1 -- got [$2] expected [$3]"; fail=1; fi; }
logged() { if grep -q "$2" "$TMP/$1/log.txt"; then echo "  OK   $3"; else echo "  FAIL $3 -- not in the log: $2"; fail=1; fi; }
boxes() { ls -A "$TMP/$1/md" | tr '\n' ' ' | sed 's/ $//'; }
delivered() { for i in $(seq 1 40); do grep -rqs "Subject: $2" "$TMP/$1/md" && break; sleep 0.25; done
              grep -rls "Subject: $2" "$TMP/$1/md" | sed "s|$TMP/$1/md/||; s|/new/.*||" | sort | tr '\n' ' ' | sed 's/ $//'; }

U550="550 5.1.1"

# ── one defined user ────────────────────────────────────────────────────────
start one LOOK_SMTP_LOCAL_DOMAINS=localhost,other.test LOOK_MAIL_USER=info@localhost
check "an unknown user at a local domain is refused" "$(smtp nobody@localhost)" "$U550"
check "the same name at another local domain is not that user" "$(smtp info@other.test)" "$U550"
check "several invented names: all refused" "$(smtp a1@localhost a2@localhost a3@localhost a4@localhost)" "$U550|$U550|$U550|$U550"
check "refused names create nothing" "$(boxes one)" ""
check "an outside domain is refused as relaying" "$(smtp info@outside.test)" "550 5.7.1"
check "the defined user is accepted" "$(smtp info@localhost DATA:PLAIN)" "250|250"
check "any letter case and a trailing dot are the same user" "$(smtp INFO@LocalHost. DATA:CASED)" "250|250"
check "delivered to the user's directory" "$(delivered one PLAIN)" "info@localhost/inbox"
check "other spellings land in the same directory" "$(delivered one CASED)" "info@localhost/inbox"
check "one directory only" "$(boxes one)" "info@localhost"
check "pipelined: known, unknown, DATA" "$(smtp PIPE)" "250|250|550|354|250"
check "pipelined message delivered" "$(delivered one PIPED)" "info@localhost/inbox"
check "unknown recipients count towards the error limit" \
    "$(smtp b1@localhost b2@localhost b3@localhost b4@localhost b5@localhost)" "$U550|$U550|$U550|$U550|421 4.7.0"
if grep -q "No mail user is defined\|No local domain" "$TMP/one/log.txt"; then echo "  FAIL a complete setup is warned about"; fail=1; else echo "  OK   a complete setup gets no warning"; fi
stop

# ── nothing to receive for: refused, and said at start ──────────────────────
start nouser LOOK_SMTP_LOCAL_DOMAINS=localhost
check "no user defined: every recipient refused" "$(smtp info@localhost postmaster@localhost)" "$U550|$U550"
logged nouser "No mail user is defined, so every recipient is refused" "no user defined: warned at start"
check "no user defined: nothing created" "$(boxes nouser)" ""
stop

start nodomain LOOK_MAIL_USER=info@localhost
check "no local domain: refused" "$(smtp info@localhost)" "550 5.7.1"
logged nodomain "No local domain is configured, so every recipient is refused" "no local domain: warned at start"
stop

start bare LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_MAIL_USER=info
check "LOOK_MAIL_USER without a domain matches no recipient" "$(smtp info@localhost)" "$U550"
logged bare "LOOK_MAIL_USER is not an address at a local domain" "LOOK_MAIL_USER without a domain: warned at start"
stop

start climb LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_MAIL_USER=../esc@localhost
check "a user name that would leave the mail directory is never accepted" "$(smtp ../esc@localhost)" "$U550"
check "nothing outside the mail directory" "$(ls -A "$TMP/climb" | tr '\n' ' ')" "log.txt md "
stop

# ── an unreachable user database: temporary, not permanent ──────────────────
start dbdown LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_SMTP_USER_DB=mysql://nobody:secretpw@127.0.0.1:1/none
check "database unreachable: 451, the sender retries" "$(smtp info@localhost)" "451 4.3.0"
logged dbdown "recipient lookup DB error" "database unreachable: logged"
if grep -q secretpw "$TMP/dbdown/log.txt"; then echo "  FAIL the database password is in the log"; fail=1; else echo "  OK   the database password is not logged"; fi
check "database unreachable: nothing created" "$(boxes dbdown)" ""
stop

# ── live mail_users table ───────────────────────────────────────────────────
if [ -n "$DSN" ]; then
    cat > "$TMP/setup.lk" <<'LK'
use db
use auth
$c = db::connect(env("MY_DSN"))
db::query($c, "DROP TABLE IF EXISTS mail_users", [])
db::query($c, "CREATE TABLE mail_users (id INT AUTO_INCREMENT PRIMARY KEY, email VARCHAR(255) NOT NULL UNIQUE, password VARCHAR(255) NOT NULL, active TINYINT(1) NOT NULL DEFAULT 1) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci", [])
$h = auth::hash("s123")
db::query($c, "INSERT INTO mail_users (email, password, active) VALUES (?, ?, 1)", ["Info@localhost", $h])
db::query($c, "INSERT INTO mail_users (email, password, active) VALUES (?, ?, 1)", ["ü.çelik@localhost", $h])
db::query($c, "INSERT INTO mail_users (email, password, active) VALUES (?, ?, 0)", ["gone@localhost", $h])
print("ready")
LK
    check "the mail_users table is set up" "$(cd "$TMP" && MY_DSN="$DSN" timeout 60 "$LK" setup.lk 2>&1 | tail -1)" "ready"
    start db LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_SMTP_USER_DB="$DSN" LOOK_MAIL_USER=env@localhost LOOK_IMAP_PORT=$((BASE + 1))
    check "an address in the table is accepted" "$(smtp info@LOCALHOST DATA:FROMDB)" "250|250"
    check "delivered under the address as the table has it" "$(delivered db FROMDB)" "Info@localhost/inbox"
    check "a UTF-8 address in the table" "$(smtp ü.çelik@localhost DATA:UTF8BOX)" "250|250"
    check "UTF-8 mailbox delivered" "$(delivered db UTF8BOX)" "ü.çelik@localhost/inbox"
    check "an inactive address is refused" "$(smtp gone@localhost)" "$U550"
    check "an address not in the table is refused" "$(smtp nobody@localhost)" "$U550"
    check "with a database LOOK_MAIL_USER does not count" "$(smtp env@localhost)" "$U550"
    imap=$(timeout 30 python3 - $((BASE + 1)) <<'PY'
import imaplib, sys
m = imaplib.IMAP4("127.0.0.1", int(sys.argv[1])); m.login("INFO@localhost", "s123")
typ, n = m.select("INBOX"); print(typ, n[0].decode()); m.logout()
PY
    )
    check "IMAP LOGIN with another letter case reads that mailbox" "$imap" "OK 1"
    stop
    # cost of one lookup (a new database connection each), for the record
    start dbcost LOOK_SMTP_LOCAL_DOMAINS=localhost LOOK_SMTP_USER_DB="$DSN" LOOK_SMTP_MAX_ERRORS=1000
    t0=$(date +%s%N); out="$(smtp $(seq -f 'x%g@localhost' 1 200))"; t1=$(date +%s%N)
    echo "  note 200 refused recipients on one connection: $(( (t1 - t0) / 1000000 )) ms"
    check "200 of 200 refused" "$(echo "$out" | tr '|' '\n' | grep -c "^$U550")" "200"
    stop
else
    echo "  (database part skipped: pass <lk> <mysql-dsn>)"
fi

[ $fail = 0 ] && echo "PASS: mail is accepted only for defined users" || { echo "FAIL: recipient checks"; exit 1; }
