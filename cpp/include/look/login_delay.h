#pragma once
// Password guessing is slowed per ADDRESS (see client_key.h), never blocked: a block would let anyone lock an office
// out from its own shared address. After 3 failed logins from an address, every further attempt from it waits 1, 2, 4,
// 8, then at most 10 seconds BEFORE the password is checked (right or wrong: a delay after the answer could be skipped
// by hanging up). The count is forgotten 15 minutes after the last failure; a success does not clear it (one known
// account would reset it at will). Used by the IMAP LOGIN and the SMTP AUTH; each keeps its own counts. The caller
// does the waiting: each server has its own way to wait.
#include <chrono>
#include <cstddef>
#include <iterator>
#include <mutex>
#include <string>
#include <unordered_map>

namespace look {

class LoginDelay {
public:
    // seconds the next attempt from this address has to wait
    int seconds(const std::string& key) {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = fails_.find(key);
        if (it == fails_.end()) return 0;
        if (old(it->second, std::chrono::steady_clock::now())) { fails_.erase(it); return 0; }
        const int over = it->second.n - FREE;
        if (over < 0) return 0;
        return over >= 4 ? 10 : (1 << over);
    }
    void failed(const std::string& key) {
        std::lock_guard<std::mutex> lk(mtx_);
        const auto now = std::chrono::steady_clock::now();
        if (fails_.size() >= TRACKED && !fails_.count(key)) {
            for (auto it = fails_.begin(); it != fails_.end(); )
                it = old(it->second, now) ? fails_.erase(it) : std::next(it);
            if (fails_.size() >= TRACKED) return;      // bounded memory; the per-connection limits still apply
        }
        Fails& f = fails_[key];
        if (f.n > 0 && old(f, now)) f.n = 0;
        ++f.n;
        f.last = now;
    }

private:
    struct Fails { int n = 0; std::chrono::steady_clock::time_point last; };
    static constexpr int         FREE = 3;
    static constexpr std::size_t TRACKED = 10000;
    static bool old(const Fails& f, std::chrono::steady_clock::time_point now) {
        return now - f.last >= std::chrono::minutes(15);
    }
    std::mutex                             mtx_;
    std::unordered_map<std::string, Fails> fails_;
};

} // namespace look
