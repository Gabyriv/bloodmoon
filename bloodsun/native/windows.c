#include "gpu.h"
#include "pattern.h"
#include <appmodel.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

// Only packaged, interactive launches get a prompt. A pipe or redirected
// file must never start a trial or cause a script to wait for input.
int32_t sun_console(void) {
    UINT32 size = 0;
    if (GetCurrentPackageFullName(&size, NULL) != ERROR_INSUFFICIENT_BUFFER) return 0;
    if (!GetStdHandle(STD_INPUT_HANDLE) && !GetStdHandle(STD_OUTPUT_HANDLE)) {
        if (!AllocConsole()) return 0;
    }
    DWORD mode;
    return GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode) &&
           GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &mode);
}

// The GDI display number belongs to the selected output, even on PCs with
// multiple adapters. Never choose a different monitor if a number disappears.
static uint32_t display_id(const WCHAR *name) {
    const WCHAR prefix[] = L"\\\\.\\DISPLAY";
    const size_t n = wcslen(prefix);
    if (wcsncmp(name, prefix, n) || name[n] < L'1' || name[n] > L'9') return 0;
    WCHAR *end;
    unsigned long id = wcstoul(name + n, &end, 10);
    return !*end && id <= 65535 ? id : 0;
}

static bool supported(const DXGI_OUTPUT_DESC1 *d) {
    return d->Rotation == DXGI_MODE_ROTATION_IDENTITY &&
           d->ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
}

static bool make_device(Sun *s, IDXGIAdapter1 *adapter, IDXGIOutput *output) {
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice((IDXGIAdapter *)adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL,
        D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT, &level, 1,
        D3D11_SDK_VERSION, &s->device, NULL, &s->context);
    if (!checked(hr, "Creating the NVIDIA D3D11 device")) return false;
    if (!output) {
        s->mode.height = s->settings.pattern_height;
        s->mode.width = s->mode.height * 16 / 9;
        return true;
    }
    IDXGIOutput1 *source = NULL;
    if (!checked(IDXGIOutput_QueryInterface(output, &IID_IDXGIOutput1, (void **)&source),
                 "Desktop Duplication support")) return false;
    hr = IDXGIOutput1_DuplicateOutput(source, (IUnknown *)s->device, &s->desktop);
    IDXGIOutput1_Release(source);
    if (!checked(hr, "Duplicating the selected desktop")) return false;
    DXGI_OUTDUPL_DESC dup;
    IDXGIOutputDuplication_GetDesc(s->desktop, &dup);
    s->mode = (Mode){ dup.ModeDesc.Width, dup.ModeDesc.Height,
                      dup.ModeDesc.RefreshRate.Numerator, dup.ModeDesc.RefreshRate.Denominator };
    if (dup.Rotation != DXGI_MODE_ROTATION_IDENTITY ||
        s->mode.width == 0 || s->mode.height == 0 || (s->mode.width | s->mode.height) & 1) {
        fprintf(stderr, "Capture requires unrotated SDR with even dimensions.\n");
        return false;
    }
    return true;
}

static bool inspect_output(IDXGIOutput *output, DXGI_OUTPUT_DESC1 *desc) {
    IDXGIOutput6 *details = NULL;
    if (FAILED(IDXGIOutput_QueryInterface(output, &IID_IDXGIOutput6, (void **)&details))) return false;
    HRESULT hr = IDXGIOutput6_GetDesc1(details, desc);
    IDXGIOutput6_Release(details);
    return SUCCEEDED(hr) && desc->AttachedToDesktop;
}

