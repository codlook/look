// Canonical request path — a SINGLE definition shared by every place a raw path becomes
// request::path(): the HTTP/1.1 request-line parser (http_parse.h) and FastCGI's REQUEST_URI
// (fcgi_main.cpp). Normalizes percent-encoding -- the RFC 3986 "unreserved" subset and valid
// UTF-8, to a fixed point -- then collapses repeated '/' and drops one trailing '/' (except for
// the root "/").
//
// WHY one definition: a path has more than one consumer -- VM::route_match() (vm.cpp), literal
// route segments, CSRF-exemption matching (csrf_exempt_match, http_main.cpp), the server log,
// WS/SSE upgrade routing -- and request::path() hands the same path to application code on top of
// that. Two of those consumers already normalize on their own: the router splits on '/' and drops
// empty segments, so "//a/b", "/a/b" and "/a/b/" are one route to it, and a {param} segment is
// percent-decoded (WebContext::url_decode) before the handler sees it. request::path() used to be
// the path AS RECEIVED, so application code comparing it against a literal prefix or an exact
// string could reach a different conclusion about a request than the router did. Canonicalizing
// once, here, makes every consumer read the same form, which settles the whole class rather than
// one comparison style at a time.
//
// Decode scope is deliberately narrow — RFC 3986 "unreserved" (A-Z a-z 0-9 - . _ ~) plus a
// percent-encoded byte sequence that is valid, non-overlong UTF-8 and not a control character, a
// line/paragraph separator (U+2028/U+2029) or a bidi override/isolate (U+202A-U+202E,
// U+2066-U+2069). Anything else is left exactly as received: %2F, %00, %25, %0D, %0A, %3C, an
// invalid or truncated sequence, a UTF-8 surrogate, an overlong encoding, a code point above
// U+10FFFF. Decoding those too would let request::path() (and anything that reflects it, such as
// a log line) carry a literal '/', NUL, CR/LF or '<', which changes what the string means to the
// consumers above. A {param} value's own, separate decode step (vm.cpp's match_route_pattern,
// interpreter.cpp's dispatch_routes) still fully decodes on top of this — it runs on text this
// function already left alone (every %XX this function decodes stops being a literal "%XX" at all,
// so there is nothing left here for that second pass to re-decode).
//
// Decoding runs to a fixed point rather than for a single pass, so the result holds no escape this
// function would still decode: see url_path_decode_unreserved() for why one pass is not idempotent
// and why the loop is cheap.
//
// Write guard prefixes in ASCII. Unicode has more than one byte sequence for what looks like the
// same text (normalization forms), and this function decodes percent-encoding, not Unicode
// normalization, so a non-ASCII prefix such as "/ürün" is not a reliable thing to compare
// against.
#pragma once
#include <cstdint>
#include <string>

