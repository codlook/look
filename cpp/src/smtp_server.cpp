#include "look/smtp_server.h"
#include "look/event_loop.h"
#include "look/logger.h"
#include "look/client_key.h"
#include "look/login_delay.h"
#include "look/mail_quota.h"
#include "look/smtp_parse.h"   // smtp_extract_addr + smtp_verb (exposes the seam — pure, fuzzed)
#include "look/mysql_client.h"
#include "look/host_port.h" // host[:port] + port parsing (Go net/url model)
#include "look/db_dsn.h"   // mysql_resolve_tls (the same TLS decision as db::connect)

#include <sstream>
#include <thread>
#include <map>
#include <mutex>
#include <queue>
#include <condition_variable>
#include <vector>
#include <unordered_map>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <cassert>
#include <algorithm>
#include <chrono>
#include <atomic>
#include <filesystem>
#include <fstream>
#include <random>

#if defined(__linux__) || defined(__APPLE__)
#  include <sys/socket.h>
#  include <netinet/in.h>
#  include <arpa/inet.h>
#  include <unistd.h>
#  include <fcntl.h>
#  include <sys/stat.h>
#elif defined(_WIN32)
#  ifndef NOMINMAX
#    define NOMINMAX
#  endif
#  include <winsock2.h>
#  include <ws2tcpip.h>
#  pragma comment(lib, "ws2_32.lib")
#  define close(x)   closesocket(x)
#  define ssize_t    int
#endif

// OpenSSL — STARTTLS support
#ifndef OPENSSL_NO_DEPRECATED_3_0
#  define OPENSSL_NO_DEPRECATED_3_0
#endif
#include <openssl/ssl.h>
#include <openssl/err.h>

