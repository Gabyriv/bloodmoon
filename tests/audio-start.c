// Run Moonlight's own audio receiver over loopback. Which packet is heard first
// depends on its discard and on the FEC block its queue starts from.
#include <Limelight-internal.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>

extern void bm_rtp_ready(bool);

enum { Block = RTPA_DATA_SHARDS, Payload = 32 };
static int host;
static struct sockaddr_in client;
static unsigned short heard[512];
static _Atomic unsigned count;

static int start(int config, const POPUS_MULTISTREAM_CONFIGURATION opus, void *context, int flags) {
    (void)config; (void)context; (void)flags;
    assert(opus->samplesPerFrame == 48 * AudioPacketDuration);
    return 0;
}
static void hear(char *data, int length) {
    assert(length == Payload && count < 512); // A lost packet would be (NULL, 0).
    memcpy(&heard[count], data, sizeof(*heard));
    count++;
}
static void nothing(void) {}

static void sendBytes(const void *packet, size_t size) {
    assert(sendto(host, packet, size, 0, (struct sockaddr *)&client, sizeof(client)) == (ssize_t)size);
}
static void sendAudio(unsigned short seq) {
    struct { RTP_PACKET rtp; char data[Payload]; } packet = {
        .rtp = {.header = 0x80, .packetType = 97, .sequenceNumber = htons(seq), .timestamp = htonl(seq * 5u)}};
    memcpy(packet.data, &seq, sizeof(seq));
    sendBytes(&packet, sizeof(packet));
}
static void sendParity(unsigned short base) {
    for (int i = 0; i < RTPA_FEC_SHARDS; i++) {
        struct { RTP_PACKET rtp; AUDIO_FEC_HEADER fec; char data[Payload]; } packet = {
            .rtp = {.header = 0x80, .packetType = 127, .sequenceNumber = htons(base + Block + i)},
            .fec = {.fecShardIndex = i, .payloadType = 97, .baseSequenceNumber = htons(base),
                    .baseTimestamp = htonl(base * 5u)}};
        sendBytes(&packet, sizeof(packet));
    }
}
static void sendTo(unsigned short first, unsigned short end) {
    for (unsigned short seq = first; seq != end; seq++) {
        sendAudio(seq);
        if (seq % Block == Block - 1) sendParity(seq - Block + 1);
    }
}

// Packets first to last wait for the receiver. The rest of that block may get
// lost, then live ones follow. Return the first one heard. All later ones must
// follow in order, once each.
static unsigned short play(bool sunshine, unsigned short first, unsigned short last, bool lost, int live) {
    bm_rtp_ready(sunshine);
    count = 0;
    assert(!initializeAudioStream() && !notifyAudioPortNegotiationComplete());
    char ping[64];
    socklen_t size = sizeof(client);
    assert(recvfrom(host, ping, sizeof(ping), 0, (struct sockaddr *)&client, &size) > 0);
    unsigned short next = last + 1;
    sendTo(first, last);
    sendAudio(last);
    if (!lost && next % Block == 0) sendParity(next - Block);
    assert(!startAudioStream(NULL, 0));
    // The core counts each packet it gets, here the one that ends the discard.
    RTP_AUDIO_STATS stats;
    do {
        usleep(1000);
        LiGetRTPAudioStats(&stats);
    } while (!stats.byteCountReceived);
    if (lost) next += (Block - next % Block) % Block;
    unsigned short end = next - next % Block + live;
    sendTo(next, end);
    for (int i = 0; i < 2000 && (!count || heard[count - 1] != (unsigned short)(end - 1)); i++) usleep(1000);
    stopAudioStream();
    destroyAudioStream();
    assert(count && heard[count - 1] == (unsigned short)(end - 1));
    for (unsigned i = 1; i < count; i++) assert(heard[i] == (unsigned short)(heard[0] + i));
    return heard[0];
}

int main(void) {
    alarm(30);
    struct sockaddr_in sa = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(sa);
    host = socket(AF_INET, SOCK_DGRAM, 0);
    assert(host >= 0 && !bind(host, (struct sockaddr *)&sa, size) && !getsockname(host, (struct sockaddr *)&sa, &size));
    memcpy(&RemoteAddr, &sa, sizeof(sa));
    sa.sin_port = 0;
    memcpy(&LocalAddr, &sa, sizeof(sa));
    AddrLen = sizeof(sa);
    AudioPortNumber = ntohs(((struct sockaddr_in *)&RemoteAddr)->sin_port);
    AudioPacketDuration = 5;
    NormalQualityOpusConfig = (OPUS_MULTISTREAM_CONFIGURATION){.sampleRate = 48000, .channelCount = 2, .streams = 1, .coupledStreams = 1};
    AudioCallbacks = (AUDIO_RENDERER_CALLBACKS){.init = start, .start = nothing, .stop = nothing, .cleanup = nothing,
        .decodeAndPlaySample = hear, .capabilities = CAPABILITY_DIRECT_SUBMIT};

    // Sound starts at the block after the last packet that waited, wherever that
    // was in its own block and even if nothing else of it arrives.
    unsigned wrong = 0;
    for (int waiting = 1; waiting <= 9; waiting += 4) {
        for (unsigned short last = 40; last < 40 + Block; last++) {
            for (int lost = 0; lost < 2; lost++) {
                unsigned short from = play(true, last - waiting + 1, last, lost, 6 * Block);
                if (from == 40 + Block) continue;
                fprintf(stderr, "%d waited up to %d%s: heard from %d\n", waiting, last, lost ? ", rest lost" : "", from);
                wrong++;
            }
        }
    }
    assert(!wrong);
    assert(play(true, 0, 0, false, 6 * Block) == Block); // A stream from its first packet.
    assert(play(false, 0, 7, false, 30 * Block) == 500 / AudioPacketDuration); // GFE
    bm_rtp_ready(false);
    puts("PASS: first packet heard from the core's audio receiver");
}