namespace look {

namespace detail {

inline bool url_path_is_unreserved(unsigned char b) {
    return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') ||
           b == '-' || b == '.' || b == '_' || b == '~';
}

inline int url_path_hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    unsigned char lc = static_cast<unsigned char>(c) | 0x20;
    if (lc >= 'a' && lc <= 'f') return lc - 'a' + 10;
    return -1;
}

// Decodes the %XX at s[i] into *out and returns true, iff i+2 is a valid index and both hex
// digits are valid. Does not check the resulting byte's value.
inline bool url_path_decode_pct(const std::string& s, size_t i, unsigned char& out) {
    if (i + 2 >= s.size() || s[i] != '%') return false;
    int h1 = url_path_hex_val(s[i + 1]);
    int h2 = url_path_hex_val(s[i + 2]);
    if (h1 < 0 || h2 < 0) return false;
    out = static_cast<unsigned char>(h1 * 16 + h2);
    return true;
}

inline bool url_path_is_excluded_code_point(uint32_t cp) {
    if (cp >= 0x80 && cp <= 0x9F) return true;      // C1 controls
    if (cp == 0x2028 || cp == 0x2029) return true;   // line / paragraph separator
    if (cp >= 0x202A && cp <= 0x202E) return true;    // bidi embedding / override
    if (cp >= 0x2066 && cp <= 0x2069) return true;    // bidi isolate
    return false;
}

// ONE decoding pass: decodes only RFC 3986 "unreserved" percent-encoded bytes, plus a
// percent-encoded byte sequence that forms valid, non-overlong, non-surrogate UTF-8 whose code
// point is not a control character, a line/paragraph separator or a bidi override/isolate.
// Everything else is left as received. Sets `changed` iff it decoded something, so the caller can
// stop without paying for another whole scan. Call url_path_decode_unreserved(), not this: a single
// pass is NOT idempotent (see there).
inline std::string url_path_decode_unreserved_pass(const std::string& path, bool& changed) {
    changed = false;
    std::string out;
    out.reserve(path.size());
    size_t i = 0;
    while (i < path.size()) {
        unsigned char b0;
        if (!url_path_decode_pct(path, i, b0)) { out.push_back(path[i]); ++i; continue; }
        if (url_path_is_unreserved(b0)) {
            out.push_back(static_cast<char>(b0));
            i += 3;
            changed = true;
            continue;
        }

        // Not a single-byte unreserved decode — see if it is the lead byte of a valid,
        // non-overlong multi-byte UTF-8 sequence (each byte still arriving as its own %XX).
        int len = 0;
        uint32_t cp = 0;
        unsigned char lo = 0x80, hi = 0xBF;   // valid range for the FIRST continuation byte
        if (b0 >= 0xC2 && b0 <= 0xDF) { len = 2; cp = b0 & 0x1Fu; }
        else if (b0 >= 0xE0 && b0 <= 0xEF) {
            len = 3; cp = b0 & 0x0Fu;
            if (b0 == 0xE0) lo = 0xA0;   // reject overlong 3-byte encodings
            if (b0 == 0xED) hi = 0x9F;   // reject UTF-16 surrogates U+D800-U+DFFF
        } else if (b0 >= 0xF0 && b0 <= 0xF4) {
            len = 4; cp = b0 & 0x07u;
            if (b0 == 0xF0) lo = 0x90;   // reject overlong 4-byte encodings
            if (b0 == 0xF4) hi = 0x8F;   // reject code points above U+10FFFF
        }
        if (len == 0) { out.push_back(path[i]); ++i; continue; }   // 0x80-0xC1 / 0xF5-0xFF: not a lead byte

        unsigned char cont[3];
        bool ok = true;
        for (int k = 0; k < len - 1 && ok; ++k) {
            unsigned char cb;
            if (!url_path_decode_pct(path, i + 3 * (k + 1), cb)) { ok = false; break; }
            unsigned char clo = (k == 0) ? lo : 0x80, chi = (k == 0) ? hi : 0xBF;
            if (cb < clo || cb > chi) { ok = false; break; }
            cont[k] = cb;
            cp = (cp << 6) | (cb & 0x3Fu);
        }
        if (!ok || url_path_is_excluded_code_point(cp)) { out.push_back(path[i]); ++i; continue; }

        out.push_back(static_cast<char>(b0));
        for (int k = 0; k < len - 1; ++k) out.push_back(static_cast<char>(cont[k]));
        i += 3 * static_cast<size_t>(len);
        changed = true;
    }
    return out;
}

// Decodes to a FIXED POINT: repeats the pass until nothing more decodes, so the result contains no
// percent-escape this function would still decode.
//
// WHY the loop: a single pass is not idempotent, so its output is not a canonical form. A '%' that
// is not followed by two hex digits is left as received, and the bytes after it may themselves
// decode into hex digits, so one pass can produce a "%XX" that another pass would decode. Two
// consumers that decode a different number of times would then read the same path differently --
// exactly the divergence this file exists to remove. Repeating until nothing changes removes it by
// construction, for any input, instead of for the shapes someone thought to enumerate.
//
// It terminates, and cheaply. A pass that changes anything strictly SHRINKS the string (3 bytes
// become 1, or 3n become n) and a '%' is never produced by decoding -- %25 decodes to 0x25, which
// is not unreserved, so it is left encoded. Each extra pass an input can force therefore needs its
// own surviving literal '%' plus two more encoded hex digits, which roughly doubles the input's
// length per level: the pass count is logarithmic in the path's length, not linear. A path with no
// escape at all -- nearly every real request -- costs exactly one pass, because the pass reports
// that it decoded nothing instead of the loop proving it with another scan.
//
// Double-encoding still decodes exactly once, because the fixed point is reached immediately for
// it: "%2561" -> "%25" is not unreserved and stays, so the result is "%2561" unchanged, and the
// {param} layer's own single decode yields "%61" as before.
inline std::string url_path_decode_unreserved(const std::string& path) {
    bool changed = false;
    std::string cur = url_path_decode_unreserved_pass(path, changed);
    while (changed) cur = url_path_decode_unreserved_pass(cur, changed);
    return cur;
}

} // namespace detail

inline std::string canonicalize_url_path(const std::string& path) {
    if (path == "*") return path;   // OPTIONS asterisk-form (RFC 9112 §3.2.4) — not a real path, leave as-is
    std::string decoded = detail::url_path_decode_unreserved(path);
    std::string out;
    out.reserve(decoded.size());
    for (char c : decoded) {
        if (c == '/' && !out.empty() && out.back() == '/') continue;  // collapse a run of slashes
        out.push_back(c);
    }
    if (out.empty() || out[0] != '/') out.insert(out.begin(), '/');   // always rooted
    if (out.size() > 1 && out.back() == '/') out.pop_back();          // one trailing slash, not the root
    return out;
}

} // namespace look