namespace look {

namespace fs = std::filesystem;

// ── DoS limits (env-configurable) ────────────────────────────────────────────

static int smtp_max_conn() {
    static int v = []() {
        const char* e = std::getenv("LOOK_SMTP_MAX_CONN");
        if (e && *e) { int x = std::atoi(e); if (x > 0) return x; }
        return 1000;
    }();
    return v;
}
static size_t smtp_max_msg() {
    static size_t v = []() -> size_t {
        const char* e = std::getenv("LOOK_SMTP_MAX_MSG_SIZE");
        if (e && *e) { long x = std::atol(e); if (x > 0) return (size_t)x; }
        return 25ul * 1024 * 1024; // 25 MB
    }();
    return v;
}
static int smtp_max_rcpt() {
    static int v = []() {
        const char* e = std::getenv("LOOK_SMTP_MAX_RCPT");
        if (e && *e) { int x = std::atoi(e); if (x > 0) return x; }
        return 100;
    }();
    return v;
}
// The size a mailbox may reach (look/mail_quota.h): LOOK_MAIL_QUOTA_MB, default 1024, 0 = no limit.
static uint64_t smtp_mail_quota() {
    const uint64_t def = 1024;
    const char* e = std::getenv("LOOK_MAIL_QUOTA_MB");
    if (!e || !*e) return def << 20;
    const std::string v = e;
    if (v.size() <= 9 && v.find_first_not_of("0123456789") == std::string::npos) return (uint64_t)std::stoull(v) << 20;
    Logger::instance().log(LogLevel::LOG_WARN, "smtp", "LOOK_MAIL_QUOTA_MB=\"" + v +
        "\" is not a number of megabytes; the default of 1024 applies");
    return def << 20;
}
static std::string smtp_mail_dir() {
    const char* e = std::getenv("LOOK_MAIL_DIR");
    return (e && *e) ? e : "/var/mail/look";
}
static int smtp_max_errors() {
    static int v = []() {
        const char* e = std::getenv("LOOK_SMTP_MAX_ERRORS");
        if (e && *e) { int x = std::atoi(e); if (x > 0) return x; }
        return 5;
    }();
    return v;
}
static std::string smtp_banner() {
    static std::string v = []() -> std::string {
        const char* e = std::getenv("LOOK_SMTP_BANNER");
        return (e && *e) ? e : "localhost";
    }();
    return v;
}
static int smtp_max_conns_per_ip() {
    static int v = []() {
        const char* e = std::getenv("LOOK_SMTP_MAX_CONNS_IP");
        if (e && *e) { int x = std::atoi(e); if (x > 0) return x; }
        return 10;
    }();
    return v;
}
// Slowloris protection: if a connection sends no data for this long the EventLoop
// closes it (parallel to IMAP LOOK_IMAP_IDLE_TIMEOUT). Since SMTP sessions are much
// shorter-lived than IMAP, a default of 300 s (5 min) is reasonable; the RFC 5321
// §4.5.3.2 command/data timeout ceilings are in this range too. <=0 → disabled.
static int smtp_idle_timeout() {
    static int v = []() {
        const char* e = std::getenv("LOOK_SMTP_IDLE_TIMEOUT");
        if (e && *e) { int x = std::atoi(e); return x; }  // 0/negative = off
        return 300;
    }();
    return v;
}

// ── Per-IP connection tracking ────────────────────────────────────────────────
static std::mutex                            g_ip_mutex;
static std::unordered_map<std::string, int>  g_ip_conns;

static bool ip_acquire(const std::string& ip) {
    std::lock_guard<std::mutex> lk(g_ip_mutex);
    int& n = g_ip_conns[ip];
    if (n >= smtp_max_conns_per_ip()) return false;
    ++n; return true;
}
static void ip_release(const std::string& ip) {
    std::lock_guard<std::mutex> lk(g_ip_mutex);
    auto it = g_ip_conns.find(ip);
    if (it != g_ip_conns.end() && --it->second <= 0) g_ip_conns.erase(it);
}

// ── AUTH PLAIN validation ─────────────────────────────────────────────────────
// RFC 4616 base64-decode "\0authcid\0passwd"
static std::string smtp_b64_decode(const std::string& s) {
    static const char* tbl =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    int val = 0, bits = -8;
    for (unsigned char c : s) {
        if (c == '=') break;
        const char* p = std::strchr(tbl, c);
        if (!p) continue;
        val = (val << 6) | (int)(p - tbl);
        bits += 6;
        if (bits >= 0) { out += (char)((val >> bits) & 0xFF); bits -= 8; }
    }
    return out;
}

// PBKDF2-HMAC-SHA256 — verifies the pbkdf2$sha256$iterations$salt_b64$hash_b64 format;
// same format as auth::hash(), constant-time comparison.
static std::vector<uint8_t> smtp_hmac_sha256(const std::vector<uint8_t>& key,
                                              const std::vector<uint8_t>& data) {
    // Inner/outer hash — HMAC-SHA256 (portable, no dependency)
    auto sha256 = [](const std::vector<uint8_t>& in) -> std::vector<uint8_t> {
        // SHA-256 via OpenSSL EVP (already linked for TLS)
        std::vector<uint8_t> out(32);
        unsigned int len = 32;
        EVP_MD_CTX* ctx = EVP_MD_CTX_new();
        EVP_DigestInit_ex(ctx, EVP_sha256(), nullptr);
        EVP_DigestUpdate(ctx, in.data(), in.size());
        EVP_DigestFinal_ex(ctx, out.data(), &len);
        EVP_MD_CTX_free(ctx);
        return out;
    };
    const size_t BS = 64;
    std::vector<uint8_t> k = key;
    if (k.size() > BS) k = sha256(k);
    k.resize(BS, 0);
    std::vector<uint8_t> inner(BS + data.size()), outer(BS + 32);
    for (size_t i = 0; i < BS; i++) { inner[i] = k[i] ^ 0x36; outer[i] = k[i] ^ 0x5c; }
    std::copy(data.begin(), data.end(), inner.begin() + BS);
    auto h1 = sha256(inner);
    std::copy(h1.begin(), h1.end(), outer.begin() + BS);
    return sha256(outer);
}

static std::vector<uint8_t> smtp_pbkdf2_sha256(const std::string& password,
                                                const std::vector<uint8_t>& salt,
                                                uint32_t iterations, uint32_t dk_len) {
    std::vector<uint8_t> pwd(password.begin(), password.end());
    std::vector<uint8_t> dk;
    uint32_t blocks = (dk_len + 31) / 32;
    for (uint32_t block = 1; block <= blocks; block++) {
        std::vector<uint8_t> sb = salt;
        sb.push_back((block>>24)&0xFF); sb.push_back((block>>16)&0xFF);
        sb.push_back((block>>8)&0xFF);  sb.push_back(block&0xFF);
        auto u = smtp_hmac_sha256(pwd, sb);
        auto f = u;
        for (uint32_t i = 1; i < iterations; i++) {
            u = smtp_hmac_sha256(pwd, u);
            for (size_t j = 0; j < f.size(); j++) f[j] ^= u[j];
        }
        dk.insert(dk.end(), f.begin(), f.end());
    }
    dk.resize(dk_len);
    return dk;
}

static std::vector<uint8_t> smtp_b64_decode_bytes(const std::string& s) {
    static const char* tbl =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::vector<uint8_t> out;
    int val = 0, bits = -8;
    for (unsigned char c : s) {
        if (c == '=') break;
        const char* p = std::strchr(tbl, c);
        if (!p) continue;
        val = (val << 6) | (int)(p - tbl);
        bits += 6;
        if (bits >= 0) { out.push_back((uint8_t)((val >> bits) & 0xFF)); bits -= 8; }
    }
    return out;
}

// verifies a hash in the pbkdf2$sha256$<iter>$<salt_b64>$<hash_b64> format
static bool smtp_pbkdf2_verify(const std::string& password, const std::string& stored_hash) {
    std::vector<std::string> parts;
    std::istringstream ss(stored_hash);
    std::string tok;
    while (std::getline(ss, tok, '$')) parts.push_back(tok);
    if (parts.size() < 5 || parts[0] != "pbkdf2") return false;
    uint32_t iter = 0;
    try { iter = (uint32_t)std::stoul(parts[2]); } catch (...) { return false; }  // malformed hash → verification fails
    // DoS protection: a malicious/malformed hash with excessive iterations could pin the CPU.
    if (iter == 0 || iter > 1000000) return false;
    auto     salt   = smtp_b64_decode_bytes(parts[3]);
    auto     stored = smtp_b64_decode_bytes(parts[4]);
    auto     derived = smtp_pbkdf2_sha256(password, salt, iter, 32);
    if (derived.size() != stored.size()) return false;
    uint8_t diff = 0;
    for (size_t i = 0; i < derived.size(); i++) diff |= derived[i] ^ stored[i];
    return diff == 0;
}

// Constant-time string equality — no early exit. In auth token/password comparison
// a plain `==` (returns at the first differing byte) is open to byte-by-byte guessing via a timing attack.
static bool smtp_ct_equal(const std::string& a, const std::string& b) {
    uint8_t diff = (uint8_t)(a.size() ^ b.size());
    size_t n = a.size() > b.size() ? a.size() : b.size();
    for (size_t i = 0; i < n; i++)
        diff |= (uint8_t)((i < a.size() ? a[i] : 0) ^ (i < b.size() ? b[i] : 0));
    return diff == 0;
}

// Create a MySQL connection from the DSN — for smtp_validate_auth
static std::shared_ptr<MySQLClient> smtp_make_db_conn(const std::string& dsn) {
    std::string user, pass, host = "127.0.0.1", db;
    int port = 3306;
    // mysql://user:pass@host:port/db?tls=...  — same split as db::connect (last '@', first '/' or '?')
    size_t se = dsn.find("://");
    if (se == std::string::npos) throw std::runtime_error("invalid DSN");
    const std::string scheme = dsn.substr(0, se);
    std::string rest = dsn.substr(se + 3);
    size_t at = rest.rfind('@');
    if (at != std::string::npos) {
        std::string ui = rest.substr(0, at); rest = rest.substr(at + 1);
        size_t c = ui.find(':');
        if (c != std::string::npos) { user = ui.substr(0, c); pass = ui.substr(c + 1); }
        else user = ui;
    }
    size_t sl = rest.find_first_of("/?");
    std::string hp = (sl != std::string::npos) ? rest.substr(0, sl) : rest;
    db = (sl == std::string::npos) ? "" : rest[sl] == '/' ? rest.substr(sl + 1) : rest.substr(sl);
    // Go net/url model; previously stoi: "3306x" → 3306, a malformed port → silently 3306.
    std::string err = look::split_host_port(hp, host, port);
    if (!err.empty()) throw std::runtime_error("invalid DSN: " + err);
    // Query: it used to bleed into the database name (a database named "mail?tls=1") and ?tls was
    // treated as absent. The same TLS decision as db::connect (look/db_dsn.h).
    std::string query;
    { size_t q = db.find('?'); if (q != std::string::npos) { query = db.substr(q + 1); db = db.substr(0, q); } }
    bool tls = (scheme == "mysqls" || scheme == "mariadbs"), tls_verify = false;
    look::mysql_resolve_tls(query, tls, tls, tls_verify);

    DbConfig cfg;
    cfg.host = host; cfg.port = port;
    cfg.user = user; cfg.password = pass; cfg.database = db;
    cfg.tls = tls; cfg.tls_verify = tls_verify;
    auto conn = std::make_shared<MySQLClient>();
    conn->connect(cfg);
    return conn;
}

static bool smtp_validate_auth(const std::string& b64) {
    const char* disabled = std::getenv("LOOK_SMTP_AUTH_DISABLED");
    if (disabled && std::string(disabled) == "true") return false;

    std::string plain = smtp_b64_decode(b64);
    // Format: [authzid NUL] authcid NUL passwd
    std::vector<std::string> parts;
    std::string part;
    for (char c : plain) {
        if (c == '\0') { parts.push_back(part); part.clear(); }
        else part += c;
    }
    parts.push_back(part);
    if (parts.size() < 2) return false;
    std::string passwd = parts.back();
    std::string username = (parts.size() >= 3) ? parts[parts.size()-2] : parts[0];
    if (passwd.empty()) return false;

    // DB verification: if LOOK_SMTP_USER_DB is set, query the DB
    const char* db_dsn = std::getenv("LOOK_SMTP_USER_DB");
    if (db_dsn && *db_dsn) {
        try {
            auto conn = smtp_make_db_conn(db_dsn);
            // Prepared query: check email and active
            auto rows = conn->execute(
                "SELECT password FROM mail_users WHERE email=? AND active=1",
                {DbParam::from_text(username)});
            if (rows.empty()) return false;
            // DbRow = vector<pair<string, DbValue>>, DbValue.str = string value
            for (auto& col : rows[0]) {
                if (col.first == "password")
                    return smtp_pbkdf2_verify(passwd, col.second.str);
            }
            return false;
        } catch (const std::exception& e) {
            Logger::instance().log(LogLevel::LOG_ERROR, "smtp",
                std::string("auth DB error: ") + e.what());
            return false; // DB error → reject (safe side)
        }
    }

    // Fallback: single token (development / simple deployment)
    const char* token = std::getenv("LOOK_SMTP_AUTH_TOKEN");
    if (token && *token) return smtp_ct_equal(passwd, std::string(token));  // constant-time
    return false;
}

// The user database of the mail servers (LOOK_MAIL_USER_DB, else LOOK_SMTP_USER_DB); empty = none.
static std::string smtp_mail_user_db() {
    const char* e = std::getenv("LOOK_MAIL_USER_DB");
    if (!e || !*e) e = std::getenv("LOOK_SMTP_USER_DB");
    return e ? e : "";
}

// A user name becomes a Maildir path component: no separators, no "..", no control characters.
static bool smtp_safe_mailbox_name(const std::string& name) {
    if (name.empty() || name.find("..") != std::string::npos) return false;
    for (unsigned char c : name)
        if (c == '/' || c == '\\' || c == '\0' || c < 0x20) return false;
    return true;
}

// ── Shared mail authentication (IMAP LOGIN + future services) ─────────────
bool mail_user_auth(const std::string& user, const std::string& pass,
                    std::string& maildir_out) {
    maildir_out.clear();
    if (user.empty() || pass.empty()) return false;
    // SECURITY: the username becomes a Maildir path component — reject traversal/control
    // characters up front (defense-in-depth even if authenticated).
    if (!smtp_safe_mailbox_name(user)) return false;

    bool ok = false;
    // The mailbox is named as the user is DEFINED, not as typed at login: SMTP delivery does the same, so a
    // database that compares addresses without regard to case leads both to one directory.
    std::string name = user;
    const std::string db_dsn = smtp_mail_user_db();
    if (!db_dsn.empty()) {
        try {
            auto conn = smtp_make_db_conn(db_dsn);
            auto rows = conn->execute(
                "SELECT email, password FROM mail_users WHERE email=? AND active=1",
                {DbParam::from_text(user)});
            if (!rows.empty())
                for (auto& col : rows[0]) {
                    if (col.first == "password") ok = smtp_pbkdf2_verify(pass, col.second.str);
                    else if (col.first == "email") name = col.second.str;
                }
        } catch (const std::exception& e) {
            Logger::instance().log(LogLevel::LOG_ERROR, "imap",
                std::string("auth DB error: ") + e.what());
            return false;   // DB error → reject (safe side)
        }
    } else {
        // Fallback: single user (dev / simple deployment) — constant-time comparison
        const char* du = std::getenv("LOOK_MAIL_USER");
        const char* dp = std::getenv("LOOK_MAIL_PASS");
        if (du && dp && *du && *dp) {
            std::string eu(du), ep(dp);
            uint8_t diff = (uint8_t)(user.size() ^ eu.size()) | (uint8_t)(pass.size() ^ ep.size());
            for (size_t i = 0; i < user.size(); i++) diff |= (uint8_t)(user[i] ^ eu[i % eu.size()]);
            for (size_t i = 0; i < pass.size(); i++) diff |= (uint8_t)(pass[i] ^ ep[i % ep.size()]);
            ok = (diff == 0) && (user == eu) && (pass == ep);
        }
    }
    if (!ok || !smtp_safe_mailbox_name(name)) return false;

    const char* base = std::getenv("LOOK_MAIL_DIR");
    if (!base || !*base) base = "/var/mail/look";
    // INBOX = the same path as SMTP delivery: <base>/<user>/inbox
    maildir_out = (fs::path(base) / name / "inbox").string();
    return true;
}

// ── Local domain check: only mail for these domains is accepted ──────────────
// RFC 5321 §2.4: domain names are case-INSENSITIVE; a trailing dot on an FQDN
// (example.com.) is valid. A strict case-sensitive, untrimmed match wrongly rejected
// legitimate inbound mail (user@EXAMPLE.COM / user@example.com.) and
// caused a bounce (availability/interop — not security, fail-closed is preserved).
// Normalize both sides.
static std::string smtp_norm_domain(std::string d) {
    size_t s = d.find_first_not_of(" \t");
    d = (s == std::string::npos) ? "" : d.substr(s);
    while (!d.empty() && (d.back() == ' ' || d.back() == '\t' || d.back() == '.')) d.pop_back();
    for (char& c : d) c = (char)std::tolower((unsigned char)c);
    return d;
}
static std::string smtp_local_domains() {
    const char* e = std::getenv("LOOK_SMTP_LOCAL_DOMAINS");
    if (e && *e) return e;
    e = std::getenv("LOOK_MAIL_DOMAIN");
    return e ? e : "";
}
static bool is_local_domain(const std::string& addr_domain) {
    const std::string cfg = smtp_local_domains();
    if (cfg.empty()) return false; // no domains configured → reject all
    std::string want = smtp_norm_domain(addr_domain);
    if (want.empty()) return false;
    std::istringstream ss(cfg);
    std::string d;
    while (std::getline(ss, d, ',')) {
        if (smtp_norm_domain(d) == want) return true;
    }
    return false;
}

// ── Recipients: only defined mail users ──────────────────────────────────────
// Mail is taken only for a user that exists: an active address in mail_users, or, without a user database,
// LOOK_MAIL_USER. No other name gets a directory. With neither defined every recipient is refused (warned at
// start).
// `name` is the address as the user is defined, which is the mailbox directory. Blocks (database): worker only.
enum class SmtpRcpt { FOUND, UNKNOWN, TEMPFAIL };

static std::string smtp_fold_address(std::string a) {
    while (!a.empty() && a.back() == '.') a.pop_back();   // trailing dot of a fully qualified domain
    for (char& c : a)
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    return a;
}

static SmtpRcpt smtp_find_recipient(std::string addr, std::string& name) {
    while (!addr.empty() && addr.back() == '.') addr.pop_back();
    const std::string dsn = smtp_mail_user_db();
    if (!dsn.empty()) {
        try {
            auto conn = smtp_make_db_conn(dsn);
            auto rows = conn->execute("SELECT email FROM mail_users WHERE email=? AND active=1",
                                      {DbParam::from_text(addr)});
            if (!rows.empty())
                for (auto& col : rows[0])
                    if (col.first == "email" && smtp_safe_mailbox_name(col.second.str)) {
                        name = col.second.str;
                        return SmtpRcpt::FOUND;
                    }
            return SmtpRcpt::UNKNOWN;
        } catch (const std::exception& e) {
            // Not "unknown": a permanent refusal would lose mail for a user who exists. The sender retries.
            Logger::instance().log(LogLevel::LOG_ERROR, "smtp",
                std::string("recipient lookup DB error: ") + e.what());
            return SmtpRcpt::TEMPFAIL;
        }
    }
    const char* user = std::getenv("LOOK_MAIL_USER");
    if (user && smtp_safe_mailbox_name(user) && smtp_fold_address(user) == smtp_fold_address(addr)) {
        name = user;
        return SmtpRcpt::FOUND;
    }
    return SmtpRcpt::UNKNOWN;
}

// A setup that can receive nothing says so at start, and why.
static void smtp_warn_nobody_can_receive() {
    auto warn = [](const std::string& m) { Logger::instance().log(LogLevel::LOG_WARN, "smtp", m); };
    if (smtp_local_domains().empty())
        warn("No local domain is configured, so every recipient is refused with 550 and no mail is received. "
             "Set LOOK_SMTP_LOCAL_DOMAINS (or LOOK_MAIL_DOMAIN).");
    if (!smtp_mail_user_db().empty()) return;
    const char* user = std::getenv("LOOK_MAIL_USER");
    if (!user || !*user) {
        warn("No mail user is defined, so every recipient is refused with 550 and no mail is received. "
             "Set LOOK_MAIL_USER (with LOOK_MAIL_PASS), or a user database in LOOK_MAIL_USER_DB or "
             "LOOK_SMTP_USER_DB.");
        return;
    }
    const std::string u = user;
    const size_t at = u.rfind('@');
    if (at == std::string::npos || (!smtp_local_domains().empty() && !is_local_domain(u.substr(at + 1))))
        warn("LOOK_MAIL_USER is not an address at a local domain, so no recipient can match it and no mail "
             "is received. Use the full address, for example info@example.com.");
}

// ── SMTP session state machine ────────────────────────────────────────────────

enum class SmtpState {
    GREETING,        // connection opened, send 220
    EHLO,            // waiting for EHLO/HELO
    READY,           // post-EHLO, waiting for AUTH/MAIL/QUIT/RSET/STARTTLS
    STARTTLS_WAIT,   // sent 220 Go ahead, waiting for TLS ClientHello
    MAIL_FROM,       // received MAIL FROM, waiting for RCPT TO
    RCPT_TO,         // received ≥1 RCPT TO, waiting for more or DATA
    DATA_INIT,       // received DATA, sending 354
    DATA_BODY,       // accumulating message body until lone "."
    QUIT,            // QUIT received, closing
};

struct SmtpSession {
    int         fd       = -1;
    SmtpState   state    = SmtpState::GREETING;
    std::string buf;           // raw read buffer (may span multiple reads)
    // A reply is in flight or the message is in a worker: until that finishes the next lines in buf are NOT PROCESSED.
    // Read and written only on the event-loop thread.
    bool        waiting  = false;
    SmtpMessage msg;           // in-progress message
    std::string ehlo_domain;   // client EHLO domain
    int         error_count = 0;
    bool        submission  = false; // connected on :587
    bool        auth_ok     = false; // AUTH PLAIN succeeded
    std::string client_key;          // what password failures are counted under (look/client_key.h)
    std::string auth_initial;        // the AUTH response being checked; here so that it goes with the session

