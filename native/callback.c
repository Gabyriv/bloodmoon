#include <Limelight.h>
#include <pthread.h>

// The Blood export borrows byte slices as (pointer, length) pairs.
extern int bm_submit(const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t);

static int submit(PDECODE_UNIT unit) {
    PLENTRY sps = unit->bufferList;
    PLENTRY pps = sps ? sps->next : NULL;
    PLENTRY pic = pps ? pps->next : NULL;
    if (!pic || pic->next || sps->bufferType != BUFFER_TYPE_SPS ||
        pps->bufferType != BUFFER_TYPE_PPS || pic->bufferType != BUFFER_TYPE_PICDATA ||
        sps->length <= 0 || pps->length <= 0 || pic->length <= 0) {
        return DR_NEED_IDR;
    }
    return bm_submit((const uint8_t *)sps->data, sps->length,
                     (const uint8_t *)pps->data, pps->length,
                     (const uint8_t *)pic->data, pic->length);
}

static void *deliver(void *unused) {
    (void)unused;
    // Annex B with start codes normalized to four bytes. Generated with:
    // ffmpeg -f lavfi -i 'color=black:s=64x64,drawbox=x=16:y=32:w=48:h=32:color=white:t=fill'
    //        -frames:v 1 -c:v libx264 -profile:v baseline -preset ultrafast -qp 12
    //        -bsf:v filter_units=remove_types=6 -f h264 -
    uint8_t sps[] = {
        0, 0, 0, 1, 0x67, 0x42, 0xc0, 0x0a, 0xda, 0x10, 0x9b, 0x01, 0x10, 0x00, 0x00,
        0x03, 0x00, 0x10, 0x00, 0x00, 0x03, 0x03, 0x20, 0xf1, 0x22, 0x6a
    };
    uint8_t pps[] = {0, 0, 0, 1, 0x68, 0xce, 0x03, 0xbc, 0x80};
    uint8_t idr[] = {
        0, 0, 0, 1, 0x65, 0x88, 0x84, 0x3a, 0x26, 0x28, 0x00, 0x0b, 0xef,
        0xc9, 0xc9, 0xc9, 0xd7, 0x5d, 0x75, 0xd7, 0x58, 0xa0, 0x00, 0x3f,
        0x05, 0x7d, 0xf5, 0xd7, 0x5d, 0x78
    };
    LENTRY picture = {NULL, (char *)idr, sizeof(idr), BUFFER_TYPE_PICDATA};
    LENTRY params = {&picture, (char *)pps, sizeof(pps), BUFFER_TYPE_PPS};
    LENTRY sequence = {&params, (char *)sps, sizeof(sps), BUFFER_TYPE_SPS};
    DECODE_UNIT unit = {
        .frameType = FRAME_TYPE_IDR,
        .fullLength = sizeof(sps) + sizeof(pps) + sizeof(idr),
        .bufferList = &sequence,
    };
    DECODER_RENDERER_CALLBACKS callbacks;
    LiInitializeVideoCallbacks(&callbacks);
    callbacks.submitDecodeUnit = submit;
    return (void *)(intptr_t)callbacks.submitDecodeUnit(&unit);
}

int bm_run_callback(void) {
    void *result;
    pthread_t thread;
    if (pthread_create(&thread, NULL, deliver, NULL)) return -1;
    if (pthread_join(thread, &result)) return -1;
    return (int)(intptr_t)result;
}
