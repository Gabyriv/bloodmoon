// Keep both the desktop and the test pattern on the selected GPU. Convert
// full-range SDR BGRA into limited-range BT.709 NV12 without resizing.
#include "gpu.h"

bool convert_open(Sun *s) {
    ID3D11VideoDevice *device = NULL;
    ID3D11VideoProcessorEnumerator *formats = NULL;
    bool ok = false;
    D3D11_TEXTURE2D_DESC texture = {
        .Width = s->mode.width, .Height = s->mode.height,
        .MipLevels = 1, .ArraySize = 1, .Format = DXGI_FORMAT_B8G8R8A8_UNORM,
        .SampleDesc = {1, 0}, .Usage = D3D11_USAGE_DEFAULT, .BindFlags = D3D11_BIND_RENDER_TARGET
    };
    if (!checked(ID3D11Device_CreateTexture2D(s->device, &texture, NULL, &s->bgra), "BGRA texture")) return false;
    texture.Format = DXGI_FORMAT_NV12;
    if (!checked(ID3D11Device_CreateTexture2D(s->device, &texture, NULL, &s->nv12), "NV12 texture")) return false;
    if (!checked(ID3D11Device_QueryInterface(s->device, &IID_ID3D11VideoDevice, (void **)&device),
                 "D3D11 video device")) return false;
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content = {
        .InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
        .InputFrameRate = {s->settings.fps, 1}, .OutputFrameRate = {s->settings.fps, 1},
        .InputWidth = texture.Width, .InputHeight = texture.Height,
        .OutputWidth = texture.Width, .OutputHeight = texture.Height,
        .Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL
    };
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC in = { .ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D };
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out = { .ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D };
    if (!checked(ID3D11DeviceContext_QueryInterface(s->context, &IID_ID3D11VideoContext, (void **)&s->video),
                 "D3D11 video context") ||
        !checked(ID3D11VideoDevice_CreateVideoProcessorEnumerator(device, &content, &formats),
                 "Video processor formats") ||
        !checked(ID3D11VideoDevice_CreateVideoProcessor(device, formats, 0, &s->processor), "Video processor") ||
        !checked(ID3D11VideoDevice_CreateVideoProcessorInputView(device, (ID3D11Resource *)s->bgra,
                 formats, &in, &s->input), "Video input view") ||
        !checked(ID3D11VideoDevice_CreateVideoProcessorOutputView(device, (ID3D11Resource *)s->nv12,
                 formats, &out, &s->output), "Video output view")) goto done;
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb = {
        .Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255
    };
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE yuv = {
        .YCbCr_Matrix = 1, .Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235
    };
    // The D3D11 stream destination defaults to an empty rectangle.
    RECT full = { 0, 0, (LONG)texture.Width, (LONG)texture.Height };
    ID3D11VideoContext_VideoProcessorSetStreamSourceRect(s->video, s->processor, 0, TRUE, &full);
    ID3D11VideoContext_VideoProcessorSetStreamDestRect(s->video, s->processor, 0, TRUE, &full);
    ID3D11VideoContext_VideoProcessorSetOutputTargetRect(s->video, s->processor, TRUE, &full);
    ID3D11VideoContext_VideoProcessorSetStreamAutoProcessingMode(s->video, s->processor, 0, FALSE);
    ID3D11VideoContext_VideoProcessorSetStreamFrameFormat(s->video, s->processor, 0,
                                                        D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    ID3D11VideoContext_VideoProcessorSetStreamColorSpace(s->video, s->processor, 0, &rgb);
    ID3D11VideoContext_VideoProcessorSetOutputColorSpace(s->video, s->processor, &yuv);
    ok = true;
done:
    if (formats) ID3D11VideoProcessorEnumerator_Release(formats);
    ID3D11VideoDevice_Release(device);
    return ok;
}

bool convert_frame(Sun *s) {
    D3D11_VIDEO_PROCESSOR_STREAM stream = { .Enable = TRUE, .pInputSurface = s->input };
    return checked(ID3D11VideoContext_VideoProcessorBlt(s->video, s->processor, s->output, 0, 1, &stream),
                   "BGRA to NV12 conversion");
}

void convert_close(Sun *s) {
    if (s->output) ID3D11VideoProcessorOutputView_Release(s->output);
    if (s->input) ID3D11VideoProcessorInputView_Release(s->input);
    if (s->processor) ID3D11VideoProcessor_Release(s->processor);
    if (s->video) ID3D11VideoContext_Release(s->video);
    if (s->nv12) ID3D11Texture2D_Release(s->nv12);
    if (s->bgra) ID3D11Texture2D_Release(s->bgra);
}