    // TLS — set after STARTTLS handshake completes
    SSL*        ssl      = nullptr;
    bool        tls_active = false;

    // close_session closed this session. Written only on the event-loop thread; the worker pools read it to
    // skip work for a client that is gone (hence atomic).
    // The fd NUMBER is not an identity: the next accept gets a closed fd
    // with the same number; work returning from a worker checks this for "is the session still open".
    std::atomic<bool> closed{false};

    ~SmtpSession() {
        if (ssl) { SSL_shutdown(ssl); SSL_free(ssl); ssl = nullptr; }
    }

    // Reset envelope for RSET / after successful delivery
    void reset_envelope() {
        msg.mail_from.clear();
        msg.rcpt_to.clear();
        msg.data.clear();
        state = SmtpState::READY;
    }
};

// ── TLS (STARTTLS) — in the event loop with memory BIOs ──────────────────────
// The socket stays in the event loop: the raw bytes the loop reads are written to SSL's read BIO,
// the encrypted bytes SSL produces are taken from the write BIO and sent through the loop's normal write path
// (async_write). The worker thread does not wait, the socket does not change hands.
// Up to 1.0.17 the handshake was done on the socket in the worker, then the loop read the raw bytes itself
// and told SSL_read to read from the socket AGAIN (the bytes were already consumed) and replies
// were written unencrypted: a TLS sender got no reply at all (measured). In epoll there is
// the writes of one fd wait in a queue, in order (EpollEventLoop::async_write); the whole encrypted output of a step
// still goes in ONE async_write, so its bytes leave in the order OpenSSL produced them.
static std::string smtp_tls_drain(SSL* ssl) {
    std::string out;
    BIO* w = SSL_get_wbio(ssl);
    char b[16384];
    int n;
    while ((n = BIO_read(w, b, (int)sizeof(b))) > 0) out.append(b, (size_t)n);
    return out;
}

// The reply that goes to the session: encrypted if TLS is active, as is otherwise.
static std::string smtp_wire(SmtpSession* s, const std::string& plain) {
    if (!s->ssl || !s->tls_active) return plain;
    if (!plain.empty()) SSL_write(s->ssl, plain.data(), (int)plain.size());   // memory BIO: written in full
    return smtp_tls_drain(s->ssl);
}

// ── Address extraction ─────────────────────────────────────────────────────────
// Extract <addr> from "MAIL FROM:<addr>" or "RCPT TO:<addr>".
// Parse the "MAIL FROM:<addr>" / "RCPT TO:<addr>" parameter (RFC 5321 §4.1.2).
// Returns: whether the syntax is valid. `addr` empty + valid = null sender (`<>`).
//
// OLD BUG — measured, garbage data was WRITTEN TO DISK:
//   `MAIL FROM:`            → everything after the first space was taken → address "FROM:"
//                             → Return-Path: <FROM:>   (this is how it was written to maildir)
//   `MAIL FROM: bare@x.com` → address "FROM: bare@x.com"  (bare address support BROKEN)
//   `MAIL FROM:<a@b<c>`     → malformed address accepted as is
//   `MAIL FROM:<>`          → it was REJECTED because it returned empty — yet the null sender
//                             is REQUIRED to be accepted for bounce/DSN in RFC 5321 §4.5.5
// That is, parsing was lax in the wrong direction: it accepted garbage and rejected the legitimate.
// A broken Return-Path misroutes bounces and confuses receiving
// software that parses the header (the address could contain spaces/`<`).
// smtp_extract_addr() → look/smtp_parse.h (exposes the seam: pure parser, fuzz + table tested).
// The comment block above remains as a record of the extract behavior / past bugs.

// ── SMTP command tokenizer → look/smtp_parse.h (smtp_verb) ─────────────────────

// ── Worker thread pool ────────────────────────────────────────────────────────

struct WorkItem {
    SmtpMessage msg;
    int         fd;
    SmtpHandler handler;
    EventLoop*  loop;
    std::shared_ptr<SmtpSession> session;
    std::function<void()> resume;   // on the event-loop thread: go back to lines waiting in the buffer
    MailQuota*  quota = nullptr;
};

struct SmtpWorkerPool {
    std::vector<std::thread>      threads;
    std::queue<WorkItem>          queue;
    std::mutex                    mtx;
    std::condition_variable       cv;
    std::atomic<bool>             stop{false};

