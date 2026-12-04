#pragma once
// How much a mailbox may hold. A mailbox is the directory <LOOK_MAIL_DIR>/<user> with everything in it; its size is
// the sum of the file sizes. The SMTP server takes no more mail for a mailbox that has reached the limit.
//
// The rule is "below the limit when the message is accepted", so a mailbox can end up over the limit by one message
// at most: reserve() checks and books the message under one lock, and two sessions cannot both take the last room.
//
// Walking a large mailbox for every recipient would cost more than the delivery itself, so a measured size is kept
// for REMEASURE_AFTER and deliveries are added to it. Room freed by deleting mail is therefore seen after that long.
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>
#include <system_error>
#include <unordered_map>
#include <vector>

namespace look {

class MailQuota {
public:
    enum class Room { OK, ALL_FULL, SOME_FULL };

    // limit 0 = no limit
    MailQuota(std::string base, std::uint64_t limit) : base_(std::move(base)), limit_(limit) {}

    bool full(const std::string& name) {
        if (!limit_) return false;
        std::lock_guard<std::mutex> lk(mtx_);
        return used(name) >= limit_;
    }

    // OK: every mailbox had room and the message is booked on each; call done() when it is written.
    Room reserve(const std::vector<std::string>& names, std::uint64_t bytes) {
        if (!limit_) return Room::OK;
        std::lock_guard<std::mutex> lk(mtx_);
        std::size_t no_room = 0;
        for (const auto& n : names)
            if (used(n) >= limit_) ++no_room;
        if (no_room) return no_room == names.size() ? Room::ALL_FULL : Room::SOME_FULL;
        for (const auto& n : names) boxes_[n].in_flight += bytes;
        return Room::OK;
    }

    void done(const std::vector<std::string>& names, std::uint64_t bytes) {
        if (!limit_) return;
        std::lock_guard<std::mutex> lk(mtx_);
        for (const auto& n : names) {
            Box& b = boxes_[n];
            b.in_flight -= bytes < b.in_flight ? bytes : b.in_flight;
            b.stored += bytes;
        }
    }

private:
    struct Box {
        std::uint64_t stored = 0, in_flight = 0;
        std::chrono::steady_clock::time_point measured{};
        bool known = false;
    };
    static constexpr std::chrono::seconds REMEASURE_AFTER{30};

    std::uint64_t used(const std::string& name) {       // under mtx_
        Box& b = boxes_[name];
        const auto now = std::chrono::steady_clock::now();
        if (!b.known || now - b.measured >= REMEASURE_AFTER) {
            b.stored = measure(std::filesystem::path(base_) / name);
            b.measured = now;
            b.known = true;
        }
        return b.stored + b.in_flight;
    }

    // Files may come and go while this walks (IMAP renames and deletes): what cannot be read is skipped.
    static std::uint64_t measure(const std::filesystem::path& dir) {
        namespace fs = std::filesystem;
        std::uint64_t total = 0;
        std::error_code ec;
        fs::recursive_directory_iterator it(dir, fs::directory_options::skip_permission_denied, ec), end;
        while (!ec && it != end) {
            std::error_code one;
            if (it->is_regular_file(one) && !one) {
                const auto size = it->file_size(one);
                if (!one) total += size;
            }
            it.increment(ec);
        }
        return total;
    }

    const std::string   base_;
    const std::uint64_t limit_;
    std::mutex          mtx_;
    std::unordered_map<std::string, Box> boxes_;     // only defined mail users ever get here
};

} // namespace look
