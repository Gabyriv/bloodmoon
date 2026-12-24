#include "callback.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

extern int bm_submit(const uint8_t *data, size_t length, int idr, int probe);

static int submit(PDECODE_UNIT unit, int probe) {
    // Match the upper bound in moonlight-common-c's video depacketizer.
    if (!unit || unit->fullLength <= 0 || unit->fullLength > 32 * 1024 * 1024) return DR_NEED_IDR;
    size_t size = (size_t)unit->fullLength;
    uint8_t *data = malloc(size);
    if (!data) return DR_NEED_IDR;
    size_t offset = 0;
    int result = DR_NEED_IDR;
    for (PLENTRY entry = unit->bufferList; entry; entry = entry->next) {
        if (!entry->data || entry->length <= 0 || (size_t)entry->length > size - offset) goto done;
        memcpy(data + offset, entry->data, entry->length);
        offset += entry->length;
    }
    if (offset == size && bm_submit(data, size, unit->frameType == FRAME_TYPE_IDR, probe) == 0) {
        result = DR_OK;
    }
done:
    free(data);
    return result;
}

int bm_submit_decode_unit(PDECODE_UNIT unit) {
    return submit(unit, 0);
}

static int submit_probe(PDECODE_UNIT unit) {
    return submit(unit, 1);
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
    // Exercise the same fragmented picture path used by live video.
    LENTRY tail = {NULL, (char *)idr + 12, sizeof(idr) - 12, BUFFER_TYPE_PICDATA};
    LENTRY picture = {&tail, (char *)idr, 12, BUFFER_TYPE_PICDATA};
    LENTRY params = {&picture, (char *)pps, sizeof(pps), BUFFER_TYPE_PPS};
    LENTRY sequence = {&params, (char *)sps, sizeof(sps), BUFFER_TYPE_SPS};
    DECODE_UNIT unit = {
        .frameType = FRAME_TYPE_IDR,
        .fullLength = sizeof(sps) + sizeof(pps) + sizeof(idr),
        .bufferList = &sequence,
    };
    DECODER_RENDERER_CALLBACKS callbacks;
    LiInitializeVideoCallbacks(&callbacks);
    callbacks.submitDecodeUnit = submit_probe;
    return (void *)(intptr_t)callbacks.submitDecodeUnit(&unit);
}

int bm_run_callback(void) {
    void *result;
    pthread_t thread;
    if (pthread_create(&thread, NULL, deliver, NULL)) return -1;
    if (pthread_join(thread, &result)) return -1;
    return (int)(intptr_t)result;
}