    void start(int n) {
        for (int i = 0; i < n; ++i)
            threads.emplace_back([this]{ worker_loop(); });
    }
    void shutdown() {
        stop = true;
        cv.notify_all();
        for (auto& t : threads) if (t.joinable()) t.join();
    }
    void enqueue(WorkItem item) {
        std::lock_guard<std::mutex> lk(mtx);
        queue.push(std::move(item));
        cv.notify_one();
    }

    // For non-delivery tasks (e.g. STARTTLS handshake) — direct lambda
    using RawFn = std::function<void()>;
    std::queue<RawFn> raw_queue;
    void enqueue_raw(RawFn fn) {
        std::lock_guard<std::mutex> lk(mtx);
        raw_queue.push(std::move(fn));
        cv.notify_one();
    }

private:
    void worker_loop() {
        while (true) {
            // Prefer raw tasks (e.g. STARTTLS) over delivery items
            {
                std::unique_lock<std::mutex> lk(mtx);
                cv.wait(lk, [this]{ return stop || !queue.empty() || !raw_queue.empty(); });
                if (stop && queue.empty() && raw_queue.empty()) return;
                if (!raw_queue.empty()) {
                    RawFn fn = std::move(raw_queue.front());
                    raw_queue.pop();
                    lk.unlock();
                    try { fn(); } catch (...) {}
                    continue;
                }
            }
            WorkItem item;
            {
                std::unique_lock<std::mutex> lk(mtx);
                if (queue.empty()) continue;
                item = std::move(queue.front());
                queue.pop();
            }
            // A mailbox may have filled up since RCPT TO. One reply covers the whole message: if only some
            // recipients are full the answer is temporary, and on the retry RCPT TO refuses just those.
            const uint64_t size = item.msg.data.size();
            const auto room = item.quota ? item.quota->reserve(item.msg.rcpt_to, size) : MailQuota::Room::OK;
            std::string reply;
            if (room == MailQuota::Room::ALL_FULL) {
                reply = "552 5.2.2 Mailbox full\r\n";
            } else if (room == MailQuota::Room::SOME_FULL) {
                reply = "452 4.2.2 A recipient's mailbox is full, try again later\r\n";
            } else {
                bool ok = false;
                try { ok = item.handler(item.msg); }
                catch (const std::exception& e) {
                    Logger::instance().log(LogLevel::LOG_ERROR, "smtp",
                        std::string("handler exception: ") + e.what());
                }
                if (item.quota) item.quota->done(item.msg.rcpt_to, size);
                reply = ok
                    ? "250 2.6.0 Message accepted\r\n"
                    : "550 5.7.1 Message rejected by policy\r\n";
            }
            // Reply on event loop thread
            item.loop->post([loop = item.loop, fd = item.fd, reply, session = item.session,
                             resume = std::move(item.resume)]() mutable {
                // If the client dropped while the worker was busy (SPF DNS can take ~10 s)
                // the fd is closed, and a new connection that came in between may have taken the same number.
                // Measured: the reply was written to that UNRELATED connection, after its
                // 220 banner. If the session closed, the reply has no recipient.
                if (session->closed) return;
                loop->async_write(fd, smtp_wire(session.get(), reply), [loop, fd, session, resume = std::move(resume)](bool ok) {
                    session->reset_envelope();
                    // Reply written: commands sent back-to-back after the dot are waiting in the buffer.
                    if (ok && !session->closed && resume) resume();
                });
            });
        }
    }
};

// Runs a function at a later time on its own thread. The AUTH delay waits here: not on the event loop and not on
// an AUTH thread, where a few waiting guessers would hold up everyone else's login.
struct SmtpDelayQueue {
    using Clock = std::chrono::steady_clock;
    std::multimap<Clock::time_point, std::function<void()>> due;
    std::mutex              mtx;
    std::condition_variable cv;
    std::thread             thread;
    bool                    stop = false;

    void start() { thread = std::thread([this] { run(); }); }
    void shutdown() {
        { std::lock_guard<std::mutex> lk(mtx); stop = true; due.clear(); }
        cv.notify_all();
        if (thread.joinable()) thread.join();
    }
    void after(int seconds, std::function<void()> fn) {
        { std::lock_guard<std::mutex> lk(mtx); due.emplace(Clock::now() + std::chrono::seconds(seconds), std::move(fn)); }
        cv.notify_all();
    }
    void run() {
        std::unique_lock<std::mutex> lk(mtx);
        while (!stop) {
            if (due.empty()) { cv.wait(lk); continue; }
            const auto when = due.begin()->first;
            if (Clock::now() < when) { cv.wait_until(lk, when); continue; }
            auto fn = std::move(due.begin()->second);
            due.erase(due.begin());
            lk.unlock();
            fn();
            lk.lock();
        }
    }
};

// Is the connection from the same machine? remote_ip comes from getpeername; an IPv4-mapped IPv6
// (::ffff:127.0.0.1) has been converted to IPv4 there. 127.0.0.0/8 and ::1.
static bool smtp_is_loopback(const std::string& ip) {
    return ip.rfind("127.", 0) == 0 || ip == "::1";
}

// ── SmtpServer::Impl ──────────────────────────────────────────────────────────

// ── TLS server context (shared, created once) ─────────────────────────────────
static SSL_CTX* make_smtp_ssl_ctx() {
    // Cert/key from env — LOOK_SMTP_CERT and LOOK_SMTP_KEY
    const char* cert = std::getenv("LOOK_SMTP_CERT");
    const char* key  = std::getenv("LOOK_SMTP_KEY");
    if (!cert || !key) return nullptr; // TLS not configured

    SSL_CTX* ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx) return nullptr;

    SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION); // TLS 1.2 minimum
    SSL_CTX_set_options(ctx, SSL_OP_NO_SSLv2 | SSL_OP_NO_SSLv3 |
                              SSL_OP_NO_TLSv1 | SSL_OP_NO_TLSv1_1);

    if (SSL_CTX_use_certificate_file(ctx, cert, SSL_FILETYPE_PEM) != 1 ||
        SSL_CTX_use_PrivateKey_file(ctx,  key,  SSL_FILETYPE_PEM) != 1 ||
        SSL_CTX_check_private_key(ctx) != 1) {
        SSL_CTX_free(ctx);
        Logger::instance().log(LogLevel::LOG_ERROR, "smtp",
            "STARTTLS: could not load certificate/key");
        return nullptr;
    }
    return ctx;
}

struct SmtpServer::Impl {
    std::unique_ptr<EventLoop> loop;
    SmtpWorkerPool             pool;      // delivery
    SmtpWorkerPool             lookups;   // recipient checks (database), apart from delivery
    SmtpWorkerPool             auths;     // AUTH password checks, apart from both: anyone can ask for one
    SmtpDelayQueue             delays;    // attempts from an address that has failed too often wait here
    look::LoginDelay           login_delay;
    MailQuota                  quota{smtp_mail_dir(), smtp_mail_quota()};
    SmtpHandler                handler;
    std::atomic<int>           conn_count{0};
    SSL_CTX*                   ssl_ctx = nullptr; // null = TLS not configured

