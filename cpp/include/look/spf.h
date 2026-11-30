#pragma once
// SPF evaluation of an inbound message (RFC 7208, the subset LOOK reads: all, ip4, include, redirect). A pure function:
// the TXT lookup is passed in, so tests/spf_lookup_budget_test.cpp can count what a hostile record makes it ask.
//
// The whole check may make at most 10 DNS lookups (RFC 7208 §4.6.4). Only the nesting depth was limited: a record with
// several "include:" of itself multiplied at every level, and ONE message from a domain with such a record made a mail
// worker ask hundreds of thousands of times and not come back (6 includes: 6^10 lookups). A few messages stopped all
// mail delivery, with no login. Over the limit the check ends as NEUTRAL.
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <sstream>
#include <string>
#include <vector>

#if defined(_WIN32)
#  include <winsock2.h>
#  include <ws2tcpip.h>
#else
#  include <arpa/inet.h>
#  include <netinet/in.h>
#endif

namespace look {

enum class SpfResult { PASS, SOFTFAIL, FAIL, NEUTRAL, NONE };

using SpfLookup = std::function<std::vector<std::string>(const std::string&)>;   // domain -> its TXT records

constexpr int SPF_MAX_LOOKUPS = 10;

struct SpfBudget {
    int  lookups = 0;
    bool exceeded = false;
    bool take() {                              // false: no further lookup is allowed
        if (lookups >= SPF_MAX_LOOKUPS) { exceeded = true; return false; }
        ++lookups;
        return true;
    }
};

// Match IPv4 CIDR: ip4:A.B.C.D/N
inline bool spf_match_ip4(const std::string& mechanism, const std::string& remote_ip) {
    std::string cidr = mechanism.substr(4); // strip "ip4:"
    size_t slash = cidr.find('/');
    std::string net_str = (slash != std::string::npos) ? cidr.substr(0, slash) : cidr;
    int prefix = (slash != std::string::npos) ? std::atoi(cidr.c_str() + slash + 1) : 32;
    if (prefix < 0 || prefix > 32) return false;
    struct in_addr net_addr{}, rem_addr{};
#if defined(_WIN32)
    if (InetPtonA(AF_INET, net_str.c_str(), &net_addr) != 1) return false;
    if (InetPtonA(AF_INET, remote_ip.c_str(), &rem_addr) != 1) return false;
#else
    if (inet_pton(AF_INET, net_str.c_str(), &net_addr) != 1) return false;
    if (inet_pton(AF_INET, remote_ip.c_str(), &rem_addr) != 1) return false;
#endif
    if (prefix == 0) return true;
    uint32_t mask = prefix == 32 ? 0xFFFFFFFFu : (~0u << (32 - prefix));
    return (ntohl(net_addr.s_addr) & mask) == (ntohl(rem_addr.s_addr) & mask);
}

inline SpfResult spf_evaluate(const std::string& record, const std::string& remote_ip, const SpfLookup& lookup,
                              SpfBudget& budget, int depth = 0) {
    if (depth >= SPF_MAX_LOOKUPS) return SpfResult::NEUTRAL;

    std::istringstream ss(record);
    std::string token;
    while (ss >> token) {
        if (token == "v=spf1") continue;

        // Qualifier: +pass -fail ~softfail ?neutral (default +)
        char qual = '+';
        std::string mech = token;
        if (!token.empty() && (token[0] == '+' || token[0] == '-' || token[0] == '~' || token[0] == '?')) {
            qual = token[0];
            mech = token.substr(1);
        }
        auto result_for = [&]() -> SpfResult {
            switch (qual) {
                case '+': return SpfResult::PASS;
                case '-': return SpfResult::FAIL;
                case '~': return SpfResult::SOFTFAIL;
                default:  return SpfResult::NEUTRAL;
            }
        };

        std::string ml = mech;
        for (char& c : ml) c = (char)std::tolower((unsigned char)c);

        if (ml == "all") return result_for();
        if (ml.substr(0, 4) == "ip4:") {
            if (spf_match_ip4(ml, remote_ip)) return result_for();
            continue;
        }
        if (ml.substr(0, 8) == "include:") {
            if (!budget.take()) return SpfResult::NEUTRAL;
            std::string inc_domain = mech.substr(8);
            try {
                for (auto& t : lookup(inc_domain)) {
                    if (t.find("v=spf1") != std::string::npos) {
                        SpfResult r = spf_evaluate(t, remote_ip, lookup, budget, depth + 1);
                        if (budget.exceeded) return SpfResult::NEUTRAL;   // stop here, do not try the next include
                        if (r == SpfResult::PASS) return SpfResult::PASS;
                        if (r == SpfResult::FAIL) return SpfResult::FAIL;
                        break;
                    }
                }
            } catch (...) {}
            continue;
        }
        if (ml.substr(0, 9) == "redirect=") {
            if (!budget.take()) return SpfResult::NEUTRAL;
            std::string redir = mech.substr(9);
            try {
                for (auto& t : lookup(redir)) {
                    if (t.find("v=spf1") != std::string::npos)
                        return spf_evaluate(t, remote_ip, lookup, budget, depth + 1);
                }
            } catch (...) {}
            return SpfResult::NEUTRAL;
        }
        // ip6: — skipped (IPv6 not in scope); mx:, a: — not evaluated
    }
    return SpfResult::NEUTRAL;
}

} // namespace look
