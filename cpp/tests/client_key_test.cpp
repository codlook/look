// Per-client limits count IPv6 by /64, IPv4 by address (look/client_key.h).
// Build: g++ -std=c++17 -Iinclude tests/client_key_test.cpp -o /tmp/ck && /tmp/ck
#include "look/client_key.h"
#include <cstdio>
#include <string>

static int fails = 0;

static std::string key(const char* ip) {
    struct sockaddr_storage a{};
    auto* v4 = reinterpret_cast<struct sockaddr_in*>(&a);
    auto* v6 = reinterpret_cast<struct sockaddr_in6*>(&a);
    if (inet_pton(AF_INET, ip, &v4->sin_addr) == 1) a.ss_family = AF_INET;
    else if (inet_pton(AF_INET6, ip, &v6->sin6_addr) == 1) a.ss_family = AF_INET6;
    else return "(bad test address)";
    return look::client_key(a);
}

static void check(const char* what, const std::string& got, const std::string& want) {
    bool ok = got == want;
    std::printf("  %s %s: %s\n", ok ? "OK  " : "FAIL", what, got.c_str());
    if (!ok) ++fails;
}

static void same(const char* what, const char* a, const char* b, bool want) {
    bool ok = (key(a) == key(b)) == want;
    std::printf("  %s %s: %s and %s count %s\n", ok ? "OK  " : "FAIL", what, a, b, key(a) == key(b) ? "together" : "apart");
    if (!ok) ++fails;
}

int main() {
    check("IPv4 is the address", key("192.0.2.7"), "192.0.2.7");
    check("IPv4 through a dual-stack socket", key("::ffff:192.0.2.7"), "192.0.2.7");
    check("IPv6 is its /64", key("2001:db8:1:2:aaaa:bbbb:cccc:dddd"), "2001:db8:1:2::/64");
    check("loopback", key("::1"), "::1");
    same("two addresses of one /64", "2001:db8:1:2::1", "2001:db8:1:2:ffff:ffff:ffff:ffff", true);
    same("the next /64", "2001:db8:1:2::1", "2001:db8:1:3::1", false);
    same("two IPv4 clients behind a dual-stack socket", "::ffff:192.0.2.7", "::ffff:192.0.2.8", false);
    std::printf(fails ? "FAIL: client key\n" : "PASS: IPv6 counts per /64, IPv4 per address\n");
    return fails ? 1 : 0;
}
