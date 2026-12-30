// Exercise the real scheduling boundary and resource lifetimes without a
// display, a game or an NVIDIA GPU. No runtime injection path in the host.
#include "../native/windows.c"
#include "../native/encoder.c"
#include <assert.h>

static HRESULT acquire_result;
static DXGI_OUTDUPL_FRAME_INFO update;
static IDXGIResource *borrowed;
static int returned, released;

static HRESULT WINAPI acquire(IDXGIOutputDuplication *dup, UINT ms, DXGI_OUTDUPL_FRAME_INFO *info,
                              IDXGIResource **out) {
    (void)dup;
    assert(ms > 0 && ms <= 16);
    *info = update;
    *out = borrowed;
    return acquire_result;
}

static HRESULT WINAPI release_frame(IDXGIOutputDuplication *dup) {
    (void)dup;
    ++returned;
    return S_OK;
}

static HRESULT WINAPI no_texture(IDXGIResource *r, REFIID id, void **out) {
    (void)r; (void)id; (void)out;
    return E_NOINTERFACE;
}

static ULONG WINAPI release_resource(IDXGIResource *r) {
    (void)r;
    ++released;
    return 0;
}

static IDXGIOutputDuplicationVtbl methods = { .AcquireNextFrame = acquire, .ReleaseFrame = release_frame };
static IDXGIOutputDuplication source = { &methods };
static IDXGIResourceVtbl resources = { .QueryInterface = no_texture, .Release = release_resource };
static IDXGIResource surface = { &resources };

static void desktop(Sun *s) {
    assert(display_id(L"\\\\.\\DISPLAY17") == 17 && !display_id(L"\\\\.\\DISPLAY1-extra"));
    s->desktop = &source;
    borrowed = &surface;
    uint64_t end = sun_time(s) + 5000000;
    acquire_result = DXGI_ERROR_WAIT_TIMEOUT;
    assert(sun_frame(s, 0, 0, end).kind == IDLE);
    acquire_result = DXGI_ERROR_ACCESS_LOST;
    assert(sun_frame(s, 0, 0, end).kind == FAILED_FRAME);
    assert(!returned && !released);
    acquire_result = S_OK;
    assert(sun_frame(s, 0, 0, end).kind == POINTER_ONLY);
    QueryPerformanceCounter(&update.LastPresentTime);
    s->last_present = micros(s, update.LastPresentTime);
    assert(sun_frame(s, 0, 0, end).kind == STALE);
    s->last_present = 0;
    assert(sun_frame(s, 0, 0, end).kind == FAILED_FRAME);
    assert(returned == 3 && released == 3);
    s->desktop = NULL;
}

// WARP does not guarantee a video processor. When present, verify the
// conversion writes actual limited-range luma at both ends of the image.
static void conversion(Sun *s) {
    Sun c = { .device = s->device, .context = s->context, .mode = s->mode, .settings = { .fps = 120 } };
    if (!convert_open(&c)) {
        puts("SKIP WARP has no compatible BGRA to NV12 video processor");
        convert_close(&c);
        return;
    }
    ID3D11DeviceContext_CopyResource(c.context, (ID3D11Resource *)c.bgra, (ID3D11Resource *)s->bgra);
    assert(convert_frame(&c));
    D3D11_TEXTURE2D_DESC d;
    ID3D11Texture2D_GetDesc(c.nv12, &d);
    d.Usage = D3D11_USAGE_STAGING;
    d.BindFlags = 0;
    d.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *readback;
    assert(SUCCEEDED(ID3D11Device_CreateTexture2D(c.device, &d, NULL, &readback)));
    ID3D11DeviceContext_CopyResource(c.context, (ID3D11Resource *)readback, (ID3D11Resource *)c.nv12);
    D3D11_MAPPED_SUBRESOURCE pixels;
    assert(SUCCEEDED(ID3D11DeviceContext_Map(c.context, (ID3D11Resource *)readback, 0, D3D11_MAP_READ, 0, &pixels)));
    uint8_t *line = (uint8_t *)pixels.pData + 8 * pixels.RowPitch;
    assert(abs(line[8] - 16) <= 4 && abs(line[24] - 235) <= 4);
    line = (uint8_t *)pixels.pData + (d.Height - 1) * pixels.RowPitch;
    assert(line[d.Width - 1] > 24);
    ID3D11DeviceContext_Unmap(c.context, (ID3D11Resource *)readback, 0);
    ID3D11Texture2D_Release(readback);
    convert_close(&c);
    puts("PASS video processor output range and coverage");
}

