// Canonical request path — a SINGLE definition shared by every place a raw path becomes
// request::path(): the HTTP/1.1 request-line parser (http_parse.h) and FastCGI's REQUEST_URI
// (fcgi_main.cpp). Collapses repeated '/' and drops one trailing '/' (except for the root "/").
//
// WHY: VM::route_match() (vm.cpp) splits a path on '/' and drops EMPTY segments, so the router
// already treats "//admin/users", "/admin/users" and "/admin/users/" as the SAME route — a
// registered route("GET", "/admin/users", ...) fires for all three. But request::path() used to
// hand back the path AS RECEIVED, uncanonicalized. A before_route() guard written the documented
// way — string::starts_with(request::path(), "/admin") or request::path() == "/export" — saw
// "//admin/users" (does not start with "/admin") or "/export/" (not equal to "/export") and let
// the request through, while the route itself still matched underneath (adversarial round 1,
// finding web-F2). Canonicalizing req.path/web.path ONCE, here, makes the router and
// request::path() agree, closing the whole class instead of special-casing one guard style.
//
// Scope, deliberately narrow: only literal '/' characters are touched. A path is canonicalized
// BEFORE percent-decoding (route_match splits on the raw string the same way), so "%2F%2Fadmin"
// is NOT touched — that is a decode-ordering question for upstream proxies/front-ends, not this
// bug. The query string is never passed in here (callers split it off first) and is therefore
// never touched either.
#pragma once
#include <string>

namespace look {

inline std::string canonicalize_url_path(const std::string& path) {
    if (path == "*") return path;   // OPTIONS asterisk-form (RFC 9112 §3.2.4) — not a real path, leave as-is
    std::string out;
    out.reserve(path.size());
    for (char c : path) {
        if (c == '/' && !out.empty() && out.back() == '/') continue;  // collapse a run of slashes
        out.push_back(c);
    }
    if (out.empty() || out[0] != '/') out.insert(out.begin(), '/');   // always rooted
    if (out.size() > 1 && out.back() == '/') out.pop_back();          // one trailing slash, not the root
    return out;
}

} // namespace look
