// Stand in for DNS after a wake: a name that fails at once, or a lookup that
// hangs. tests/library.m sets the mode. The reserved name studio.test is this
// computer and never leaves it. Also count this process's IPv4 connections,
// since a port that refuses them keeps no record. A loss targets /applist
// (1) or /serverinfo (2). A negative number drops instead of refusing.
#include <curl/curl.h>
#include <errno.h>
#include <netdb.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "addresses.h"

_Atomic int bm_test_lookup, bm_test_connects, bm_test_waiting, bm_test_hurry, bm_test_lose;

static int lookup(const char *name, const char *service, const struct addrinfo *hints, struct addrinfo **result) {
    const char *test = name && strspn(name, "46xl-") ? strstr(name, ".test") : NULL;
    if (test && !test[5]) return listed(name, service, hints ? hints->ai_family : 0, result);
    if (!name || strcmp(name, "studio.test")) return getaddrinfo(name, service, hints, result);
    int mode = bm_test_lookup;
    if (mode == 2) {
        bm_test_waiting++;
        sleep(8);
        bm_test_waiting--;
    }
    return mode == 1 || mode == 2 ? EAI_NONAME : getaddrinfo("127.0.0.1", service, hints, result);
}

// A response can already be complete while cleanup waits for the other
// address family. Hold it independently of this curl build's DNS timing.
static CURLMcode cleanup(CURLM *multi) {
    if (bm_test_lookup == 3) {
        bm_test_waiting++;
        for (int i = 0; i < 800 && bm_test_lookup == 3; i++) usleep(10000);
        bm_test_waiting--;
    }
    return curl_multi_cleanup(multi);
}

// curl can connect the two reads in either order. Mark the socket of
// the chosen request before connect, once per simulated outage.
static _Atomic int target = -1;
static int mark(void *unused, curl_socket_t file, curlsocktype purpose) {
    (void)unused;
    if (purpose == CURLSOCKTYPE_IPCXN && bm_test_lose) target = file;
    return CURL_SOCKOPT_OK;
}

// A launch may take two minutes to answer. Don't wait that long for a stalled one.
static CURLMcode hurry(CURLM *multi, CURL *curl) {
    if (bm_test_hurry && curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 3000L) != CURLE_OK) return CURLM_INTERNAL_ERROR;
    int loss = bm_test_lose;
    if (loss) {
        char *url = NULL;
        if (curl_easy_getinfo(curl, CURLINFO_EFFECTIVE_URL, &url) != CURLE_OK || !url) return CURLM_INTERNAL_ERROR;
        const char *path = loss == 1 || loss == -1 ? "/applist?" : "/serverinfo?";
        if (strstr(url, path) && curl_easy_setopt(curl, CURLOPT_SOCKOPTFUNCTION, mark) != CURLE_OK)
            return CURLM_INTERNAL_ERROR;
    }
    return curl_multi_add_handle(multi, curl);
}

static int counted(int file, const struct sockaddr *address, socklen_t length) {
    static const struct sockaddr_in nowhere = {.sin_len = sizeof(nowhere), .sin_family = AF_INET, .sin_addr.s_addr = 0x010200c0};
    if (address->sa_family == AF_INET) bm_test_connects++;
    if (file == target) {
        target = -1;
        if (atomic_exchange(&bm_test_lose, 0) < 0)
            return reach(file, (const struct sockaddr *)&nowhere, sizeof(nowhere));
        errno = ECONNREFUSED;
        return -1;
    }
    return reach(file, address, length);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct { const void *to, *from; } hooks[] = {
    {(const void *)lookup, (const void *)getaddrinfo}, {(const void *)counted, (const void *)connect},
    {(const void *)cleanup, (const void *)curl_multi_cleanup}, {(const void *)hurry, (const void *)curl_multi_add_handle}
};
