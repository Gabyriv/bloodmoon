// One input surface, one output buffer and one completion event. The caller
// cannot reuse the NV12 texture until the encoded frame has been consumed.
#include "gpu.h"
#include <nvEncodeAPI.h>
#include <stdlib.h>

struct Encoder {
    HMODULE library;
    NV_ENCODE_API_FUNCTION_LIST api;
    void *session;
    NV_ENC_REGISTERED_PTR input;
    NV_ENC_OUTPUT_PTR output;
    HANDLE event;
    bool registered, pending;
    uint32_t sequence;
};

static bool nv(NVENCSTATUS result, const char *operation) {
    if (result == NV_ENC_SUCCESS) return true;
    fprintf(stderr, "NVENC %s failed (status %d).\n", operation, (int)result);
    return false;
}

static bool load_driver(Encoder *e) {
    typedef NVENCSTATUS (NVENCAPI *GetVersion)(uint32_t *);
    typedef NVENCSTATUS (NVENCAPI *CreateInstance)(NV_ENCODE_API_FUNCTION_LIST *);
    e->library = LoadLibraryExW(L"nvEncodeAPI64.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!e->library) {
        fprintf(stderr, "NVIDIA NVENC driver unavailable.\n");
        return false;
    }
    GetVersion version = (GetVersion)GetProcAddress(e->library, "NvEncodeAPIGetMaxSupportedVersion");
    CreateInstance create = (CreateInstance)GetProcAddress(e->library, "NvEncodeAPICreateInstance");
    uint32_t available = 0;
    if (!version || !create || !nv(version(&available), "driver version") ||
        available < ((NVENCAPI_MAJOR_VERSION << 4) | NVENCAPI_MINOR_VERSION)) {
        fprintf(stderr, "This build needs NVENC API %d.%d or newer.\n", NVENCAPI_MAJOR_VERSION, NVENCAPI_MINOR_VERSION);
        return false;
    }
    e->api.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    return nv(create(&e->api), "API initialization");
}

static void low_delay(NV_ENC_CONFIG *c, Settings options) {
    c->profileGUID = options.hevc ? NV_ENC_HEVC_PROFILE_MAIN_GUID : NV_ENC_H264_PROFILE_HIGH_GUID;
    c->frameIntervalP = 1;
    c->gopLength = NVENC_INFINITE_GOPLENGTH;
    c->frameFieldMode = NV_ENC_PARAMS_FRAME_FIELD_MODE_FRAME;
    NV_ENC_RC_PARAMS *rc = &c->rcParams;
    rc->version = NV_ENC_RC_PARAMS_VER;
    rc->rateControlMode = NV_ENC_PARAMS_RC_CBR;
    rc->averageBitRate = rc->maxBitRate = options.mbps * 1000000;
    rc->vbvBufferSize = (rc->averageBitRate + options.fps - 1) / options.fps;
    rc->vbvInitialDelay = rc->vbvBufferSize;
    rc->enableLookahead = rc->lookaheadDepth = 0;
    rc->enableAQ = rc->enableTemporalAQ = 0;
    rc->multiPass = NV_ENC_MULTI_PASS_DISABLED;
    rc->zeroReorderDelay = 1;
    NV_ENC_CONFIG_H264_VUI_PARAMETERS *vui;
    if (options.hevc) {
        NV_ENC_CONFIG_HEVC *h = &c->encodeCodecConfig.hevcConfig;
        h->chromaFormatIDC = 1;
        h->pixelBitDepthMinus8 = 0;
        h->idrPeriod = c->gopLength;
        h->repeatSPSPPS = 1;
        h->disableSPSPPS = 0;
        vui = &h->hevcVUIParameters;
    } else {
        NV_ENC_CONFIG_H264 *h = &c->encodeCodecConfig.h264Config;
        h->chromaFormatIDC = 1;
        h->idrPeriod = c->gopLength;
        h->repeatSPSPPS = 1;
        h->disableSPSPPS = 0;
        vui = &h->h264VUIParameters;
    }
    vui->videoSignalTypePresentFlag = vui->colourDescriptionPresentFlag = 1;
    vui->videoFormat = NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED;
    vui->videoFullRangeFlag = 0;
    vui->colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
    vui->transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709;
    vui->colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT709;
}