// This path runs on a hosted Windows VM. Read back test pixels only here.
static void warp(Sun *s) {
    assert(SUCCEEDED(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_WARP, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        NULL, 0, D3D11_SDK_VERSION, &s->device, NULL, &s->context)));
    D3D11_TEXTURE2D_DESC d = { .Width = s->mode.width, .Height = s->mode.height, .MipLevels = 1,
        .ArraySize = 1, .SampleDesc = {1, 0}, .Format = DXGI_FORMAT_B8G8R8A8_UNORM };
    assert(SUCCEEDED(ID3D11Device_CreateTexture2D(s->device, &d, NULL, &s->bgra)));
    assert(pattern_open(s));
    d.Usage = D3D11_USAGE_STAGING;
    d.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *readback;
    assert(SUCCEEDED(ID3D11Device_CreateTexture2D(s->device, &d, NULL, &readback)));
    const UINT ids[] = {0, 1, 119, 7199};
    for (size_t i = 0; i < sizeof(ids)/sizeof(ids[0]); ++i) {
        draw(s, ids[i]);
        ID3D11DeviceContext_CopyResource(s->context, (ID3D11Resource *)readback, (ID3D11Resource *)s->bgra);
        D3D11_MAPPED_SUBRESOURCE pixels;
        assert(SUCCEEDED(ID3D11DeviceContext_Map(s->context, (ID3D11Resource *)readback, 0,
                                                D3D11_MAP_READ, 0, &pixels)));
        uint32_t *line = (uint32_t *)((uint8_t *)pixels.pData + 8 * pixels.RowPitch);
        UINT id = 0;
        for (int bit = 0; bit < 13; ++bit) id |= (line[40 + 16 * bit] & 1u) << bit;
        assert(id == ids[i] && line[8] == 0xff000000u && line[24] == 0xffffffffu);
        ID3D11DeviceContext_Unmap(s->context, (ID3D11Resource *)readback, 0);
    }
    ID3D11Texture2D_Release(readback);
    conversion(s);

    // Supply a synthetic resource through the same interface as a desktop
    // update. The duplicate owns one reference until capture returns it.
    s->desktop = &source;
    assert(SUCCEEDED(ID3D11Texture2D_QueryInterface(s->pattern, &IID_IDXGIResource, (void **)&borrowed)));
    QueryPerformanceCounter(&update.LastPresentTime);
    update.AccumulatedFrames = 3;
    Frame f = {0};
    assert(capture(s, &f, sun_time(s) + 1000000));
    assert(f.accumulated == 3 && f.source_us <= f.acquired_us && returned == 4);
    s->desktop = NULL;
    puts("PASS D3D11 WARP pattern IDs and desktop copy");
}