// A null host lists outputs without creating any capture device.
static bool select_gpu(Sun *s) {
    IDXGIFactory1 *factory = NULL;
    if (!checked(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory), "Creating DXGI factory")) return false;
    // GetDesc1 otherwise reports logical pixels on a scaled desktop.
    DPI_AWARENESS_CONTEXT previous = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    bool found = false, done = false;
    for (UINT i = 0; !done; ++i) {
        IDXGIAdapter1 *adapter = NULL;
        HRESULT hr = IDXGIFactory1_EnumAdapters1(factory, i, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND) break;
        if (!checked(hr, "Enumerating adapters")) { found = false; break; }
        DXGI_ADAPTER_DESC1 desc;
        if (FAILED(IDXGIAdapter1_GetDesc1(adapter, &desc)) || desc.VendorId != 0x10de ||
            (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
            IDXGIAdapter1_Release(adapter);
            continue;
        }
        if (s && s->settings.pattern_height) {
            found = make_device(s, adapter, NULL);
            done = true;
        }
        for (UINT j = 0; !done; ++j) {
            IDXGIOutput *output = NULL;
            hr = IDXGIAdapter1_EnumOutputs(adapter, j, &output);
            if (hr == DXGI_ERROR_NOT_FOUND) break;
            if (!checked(hr, "Enumerating displays")) { done = true; found = false; break; }
            DXGI_OUTPUT_DESC1 d;
            uint32_t id = inspect_output(output, &d) ? display_id(d.DeviceName) : 0;
            if (id && !s) {
                RECT r = d.DesktopCoordinates;
                printf("Display %u  %ldx%ld  %s\n", id, r.right - r.left, r.bottom - r.top,
                       supported(&d) ? "SDR" : "unsupported color space or rotation");
                found = true;
            } else if (s && id && id == s->settings.display) {
                done = true;
                if (supported(&d)) found = make_device(s, adapter, output);
                else fprintf(stderr, "Select an unrotated SDR output.\n");
            }
            IDXGIOutput_Release(output);
        }
        IDXGIAdapter1_Release(adapter);
    }
    if (previous) SetThreadDpiAwarenessContext(previous);
    IDXGIFactory1_Release(factory);
    if (!found && !done) fprintf(stderr, "No matching NVIDIA adapter or attached display.\n");
    return found;
}

int32_t sun_list(void) { return select_gpu(NULL); }

// Generate the background once. Copy two moving regions on the GPU per tick.
// A 16-cell marker makes repeated, dropped and reordered frames observable
// after lossy decode. Only the synthetic source has a marker.
static bool pattern_open(Sun *s) {
    UINT w = s->mode.width, h = s->mode.height;
    uint32_t *pixels = malloc((size_t)w * h * sizeof(*pixels));
    if (!pixels) return false;
    background(pixels, w, h);
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(s->bgra, &desc);
    desc.BindFlags = 0;
    D3D11_SUBRESOURCE_DATA data = { .pSysMem = pixels, .SysMemPitch = w * 4 };
    HRESULT hr = ID3D11Device_CreateTexture2D(s->device, &desc, &data, &s->pattern);
    free(pixels);
    return checked(hr, "Creating the test pattern");
}

static void draw(Sun *s, uint32_t tick) {
    UINT w = s->mode.width, h = s->mode.height, shift = tick * 7 % w;
    D3D11_BOX box = { shift, 0, 0, w, h, 1 };
    ID3D11Resource *dst = (ID3D11Resource *)s->bgra, *src = (ID3D11Resource *)s->pattern;
    ID3D11DeviceContext_CopySubresourceRegion(s->context, dst, 0, 0, 0, 0, src, 0, &box);
    if (shift) {
        box.left = 0;
        box.right = shift;
        ID3D11DeviceContext_CopySubresourceRegion(s->context, dst, 0, w - shift, 0, 0, src, 0, &box);
    }
    uint32_t marker[16][256];
    frame_id(marker, tick);
    box = (D3D11_BOX){ 0, 0, 0, 256, 16, 1 };
    ID3D11DeviceContext_UpdateSubresource(s->context, dst, 0, &box, marker, sizeof(marker[0]), 0);
}

static uint64_t micros(Sun *s, LARGE_INTEGER value) {
    uint64_t ticks = (uint64_t)value.QuadPart;
    return ticks / s->frequency * 1000000 + ticks % s->frequency * 1000000 / s->frequency;
}

uint64_t sun_time(Sun *s) {
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return micros(s, now);
}

int32_t sun_wait(Sun *s, uint64_t until) {
    uint64_t now = sun_time(s);
    if (now >= until) return 1;
    LARGE_INTEGER relative;
    relative.QuadPart = -(LONGLONG)((until - now) * 10);
    if (!SetWaitableTimer(s->timer, &relative, 0, NULL, NULL, FALSE) ||
        WaitForSingleObject(s->timer, 1000) != WAIT_OBJECT_0) {
        fprintf(stderr, "The frame timer failed.\n");
        return 0;
    }
    return 1;
}

