#include "look/lexer.h"
#include "look/parser.h"
#include "look/interpreter.h"
#include "look/logger.h"
#include "look/web.h"
#include "look/runtime_init.h"   // runtime_init (CA probe + SQLite init, süreç başı — 3 giriş noktası ortak)
#include "look/session_files.h"  // yanıttan sonra oturum temizliği (kısa ömürlü süreç)
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <set>
#include <sstream>
#include <string>
#include <cstring>
#ifdef _WIN32
#  include <io.h>
#  include <fcntl.h>
#endif

namespace fs = std::filesystem;

// ── HTML escape ───────────────────────────────────────────────────────────────

static std::string html_escape(const std::string& s) {
    std::string out;
    for (char c : s) {
        switch (c) {
            case '&':  out += "&amp;";  break;
            case '<':  out += "&lt;";   break;
            case '>':  out += "&gt;";   break;
            case '"':  out += "&quot;"; break;
            default:   out += c;
        }
    }
    return out;
}

// ── Error response ────────────────────────────────────────────────────────────

static bool is_production() {
    const char* env = std::getenv("APP_ENV");
    const char* dbg = std::getenv("APP_DEBUG");
    bool debug = dbg && std::string(dbg) == "true";
    bool dev   = env && std::string(env) == "development";
    return !dev && !debug;
}

// development: detayli hata | production: temiz sayfa
static void send_error(int status, const std::string& title, const std::string& msg) {
    // Her zaman JSON — bu bir API runtime'i
    std::cout << "Status: " << status << " " << title << "\r\n"
              << "Content-Type: application/json; charset=utf-8\r\n"
              << "Access-Control-Allow-Origin: *\r\n\r\n";

    if (is_production()) {
        // Production: kullaniciya genel mesaj, detay sadece log'a gider
        // "error"/"code" = İngilizce anahtarlar; "hata"/"kod" 1.x boyunca yanında kalır.
        std::cout << "{\"ok\":false,\"error\":\"Server error. Please try again.\",\"code\":" << status
                  << ",\"hata\":\"Server error. Please try again.\","
                  << "\"kod\":" << status << "}\n";
    } else {
        // Development: hata detayi JSON icinde
        // msg icindeki ozel karakterleri escape et
        std::string safe;
        for (char c : msg) {
            if      (c == '"')  safe += "\\\"";
            else if (c == '\\') safe += "\\\\";
            else if (c == '\n') safe += "\\n";
            else if (c == '\r') safe += "\\r";
            else                safe += c;
        }
        std::cout << "{\"ok\":false,\"error\":\"" << safe << "\",\"code\":" << status
                  << ",\"hata\":\"" << safe << "\","
                  << "\"kod\":" << status << "}\n";
    }
}

// ── File helpers ──────────────────────────────────────────────────────────────

static std::string read_file(const fs::path& path) {
    std::ifstream f(path);
    if (!f) throw std::runtime_error("Cannot open: " + path.string());
    return std::string(std::istreambuf_iterator<char>(f), {});
}


// ── before_route detection ───────────────────────────────────────────────────

// True when the script, or any file it brings in with `use`, names before_route. Tokens are
// scanned (not the AST) so that nesting cannot hide a call. An unreadable or unlexable file
// counts as true: the two-pass path is the one that enforces the guards.
static bool uses_before_route(const fs::path& file, std::set<std::string>& seen) {
    std::error_code ec;
    if (!seen.insert(fs::weakly_canonical(file, ec).string()).second) return false;
    try {
        look::Lexer lexer(read_file(file));
        const auto tokens = lexer.scan_tokens();
        for (size_t i = 0; i < tokens.size(); ++i) {
            const auto& t = tokens[i];
            if (t.type == look::TokenType::IDENT && t.lexeme == "before_route") return true;
            if (t.type != look::TokenType::USE || i + 1 >= tokens.size()) continue;
            const auto& next = tokens[i + 1];
            fs::path module;
            if (next.type == look::TokenType::STRING && next.literal) {
                module = file.parent_path() / *next.literal;
            } else {
                const char* home = std::getenv("HOME");
#ifdef _WIN32
                home = std::getenv("USERPROFILE");
                if (!home) home = std::getenv("HOMEDRIVE");
#endif
                if (!home) continue;
                module = fs::path(home) / ".look" / "modules" / next.lexeme / (next.lexeme + ".lk");
                if (!fs::exists(module, ec)) continue;   // a built-in module
            }
            if (uses_before_route(module, seen)) return true;
        }
    } catch (const std::exception&) {
        return true;
    }
    return false;
}