static bool configure(Encoder *e, Sun *s) {
    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS open = {
        .version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER, .apiVersion = NVENCAPI_VERSION,
        .deviceType = NV_ENC_DEVICE_TYPE_DIRECTX, .device = s->device
    };
    if (!nv(e->api.nvEncOpenEncodeSessionEx(&open, &e->session), "opening the D3D11 session")) return false;
    GUID codec = s->settings.hevc ? NV_ENC_CODEC_HEVC_GUID : NV_ENC_CODEC_H264_GUID;
    NV_ENC_CAPS_PARAM caps = { .version = NV_ENC_CAPS_PARAM_VER, .capsToQuery = NV_ENC_CAPS_ASYNC_ENCODE_SUPPORT };
    int async = 0;
    if (!nv(e->api.nvEncGetEncodeCaps(e->session, codec, &caps, &async), "querying codec support") || !async) {
        fprintf(stderr, "The selected codec requires asynchronous WDDM encoding.\n");
        return false;
    }
    int custom_vbv = 0;
    caps.capsToQuery = NV_ENC_CAPS_SUPPORT_CUSTOM_VBV_BUF_SIZE;
    if (!nv(e->api.nvEncGetEncodeCaps(e->session, codec, &caps, &custom_vbv), "querying VBV support") || !custom_vbv) {
        fprintf(stderr, "A one-frame VBV is unavailable in this mode.\n");
        return false;
    }
    NV_ENC_PRESET_CONFIG preset = { .version = NV_ENC_PRESET_CONFIG_VER };
    preset.presetCfg.version = NV_ENC_CONFIG_VER;
    NV_ENC_INITIALIZE_PARAMS init = {
        .version = NV_ENC_INITIALIZE_PARAMS_VER, .encodeGUID = codec, .presetGUID = NV_ENC_PRESET_P1_GUID,
        .tuningInfo = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY, .encodeConfig = &preset.presetCfg,
        .encodeWidth = s->mode.width, .encodeHeight = s->mode.height,
        .darWidth = s->mode.width, .darHeight = s->mode.height,
        .frameRateNum = s->settings.fps, .frameRateDen = 1, .enablePTD = 1, .enableEncodeAsync = 1
    };
    if (!nv(e->api.nvEncGetEncodePresetConfigEx(e->session, codec, init.presetGUID, init.tuningInfo, &preset),
            "loading low-latency P1")) return false;
    low_delay(init.encodeConfig, s->settings);
    if (!nv(e->api.nvEncInitializeEncoder(e->session, &init), "initializing the requested mode")) return false;
    NV_ENC_REGISTER_RESOURCE reg = {
        .version = NV_ENC_REGISTER_RESOURCE_VER, .resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX,
        .resourceToRegister = s->nv12, .width = s->mode.width, .height = s->mode.height,
        .bufferFormat = NV_ENC_BUFFER_FORMAT_NV12, .bufferUsage = NV_ENC_INPUT_IMAGE
    };
    if (!nv(e->api.nvEncRegisterResource(e->session, &reg), "registering the NV12 surface")) return false;
    e->input = reg.registeredResource;
    NV_ENC_CREATE_BITSTREAM_BUFFER output = { .version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER };
    if (!nv(e->api.nvEncCreateBitstreamBuffer(e->session, &output), "allocating the bitstream")) return false;
    e->output = output.bitstreamBuffer;
    e->event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!e->event) return false;
    NV_ENC_EVENT_PARAMS ev = { .version = NV_ENC_EVENT_PARAMS_VER, .completionEvent = e->event };
    e->registered = nv(e->api.nvEncRegisterAsyncEvent(e->session, &ev), "registering the completion event");
    return e->registered;
}

bool encoder_open(Sun *s) {
    s->encoder = calloc(1, sizeof(*s->encoder));
    return s->encoder && load_driver(s->encoder) && configure(s->encoder, s);
}

static bool save(Sun *s, const void *data, DWORD bytes) {
    if (!s->file) {
        const WCHAR *name = s->settings.hevc ? L"bloodsun.hevc" : L"bloodsun.h264";
        HANDLE file = CreateFileW(name, GENERIC_WRITE | DELETE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        if (file == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "Cannot create the clip (Windows error %lu). Existing files are never overwritten.\n",
                    GetLastError());
            return false;
        }
        s->file = file;
    }
    DWORD written = 0;
    if (WriteFile(s->file, data, bytes, &written, NULL) && written == bytes) return true;
    fprintf(stderr, "Could not write the whole clip.\n");
    return false;
}

static bool submit(Sun *s, NV_ENC_PIC_PARAMS *pic) {
    Encoder *e = s->encoder;
    uint64_t until = sun_time(s) + 50000;
    NVENCSTATUS status;
    do {
        status = e->api.nvEncEncodePicture(e->session, pic);
        if (status != NV_ENC_ERR_ENCODER_BUSY) break;
        uint64_t now = sun_time(s);
        if (now >= until || !sun_wait(s, now + 500)) break;
    } while (true);
    if (status == NV_ENC_ERR_NEED_MORE_INPUT) {
        // This zero-reorder probe cannot reuse an input the driver retained.
        // Discard the session without reading an unfinished bitstream.
        e->pending = true;
        fprintf(stderr, "The driver buffered input in zero-reorder mode.\n");
        return false;
    }
    if (!nv(status, "submitting a picture")) return false;
    // We lock and consume every picture before the next submission. At EOS
    // there is no remaining output buffer whose completion we need to await.
    if (pic->encodePicFlags & NV_ENC_PIC_FLAG_EOS) return true;
    e->pending = true;
    if (WaitForSingleObject(e->event, 2000) != WAIT_OBJECT_0) {
        fprintf(stderr, "NVENC completion timed out.\n");
        return false;
    }
    e->pending = false;
    return true;
}

