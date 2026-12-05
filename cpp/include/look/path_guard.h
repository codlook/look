// Canonical path-under-root check — removes the SYMLINK and the upstream-decode assumption
// that a string-based traversal check cannot see. A single definition; cgi_main.cpp,
// fcgi_main.cpp (and conceptually file_stdlib.cpp assert_in_file_root) share the same pattern.
//
// A string check (looking for "../") is insufficient for two reasons:
//  1. symlink: the path doc/report.lk -> /other-tenant/config.lk has NO ".." but escapes doc.
//  2. upstream-decode: whether %2e or ".." reaches the guard differs between Apache/nginx/IIS.
// weakly_canonical both resolves the symlink and normalizes the path -> whatever the encoding/symlink,
// the decision is made on the CANONICAL path. Component-based comparison also closes the
// string-prefix bypass of "/srv/app" vs "/srv/app-evil".
#pragma once
#include <filesystem>
#include <string>
#include <system_error>
#include <stdexcept>

namespace look {

// A NUL byte (or any other control character) inside a path string breaks every guard above:
// the C++ string the guard validates is NOT the string the OS actually opens. std::ifstream /
// std::ofstream / fopen() hand the path to a C API that stops at the first '\0' — so
// "public_docs/../.env\0.txt" is CHECKED as the whole (harmless, in-root) string, but OPENED
// as "public_docs/../.env" (a different, shorter path the app's own prefix+suffix pattern, e.g.
// `"dir/" . $input . ".ext"`, was meant to keep the user out of). Other control characters
// (0x01-0x1F, DEL) are rejected too: none is valid in a real filename and letting them through
// serves no legitimate use. Call this FIRST, before any other path logic, on every path that can
// carry request data — file::*, template::render, and any future path-taking function.
inline void reject_path_control_chars(const std::string& path) {
    for (unsigned char c : path) {
        if (c < 0x20 || c == 0x7f)
            throw std::runtime_error("file: invalid path (control character): " + path);
    }
}

inline bool path_under_root(const std::string& root, const std::string& cand) {
    namespace fs = std::filesystem;
    std::error_code ec;
    fs::path r = fs::weakly_canonical(fs::absolute(fs::path(root), ec), ec);
    if (ec) return false;
    fs::path c = fs::weakly_canonical(fs::absolute(fs::path(cand), ec), ec);
    if (ec) return false;
    auto ri = r.begin();
    auto ci = c.begin();
    for (; ri != r.end(); ++ri, ++ci)
        if (ci == c.end() || *ci != *ri) return false;   // component-based prefix
    return true;
}

} // namespace look
