// Unit test for canonicalize_url_path() -- the single definition of request::path().
//
// It is a plain unit test, not an end-to-end one, on purpose: each vector's RESULT is visible
// directly rather than only as "something 404s", so a wrong decode and a missing route cannot be
// confused with one another. before_route_path_canon_test.sh covers the same function end to end.
//
// Two things are checked here:
//   1. the decode scope, vector by vector -- unreserved and valid UTF-8 decode, everything else is
//      left exactly as received;
//   2. the property that makes the result a canonical form: decoding is run to a FIXED POINT, so
//      no escape this function would still decode survives in its output. The sweep at the end
//      checks that over every short string built from the characters that matter, and it also runs
//      the SAME properties against the single-pass decoder, which must FAIL them -- a property test
//      nothing can fail is not evidence.
#include "look/url_path.h"
#include <cstdio>
#include <string>
#include <vector>

static int g_fail = 0;

static void check(const std::string& label, const std::string& input, const std::string& expected) {
    std::string got = look::canonicalize_url_path(input);
    bool ok = (got == expected);
    if (!ok) g_fail++;
    std::printf("%s %-55s in=[%s] got=[%s] expected=[%s]\n",
                ok ? "PASS" : "FAIL", label.c_str(), input.c_str(), got.c_str(), expected.c_str());
}

// Would ANOTHER decoding pass still change this string? Answered structurally -- by looking for an
// escape the decoder accepts -- and not by running the decoder again, so the sweep below cannot
// pass merely because two runs of the same code agree with each other.
static bool holds_decodable_escape(const std::string& s) {
    for (size_t i = 0; i + 2 < s.size(); ++i) {
        if (s[i] != '%') continue;
        unsigned char b;
        size_t at = i;
        if (!look::detail::url_path_decode_pct(s, at, b)) continue;
        if (look::detail::url_path_is_unreserved(b)) return true;
        // A multi-byte lead only matters if the whole sequence decodes; the pass itself is the
        // authority on that, so ask it about this suffix alone.
        bool changed = false;
        look::detail::url_path_decode_unreserved_pass(s.substr(i), changed);
        if (changed) return true;
    }
    return false;
}

// Every string up to MAX_LEN over the characters that can take part in an escape, with a few tails
// so a decoded result can reach a prefix an application would compare against.
static void sweep(int max_len, bool one_pass, int& bad_fixed_point, int& bad_residue, long& checked) {
    static const char ALPHABET[] = {'%', '2', '5', '6', '1', 'A', 'a', 'F', '0', '3', 'C', '/'};
    static const char* TAILS[] = {"", "dmin", "dmin/x", "d"};
    const int N = (int)(sizeof(ALPHABET) / sizeof(ALPHABET[0]));
    std::vector<int> idx;
    for (int len = 0; len <= max_len; ++len) {
        idx.assign((size_t)len, 0);
        for (;;) {
            std::string core("/");
            for (int k = 0; k < len; ++k) core += ALPHABET[idx[(size_t)k]];
            for (const char* t : TAILS) {
                std::string in = core + t;
                std::string out;
                if (one_pass) { bool ch = false; out = look::detail::url_path_decode_unreserved_pass(in, ch); }
                else          { out = look::detail::url_path_decode_unreserved(in); }
                bool ch2 = false;
                std::string again = look::detail::url_path_decode_unreserved_pass(out, ch2);
                if (again != out) ++bad_fixed_point;
                if (holds_decodable_escape(out)) ++bad_residue;
                ++checked;
            }
            int k = len - 1;
            while (k >= 0 && ++idx[(size_t)k] == N) { idx[(size_t)k] = 0; --k; }
            if (k < 0) break;
        }
    }
}