    // Per-connection session map (fd → session), guarded by loop thread
    std::unordered_map<int, std::shared_ptr<SmtpSession>> sessions;
    int bound_ports = 0;   // how many ports are ACTUALLY listening (prevents a misleading "started" log)

    // ── Server socket helpers ────────────────────────────────────────────────
    // OLD BUG: only AF_INET6 was tried. In environments where IPv6 support is not compiled in/disabled
    // socket() gives EAFNOSUPPORT and SMTP NEVER STARTS — silently, because http_main
    // printed the "started" log. HTTP uses AF_INET so it worked in those
    // environments; the difference came from here. An IPv4 fallback was added.
    static int make_server_fd_v4(int port) {
#if defined(_WIN32)
        int fd = (int)socket(AF_INET, SOCK_STREAM, 0);
#else
        int fd = socket(AF_INET, SOCK_STREAM, 0);
#endif
        if (fd < 0) return -1;
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, (char*)&yes, sizeof(yes));
        struct sockaddr_in a4{};
        a4.sin_family      = AF_INET;
        a4.sin_port        = htons((uint16_t)port);
        a4.sin_addr.s_addr = INADDR_ANY;
        if (::bind(fd, (struct sockaddr*)&a4, sizeof(a4)) < 0) { close(fd); return -1; }
        if (::listen(fd, 128) < 0) { close(fd); return -1; }
        return fd;
    }
    static int make_server_fd(int port) {
#if defined(_WIN32)
        WSADATA wsa; WSAStartup(MAKEWORD(2,2), &wsa);
        int fd = (int)socket(AF_INET6, SOCK_STREAM, 0);
#else
        int fd = socket(AF_INET6, SOCK_STREAM, 0);
#endif
        if (fd < 0) return make_server_fd_v4(port);   // no IPv6 → IPv4
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, (char*)&yes, sizeof(yes));
        // Dual-stack: accept both IPv4 and IPv6
        int no = 0;
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, (char*)&no, sizeof(no));

        struct sockaddr_in6 addr{};
        addr.sin6_family = AF_INET6;
        addr.sin6_port   = htons((uint16_t)port);
        addr.sin6_addr   = in6addr_any;
        if (::bind(fd, (struct sockaddr*)&addr, sizeof(addr)) < 0) {
            close(fd); return make_server_fd_v4(port);   // IPv6 interface down → IPv4
        }
        if (::listen(fd, 128) < 0) { close(fd); return -1; }
        return fd;
    }

    // ── Session I/O ──────────────────────────────────────────────────────────
    void on_accept(int fd, bool submission) {
        // Extract remote IP via getpeername
        std::string remote_ip = "unknown";
        std::string key;      // the address password failures are counted under
        {
            struct sockaddr_storage sa{};
            socklen_t salen = sizeof(sa);
            if (::getpeername(fd, (struct sockaddr*)&sa, &salen) == 0) {
                char buf[INET6_ADDRSTRLEN] = {};
                if (sa.ss_family == AF_INET6) {
                    auto* s6 = (struct sockaddr_in6*)&sa;
                    if (IN6_IS_ADDR_V4MAPPED(&s6->sin6_addr))
                        inet_ntop(AF_INET, &s6->sin6_addr.s6_addr[12], buf, sizeof(buf));
                    else
                        inet_ntop(AF_INET6, &s6->sin6_addr, buf, sizeof(buf));
                } else {
                    inet_ntop(AF_INET, &((struct sockaddr_in*)&sa)->sin_addr, buf, sizeof(buf));
                }
                remote_ip = buf;
                key = look::client_key(sa);
            }
        }

        // Per-IP connection limit
        if (!ip_acquire(remote_ip)) {
            const char* msg = "421 4.3.2 Too many connections from your IP\r\n";
#if defined(_WIN32)
            send(fd, msg, (int)strlen(msg), 0);
#else
            ::send(fd, msg, strlen(msg), MSG_NOSIGNAL);
#endif
            close(fd); return;
        }

        if (conn_count.load() >= smtp_max_conn()) {
            ip_release(remote_ip);
            const char* busy = "421 4.3.2 Service temporarily unavailable\r\n";
#if defined(_WIN32)
            send(fd, busy, (int)strlen(busy), 0);
#else
            ::send(fd, busy, strlen(busy), MSG_NOSIGNAL);
#endif
            close(fd); return;
        }
        conn_count.fetch_add(1);

        auto sess = std::make_shared<SmtpSession>();
        sess->fd            = fd;
        sess->state         = SmtpState::GREETING;
        sess->submission    = submission;
        sess->msg.remote_ip = remote_ip;
        sess->client_key    = key.empty() ? remote_ip : key;
        sessions[fd]        = sess;

        // Slowloris protection: put the connection under idle-timeout tracking. SO_RCVTIMEO does not work on a non-blocking
        // ET socket, so the protection is in the EventLoop layer.
        if (smtp_idle_timeout() > 0)
            loop->set_idle_timeout(fd, smtp_idle_timeout());

        std::string banner = "220 " + smtp_banner() + " ESMTP LOOK\r\n";
        loop->async_write(fd, banner, [this, fd, sess](bool ok) {
            if (!ok) { close_session(fd); return; }
            sess->state = SmtpState::EHLO;
            read_more(fd, sess);
        });
    }

    // Set up the next read: once TLS has started raw bytes go through SSL first.
    void read_more(int fd, std::shared_ptr<SmtpSession> sess) {
        loop->async_read(fd, [this, fd, sess](const char* data, size_t len) {
            if (sess->ssl) on_raw_tls(fd, sess, data, len);
            else on_data(fd, sess, data, len);
        });
    }

    void close_session(int fd) {
        auto it = sessions.find(fd);
        if (it != sessions.end()) {
            it->second->closed = true;
            ip_release(it->second->msg.remote_ip);
            sessions.erase(it);
        }
        loop->close_fd(fd);
        conn_count.fetch_sub(1);
    }

    void send_reply(int fd, std::shared_ptr<SmtpSession> sess,
                    const std::string& reply,
                    std::function<void()> then = nullptr) {
        loop->async_write(fd, smtp_wire(sess.get(), reply), [this, fd, sess, then](bool ok) {
            if (!ok) { close_session(fd); return; }
            if (then) then();
            else resume(fd, sess);
        });
    }

    static constexpr size_t SMTP_PENDING_SLACK = 64 * 1024;

    void on_data(int fd, std::shared_ptr<SmtpSession> sess,
                 const char* data, size_t len) {
        if (len == 0) { close_session(fd); return; }
        sess->buf.append(data, len);
        if (sess->waiting) {
            // Lines arriving before the reply/worker finishes wait in the queue (PIPELINING). It used to be processed here:
            // in the DATA state the following commands were appended to the message body and
            // discarded, and whatever stayed in the buffer while a reply was written was never
            // processed until new data arrived — the mail of a client sending back-to-back silently disappeared.
            if (sess->buf.size() > smtp_max_msg() + SMTP_PENDING_SLACK) close_session(fd);
            return;
        }
        pump(fd, sess);
    }

    // Reply written / worker finished: continue from the lines waiting in the buffer.
    void resume(int fd, std::shared_ptr<SmtpSession> sess) {
        if (sess->closed) return;
        sess->waiting = false;
        pump(fd, sess);
    }

    void pump(int fd, std::shared_ptr<SmtpSession> sess) {

        // Line-by-line processing from accumulated buffer.
        // Handles ".\r\n" split across chunks correctly: we only extract a line
        // when '\n' is present in buf — partial lines stay in buf until next read.
        // RFC 5321 §4.5.3.1: line length is limited. Unbounded growth of buf without a newline
        // = unauthenticated OOM DoS. A single-line ceiling of 64 KB
        // (ample for legitimate long headers/base64 lines; the RFC minimum is 1000 octets).
        static constexpr size_t SMTP_LINE_MAX = 64 * 1024;

        // Adversarial round 1, finding mail-2: erasing the front of sess->buf ONCE PER LINE shifts
        // the whole remaining buffer down every time — O(buffer size) per line, so a backlog of many
        // short lines (e.g. during DATA) costs O(lines * buffer size), not O(buffer size). Consume
        // with a read-only cursor instead and erase the processed prefix ONCE, however many lines
        // were in this batch. Measured: 12 MB of "\n" froze the server (71 s of CPU in 10 s wall time)
        // and it was still frozen after the client disconnected, because the backlog was already
        // buffered and kept being re-shifted line by line.
        size_t pos = 0;
        while (true) {
            size_t nl = sess->buf.find('\n', pos);
            if (nl == std::string::npos) {
                if (sess->buf.size() - pos > SMTP_LINE_MAX) {
                    // Adversarial round 1, finding mail-1: this branch is reached again and again —
                    // every chunk of a sender that just keeps sending with no newline re-enters pump()
                    // (on_data() only queues instead of calling pump() while `sess->waiting` is set,
                    // and this path never set it), so the SAME oversized, still-growing buffer is
                    // re-scanned from the start on every read, and a new "500" reply is queued on top
                    // of the one already in flight. Measured: one connection pinned a worker and grew
                    // past 350 MB in under a minute. Mark the session waiting (as every other reply
                    // path already does) and drop the buffer now — nothing in it will ever be a valid
                    // line, and holding it serves no purpose while the close is in flight.
                    sess->waiting = true;
                    sess->buf.clear();
                    send_reply(fd, sess, "500 5.5.2 Line too long\r\n",
                               [this, fd]{ close_session(fd); });
                    return;
                }
                break;
            }

            std::string line = sess->buf.substr(pos, nl - pos);
            pos = nl + 1;
            if (!line.empty() && line.back() == '\r') line.pop_back();

            sess->waiting = true;   // if dispatch starts a reply/worker, stop until it finishes
            bool keep_reading = dispatch_line(fd, sess, line);
            if (!keep_reading) { sess->buf.erase(0, pos); return; } // a reply is in flight, in a worker, or the session closed — resume() continues
            sess->waiting = false;
        }
        sess->buf.erase(0, pos);

        // Need more data
        read_more(fd, sess);
    }

    // Returns false when reading is handed off to async_write or session is closed
    bool dispatch_line(int fd, std::shared_ptr<SmtpSession> sess,
                       const std::string& line) {
        if (sess->state == SmtpState::DATA_BODY) {
            return handle_data_body(fd, sess, line);
        }

        std::string verb = smtp_verb(line);

        // QUIT — always valid
        if (verb == "QUIT") {
            send_reply(fd, sess, "221 2.0.0 Bye\r\n", [this, fd]{ close_session(fd); });
            return false;
        }

        // RSET — always valid post-EHLO
        if (verb == "RSET") {
            sess->reset_envelope();
            send_reply(fd, sess, "250 2.0.0 Reset\r\n");
            return false;
        }

        // NOOP
        if (verb == "NOOP") {
            send_reply(fd, sess, "250 2.0.0 OK\r\n");
            return false;
        }

        switch (sess->state) {
            case SmtpState::EHLO:
                return handle_ehlo(fd, sess, verb, line);
            case SmtpState::READY:
                return handle_ready(fd, sess, verb, line);
            case SmtpState::MAIL_FROM:
                return handle_mail_from_state(fd, sess, verb, line);
            case SmtpState::RCPT_TO:
                return handle_rcpt_to_state(fd, sess, verb, line);
            case SmtpState::DATA_INIT:
                return handle_data_init(fd, sess, verb, line);
            default:
                return error_reply(fd, sess, "503 5.5.1 Bad sequence\r\n");
        }
    }

    bool handle_ehlo(int fd, std::shared_ptr<SmtpSession> sess,
                     const std::string& verb, const std::string& line) {
        if (verb != "EHLO" && verb != "HELO") {
            return error_reply(fd, sess, "503 5.5.1 Send EHLO first\r\n");
        }
        size_t sp = line.find(' ');
        sess->ehlo_domain = (sp != std::string::npos) ? line.substr(sp + 1) : "unknown";

        std::string r = "250-" + smtp_banner() + "\r\n"
                        "250-SIZE " + std::to_string(smtp_max_msg()) + "\r\n"
                        "250-8BITMIME\r\n"
                        "250-PIPELINING\r\n"
                        "250-SMTPUTF8\r\n";
        // STARTTLS: advertised if a certificate is defined and the session is not yet encrypted (TLS with memory
        // BIOs, above). It was not advertised between 1.0.18 and this release: the implementation of that time never
        // replied after the handshake.
        if (ssl_ctx && !sess->tls_active) r += "250-STARTTLS\r\n";
        // AUTH PLAIN only ENCODES the password with base64, it does not encrypt it. If there is a certificate AUTH
        // is offered only inside TLS; if there is no certificate only to connections from the same machine (1.0.19):
        // the password does not travel in the clear over the network. The address comes from getpeername (on_accept), no header is trusted.
        if (sess->submission &&
            (sess->tls_active || (!ssl_ctx && smtp_is_loopback(sess->msg.remote_ip))))
            r += "250-AUTH PLAIN\r\n";
        r += "250 OK\r\n";
        sess->state = SmtpState::READY;
        send_reply(fd, sess, r);
        return false;
    }

    bool handle_ready(int fd, std::shared_ptr<SmtpSession> sess,
                      const std::string& verb, const std::string& line) {
        if (verb == "STARTTLS") {
            if (!ssl_ctx)
                return error_reply(fd, sess, "502 5.5.1 STARTTLS is not available on this server (no certificate)\r\n");
            if (sess->ssl)
                return error_reply(fd, sess, "503 5.5.1 TLS is already active\r\n");
            start_tls(fd, sess);
            return false;
        }
        // AUTH PLAIN [initial-response]
        if (verb == "AUTH") {
            if (!sess->submission) {
                return error_reply(fd, sess, "503 5.5.1 AUTH not permitted on port 25\r\n");
            }
            if (sess->auth_ok) {
                return error_reply(fd, sess, "503 5.5.1 Already authenticated\r\n");
            }
            if (!sess->tls_active && ssl_ctx) {
                return error_reply(fd, sess, "530 5.7.0 Must issue a STARTTLS command first\r\n");
            }
            if (!sess->tls_active && !smtp_is_loopback(sess->msg.remote_ip)) {
                // Rejected without reading the password (the base64 on the line is not decoded).
                return error_reply(fd, sess, "530 5.7.0 AUTH without encryption is accepted from this machine only (127.0.0.1 / ::1)\r\n");
            }
            // Extract mechanism and optional initial response
            // Line format: "AUTH PLAIN [base64]" or "AUTH PLAIN"
            size_t mech_start = line.find(' ');
            std::string rest = (mech_start != std::string::npos)
                ? line.substr(mech_start + 1) : "";
            // rest = "PLAIN" or "PLAIN <b64>"
            size_t sp2 = rest.find(' ');
            std::string mech    = (sp2 != std::string::npos) ? rest.substr(0, sp2) : rest;
            std::string initial = (sp2 != std::string::npos) ? rest.substr(sp2 + 1) : "";
            for (char& c : mech) c = (char)std::toupper((unsigned char)c);
            if (mech != "PLAIN") {
                return error_reply(fd, sess, "504 5.7.4 AUTH mechanism not supported\r\n");
            }
            // The check queries a database and derives a password hash: off the event loop. On the loop it
            // held up every other connection for as long as it took. No further line of this session is
            // processed until the reply is out.
            // A failed password makes later attempts from the same address wait (look/login_delay.h). Without an
            // initial response no password was sent: refused as before, and not counted.
            // What waits holds no reference to the session: a client that hangs up while its attempt is delayed
            // leaves only this small entry behind, not its buffers and password line.
            sess->auth_initial = initial;
            auto check = [this, fd, waiting = std::weak_ptr<SmtpSession>(sess)] {
                const auto sess = waiting.lock();
                if (!sess || sess->closed) return;
                const std::string initial = std::move(sess->auth_initial);
                const bool ok = smtp_validate_auth(initial);
                if (!ok && !initial.empty()) login_delay.failed(sess->client_key);
                loop->post([this, fd, sess, ok] {
                    if (sess->closed) return;
                    if (ok) {
                        sess->auth_ok    = true;
                        sess->msg.authenticated = true;
                        send_reply(fd, sess, "235 2.7.0 Authentication successful\r\n");
                    } else {
                        error_reply(fd, sess, "535 5.7.8 Authentication credentials invalid\r\n");
                    }
                });
            };
            const int wait = initial.empty() ? 0 : login_delay.seconds(sess->client_key);
            if (wait == 0) auths.enqueue_raw(check);
            else delays.after(wait, [this, check] { auths.enqueue_raw(check); });
            return false;
        }
        if (verb == "MAIL") {
            // :587 submission requires TLS before MAIL FROM (RFC 8314)
            if (sess->submission && !sess->tls_active && ssl_ctx) {
                return error_reply(fd, sess, "530 5.7.0 Must issue a STARTTLS command first\r\n");
            }
            // SIZE (RFC 1870): reject a declaration exceeding the advertised ceiling without reading the body.
            {
                std::string up = line;
                for (char& c : up) c = (char)std::toupper((unsigned char)c);
                size_t p = up.find(" SIZE=");
                if (p != std::string::npos) {
                    unsigned long long declared = std::strtoull(up.c_str() + p + 6, nullptr, 10);
                    if (declared > (unsigned long long)smtp_max_msg())
                        return error_reply(fd, sess, "552 5.3.4 Message size exceeds the fixed maximum message size\r\n");
                }
            }
            // :587 requires AUTH before MAIL FROM
            if (sess->submission && !sess->auth_ok) {
                return error_reply(fd, sess, "530 5.7.0 Authentication required\r\n");
            }
            std::string addr;
            // Reject if the syntax is invalid. EMPTY but valid = null sender (`<>`),
            // must be accepted for bounce/DSN per RFC 5321 §4.5.5.
            if (!smtp_extract_addr(line, addr)) {
                return error_reply(fd, sess, "501 5.1.7 Bad sender address\r\n");
            }
            sess->msg.mail_from = addr;
            sess->msg.remote_ip = sess->msg.remote_ip; // already set on accept
            sess->state = SmtpState::MAIL_FROM;
            send_reply(fd, sess, "250 2.1.0 OK\r\n");
            return false;
        }
        if (verb == "EHLO" || verb == "HELO") {
            return handle_ehlo(fd, sess, verb, line);
        }
        return error_reply(fd, sess, "503 5.5.1 Need MAIL command\r\n");
    }

    // STARTTLS (RFC 3207): "220 Ready" goes out in plaintext; after it is written the session switches to TLS.
    void start_tls(int fd, std::shared_ptr<SmtpSession> sess) {
        send_reply(fd, sess, "220 2.0.0 Ready to start TLS\r\n", [this, fd, sess] {
            if (sess->closed) return;
            // SECURITY (RFC 3207 §4): plaintext left in the buffer after STARTTLS, BEFORE the handshake,
            // is DISCARDED. Otherwise an attacker sends `STARTTLS\r\nMAIL FROM:<x>\r\n` in a single plaintext
            // chunk and gets those lines processed as if they had arrived inside TLS (STARTTLS
            // command injection — CVE-2011-0411 class). Plaintext arriving later also
            // breaks the handshake and the connection closes.
            sess->buf.clear();
            sess->reset_envelope();
            // pump() set waiting=true before the STARTTLS line; normally resume() clears it, here
            // a special continuation is used so we clear it (otherwise every line arriving in TLS would wait).
            sess->waiting = false;
            // RFC 3207 §4.2: pre-TLS knowledge is forgotten — the client must send EHLO again.
            sess->state       = SmtpState::EHLO;
            sess->ehlo_domain.clear();
            sess->auth_ok     = false;
            sess->msg.authenticated = false;
            SSL* ssl = SSL_new(ssl_ctx);
            BIO* rb  = BIO_new(BIO_s_mem());
            BIO* wb  = BIO_new(BIO_s_mem());
            if (!ssl || !rb || !wb) {
                if (ssl) SSL_free(ssl);
                if (rb) BIO_free(rb);
                if (wb) BIO_free(wb);
                close_session(fd);
                return;
            }
            SSL_set_bio(ssl, rb, wb);   // the BIOs now belong to SSL (SSL_free releases them)
            SSL_set_accept_state(ssl);
            sess->ssl = ssl;
            read_more(fd, sess);
        });
    }

    // Raw bytes the loop reads after TLS has started arrive here.
    void on_raw_tls(int fd, std::shared_ptr<SmtpSession> sess, const char* data, size_t len) {
        // len==0 = the loop's "connection ended" signal (FIN / error / idle-timeout): so the upper layer
        // cleanup (ip_release, sessions.erase, conn_count--) runs on every path.
        if (len == 0) { close_session(fd); return; }
        BIO_write(SSL_get_rbio(sess->ssl), data, (int)len);
        bool fatal = false;
        if (!sess->tls_active) {
            int r = SSL_do_handshake(sess->ssl);
            if (r == 1) {
                sess->tls_active = true;
                sess->msg.tls    = true;
            } else if (SSL_get_error(sess->ssl, r) != SSL_ERROR_WANT_READ) {
                unsigned long e = ERR_get_error();
                char buf[256]; ERR_error_string_n(e, buf, sizeof(buf));
                Logger::instance().log(LogLevel::LOG_WARN, "smtp",
                    std::string("STARTTLS handshake failed: ") + buf);
                fatal = true;
            }
        }
        std::string plain;
        if (sess->tls_active && !fatal) {
            char b[16384];
            for (;;) {
                int n = SSL_read(sess->ssl, b, (int)sizeof(b));
                if (n > 0) { plain.append(b, (size_t)n); continue; }
                int e = SSL_get_error(sess->ssl, n);
                if (e != SSL_ERROR_WANT_READ) fatal = true;   // close_notify or error
                break;
            }
        }
        // Handshake messages, alerts, session tickets: all in a single write (see smtp_tls_drain).
        std::string out = smtp_tls_drain(sess->ssl);
        auto next = [this, fd, sess, plain = std::move(plain), fatal]() {
            if (sess->closed) return;
            if (fatal && plain.empty()) { close_session(fd); return; }
            if (plain.empty()) read_more(fd, sess);
            else on_data(fd, sess, plain.data(), plain.size());   // lines take the same path as plaintext
        };
        if (out.empty()) { next(); return; }
        // The loop keeps reading the socket until it is empty and hands every piece to this callback. A client
        // that sends its Finished and its first command in one go (the second piece is already waiting when the
        // handshake output is queued) would get that command processed BEFORE this write is out: the steps of a
        // session must run one after the other (this step's plain text first, then the next piece's).
        // History: async_write used to keep ONE pending write per fd, and the reply to that command REPLACED this
        // output: with TLS 1.3 the two session tickets never left, the client's first record was the reply and its
        // decryption failed ("bad record mac", the session dropped; 3-7% of the sessions on a loaded machine,
        // none on an idle one, none with TLS 1.2). The loop queues writes now, but the ORDER of the steps is
        // this callback's business: no more reads until this write is out.
        loop->pause_read(fd);
        loop->async_write(fd, std::move(out), [this, fd, sess, next](bool ok) {
            if (!ok) { close_session(fd); return; }
            // reading was paused above: re-arm it (the fd may be gone — a new connection can already have its number)
            if (!sess->closed) read_more(fd, sess);
            next();
        });
    }

    // RCPT TO: rcpt limit, local domain, defined user. Returns false (a reply or a lookup is in flight).
    bool handle_rcpt(int fd, std::shared_ptr<SmtpSession> sess,
                     const std::string& line) {
        std::string addr;
        smtp_extract_addr(line, addr);   // malformed syntax → addr empty → 501
        if (addr.empty())
            return error_reply(fd, sess, "501 5.1.3 Bad recipient address\r\n");
        if ((int)sess->msg.rcpt_to.size() >= smtp_max_rcpt())
            return error_reply(fd, sess, "452 4.5.3 Too many recipients\r\n");
        // This server only receives: it has no outgoing delivery, so it takes mail for its own domains only -
        // from everyone, logged in or not. Accepting an outside address would answer "250" for a message that
        // is written to disk and never sent. Outgoing mail goes through mail:: with a provider.
        size_t at = addr.rfind('@');
        std::string domain = (at != std::string::npos) ? addr.substr(at + 1) : "";
        if (!is_local_domain(domain))
            return error_reply(fd, sess, "550 5.7.1 Relay access denied: this server only receives mail for "
                "LOOK_SMTP_LOCAL_DOMAINS, it does not send\r\n");
        // The lookup may query a database: off the event loop, on its own threads (a slow database must not
        // hold up delivery). The session processes no further line until the reply is out.
        lookups.enqueue_raw([this, fd, sess, addr] {
            if (sess->closed) return;
            std::string name;
            const SmtpRcpt found = smtp_find_recipient(addr, name);
            const bool full = found == SmtpRcpt::FOUND && quota.full(name);
            loop->post([this, fd, sess, found, name, full] {
                if (sess->closed) return;
                if (full) {
                    error_reply(fd, sess, "552 5.2.2 Mailbox full\r\n");
                } else if (found == SmtpRcpt::FOUND) {
                    sess->msg.rcpt_to.push_back(name);
                    sess->state = SmtpState::RCPT_TO;
                    send_reply(fd, sess, "250 2.1.5 OK\r\n");
                } else if (found == SmtpRcpt::UNKNOWN) {
                    error_reply(fd, sess, "550 5.1.1 No such user here\r\n");
                } else {
                    error_reply(fd, sess, "451 4.3.0 Recipient cannot be checked now, try again later\r\n");
                }
            });
        });
        return false;
    }

    bool handle_mail_from_state(int fd, std::shared_ptr<SmtpSession> sess,
                                const std::string& verb, const std::string& line) {
        if (verb != "RCPT") {
            return error_reply(fd, sess, "503 5.5.1 Need RCPT TO\r\n");
        }
        return handle_rcpt(fd, sess, line);
    }

    bool handle_rcpt_to_state(int fd, std::shared_ptr<SmtpSession> sess,
                               const std::string& verb, const std::string& line) {
        if (verb == "RCPT") return handle_rcpt(fd, sess, line);
        if (verb == "DATA") {
            sess->state = SmtpState::DATA_INIT;
            send_reply(fd, sess, "354 Start mail input; end with <CRLF>.<CRLF>\r\n",
                [this, fd, sess]() {
                    sess->state = SmtpState::DATA_BODY;
                    resume(fd, sess);
                });
            return false;
        }
        return error_reply(fd, sess, "503 5.5.1 Need DATA or more RCPT\r\n");
    }

    bool handle_data_init(int /*fd*/, std::shared_ptr<SmtpSession> /*sess*/,
                          const std::string& /*verb*/, const std::string& /*line*/) {
        // Should not reach here — DATA_INIT transitions to DATA_BODY via callback
        return true;
    }

    bool handle_data_body(int fd, std::shared_ptr<SmtpSession> sess,
                          const std::string& line) {
        // RFC 5321 §4.5.2 — lone "." terminates message
        if (line == ".") {
            if (sess->msg.data.size() > smtp_max_msg()) {
                send_reply(fd, sess, "552 5.3.4 Message too large\r\n",
                    [this, fd, sess]() {
                        sess->reset_envelope();
                        resume(fd, sess);
                    });
                return false;
            }
            // Hand off to worker thread
            WorkItem item;
            item.msg     = sess->msg;
            item.fd      = fd;
            item.handler = handler;
            item.loop    = loop.get();
            item.session = sess;
            item.quota   = &quota;
            item.resume  = [this, fd, sess]() { resume(fd, sess); };
            pool.enqueue(std::move(item));
            return false;
        }
        // RFC 5321 §4.5.2 dot-unstuffing: leading "." removed
        if (!line.empty() && line[0] == '.') {
            sess->msg.data += line.substr(1) + "\r\n";
        } else {
            sess->msg.data += line + "\r\n";
        }
        if (sess->msg.data.size() > smtp_max_msg()) {
            send_reply(fd, sess, "552 5.3.4 Message too large\r\n",
                [this, fd, sess]() {
                    sess->reset_envelope();
                    resume(fd, sess);
                });
            return false;
        }
        return true; // continue accumulating
    }

    bool error_reply(int fd, std::shared_ptr<SmtpSession> sess,
                     const std::string& reply) {
        sess->error_count++;
        if (sess->error_count >= smtp_max_errors()) {
            send_reply(fd, sess, "421 4.7.0 Too many errors\r\n",
                [this, fd]{ close_session(fd); });
            return false;
        }
        send_reply(fd, sess, reply);
        return false;
    }
};