// ── Resolve script path ───────────────────────────────────────────────────────

#include "look/path_guard.h"   // kanonik symlink/traversal kapisi (string kontrolu yetmez)

// Unlike lk-fcgi, lk-cgi has no network listener another process can connect to and impersonate
// the web server on: Apache execs a FRESH lk-cgi process per request with the environment IT sets
// (true CGI), so DOCUMENT_ROOT here is trustworthy the way a per-request FastCGI variable is not.
// When it is set, confine PATH_TRANSLATED/SCRIPT_FILENAME to it too (closing the same missing-
// containment pattern as fcgi_main.cpp's resolve_script, defense-in-depth); the process's working
// directory is NOT used as the root — Apache's Action directive execs the handler from its own
// cgi-bin, not from the site's doc root, so a cwd-based root would reject legitimate requests.
static std::string resolve_script(int argc, char* argv[]) {
    // Path traversal rejection — the resolved .lk derives from client-influenced CGI envs and
    // is executed by LOOK as CODE; ".." escaping the doc root would allow arbitrary
    // .lk execution (RCE). (Same guard as resolve_script in fcgi_main.cpp.)
    auto no_traversal = [](const std::string& s) {
        return s.find("../") == std::string::npos &&
               s.find("..\\") == std::string::npos &&
               !(s.size() >= 2 && s.substr(s.size() - 2) == "..");
    };
    const char* path_translated = std::getenv("PATH_TRANSLATED");
    const char* script_filename = std::getenv("SCRIPT_FILENAME");
    const char* path_info       = std::getenv("PATH_INFO");
    const char* document_root   = std::getenv("DOCUMENT_ROOT");

    // DOCUMENT_ROOT resolving to the filesystem root makes path_under_root(document_root, ...) a
    // no-op — every absolute path is "under" "/". A real web server would not set it that way,
    // but reject it rather than confine to nothing.
    bool doc_root_usable = document_root && *document_root && [&] {
        std::error_code ec;
        fs::path dr = fs::weakly_canonical(fs::absolute(fs::path(document_root), ec), ec);
        return !ec && dr != dr.root_path();
    }();

    auto ends_lk = [&](const char* s) -> bool {
        if (!s || !*s) return false;
        std::string str(s);
        if (!no_traversal(str)) return false;
        if (str.size() <= 3 || str.substr(str.size() - 3) != ".lk") return false;
        // CANONICAL GATE: PATH_TRANSLATED/SCRIPT_FILENAME is a real CGI invocation; DOCUMENT_ROOT
        // is not in RFC 3875's own meta-variable list, but Apache and nginx (fastcgi_params) set
        // it. Without a usable one, lk-cgi has no network listener another process could forge
        // this on — a fresh process per real CGI request, env set by the web server — so there is
        // no exploit here the way there was in lk-fcgi's TCP mode; trust the candidate rather than
        // break a CGI setup that never sent DOCUMENT_ROOT. When DOCUMENT_ROOT is usable, confine
        // to it (defense in depth).
        if (!doc_root_usable) return true;
        return look::path_under_root(document_root, str);
    };

    if (ends_lk(path_translated)) return path_translated;
    if (ends_lk(script_filename)) return script_filename;

    // Apache Action directive: PATH_INFO = /index.lk/menu/burger-cafe
    // Extract just the .lk script part: DOCUMENT_ROOT + /index.lk
    if (path_info && *path_info && document_root && *document_root && no_traversal(path_info)) {
        std::string pi(path_info);
        size_t lk_pos = pi.find(".lk");
        // CANONICAL GATE: the path is built by LOOK from DOCUMENT_ROOT+PATH_INFO; the string no_traversal
        // cannot see a symlink → weakly_canonical rejects a candidate that leaves the doc root (symlink/..).
        std::string cand = (lk_pos != std::string::npos)
            ? std::string(document_root) + pi.substr(0, lk_pos + 3)
            : std::string(document_root) + pi;
        if (look::path_under_root(document_root, cand)) return cand;
        return "";
    }

    if (argc >= 2) return argv[1];
    return "";
}