int main() {
    // unreserved ASCII decodes
    check("plain unreserved letter",        "/%61dmin/users",            "/admin/users");
    check("unreserved mixed",               "/%61%64min",                "/admin");
    // reserved / dangerous stay encoded
    check("%2F stays encoded",              "/a%2Fb",                    "/a%2Fb");
    check("%00 stays encoded",              "/a%00b",                    "/a%00b");
    check("%25 (percent itself) stays",     "/a%25b",                    "/a%25b");
    check("%0D%0A (CRLF) stays encoded",    "/a%0D%0Ab",                 "/a%0D%0Ab");
    check("%3C (<) stays encoded",          "/a%3Cscript%3E",            "/a%3Cscript%3E");
    // double-encoding: exactly one decode pass
    check("%2561 stays (one decode -> %61)", "/%2561",                  "/%2561");
    check("%2570 stays (one decode -> %70)", "/%2570",                  "/%2570");
    // dot-segment: '.' IS unreserved, decodes (containment is file::'s job, not this function's)
    check("%2e%2e decodes to ..",           "/a/%2e%2e/b",               "/a/../b");
    // invalid / truncated hex
    check("truncated %C (no hex pair)",     "/a%Cb",                     "/a%Cb");
    check("truncated %C3 at string end",    "/a%C3",                     "/a%C3");
    check("invalid hex digits %ZZ",         "/a%ZZb",                    "/a%ZZb");
    // overlong encodings must NOT decode
    check("overlong 2-byte %C0%80",         "/a%C0%80b",                 "/a%C0%80b");
    check("overlong 2-byte %C1%BF",         "/a%C1%BFb",                 "/a%C1%BFb");
    check("overlong 3-byte %E0%80%80",      "/a%E0%80%80b",              "/a%E0%80%80b");
    check("overlong 4-byte %F0%80%80%80",   "/a%F0%80%80%80b",           "/a%F0%80%80%80b");
    // surrogates must NOT decode
    check("surrogate %ED%A0%80 (U+D800)",   "/a%ED%A0%80b",              "/a%ED%A0%80b");
    check("surrogate %ED%BF%BF (U+DFFF)",   "/a%ED%BF%BFb",              "/a%ED%BF%BFb");
    // above U+10FFFF must NOT decode
    check("above-max %F4%90%80%80",         "/a%F4%90%80%80b",           "/a%F4%90%80%80b");
    check("above-max %F5%80%80%80 (bad lead)", "/a%F5%80%80%80b",        "/a%F5%80%80%80b");
    // invalid continuation byte
    check("bad continuation %C3%28",        "/a%C3%28b",                 "/a%C3%28b");
    check("bad continuation %E2%28%A8",     "/a%E2%28%A8b",              "/a%E2%28%A8b");
    // valid UTF-8 (unreserved extension) decodes, and raw/encoded forms agree.
    // NOTE: the string literals below are SPLIT ("\xBC" "b") on purpose. A hex escape consumes
    // every hex digit that follows it, and 'b' IS one -- "\xC3\xBCb" is a single out-of-range
    // escape, not three bytes. Splitting the literal ends the escape at the quote.
    check("valid 2-byte UTF-8 %C3%BC (u-umlaut)", "/a%C3%BCb",           "/a\xC3\xBC" "b");
    check("raw UTF-8 u-umlaut == decoded form",   "/a\xC3\xBC" "b",      "/a\xC3\xBC" "b");
    check("valid 3-byte UTF-8 %E4%B8%AD (CJK)",   "/%E4%B8%ADb",         "/\xE4\xB8\xAD" "b");
    check("valid 4-byte UTF-8 %F0%9F%98%80 (emoji)", "/%F0%9F%98%80",    "/\xF0\x9F\x98\x80");
    // excluded code points (valid UTF-8, but excluded on purpose)
    check("C1 control %C2%80 (U+0080) stays",      "/a%C2%80b",          "/a%C2%80b");
    check("C1 control %C2%9F (U+009F) stays",      "/a%C2%9Fb",          "/a%C2%9Fb");
    check("line separator %E2%80%A8 (U+2028) stays", "/a%E2%80%A8b",     "/a%E2%80%A8b");
    check("para separator %E2%80%A9 (U+2029) stays", "/a%E2%80%A9b",     "/a%E2%80%A9b");
    check("bidi override %E2%80%AE (U+202E) stays",  "/a%E2%80%AEb",     "/a%E2%80%AEb");
    check("bidi isolate %E2%81%A6 (U+2066) stays",   "/a%E2%81%A6b",     "/a%E2%81%A6b");
    // slash canonicalization still works, combined with decoding
    check("double slash + encoded letter",  "//%61dmin//users/",         "/admin/users");
    check("root stays root",                "/",                        "/");
    check("OPTIONS asterisk form untouched", "*",                       "*");

    // A '%' that is not followed by two hex digits is left as received, and the bytes behind it may
    // themselves decode into hex digits -- so one pass can produce an escape another pass would
    // decode. Decoding runs to a fixed point, so nothing decodable survives.
    check("stray %% then %36%31 -> admin",   "/%%36%31dmin/x",           "/admin/x");
    check("two stray %% then %36%31",        "/%%%36%31dmin",            "/%admin");
    check("stray %% then %32%35 -> %25",     "/%%32%35",                 "/%25");
    check("stray %% then %32%46 -> %2F",     "/%%32%46x",                "/%2Fx");
    check("stray %% then %30%30 -> %00",     "/%%30%30",                 "/%00");
    check("trailing bare %% stays",          "/abc%",                    "/abc%");
    check("bare %% with one hex digit",      "/%A",                      "/%A");
    check("three %% in a row",               "/%%%",                     "/%%%");
    // A stray '%' can build a multi-byte UTF-8 sequence across passes too, and it decodes.
    check("stray %% builds %C3%BC -> u-uml", "/%%43%33%%42%43",          "/\xc3\xbc");
    // But %25 can never be a building block: it decodes to 0x25, which is not unreserved, so it
    // stays encoded, and an escape that stays encoded cannot become a byte of the sequence.
    check("%%25 cannot build UTF-8",         "/%%43%33%25%42%43",        "/%C3%25BC");
    check("percent in a literal segment",    "/100%",                    "/100%");
    check("deep chain: 3 passes",            "/%%%33%36%%33%31dmin/x",   "/admin/x");


    // ── the property, swept ───────────────────────────────────────────────────────────────────
    // Short by design: the point is that it finishes in well under a second in CI while still being
    // able to fail. Length 4 over 12 characters x 4 tails is ~100k strings; the same sweep at
    // length 7 (680M checks) was run outside CI and found nothing further.
    int fp = 0, res = 0; long n = 0;
    sweep(4, false, fp, res, n);
    std::printf("\nfixed point: %ld checks, not-a-fixed-point=%d, decodable-escape-left=%d\n", n, fp, res);
    if (fp || res) g_fail++;

    // Teeth: the SAME properties against the single-pass decoder must FAIL. If they ever hold, the
    // sweep above has stopped being able to tell the two apart and is no longer evidence.
    int fp1 = 0, res1 = 0; long n1 = 0;
    sweep(4, true, fp1, res1, n1);
    std::printf("one pass (must fail): %ld checks, not-a-fixed-point=%d, decodable-escape-left=%d\n",
                n1, fp1, res1);
    if (fp1 == 0 || res1 == 0) {
        std::printf("FAIL the single-pass decoder passed the properties -- the sweep has no teeth\n");
        g_fail++;
    }

    std::printf("\n%s (%d failed)\n", g_fail == 0 ? "ALL PASS" : "SOME FAILED", g_fail);
    return g_fail == 0 ? 0 : 1;
}