// DKIM signing was removed together with the idea that this server sends mail: it only receives. A setup that
// still has the old settings is told, not silently ignored.
static void smtp_warn_removed_dkim_settings() {
    std::string found;
    for (const char* name : {"LOOK_SMTP_DKIM_DOMAIN", "LOOK_SMTP_DKIM_SELECTOR", "LOOK_SMTP_DKIM_KEY_FILE"}) {
        const char* e = std::getenv(name);
        if (e && *e) found += (found.empty() ? "" : ", ") + std::string(name);
    }
    if (!found.empty())
        Logger::instance().log(LogLevel::LOG_WARN, "smtp",
            found + " set but ignored: DKIM signing was removed. The built-in SMTP server only receives mail; "
            "send through mail:: with a provider, which signs for your domain.");
}

// ── SmtpServer public API ─────────────────────────────────────────────────────

SmtpServer::SmtpServer(int port_smtp, int port_sub, int port_smtps,
                       int workers, SmtpHandler handler)
    : impl_(std::make_unique<Impl>())
{
    impl_->loop    = EventLoop::create();
    impl_->handler = std::move(handler);
    impl_->ssl_ctx = make_smtp_ssl_ctx(); // null if LOOK_SMTP_CERT/KEY not set
    smtp_warn_removed_dkim_settings();
    if (port_sub > 0 && !impl_->ssl_ctx) {
        Logger::instance().log(LogLevel::LOG_WARN, "smtp",
            "The submission port has no encryption: AUTH is offered and accepted only for connections "
            "from this machine (127.0.0.1 / ::1). A client on another host, or in another container, "
            "is refused — run it in the same container, or put a relay with TLS in front.");
    }
    if (impl_->ssl_ctx) {
        Logger::instance().log(LogLevel::LOG_INFO, "smtp",
            "STARTTLS is offered (LOOK_SMTP_CERT). On the submission port, AUTH and MAIL need TLS first.");
    }
    smtp_warn_nobody_can_receive();
    impl_->pool.start(workers);
    impl_->lookups.start(2);
    impl_->auths.start(2);
    impl_->delays.start();

    auto bind_port = [&](int port, bool submission) {
        if (port <= 0) return;
        int fd = Impl::make_server_fd(port);
        if (fd < 0) {
            Logger::instance().log(LogLevel::LOG_ERROR, "smtp",
                "cannot bind port " + std::to_string(port));
            return;
        }
        bool sub = submission;
        impl_->loop->listen(fd, [this, sub](int client_fd) {
            impl_->on_accept(client_fd, sub);
        });
        impl_->bound_ports++;   // actually listening — listening() reports this
        Logger::instance().log(LogLevel::LOG_INFO, "smtp",
            "listening on :" + std::to_string(port));
    };

    bind_port(port_smtp,  false); // :25  MTA-to-MTA
    bind_port(port_sub,   true);  // :587 authenticated submission
    // :465 implicit TLS — placeholder, wired when TLS layer is added
    (void)port_smtps;
}

