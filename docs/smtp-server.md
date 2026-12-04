# LOOK — Embedded SMTP Server

LOOK includes an embedded SMTP server that **receives** mail. No external service (Postfix, Exim) is
needed to accept it.
It is active only in `--mode http`, and only in Linux/POSIX builds (the embedded mail servers
are not part of the Windows build).

---

## What it does and does not do

- **Receive-only.** It takes mail for the domains in `LOOK_SMTP_LOCAL_DOMAINS` and writes it to
  Maildir. It does **not** send: a recipient in any other domain is refused with `550` at
  `RCPT TO`, for a logged-in user too. Send outgoing mail with `mail::` and a provider; DKIM
  signing for your domain is the provider's job.
- **Only defined users.** A recipient must be a [mail user](#mail-users) at a local domain; any
  other name gets `550 5.1.1 No such user here`. With no user defined, or no local domain, nothing
  is received, and the server says so at start.
- **A mailbox has a size limit**, 1 GB unless `LOOK_MAIL_QUOTA_MB` says otherwise: see
  [Mailbox size limit](#mailbox-size-limit). The mail directory as a whole has none.
- **`From` is not verified.** Neither the `From:` header nor the envelope sender (`MAIL FROM`) of a
  received message is checked, and a logged-in user may put any address there. Do not use them for
  authorization decisions.

---

## Quick Start

Add to your `.env` file:

```
LOOK_SMTP_PORT=25
LOOK_SMTP_SUB_PORT=587
LOOK_SMTP_LOCAL_DOMAINS=myapp.com
LOOK_SMTP_CERT=/etc/look/mail.crt
LOOK_SMTP_KEY=/etc/look/mail.key
LOOK_SMTP_USER_DB=mysql://user:pass@127.0.0.1/mydb   # the users who can receive and log in
LOOK_MAIL_DIR=/var/mail/look
```

```bash
lk-fcgi --mode http --port 7400 --workers 4
# HTTP :7400 and SMTP :25/:587 listen at the same time
```

---

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `LOOK_SMTP_PORT` | — | MTA port (25). If empty, SMTP is disabled. An invalid value logs an error and SMTP does not start. |
| `LOOK_SMTP_SUB_PORT` | 0 | Submission port (587) — AUTH is required before `MAIL FROM` |
| `LOOK_SMTP_LOCAL_DOMAINS` | — | Comma-separated list of local domains (falls back to `LOOK_MAIL_DOMAIN`). Only recipients in these domains are accepted, from everyone: with none configured, every recipient is refused. |
| `LOOK_SMTP_CERT` / `LOOK_SMTP_KEY` | — | TLS certificate and private key (PEM). When set, `STARTTLS` is offered; on the submission port AUTH and MAIL need TLS first. Also shared by the IMAP server. |
| `LOOK_SMTP_USER_DB` | — | `mysql://...` DSN. AUTH is checked against the `mail_users` table, and so are recipients (unless `LOOK_MAIL_USER_DB` is set). |
| `LOOK_MAIL_USER_DB` | — | `mysql://...` DSN of the `mail_users` table for recipients and IMAP LOGIN, if it is not the one in `LOOK_SMTP_USER_DB`. |
| `LOOK_MAIL_USER` / `LOOK_MAIL_PASS` | — | Without a user database: the one mail user. A full address (`info@myapp.com`). |
| `LOOK_SMTP_AUTH_TOKEN` | — | Simple single-token auth (for testing/development): the AUTH password must equal the token. Fallback when no DB is configured. |
| `LOOK_SMTP_AUTH_DISABLED` | — | `true` refuses every AUTH attempt. |
| `LOOK_SMTP_BANNER` | `localhost` | Host name in the `220` greeting and the EHLO reply |
| `LOOK_MAIL_DIR` | `/var/mail/look` | Maildir delivery directory |
| `LOOK_MAIL_QUOTA_MB` | `1024` | Size a mailbox may reach, in megabytes; `0` = no limit |
| `LOOK_SMTP_MAX_CONN` | 1000 | Maximum concurrent connections |
| `LOOK_SMTP_MAX_CONNS_IP` | 10 | Maximum concurrent connections per IP address |
| `LOOK_SMTP_MAX_MSG_SIZE` | 26214400 | Maximum message size (25 MB) |
| `LOOK_SMTP_MAX_RCPT` | 100 | Maximum recipients per message |
| `LOOK_SMTP_MAX_ERRORS` | 5 | Error limit per connection (then disconnect) |
| `LOOK_SMTP_IDLE_TIMEOUT` | 300 | Seconds a connection may stay silent before it is closed; `0` disables it |

---

## Mail users

Mail is accepted only for a user who is defined:

- **with a user database** (`LOOK_MAIL_USER_DB`, else `LOOK_SMTP_USER_DB`): an address with
  `active=1` in `mail_users`. `LOOK_MAIL_USER` does not count then. Whether `Info@` and `info@` are
  the same address is the column's collation (MySQL's usual `_ci` collations: yes). If the database
  cannot be reached the reply is `451`, so the sender tries again later.
- **without one:** `LOOK_MAIL_USER`, compared without regard to ASCII letter case.
- **with neither:** every recipient is refused.

The message is stored under the address as the user is defined, whatever case the sender typed.
There are no aliases and no catch-all: define every address you want mail for (`postmaster@`
included). As with any server that refuses unknown recipients, a sender can learn from the replies
which addresses exist; the error limit per connection slows that down but does not prevent it.

## User Database (`mail_users`)

The server supports one `AUTH` mechanism, `PLAIN`, with the credentials on the command line
(`AUTH PLAIN <base64>`). `AUTH LOGIN` and other mechanisms are answered with `504`, and there is
no `334` challenge: `AUTH PLAIN` without the credentials is refused, so a client has to send
them with the command.

When the `LOOK_SMTP_USER_DB` DSN is set, SMTP AUTH PLAIN checks credentials against the
`mail_users` table, and recipients are looked up there.

```sql
CREATE TABLE mail_users (
    id       INT AUTO_INCREMENT PRIMARY KEY,
    email    VARCHAR(255) UNIQUE NOT NULL,
    password VARCHAR(255) NOT NULL,  -- pbkdf2$sha256$... (generate with auth::hash)
    active   TINYINT DEFAULT 1
);
```

Creating a user (in a LOOK route):

```lk
route("POST", "/admin/mail-user-add", function() {
    $conn = db::connect(env("DB_DSN", ""))
    $hash = auth::hash(request::post("password"))
    db::exec($conn,
        "INSERT INTO mail_users (email, password, active) VALUES (?, ?, 1)",
        [request::post("email"), $hash]
    )
    response::json(["ok" => true])
})
```

---

## TLS (STARTTLS)

- With `LOOK_SMTP_CERT` / `LOOK_SMTP_KEY` set, `STARTTLS` is advertised in the EHLO reply.
  On the submission port, `AUTH` and `MAIL FROM` are refused with
  `530 5.7.0 Must issue a STARTTLS command first` until TLS is active. TLS 1.2 is the minimum.
- Without a certificate, the submission port offers and accepts AUTH only for connections
  from the same machine (`127.0.0.1` / `::1`); other clients get
  `530 5.7.0 AUTH without encryption is accepted from this machine only (127.0.0.1 / ::1)`.
- `AUTH` is not accepted on port 25 (`503 5.5.1 AUTH not permitted on port 25`).

---

## Security Features

| Feature | Detail |
|---------|--------|
| No relaying | Any recipient outside `LOOK_SMTP_LOCAL_DOMAINS`, logged in or not → `550 5.7.1 Relay access denied: this server only receives mail for LOOK_SMTP_LOCAL_DOMAINS, it does not send` |
| Defined users only | A name that is not a mail user → `550 5.1.1 No such user here`; user database unreachable → `451 4.3.0` |
| No sender checks | Incoming messages are not checked with SPF or DKIM (and no DNS query is made for them); put a filtering relay in front if you accept mail from the open internet |
| PBKDF2-HMAC-SHA256 | AUTH passwords in `pbkdf2$sha256$100000$...` format — compatible with `auth::hash()` |
| Password guessing | After 3 failed `AUTH` attempts from an address (IPv6: its /64), every further `AUTH` from it waits 1, 2, 4, 8, then at most 10 seconds before the password is checked. Nobody is locked out; the count is forgotten 15 minutes after the last failure. `AUTH` is also limited by the errors-per-connection and connections-per-IP limits |
| Per-IP connection limit | More than `LOOK_SMTP_MAX_CONNS_IP` connections from one IP → `421 4.3.2 Too many connections from your IP` |
| Slowloris | Silent connections are closed after `LOOK_SMTP_IDLE_TIMEOUT` seconds; a single line is capped at 64 KB (`500 5.5.2 Line too long`) |

---

## Mailbox size limit

The SMTP server takes no more mail for a mailbox that has reached `LOOK_MAIL_QUOTA_MB` megabytes
(default `1024`; `0` = no limit). The size is that of all files under `LOOK_MAIL_DIR/<recipient>/`.

- A full mailbox gets `552 5.2.2 Mailbox full` at `RCPT TO`. If it fills up between `RCPT TO` and the
  end of the message, the message gets `552`; when only some of its recipients are full, it gets
  `452 4.2.2` so that the sender retries, and the retry refuses just the full ones.
- The limit is checked before a message is stored, so a mailbox can end up over it by one message at
  most (`LOOK_SMTP_MAX_MSG_SIZE`), however many senders deliver at once.
- A measured size is kept for 30 seconds: room freed by deleting mail is used after at most that long.
- It limits what arrives by SMTP. What a logged-in user adds through IMAP, and what a program writes
  with `mail::deliver_maildir`, is counted but not refused.
- It is per mailbox. To limit the mail directory as a whole, put `LOOK_MAIL_DIR` on its own filesystem
  or give it a filesystem quota.

---

## Maildir Format

Delivered messages are written in Maildir format **to each local recipient's own directory**:
`LOOK_MAIL_DIR/<recipient>/inbox/new/`. This way the embedded **IMAP server** reads each user's
INBOX from the right place (see [imap-server.md](imap-server.md)).

```
/var/mail/look/
  alice@myapp.com/
    inbox/
      new/  1751234567.abc   ← message for alice
      cur/                    ← read/flagged via IMAP STORE (:2,S)
      tmp/
  bob@myapp.com/
    inbox/ ...
```

> `<recipient>` is the address as the mail user is defined. Because it is a directory component,
> a name containing `/` `\` `..` or control characters is never accepted (path traversal
> protection).

---

## Together with IMAP — The Full Mail Chain

On its own, SMTP only **delivers** (writes to the Maildir). For users to read their mail,
also enable the embedded **IMAP server**: `LOOK_IMAP_PORT=143`. Both share the same
`mail_users` table and the same Maildir — SMTP receives, IMAP serves.
Details: [imap-server.md](imap-server.md).

---

## Using with Docker

```bash
docker run -p 7400:7400 -p 25:2525 -p 587:5870 \
  -v /var/mail/look:/var/mail/look \
  -e LOOK_SMTP_PORT=2525 \
  -e LOOK_SMTP_SUB_PORT=5870 \
  -e LOOK_SMTP_LOCAL_DOMAINS=myapp.com \
  -e LOOK_SMTP_USER_DB=mysql://user:pass@host.docker.internal/mydb \
  -e LOOK_MAIL_DIR=/var/mail/look \
  look-prod
```

> Inside a container you cannot bind to privileged ports — use `LOOK_SMTP_PORT=2525` and
> `LOOK_SMTP_SUB_PORT=5870`, and map them on the host with `iptables` or Docker `-p 25:2525`.
>
> Connections that reach the container through a port mapping do not come from `127.0.0.1`,
> so without `LOOK_SMTP_CERT` / `LOOK_SMTP_KEY` the submission port refuses AUTH. Mount a
> certificate and set both variables, or put a relay with TLS in front.

---

## Testing

```bash
# Connection test
telnet localhost 587

# AUTH PLAIN (base64: \0user@domain.com\0password)
B64=$(printf '\0user@domain.com\0mypassword' | base64 | tr -d '\n')
echo "AUTH PLAIN $B64"

# Relay prevention test
# RCPT TO an external domain → expect 550, also after AUTH
```

With a certificate configured, test the submission port over TLS instead:
`openssl s_client -quiet -crlf -starttls smtp -connect localhost:587`.

---

## Difference from the mail:: Module

| | `mail::` | Embedded SMTP |
|--|----------|---------------|
| Method | External API (Mailgun, SendGrid, Postmark) or an SMTP relay (`MAIL_PROVIDER=smtp`) | Your own server |
| Setup | Just an API key (or relay credentials) | A DNS MX record |
| Usage | `mail::send(to, subject, body)` | Receives mail into Maildir |
| Best for | Everything you send | Mail addressed to your own domains |

The two can be used together: `mail::` for outgoing mail, the embedded SMTP server for incoming.
