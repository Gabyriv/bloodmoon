#ifndef BLOODSUN_GPU_H
#define BLOODSUN_GPU_H
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0a00
#endif
#ifndef WINVER
#define WINVER _WIN32_WINNT
#endif
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_6.h>
#include <stdbool.h>
#include <stdio.h>
#include "host.h"

typedef struct Encoder Encoder;
struct Sun {
    Settings settings;
    Mode mode;
    uint64_t frequency, last_present;
    HANDLE timer, file;
    IDXGIOutputDuplication *desktop;
    ID3D11Device *device;
    ID3D11DeviceContext *context;
    ID3D11Texture2D *pattern, *bgra, *nv12;
    ID3D11VideoContext *video;
    ID3D11VideoProcessor *processor;
    ID3D11VideoProcessorInputView *input;
    ID3D11VideoProcessorOutputView *output;
    Encoder *encoder;
};

static inline bool checked(HRESULT hr, const char *operation) {
    if (SUCCEEDED(hr)) return true;
    fprintf(stderr, "%s failed (0x%08lx).%s\n", operation, (unsigned long)hr,
        hr == DXGI_ERROR_ACCESS_LOST ? " The desktop changed. List displays and restart capture." : "");
    return false;
}

bool convert_open(Sun *s);
bool convert_frame(Sun *s);
void convert_close(Sun *s);
bool encoder_open(Sun *s);
bool encoder_frame(Sun *s, Frame *frame);
bool encoder_finish(Sun *s);
void encoder_close(Sun *s);
#endif
