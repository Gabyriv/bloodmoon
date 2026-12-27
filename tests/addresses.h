#pragma once

// Names with several addresses for tests/lookup.c. 6x-4.test lists its own: a 6
// is ::1 and a 4 is 127.0.0.1. With an x the address drops every packet. With
// an l the lookup of its family answers 2 s late.
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <limits.h>
#include <netdb.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

// The shortest wait in ms from an IPv6 connection to the next one over IPv4,
// and how many connections went to an address that never answers.
_Atomic int bm_test_gap = INT_MAX, bm_test_silent;

static int listed(const char *name, const char *service, int family, struct addrinfo **result) {
    const struct addrinfo hints = {.ai_socktype = SOCK_STREAM, .ai_flags = AI_NUMERICHOST};
    struct addrinfo **tail = result;
    bool late = false;
    *result = NULL;
    for (int i = 1; *name != '.'; i++, name += *name == '-') {
        const bool six = *name++ == '6', silent = *name == 'x', slow = name[silent] == 'l';
        name += silent + slow;
        if (family && family != (six ? AF_INET6 : AF_INET)) continue;
        late |= slow;
        char address[32] = "127.0.0.1"; // The silent ones are reserved for documentation.
        if (silent) snprintf(address, sizeof(address), six ? "2001:db8::%d" : "192.0.2.%d", i);
        else if (six) strcpy(address, "::1");
        if (getaddrinfo(address, service, &hints, tail)) return EAI_FAIL;
        tail = &(*tail)->ai_next;
    }
    if (late) sleep(2);
    return *result ? 0 : EAI_NONAME;
}

// Send a silent address to a loopback port that is bound but not listening.
// macOS drops a SYN sent there, and nothing leaves this computer.
static int reach(int file, const struct sockaddr *address, socklen_t length) {
    static struct sockaddr_in6 six = {.sin6_len = sizeof(six), .sin6_family = AF_INET6, .sin6_addr = IN6ADDR_LOOPBACK_INIT};
    static struct sockaddr_in four = {.sin_len = sizeof(four), .sin_family = AF_INET};
    static dispatch_once_t once;
    static _Atomic uint64_t tried;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
    bool silent = false;
    if (address->sa_family == AF_INET6) {
        tried = now;
        const uint8_t prefix[] = {0x20, 0x01, 0x0d, 0xb8};
        silent = !memcmp(&((const struct sockaddr_in6 *)(const void *)address)->sin6_addr, prefix, sizeof(prefix));
    } else if (address->sa_family == AF_INET) {
        if (tried && now - tried < (uint64_t)bm_test_gap) bm_test_gap = (int)(now - tried);
        silent = ntohl(((const struct sockaddr_in *)(const void *)address)->sin_addr.s_addr) >> 8 == 0xc00002;
    }
    if (!silent) return connect(file, address, length);
    bm_test_silent++;
    dispatch_once(&once, ^{
        four.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        for (int i = 0; i < 2; i++) {
            struct sockaddr *hole = i ? (struct sockaddr *)&six : (struct sockaddr *)&four;
            socklen_t size = hole->sa_len;
            const int bound = socket(hole->sa_family, SOCK_STREAM, 0);
            if (bind(bound, hole, size) || getsockname(bound, hole, &size)) abort();
        }
    });
    return address->sa_family == AF_INET6 ? connect(file, (struct sockaddr *)&six, sizeof(six)) :
                                            connect(file, (struct sockaddr *)&four, sizeof(four));
}
