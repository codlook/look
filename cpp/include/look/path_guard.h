// Kanonik path-altında-kök kontrolü — string tabanlı traversal kontrolünün göremediği
// SYMLINK'i ve upstream-decode varsayımını ortadan kaldırır. Tek tanım; cgi_main.cpp,
// fcgi_main.cpp (ve konsept olarak file_stdlib.cpp assert_in_file_root) aynı deseni paylaşır.
//
// String kontrolu ("../" ara) iki sebeple yetersiz:
//  1. symlink: doc/rapor.lk -> /baska-kiraci/config.lk yolunda ".." YOK ama doc disina cikar.
//  2. upstream-decode: guard'a %2e mi ".." mi ulastigi Apache/nginx/IIS'e gore degisir.
// weakly_canonical hem symlink'i cozer hem yolu normalize eder -> kodlama/symlink ne olursa
// olsun karar KANONIK yola gore verilir. Bilesen-bazli karsilastirma "/srv/app" vs
// "/srv/app-evil" string-prefix atlatmasini da kapatir.
#pragma once
#include <filesystem>
#include <string>
#include <system_error>
#include <stdexcept>

namespace look {

// A NUL byte (or any other control character) inside a path string breaks every guard above:
// the C++ string the guard validates is NOT the string the OS actually opens. std::ifstream /
// std::ofstream / fopen() hand the path to a C API that stops at the first '\0', so a NUL byte
// can make the validated string and the opened string disagree. Other control characters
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
        if (ci == c.end() || *ci != *ri) return false;   // bilesen bazli prefix
    return true;
}

} // namespace look
