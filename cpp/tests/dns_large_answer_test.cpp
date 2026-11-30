// dns_txt_lookup reads an answer larger than 4096 bytes completely and inside its buffer (src/dns.cpp).
// OLD: a 4096-byte buffer, and the full length res_query returned went to the parser: it read past the buffer (shown
// with a guard page) and returned nothing. The test talks to its own DNS server on 127.0.0.1 (tests/fake_dns.py) by
// pointing this thread's resolver state at it, so it needs no change to the system and no root.
// Build: g++ -std=c++17 -Iinclude tests/dns_large_answer_test.cpp src/dns.cpp -o /tmp/dlt -lresolv
// Run:   python3 tests/fake_dns.py <port> &  /tmp/dlt <port>
#include "look/dns.h"
#include <arpa/inet.h>
#include <netinet/in.h>
#include <resolv.h>
#include <cstdio>
#include <cstdlib>

int main(int argc, char** argv) {
    int port = argc > 1 ? std::atoi(argv[1]) : 5353;
    if (res_init() != 0) { std::printf("FAIL: res_init\n"); return 1; }
    _res.nscount = 1;
    _res.nsaddr_list[0].sin_family = AF_INET;
    _res.nsaddr_list[0].sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, "127.0.0.1", &_res.nsaddr_list[0].sin_addr);
    _res.retrans = 2;
    _res.retry = 2;
    int fails = 0;
    auto check = [&](const char* name, size_t want) {
        auto r = look::dns_txt_lookup(name);
        bool ok = r.size() == want;
        std::printf("  %s %s: %zu records (want %zu)\n", ok ? "OK  " : "FAIL", name, r.size(), want);
        if (!ok) ++fails;
    };
    check("small.test", 1);
    check("big.test", 200);   // about 53 KB of TXT records, over TCP
    check("long.test", 1);    // one record in three strings
    {
        auto r = look::dns_txt_lookup("long.test");
        bool ok = r.size() == 1 && r[0] == std::string(700, 'y');
        std::printf("  %s long.test: the three strings are joined\n", ok ? "OK  " : "FAIL");
        if (!ok) ++fails;
    }
    check("loop.test", 0);    // a name that points to itself: refused, no loop
    check("fail.test", 0);    // SERVFAIL gives no records (never a made-up "pass")
    std::printf(fails ? "FAIL: large DNS answer\n" : "PASS: a large DNS answer is read inside its buffer\n");
    return fails ? 1 : 0;
}
