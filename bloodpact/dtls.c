// One connected UDP socket per trial. Blood owns timing and the wire format.
// Keep the private PSK and all record protection inside this OpenSSL bridge.
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
typedef SOCKET BPSocket;
typedef int BPLength;
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <unistd.h>
typedef int BPSocket;
typedef socklen_t BPLength;
#define INVALID_SOCKET (-1)
#define closesocket close
#endif

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <openssl/err.h>
#include <openssl/ssl.h>

typedef struct {
    BPSocket fd;
    SSL *ssl;
    unsigned char key[32];
} Peer;

static const char identity[] = "bloodpact-v1";

static unsigned int supply(SSL *ssl, unsigned char *out, unsigned int capacity) {
    Peer *p = SSL_get_app_data(ssl);
    if (capacity < sizeof(p->key)) return 0;
    memcpy(out, p->key, sizeof(p->key));
    return sizeof(p->key);
}

static unsigned int client_key(SSL *ssl, const char *hint, char *id, unsigned int len,
                               unsigned char *out, unsigned int capacity) {
    (void)hint;
    if (len < sizeof(identity)) return 0;
    memcpy(id, identity, sizeof(identity));
    return supply(ssl, out, capacity);
}

static unsigned int server_key(SSL *ssl, const char *id, unsigned char *out, unsigned int capacity) {
    return id && !strcmp(id, identity) ? supply(ssl, out, capacity) : 0;
}

static int read_key(Peer *p, const char *file) {
#ifdef _WIN32
    FILE *f = fopen(file, "rb");
    if (!f) return 0;
    int ok = fread(p->key, 1, sizeof(p->key), f) == sizeof(p->key) && fgetc(f) == EOF && !ferror(f);
    fclose(f);
#else
    int fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return 0;
    struct stat s;
    int ok = !fstat(fd, &s) && S_ISREG(s.st_mode) && !(s.st_mode & 077) &&
        s.st_uid == geteuid() && s.st_size == (off_t)sizeof(p->key) &&
        read(fd, p->key, sizeof(p->key)) == (ssize_t)sizeof(p->key);
    close(fd);
#endif
    return ok;
}

void bp_close(Peer *p) {
    SSL_free(p->ssl);
    if (p->fd != INVALID_SOCKET) closesocket(p->fd);
    OPENSSL_clear_free(p, sizeof(*p));
#ifdef _WIN32
    WSACleanup();
#endif
}

Peer *bp_open(uint32_t ip, uint16_t port, int server, const char *file) {
    Peer *p = OPENSSL_zalloc(sizeof(*p));
    if (!p) return NULL;
    p->fd = INVALID_SOCKET;
#ifdef _WIN32
    WSADATA data;
    if (WSAStartup(MAKEWORD(2, 2), &data)) {
        OPENSSL_free(p);
        return NULL;
    }
#endif
    if (!read_key(p, file)) {
        fprintf(stderr, "Bloodpact needs a private 32-byte binary key file.\n");
        goto fail;
    }
    SSL_CTX *ctx = SSL_CTX_new(DTLS_method());
    if (!ctx) goto fail;
    SSL_CTX_set_options(ctx, SSL_OP_NO_QUERY_MTU | SSL_OP_NO_RENEGOTIATION | SSL_OP_NO_TICKET);
    SSL_CTX_set_psk_client_callback(ctx, client_key);
    SSL_CTX_set_psk_server_callback(ctx, server_key);
    if (SSL_CTX_set_min_proto_version(ctx, DTLS1_2_VERSION) &&
        SSL_CTX_set_max_proto_version(ctx, DTLS1_2_VERSION) &&
        SSL_CTX_set_cipher_list(ctx, "ECDHE-PSK-CHACHA20-POLY1305")) {
        p->ssl = SSL_new(ctx);
    }
    SSL_CTX_free(ctx);
    if (!p->ssl || !SSL_set_app_data(p->ssl, p)) goto fail;
    p->fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (p->fd == INVALID_SOCKET) goto fail;
#ifdef _WIN32
    u_long on = 1;
    if (p->fd > INT_MAX || ioctlsocket(p->fd, FIONBIO, &on)) goto fail;
#else
    if (p->fd >= FD_SETSIZE || fcntl(p->fd, F_SETFL, O_NONBLOCK)) goto fail;
#endif
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(ip);
    if (server) {
        if (bind(p->fd, (struct sockaddr *)&addr, sizeof(addr))) goto fail;
        SSL_set_accept_state(p->ssl);
    } else {
        if (connect(p->fd, (struct sockaddr *)&addr, sizeof(addr))) goto fail;
        SSL_set_connect_state(p->ssl);
    }
    return p;
fail:
    bp_close(p);
    return NULL;
}

// A null second handle is valid when waiting on a single leg.
int bp_ready(Peer *a, Peer *b, uint64_t us) {
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(a->fd, &fds);
    if (b) FD_SET(b->fd, &fds);
    int last = (int)(b && b->fd > a->fd ? b->fd : a->fd);
    struct timeval wait = { (long)(us / 1000000), (long)(us % 1000000) };
    int n = select(last + 1, &fds, NULL, NULL, &wait);
    if (n <= 0) return n;
    return FD_ISSET(a->fd, &fds) ? 1 : 2;
}

static int attach(Peer *p) {
    struct sockaddr_in remote;
    BPLength len = sizeof(remote);
    if (SSL_is_server(p->ssl)) {
        // Pin the first sender *before* giving the socket to the datagram BIO.
        // A subsequent datagram from a different address cannot change its peer.
        char hello[1500];
        if (recvfrom(p->fd, hello, sizeof(hello), MSG_PEEK, (struct sockaddr *)&remote, &len) <= 0 ||
            connect(p->fd, (struct sockaddr *)&remote, len)) return 0;
    } else if (getpeername(p->fd, (struct sockaddr *)&remote, &len)) return 0;
    BIO *io = BIO_new_dgram((int)p->fd, BIO_NOCLOSE);
    if (!io) return 0;
    SSL_set_bio(p->ssl, io, io);
    return BIO_ctrl_set_connected(io, &remote) > 0 && SSL_set_mtu(p->ssl, 1200) > 0;
}

// Return to Blood regularly to enforce the overall handshake deadline.
int bp_handshake(Peer *p) {
    if (!SSL_get_rbio(p->ssl) && !attach(p)) return -1;
    ERR_clear_error();
    int n = SSL_do_handshake(p->ssl);
    if (n == 1) return 1;
    if (SSL_get_error(p->ssl, n) != SSL_ERROR_WANT_READ) return -1;
    if (bp_ready(p, NULL, 50000) < 0 || DTLSv1_handle_timeout(p->ssl) < 0) return -1;
    return 0;
}

int bp_send(Peer *p, const uint8_t *bytes, size_t size) {
    ERR_clear_error();
    return size > 0 && size <= 1024 && SSL_write(p->ssl, bytes, (int)size) == (int)size;
}

int bp_receive(Peer *p, uint8_t *bytes, size_t capacity, uint64_t us) {
    if (!SSL_pending(p->ssl)) {
        int ready = bp_ready(p, NULL, us);
        if (ready <= 0) return ready;
    }
    ERR_clear_error();
    int n = SSL_read(p->ssl, bytes, (int)capacity);
    if (n > 0) return n;
    return SSL_get_error(p->ssl, n) == SSL_ERROR_WANT_READ ? 0 : -1;
}