// ── main ──────────────────────────────────────────────────────────────────────

#ifndef LOOK_VERSION
#define LOOK_VERSION "1.0.0"   // fallback; normalde CMake compile-def sağlar (tek kaynak)
#endif
#ifndef LOOK_BUILD
#define LOOK_BUILD "src"
#endif
#ifdef _WIN32
#  define LOOK_CGI_PLATFORM "windows"
#elif defined(__linux__)
#  define LOOK_CGI_PLATFORM "linux"
#elif defined(__APPLE__)
#  define LOOK_CGI_PLATFORM "darwin"
#else
#  define LOOK_CGI_PLATFORM "unknown"
#endif
#if defined(__x86_64__) || defined(_M_X64)
#  define LOOK_CGI_ARCH "amd64"
#elif defined(__aarch64__)
#  define LOOK_CGI_ARCH "arm64"
#else
#  define LOOK_CGI_ARCH "x86"
#endif

int main(int argc, char* argv[]) {
    // lk-cgi --version (lk / lk-fcgi ile aynı biçim): yalnız CGI ortamı DIŞINDA. Eskiden yoktu —
    // hangi lk-cgi'nin kurulu olduğu görülemiyordu, derleme damgası ikiliye girmiyordu (yayın
    // tutarlılık denetimi onu bu yüzden doğrulayamıyordu). CGI'da web sunucusu "=" içermeyen bir
    // sorgu dizesini argüman olarak geçirebilir: "?--version" sürümü dışarı söylemesin.
    if (argc >= 2 && std::strcmp(argv[1], "--version") == 0 && !std::getenv("GATEWAY_INTERFACE")) {
        std::cout << "LOOK " LOOK_VERSION " (" << LOOK_BUILD << ", " << LOOK_CGI_PLATFORM << "/" << LOOK_CGI_ARCH << ")\n";
        return 0;
    }
#ifdef _WIN32
    // CGI çıktısı byte-exact olmalı: text-mode \n→\r\n dönüşümü CGI header/body
    // yapısını bozar (kodda zaten \r\n var → \r\r\n olur, body kaybolur).
    _setmode(_fileno(stdout), _O_BINARY);
#endif
    // Statik OpenSSL: gömülü CA yolu derleme dağıtımına (AlmaLinux) sabitlenir; başka
    // dağıtımda (Ubuntu) o yol yok → default_verify_paths CA bulamaz, GEÇERLİ sertifika
    // bile reddedilir. main.cpp/fcgi_main.cpp bunu startup'ta yapıyordu; cgi_main ATLIYORDU
    // → CGI modunda http:: + PostgreSQL TLS (verify VARSAYILAN) dağıtımlar arası kırıktı.
    // SSL_CERT_FILE'i process-global set eder; DB istemcilerinin default_verify_paths'i okur.
    look::runtime_init();  // tüm süreç-başı init (CA probe + SQLite bir-kez init) — 3 giriş noktası ortak
    // CGI'da süreç tek istek yaşar: süresi dolan oturum dosyalarının temizliği (zamanı geldiyse)
    // yanıt gönderildikten SONRA yapılır. Çıktı önce kapatılır: web sunucusu yanıtın bittiğini
    // çıktının kapanmasından anlar, ziyaretçi taramayı beklemez. Her dönüş yolunu kapsar.
    look::session_gc_short_lived(true);
    struct SessionGcAfterResponse {
        ~SessionGcAfterResponse() {
            std::cout.flush();
            std::fflush(stdout);
#ifndef _WIN32
            int nul = ::open("/dev/null", O_WRONLY);
            if (nul >= 0) { ::dup2(nul, 1); ::close(nul); }
#endif
            look::session_gc_run_pending();
        }
    } session_gc_after_response;
    std::string script_path = resolve_script(argc, argv);

    if (script_path.empty()) {
        send_error(400, "Bad Request", "No LOOK script specified.");
        return 1;
    }

    try {
        fs::path script(script_path);

        // ── .env path fix ─────────────────────────────────────────────────────
        // CGI'da working directory Apache'nin kendi klasoru olabilir.
        // .env dosyasini script'in bulundugu klasorde ara.
        fs::path script_dir = script.parent_path();
        if (!script_dir.empty()) {
            // Script dizinine git — env() ve log:: buradan calisacak
#ifdef _WIN32
            _wchdir(script_dir.wstring().c_str());
#else
            (void)chdir(script_dir.string().c_str());
#endif
        }

        // NOT: eski ".look_cache/*.lkc" marker cache'i KALDIRILDI — bytecode
        // serileştirmiyordu, execution'ı etkilemiyordu; sadece yanıltıcı
        // artifact üretiyordu (deploy'larda "stale cache" karmaşasının kaynağı).
        std::string source = read_file(script);

        // ── Web context ───────────────────────────────────────────────────────
        look::WebContext web;
        web.init_from_cgi();
        // The body could not be accepted (short, non-numeric or over-limit Content-Length): refuse
        // here, before the script is parsed or any route runs. Previously a short body was handed to
        // the application padded with NUL bytes and nothing could tell.
        if (web.body_refuse_status != 0) {
            look::Logger::instance().log(look::LogLevel::LOG_WARN, "CGI",
                web.method + " " + web.path + " refused: " + web.body_refuse_reason);
            send_error(web.body_refuse_status,
                       web.body_refuse_status == 413 ? "Payload Too Large" : "Bad Request",
                       web.body_refuse_reason);
            return 0;
        }

        // ── Parse ─────────────────────────────────────────────────────────────
        look::Lexer  lexer(source);
        auto         tokens  = lexer.scan_tokens();
        look::Parser parser(std::move(tokens));
        std::unique_ptr<look::Program> program;
        try {
            program = parser.parse();
        } catch (const look::LookParseError& e) {
            auto err = e;
            if (err.file.empty()) err.file = script_path;
            look::Logger::instance().log(look::LogLevel::LOG_ERROR, "CGI", err.format());
            send_error(500, "Parse Error", err.format());
            return 1;
        }

        // ── Execute ───────────────────────────────────────────────────────────
        std::ostringstream output;
        look::Interpreter interp(output);
        interp.set_web_context(&web);
        interp.set_file(script_path);

        // With before_route() the guards must all be known before any handler runs, wherever
        // they are declared: register first, then dispatch, as --mode http and FastCGI do.
        // Scripts without it keep running each route() as it is reached.
        std::set<std::string> scanned;
        const bool guarded = uses_before_route(script, scanned);
        interp.set_setup_mode(guarded);
        bool dispatched = false;

        try {
            interp.interpret(*program);
            if (guarded && interp.has_routes()) {
                interp.set_setup_mode(false);
                dispatched = true;
                interp.dispatch_routes();
            }
        } catch (const look::RouteStopException&) {
            // stop() in a handler: send the response built so far
        } catch (const look::RouteMatchedException&) {
            // Normal — route() flow control
        } catch (const look::ExitException&) {
            // exit() / die() — temiz cikis, response gonder
        } catch (const look::LookRuntimeError& e) {
            auto err = e;
            if (err.location.file.empty()) err.location.file = script_path;
            look::Logger::instance().log(look::LogLevel::LOG_ERROR, "CGI", err.format());
            send_error(500, "Runtime Error", err.format());
            return 1;
        }

        // ── 404 handler ───────────────────────────────────────────────────────
        // route() kullanilmis ama hicbiri eslesmediyse
        bool used_routing = (source.find("route(") != std::string::npos);
        if (!dispatched && used_routing && !web.route_matched) {
            web.set_status(404);
            // route("404", callback) tanimli mi?
            try {
                look::Value handler = interp.get_global("__404_handler__");
                if (handler.type() == look::Value::FUNCTION) {
                    interp.invoke(handler, {});
                }
            } catch (...) {
                // 404 handler tanimli degil — varsayilan mesaj
                output << "404 Not Found";
            }
        }

        // ── Response ──────────────────────────────────────────────────────────
        std::cout << web.build_headers();
        std::cout << output.str();          // print() / echo çıktısı
        std::cout << web.response_body;      // response::json/text/html/error gövdesi

    } catch (const std::exception& e) {
        // Production: log'a yaz, kullaniciya temiz sayfa
        look::Logger::instance().log(look::LogLevel::LOG_ERROR, "CGI",
            std::string("Uncaught exception: ") + e.what() +
            " | Script: " + script_path);

        send_error(500, "Internal Server Error", e.what());
        return 1;
    }

    return 0;
}