SmtpServer::~SmtpServer() {
    impl_->delays.shutdown();
    impl_->auths.shutdown();
    impl_->lookups.shutdown();
    impl_->pool.shutdown();
    if (impl_->ssl_ctx) { SSL_CTX_free(impl_->ssl_ctx); impl_->ssl_ctx = nullptr; }
}

bool SmtpServer::listening() const { return impl_->bound_ports > 0; }
void SmtpServer::run()  { impl_->loop->run();  }
void SmtpServer::stop() { impl_->loop->stop(); }

// ── Maildir delivery ──────────────────────────────────────────────────────────
// Maildir format: base_dir/<mailbox>/{new,cur,tmp}/
// Each message = tmp/<unique> → rename to new/<unique> (atomic)

std::string deliver_maildir(const std::string& base_dir,
                            const std::string& mailbox,
                            const SmtpMessage& msg) {
    // SECURITY: mailbox is added to base_dir as a path component and this function
    // can also be called from userland (mail::deliver_maildir). If not validated,
    // "../../etc/..." or an absolute path → Maildir + message written OUTSIDE the target directory
    // (arbitrary file write). Do not trust the caller; enforce here (the same discipline as
    // mail_user_auth's user validation).
    if (mailbox.empty() || mailbox.find("..") != std::string::npos)
        throw std::runtime_error("deliver_maildir: invalid mailbox (traversal)");
    for (unsigned char c : mailbox)
        if (c == '/' || c == '\\' || c == '\0' || c < 0x20)
            throw std::runtime_error("deliver_maildir: invalid mailbox (forbidden character)");
    fs::path mbox = fs::path(base_dir) / mailbox;
    fs::create_directories(mbox / "new");
    fs::create_directories(mbox / "cur");
    fs::create_directories(mbox / "tmp");

    // Unique filename: timestamp.pid.random:2, (Maildir standard)
    auto now = std::chrono::system_clock::now();
    long long ts = std::chrono::duration_cast<std::chrono::seconds>(
                       now.time_since_epoch()).count();

    std::random_device rd;
    std::mt19937_64 rng(rd());
    std::uniform_int_distribution<uint64_t> dist;
    std::ostringstream oss;
    oss << ts << "." << std::hex << dist(rng);
    std::string unique = oss.str();

    fs::path tmp_path = mbox / "tmp" / unique;
    fs::path new_path = mbox / "new" / unique;

    {
#if defined(__linux__) || defined(__APPLE__)
        // Use POSIX open/write/fdatasync for crash safety (RFC-correct Maildir)
        int fd_out = ::open(tmp_path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd_out < 0)
            throw std::runtime_error("maildir: cannot create " + tmp_path.string());

        auto write_str = [&](const std::string& s) {
            const char* p = s.data();
            size_t rem = s.size();
            while (rem > 0) {
                ssize_t n = ::write(fd_out, p, rem);
                if (n <= 0) { ::close(fd_out); throw std::runtime_error("maildir: write error"); }
                p += n; rem -= (size_t)n;
            }
        };
        write_str("Return-Path: <" + msg.mail_from + ">\r\n");
        write_str("Received: from " + msg.remote_ip + "\r\n");
        write_str(msg.data);

        if (::fdatasync(fd_out) != 0) {
            ::close(fd_out);
            throw std::runtime_error("maildir: fdatasync failed");
        }
        ::close(fd_out);
#else
        // Windows: no fdatasync, use FlushFileBuffers via ofstream workaround
        std::ofstream f(tmp_path, std::ios::binary);
        if (!f) throw std::runtime_error("maildir: cannot write to " + tmp_path.string());
        f << "Return-Path: <" << msg.mail_from << ">\r\n";
        f << "Received: from " << msg.remote_ip << "\r\n";
        f << msg.data;
        f.flush();
        f.close();
#endif
    }

    fs::rename(tmp_path, new_path); // atomic on POSIX
#if !defined(_WIN32)
    // The file's content was synced to disk above; its NAME (the rename) is a directory entry and, if not
    // synced separately, can be lost in a power failure right after the "250 accepted".
    {
        int dfd = ::open(new_path.parent_path().c_str(), O_RDONLY | O_DIRECTORY);
        if (dfd >= 0) { ::fsync(dfd); ::close(dfd); }
    }
#endif
    return new_path.filename().string();
}

} // namespace look