// Fail each stage once. Before session destruction, every resource created
// by a successful earlier stage must have been returned to the driver.
static unsigned stage, failure, live;
static NVENCSTATUS step(unsigned n) {
    assert(++stage == n);
    return stage == failure ? NV_ENC_ERR_INVALID_PARAM : NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI open_session(NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS *p, void **session) {
    assert(p->version == NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER && p->apiVersion == NVENCAPI_VERSION);
    assert(p->deviceType == NV_ENC_DEVICE_TYPE_DIRECTX && p->device == &live);
    NVENCSTATUS status = step(1);
    if (!status) { *session = &live; live = 1; }
    return status;
}
static NVENCSTATUS NVENCAPI caps(void *session, GUID codec, NV_ENC_CAPS_PARAM *p, int *value) {
    assert(session == &live && IsEqualGUID(&codec, &NV_ENC_CODEC_HEVC_GUID));
    assert(p->version == NV_ENC_CAPS_PARAM_VER);
    *value = 1;
    if (p->capsToQuery == NV_ENC_CAPS_ASYNC_ENCODE_SUPPORT) return step(2);
    assert(p->capsToQuery == NV_ENC_CAPS_SUPPORT_CUSTOM_VBV_BUF_SIZE);
    return step(3);
}
static NVENCSTATUS NVENCAPI preset(void *session, GUID codec, GUID id, NV_ENC_TUNING_INFO tune,
                                 NV_ENC_PRESET_CONFIG *p) {
    assert(session == &live && IsEqualGUID(&codec, &NV_ENC_CODEC_HEVC_GUID));
    assert(IsEqualGUID(&id, &NV_ENC_PRESET_P1_GUID) && tune == NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY);
    assert(p->version == NV_ENC_PRESET_CONFIG_VER && p->presetCfg.version == NV_ENC_CONFIG_VER);
    return step(4);
}
static NVENCSTATUS NVENCAPI initialize(void *session, NV_ENC_INITIALIZE_PARAMS *p) {
    assert(session == &live && p->version == NV_ENC_INITIALIZE_PARAMS_VER);
    assert(p->encodeWidth == 3840 && p->encodeHeight == 2160 && p->frameRateNum == 120 && p->frameRateDen == 1);
    assert(p->enablePTD && p->enableEncodeAsync && p->encodeConfig->rcParams.averageBitRate == 7000000);
    return step(5);
}
static NVENCSTATUS NVENCAPI register_surface(void *session, NV_ENC_REGISTER_RESOURCE *p) {
    assert(session == &live && p->version == NV_ENC_REGISTER_RESOURCE_VER && p->resourceToRegister == &live);
    assert(p->bufferFormat == NV_ENC_BUFFER_FORMAT_NV12 && p->resourceType == NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX);
    NVENCSTATUS status = step(6);
    if (!status) { p->registeredResource = &live; live |= 2; }
    return status;
}
static NVENCSTATUS NVENCAPI create_output(void *session, NV_ENC_CREATE_BITSTREAM_BUFFER *p) {
    assert(session == &live && p->version == NV_ENC_CREATE_BITSTREAM_BUFFER_VER);
    NVENCSTATUS status = step(7);
    if (!status) { p->bitstreamBuffer = &stage; live |= 4; }
    return status;
}
static NVENCSTATUS NVENCAPI register_event(void *session, NV_ENC_EVENT_PARAMS *p) {
    assert(session == &live && p->version == NV_ENC_EVENT_PARAMS_VER && p->completionEvent);
    NVENCSTATUS status = step(8);
    if (!status) live |= 8;
    return status;
}
static NVENCSTATUS NVENCAPI drop_event(void *session, NV_ENC_EVENT_PARAMS *p) {
    assert(session == &live && p->completionEvent && live == 15);
    live &= ~8u;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI drop_resource(void *session, void *resource) {
    assert(session == &live && (resource == &live || resource == &stage));
    unsigned mask = resource == &live ? 2 : 4;
    assert(live & mask);
    live &= ~mask;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI close_session(void *session) {
    assert(session == &live && live == 1);
    live = 0;
    return NV_ENC_SUCCESS;
}
static void configuration(void) {
    Sun s = { .mode = { .width = 3840, .height = 2160 },
              .settings = { .fps = 120, .mbps = 7, .hevc = 1 },
              .device = (ID3D11Device *)&live, .nv12 = (ID3D11Texture2D *)&live };
    for (failure = 1; failure <= 9; ++failure) {
        stage = 0;
        s.encoder = calloc(1, sizeof(*s.encoder));
        assert(s.encoder);
        s.encoder->api = (NV_ENCODE_API_FUNCTION_LIST){
            .nvEncOpenEncodeSessionEx = open_session, .nvEncGetEncodeCaps = caps,
            .nvEncGetEncodePresetConfigEx = preset, .nvEncInitializeEncoder = initialize,
            .nvEncRegisterResource = register_surface, .nvEncCreateBitstreamBuffer = create_output,
            .nvEncRegisterAsyncEvent = register_event, .nvEncUnregisterAsyncEvent = drop_event,
            .nvEncDestroyBitstreamBuffer = drop_resource, .nvEncUnregisterResource = drop_resource,
            .nvEncDestroyEncoder = close_session
        };
        assert(configure(s.encoder, &s) == (failure == 9));
        assert(stage == (failure < 9 ? failure : 8));
        encoder_close(&s);
        assert(!live && !s.encoder);
    }
    puts("PASS NVENC configuration and cleanup at all eight driver steps");
}

enum Fault { NONE, BUSY, WRONG_TIME, LOST_EVENT, DEVICE_LOST, BUFFERED, EMPTY };
static enum Fault fault;
static bool mapped, locked, finished, requested_idr;
static uint64_t pts;
static unsigned submits, locks, unmaps, destroys;

static NVENCSTATUS NVENCAPI map_input(void *session, NV_ENC_MAP_INPUT_RESOURCE *map) {
    assert(!mapped && !locked && map->registeredResource == session);
    mapped = true;
    map->mappedResource = session;
    map->mappedBufferFmt = NV_ENC_BUFFER_FORMAT_NV12;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI encode(void *session, NV_ENC_PIC_PARAMS *pic) {
    if (pic->encodePicFlags & NV_ENC_PIC_FLAG_EOS) {
        assert(!mapped && !locked);
        finished = true;
        return NV_ENC_SUCCESS; // No more pictures and no more completion events.
    } else {
        assert(mapped && !locked && pic->inputBuffer == session && pic->outputBitstream == session);
        assert(pic->bufferFmt == NV_ENC_BUFFER_FORMAT_NV12);
        if (fault == BUSY) { fault = NONE; return NV_ENC_ERR_ENCODER_BUSY; }
        if (fault == DEVICE_LOST) return NV_ENC_ERR_DEVICE_NOT_EXIST;
        if (fault == BUFFERED) return NV_ENC_ERR_NEED_MORE_INPUT;
        ++submits;
        pts = pic->inputTimeStamp;
        requested_idr = (pic->encodePicFlags & NV_ENC_PIC_FLAG_FORCEIDR) != 0;
        if (requested_idr) assert(pic->encodePicFlags & NV_ENC_PIC_FLAG_OUTPUT_SPSPPS);
        if (fault == LOST_EVENT) return NV_ENC_SUCCESS;
    }
    assert(SetEvent(pic->completionEvent));
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI lock(void *session, NV_ENC_LOCK_BITSTREAM *out) {
    static uint8_t data[] = {0, 0, 0, 1, 0x65};
    assert(mapped && !locked && out->outputBitstream == session);
    locked = true;
    ++locks;
    out->bitstreamBufferPtr = data;
    out->hwEncodeStatus = 2;
    out->bitstreamSizeInBytes = fault == EMPTY ? 0 : sizeof(data);
    out->outputTimeStamp = pts + (fault == WRONG_TIME);
    out->pictureType = requested_idr ? NV_ENC_PIC_TYPE_IDR : NV_ENC_PIC_TYPE_P;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI unlock(void *session, NV_ENC_OUTPUT_PTR output) {
    assert(locked && mapped && session == output);
    locked = false;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI unmap(void *session, NV_ENC_INPUT_PTR input) {
    assert(!locked && mapped && session == input);
    mapped = false;
    ++unmaps;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI release_buffer(void *session, void *buffer) {
    assert(!locked && !mapped && session == buffer);
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI destroy(void *session) {
    assert(!locked && session);
    ++destroys;
    mapped = false;
    return NV_ENC_SUCCESS;
}

static void setup(Sun *s, enum Fault error) {
    fault = error;
    Encoder *e = calloc(1, sizeof(*e));
    assert(e);
    s->encoder = e;
    e->session = e->input = e->output = e;
    e->event = CreateEventW(NULL, FALSE, FALSE, NULL);
    assert(e->event);
    e->api = (NV_ENCODE_API_FUNCTION_LIST){
        .nvEncMapInputResource = map_input, .nvEncEncodePicture = encode,
        .nvEncLockBitstream = lock, .nvEncUnlockBitstream = unlock, .nvEncUnmapInputResource = unmap,
        .nvEncDestroyBitstreamBuffer = release_buffer, .nvEncUnregisterResource = release_buffer,
        .nvEncDestroyEncoder = destroy
    };
}

static void encoder(Sun *s) {
    for (UINT hevc = 0; hevc < 2; ++hevc) {
        NV_ENC_CONFIG c = {0};
        low_delay(&c, (Settings){ .mbps = 7, .fps = 120, .hevc = hevc });
        assert(c.frameIntervalP == 1 && c.rcParams.zeroReorderDelay && !c.rcParams.enableLookahead);
        assert(c.rcParams.vbvBufferSize == 58334 && c.rcParams.rateControlMode == NV_ENC_PARAMS_RC_CBR);
        assert(hevc ? c.encodeCodecConfig.hevcConfig.repeatSPSPPS : c.encodeCodecConfig.h264Config.repeatSPSPPS);
    }
    setup(s, BUSY);
    Frame f = {0};
    for (UINT i = 1; i <= 10000; ++i) {
        f.source_us = i;
        assert(encoder_frame(s, &f));
        assert(f.bytes == 5 && f.idr == (i == 1) && !mapped && !locked);
    }
    assert(encoder_finish(s) && finished && submits == 10000 && locks == submits && unmaps == submits);
    encoder_close(s);
    for (int error = WRONG_TIME; error <= EMPTY; ++error) {
        setup(s, (enum Fault)error);
        assert(!encoder_frame(s, &f) && !locked);
        assert(mapped == (error == LOST_EVENT || error == BUFFERED));
        encoder_close(s);
    }
    assert(destroys == 6);
    puts("PASS 10000 driver lifetimes, retry, invalid output, device loss and timeout");
}

// Only ever run in a new directory. Exercise creation, failure cleanup and
// collision behavior using the driver double, never a real desktop.
static void recording(Sun *s) {
    WCHAR dir[MAX_PATH], name[MAX_PATH], original[MAX_PATH];
    assert(GetCurrentDirectoryW(MAX_PATH, original) < MAX_PATH);
    assert(GetTempPathW(MAX_PATH, dir) < MAX_PATH);
    assert(GetTempFileNameW(dir, L"sun", 0, name) && DeleteFileW(name));
    assert(CreateDirectoryW(name, NULL) && SetCurrentDirectoryW(name));
    s->settings.save = 1;
    Frame f = { .source_us = 123 };
    setup(s, NONE);
    assert(encoder_frame(s, &f));
    encoder_close(s);
    assert(GetFileAttributesW(L"bloodsun.h264") == INVALID_FILE_ATTRIBUTES);
    setup(s, NONE);
    s->settings.warmup = 8;
    for (unsigned i = 0; i < 8; ++i) {
        assert(encoder_frame(s, &f) && !s->file && f.idr == (i == 0));
    }
    assert(encoder_frame(s, &f) && f.idr && encoder_finish(s));
    s->settings.warmup = 0;
    encoder_close(s);
    setup(s, NONE);
    assert(!encoder_frame(s, &f));
    encoder_close(s);
    WIN32_FILE_ATTRIBUTE_DATA data;
    assert(GetFileAttributesExW(L"bloodsun.h264", GetFileExInfoStandard, &data));
    assert(data.nFileSizeLow == 5 && DeleteFileW(L"bloodsun.h264"));
    assert(SetCurrentDirectoryW(original) && RemoveDirectoryW(name));
    puts("PASS explicit recording, partial cleanup and no overwrite");
}

int main(int argc, char **argv) {
    Sun *s = calloc(1, sizeof(*s));
    LARGE_INTEGER rate;
    QueryPerformanceFrequency(&rate);
    s->frequency = rate.QuadPart;
    s->mode = (Mode){ .width = 3840, .height = 2160 };
    s->timer = CreateWaitableTimerW(NULL, FALSE, NULL);
    assert(s->timer);
    desktop(s);
    configuration();
    encoder(s);
    recording(s);
    if (argc == 2 && !strcmp(argv[1], "--warp")) warp(s);
    sun_close(s);
    return 0;
}
