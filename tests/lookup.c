// Stand in for DNS after a wake: a name that fails at once, or a lookup that
// hangs. tests/library.m sets the mode. The reserved name studio.test is this
// computer and never leaves it.
#include <netdb.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

_Atomic int bm_test_lookup;

static int lookup(const char *name, const char *service, const struct addrinfo *hints, struct addrinfo **result) {
    if (!name || strcmp(name, "studio.test")) return getaddrinfo(name, service, hints, result);
    int mode = bm_test_lookup;
    if (mode == 2) sleep(8);
    return mode ? EAI_NONAME : getaddrinfo("127.0.0.1", service, hints, result);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct { const void *to, *from; } hook = {
    (const void *)lookup, (const void *)getaddrinfo
};