// The duplicated surface is borrowed only long enough to queue the copy.
// Pointer-only updates and repeated presents never enter the encoder.
static bool capture(Sun *s, Frame *f, uint64_t end) {
    uint64_t now = sun_time(s);
    if (now >= end) return false;
    UINT wait = (UINT)((end - now + 999) / 1000);
    DXGI_OUTDUPL_FRAME_INFO info;
    IDXGIResource *resource = NULL;
    HRESULT hr = IDXGIOutputDuplication_AcquireNextFrame(s->desktop, wait > 16 ? 16 : wait, &info, &resource);
    if (hr == DXGI_ERROR_WAIT_TIMEOUT) return false;
    if (!checked(hr, "Acquiring the next desktop frame")) { f->kind = FAILED_FRAME; return false; }
    f->acquired_us = sun_time(s);
    f->source_us = micros(s, info.LastPresentTime);
    f->accumulated = info.AccumulatedFrames;
    bool copied = false;
    if (f->acquired_us < end) {
        if (!info.LastPresentTime.QuadPart) f->kind = POINTER_ONLY;
        else if (f->source_us <= s->last_present) f->kind = STALE;
        else {
            ID3D11Texture2D *surface = NULL;
            if (checked(IDXGIResource_QueryInterface(resource, &IID_ID3D11Texture2D, (void **)&surface),
                        "Reading the desktop surface")) {
                D3D11_TEXTURE2D_DESC d;
                ID3D11Texture2D_GetDesc(surface, &d);
                if (d.Width == s->mode.width && d.Height == s->mode.height &&
                    d.Format == DXGI_FORMAT_B8G8R8A8_UNORM && d.SampleDesc.Count == 1) {
                    ID3D11DeviceContext_CopyResource(s->context, (ID3D11Resource *)s->bgra, (ID3D11Resource *)surface);
                    s->last_present = f->source_us;
                    copied = true;
                } else fprintf(stderr, "Desktop format changed. Restart capture.\n");
                ID3D11Texture2D_Release(surface);
            }
            if (!copied) f->kind = FAILED_FRAME;
        }
    }
    IDXGIResource_Release(resource);
    if (!checked(IDXGIOutputDuplication_ReleaseFrame(s->desktop), "Releasing desktop frame")) {
        f->kind = FAILED_FRAME;
        return false;
    }
    return copied;
}

Frame sun_frame(Sun *s, uint32_t tick, uint64_t instant, uint64_t end) {
    Frame f = {0};
    if (s->desktop) {
        if (!capture(s, &f, end)) return f;
    } else {
        // Use the timestamp that selected the marker, including the cost of
        // any preemption between scheduling and drawing the synthetic frame.
        if (sun_time(s) >= end) return f;
        f.source_us = f.acquired_us = instant;
        draw(s, tick);
    }
    f.kind = convert_frame(s) && encoder_frame(s, &f) ? ENCODED : FAILED_FRAME;
    return f;
}

Mode sun_mode(Sun *s) { return s->mode; }

Sun *sun_open(Settings settings) {
    Sun *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->settings = settings;
    LARGE_INTEGER rate;
    QueryPerformanceFrequency(&rate);
    s->frequency = (uint64_t)rate.QuadPart;
    s->timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                      TIMER_MODIFY_STATE | SYNCHRONIZE);
    if (!s->timer) fprintf(stderr, "Windows high-resolution frame timer unavailable.\n");
    if (!s->timer || !select_gpu(s) || !convert_open(s) ||
        (!s->desktop && !pattern_open(s)) || !encoder_open(s)) {
        sun_close(s);
        return NULL;
    }
    return s;
}

int32_t sun_finish(Sun *s) { return encoder_finish(s); }

void sun_close(Sun *s) {
    encoder_close(s);
    if (s->pattern) ID3D11Texture2D_Release(s->pattern);
    convert_close(s);
    if (s->desktop) IDXGIOutputDuplication_Release(s->desktop);
    if (s->context) ID3D11DeviceContext_Release(s->context);
    if (s->device) ID3D11Device_Release(s->device);
    if (s->timer) CloseHandle(s->timer);
    free(s);
}
