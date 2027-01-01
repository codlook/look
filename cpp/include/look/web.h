#pragma once

#include "look/url_path.h"
#include <string>
#include <map>
#include <set>
#include <vector>
#include <cstdio>
#include <memory>

namespace look {

// ── SVG Sanitizer ─────────────────────────────────────────────────────────────
// Single source of truth — used by both production (file::store allow_svg:true)
// and the test runner (html::sanitize_svg).
//
// To add a safe element: add its lower-case name to SVG_SAFE_ELEMENTS and
// recompile. Both production and test binaries pick up the change.

inline const std::set<std::string> SVG_SAFE_ELEMENTS = {
    "svg", "g", "path", "circle", "rect", "ellipse",
    "line", "polyline", "polygon",
    "text", "tspan",
    "defs", "symbol", "title", "desc",
    "lineargradient", "radialgradient", "stop",
    "clippath", "mask", "pattern",
    "use"
    // Excluded: script, foreignobject, animate, set, image, feimage,
    //           iframe, embed, object, style
};

// Sanitize raw SVG markup. Never throws on malformed input.
std::string svg_sanitize(const std::string& input);

// ── Uploaded File ─────────────────────────────────────────────────────────────

// Temp dosya RAII bekçisi — son referans (shared_ptr) yok olunca dosyayı siler.
// UploadedFile kopyalanabilir kalır (WebContext kopyalanıyor); shared refcount
// sayesinde dosya yalnız TÜM kopyalar gidince silinir (erken silme yok).
struct TempFileGuard {
    std::string path;
    ~TempFileGuard() { if (!path.empty()) std::remove(path.c_str()); }
};

struct UploadedFile {
    std::string field_name;     // form field adı
    std::string orig_name;      // istemcinin gönderdiği dosya adı (basename, sanitize — GÜVENİLMEZ, kullanımda escape)
    std::string temp_path;      // temp dosya yolu
    std::string mime;           // doğrulanmış MIME (magic byte'dan)
    std::string sha256;         // dosya içeriğinin SHA-256 hex hash'i
    size_t      size = 0;       // byte
    bool        valid = false;  // parse başarılı mı
    // WebContext yıkılınca uygulama file::store() ile TÜKETMEDİĞİ temp dosya silinir
    // (aksi halde disk/inode tükenmesi). file::store dosyayı taşımışsa std::remove
    // no-op olur → zararsız. Parser her yeni temp dosya için bunu set eder.
    std::shared_ptr<TempFileGuard> temp_cleanup;
};

// ── Web Context ───────────────────────────────────────────────────────────────
// CGI isteğinin tüm bilgilerini tutar. Interpreter tarafından paylaşılır.

struct WebContext {
    // Request
    std::string method;
    std::string path;
    std::string query_string;
    std::string body;
    // Set when the request body cannot be accepted: fewer bytes than Content-Length promised, a
    // Content-Length that is not a number, or one over the limit. cgi_main refuses the request with
    // this status BEFORE dispatch. 0 means there is nothing wrong.
    int         body_refuse_status = 0;
    std::string body_refuse_reason;
    std::string remote_addr;
    std::string content_type;
    // True only when the client connection is actually HTTPS — set from an HTTPS FCGI param, or
    // X-Forwarded-Proto=https from a TRUSTED proxy (LOOK_TRUSTED_PROXY). The session cookie's
    // Secure flag is gated on this: Secure only helps under TLS, so setting it over plain HTTP
    // just stops the cookie from being sent (which silently breaks local http:// dev).
    bool is_https = false;
    std::map<std::string, std::string> get_params;
    std::map<std::string, std::string> post_params;
    std::map<std::string, std::string> cookies_in;
    std::map<std::string, std::string> headers_in;   // request headers, lowercase keys
    std::map<std::string, UploadedFile> uploaded_files;  // multipart dosyaları

    // Response
    int status_code = 200;
    std::string status_text = "OK";
    std::map<std::string, std::string> headers_out;
    std::vector<std::string> set_cookies_out;  // Set-Cookie: std::map tek anahtarı
                                               // ezerdi; her çerez ayrı satır olur.
    std::string response_body;   // response::json/text/html tarafından set edilir
    bool headers_sent = false;

    // Routing
    bool route_matched = false;
    bool not_found_handler_registered = false;
    std::map<std::string, std::string> route_params;

    // The ONLY way a raw CGI path becomes request::path(): before_route must see the same
    // canonical form the router matches on, or a //path or trailing-slash variant bypasses it
    // (look/url_path.h).
    void set_request_path(const std::string& raw) { path = canonicalize_url_path(raw); }

    // Initialize from CGI environment
    void init_from_cgi();

    // Multipart parser — init_from_cgi tarafından çağrılır
    void parse_multipart(const std::string& boundary);

    // POST gövdesini content_type'a göre ayrıştır: urlencoded → post_params,
    // multipart/form-data → parse_multipart (dosyalar + alanlar).
    // TEK KAYNAK: üç giriş noktası da (FastCGI, --mode http, CGI) bunu çağırır.
    // Eskiden aynı 6 satır fcgi_main ve web.cpp'de KOPYALANMIŞTI, http_main'de ise
    // yalnızca urlencoded dalı vardı → `request::file` FastCGI'de çalışıp
    // `--mode http`'de çalışmıyordu (mod-özgü boşluk, S12).
    void parse_post_body();

    // Helpers
    // plus_is_space: query strings encode space as '+', but in a PATH segment '+' is literal.
    static std::string url_decode(const std::string& s, bool plus_is_space = true);
    static std::map<std::string, std::string> parse_query(const std::string& qs);
    static std::map<std::string, std::string> parse_cookies(const std::string& raw);

    // Header output
    std::string build_headers() const;
    void set_status(int code);
};

// Route matched — used as flow control exception
class RouteMatchedException : public std::exception {
    const char* what() const noexcept override { return "route_matched"; }
};

// stop() — before_route middleware'den route execution'ı iptal eder
class RouteStopException : public std::exception {
    const char* what() const noexcept override { return "route_stop"; }
};

// ── Connection pool — thread-safe, per-request borrow/return ──────────────────
// Bağlantı ilk db:: çağrısında tembel alınır; istek/geri çağrı sonunda hepsi iade edilir.
void release_thread_connections();   // return all conns borrowed by this request to pools
void set_db_pool_size(int n);        // set pool size before any db::connect call
void clear_db_pools();               // close all pools — called before hot reload

// Kullanılabilir CPU sayısı — cgroup CPU limitini (container/Docker/systemd CPUQuota,
// kısıtlı cloud vCPU) dikkate alır. std::thread::hardware_concurrency() FİZİKSEL
// çekirdeği döndürür; kısıtlı ortamda worker/pool default'u aşırı thread açıp boşa
// RAM harcardı. Worker ve DB-pool default'ları bunu kullanır → ortama otomatik uyum.
int available_cpus();
// CFS CPU quota (cgroup) rounded to whole cores, or -1 if no quota is set.
// For the startup warning: workers > quota → CFS throttling spikes tail latency.
int cfs_quota_cpus();

} // namespace look
