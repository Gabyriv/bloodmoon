#include "callback.h"
#include "batch.h"
#include "video.h"
#include <stdlib.h>
#include <string.h>

#include "bloodmoon.h"

// Connection.c calls this synchronously on the thread starting the stream.
// A view-only session or automatic recovery must not move the host pointer.
static _Thread_local bool allowWake;
void bm_allow_wake(bool allowed) { allowWake = allowed; }

int bm_wake_mouse(short x, short y) {
    return allowWake ? bm_move_mouse(x, y) : 0;
}

int bm_submit_decode_unit(PDECODE_UNIT unit) {
    int format = bm_video_format();
    if (!format) return DR_NEED_IDR;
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
    if (offset == size && bm_submit(data, size, unit->frameType == FRAME_TYPE_IDR, format, unit->hdrActive) == 0) {
        result = DR_OK;
    }
done:
    free(data);
    return result;
}
