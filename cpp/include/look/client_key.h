#pragma once
// The name a per-client limit counts under (IMAP: connections not yet logged in, failed logins). A pure function of
// the peer address, so tests/client_key_test.cpp can check it.
//
// IPv4: the address. IPv6: its /64 - one host or network usually holds a whole /64 and can use any of its 2^64
// addresses, so counting per address lets one client pass every limit. An IPv4 client seen through a dual-stack
// socket (::ffff:a.b.c.d) counts as its IPv4 address, not as one shared /64 for all of IPv4.
#include <cstdio>
#include <cstring>
#include <string>

#if defined(_WIN32)
#  include <winsock2.h>
#  include <ws2tcpip.h>
#else
#  include <arpa/inet.h>
#  include <netinet/in.h>
#  include <sys/socket.h>
#endif

namespace look {

inline std::string client_key(const struct sockaddr_storage& a) {
    char text[INET6_ADDRSTRLEN] = {0};
    if (a.ss_family == AF_INET) {
        const auto* v4 = reinterpret_cast<const struct sockaddr_in*>(&a);
        if (inet_ntop(AF_INET, &v4->sin_addr, text, sizeof(text))) return text;
        return "?";
    }
    if (a.ss_family == AF_INET6) {
        const auto* v6 = reinterpret_cast<const struct sockaddr_in6*>(&a);
        const unsigned char* b = reinterpret_cast<const unsigned char*>(&v6->sin6_addr);
        static const unsigned char mapped[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
        if (std::memcmp(b, mapped, 12) == 0) {
            std::snprintf(text, sizeof(text), "%u.%u.%u.%u", b[12], b[13], b[14], b[15]);
            return text;
        }
        // ::1 stays itself (the loopback of this machine, not a network)
        static const unsigned char loopback[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
        if (std::memcmp(b, loopback, 16) == 0) return "::1";
        std::snprintf(text, sizeof(text), "%x:%x:%x:%x::/64", (b[0] << 8) | b[1], (b[2] << 8) | b[3],
                      (b[4] << 8) | b[5], (b[6] << 8) | b[7]);
        return text;
    }
    return "?";
}

} // namespace look