static bool consume(Sun *s, Frame *frame) {
    Encoder *e = s->encoder;
    NV_ENC_LOCK_BITSTREAM bitstream = {
        .version = NV_ENC_LOCK_BITSTREAM_VER, .outputBitstream = e->output, .doNotWait = 1
    };
    if (!nv(e->api.nvEncLockBitstream(e->session, &bitstream), "locking the bitstream")) return false;
    frame->ready_us = sun_time(s);
    frame->bytes = bitstream.bitstreamSizeInBytes;
    frame->idr = bitstream.pictureType == NV_ENC_PIC_TYPE_IDR;
    // The API does not define numeric hwEncodeStatus values. Completion and
    // a successful whole-picture lock are the readiness signals.
    bool ok = frame->bytes && bitstream.bitstreamBufferPtr &&
              bitstream.outputTimeStamp == frame->source_us &&
              ((e->sequence && e->sequence != s->settings.warmup) || frame->idr) &&
              (frame->idr || bitstream.pictureType == NV_ENC_PIC_TYPE_P || bitstream.pictureType == NV_ENC_PIC_TYPE_I);
    if (!ok) fprintf(stderr, "Unexpected NVENC output (type %d, %u bytes, hardware status %u).\n",
                     (int)bitstream.pictureType, frame->bytes, bitstream.hwEncodeStatus);
    if (ok && s->settings.save && e->sequence >= s->settings.warmup)
        ok = save(s, bitstream.bitstreamBufferPtr, frame->bytes);
    return nv(e->api.nvEncUnlockBitstream(e->session, e->output), "unlocking the bitstream") && ok;
}

bool encoder_frame(Sun *s, Frame *frame) {
    Encoder *e = s->encoder;
    NV_ENC_MAP_INPUT_RESOURCE map = { .version = NV_ENC_MAP_INPUT_RESOURCE_VER, .registeredResource = e->input };
    if (!nv(e->api.nvEncMapInputResource(e->session, &map), "mapping the input")) return false;
    NV_ENC_PIC_PARAMS pic = {
        .version = NV_ENC_PIC_PARAMS_VER, .pictureStruct = NV_ENC_PIC_STRUCT_FRAME,
        .inputWidth = s->mode.width, .inputHeight = s->mode.height, .bufferFmt = map.mappedBufferFmt,
        .frameIdx = e->sequence, .inputTimeStamp = frame->source_us,
        .inputBuffer = map.mappedResource, .outputBitstream = e->output, .completionEvent = e->event
    };
    if (!e->sequence || e->sequence == s->settings.warmup)
        pic.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
    bool ok = submit(s, &pic) && consume(s, frame);
    if (!e->pending && !nv(e->api.nvEncUnmapInputResource(e->session, map.mappedResource), "unmapping the input"))
        return false;
    if (ok) ++e->sequence;
    return ok;
}

bool encoder_finish(Sun *s) {
    Encoder *e = s->encoder;
    NV_ENC_PIC_PARAMS eos = {
        .version = NV_ENC_PIC_PARAMS_VER, .encodePicFlags = NV_ENC_PIC_FLAG_EOS, .completionEvent = e->event
    };
    if (e->sequence && !submit(s, &eos)) return false;
    if (s->file) {
        if (!FlushFileBuffers(s->file)) {
            fprintf(stderr, "Could not flush the clip.\n");
            return false;
        }
        CloseHandle(s->file);
        s->file = NULL;
    }
    return true;
}

void encoder_close(Sun *s) {
    Encoder *e = s->encoder;
    if (!e) return;
    if (s->file) {
        // A failed run must not leave a partial recording. Delete by handle
        // so even a subsequent change of working directory is harmless.
        FILE_DISPOSITION_INFO discard = { .DeleteFile = TRUE };
        if (!SetFileInformationByHandle(s->file, FileDispositionInfo, &discard, sizeof(discard)))
            fprintf(stderr, "Windows could not remove the incomplete clip.\n");
        CloseHandle(s->file);
        s->file = NULL;
    }
    if (e->session) {
        // If completion was lost, never recycle an in-flight resource.
        if (!e->pending) {
            NV_ENC_EVENT_PARAMS ev = { .version = NV_ENC_EVENT_PARAMS_VER, .completionEvent = e->event };
            if (e->registered) e->api.nvEncUnregisterAsyncEvent(e->session, &ev);
            if (e->output) e->api.nvEncDestroyBitstreamBuffer(e->session, e->output);
            if (e->input) e->api.nvEncUnregisterResource(e->session, e->input);
        }
        e->api.nvEncDestroyEncoder(e->session);
    }
    if (e->event) CloseHandle(e->event);
    if (e->library) FreeLibrary(e->library);
    free(e);
    s->encoder = NULL;
}
