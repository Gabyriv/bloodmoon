#import "callback.h"
#import "video.h"
#include <pthread.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

// A blocking GPU readback is intentional for this offline test only.
static int verify_pattern(id<MTLTexture> texture) {
    if (texture.width != 64 || texture.height != 64) return -1;
    const NSUInteger stride = 256;
    id<MTLBuffer> bytes = [texture.device newBufferWithLength:stride * 64
                                                     options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [texture.device newCommandQueue];
    id<MTLCommandBuffer> command = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    if (!bytes || !blit) return -1;
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1)
                 toBuffer:bytes destinationOffset:0 destinationBytesPerRow:stride
       destinationBytesPerImage:stride * 64];
    [blit endEncoding];
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted) return -1;

    const uint8_t *luma = bytes.contents;
    for (int y = 0; y < 64; y++) {
        for (int x = 0; x < 64; x++) {
            const int expected = x >= 16 && y >= 32 ? 235 : 16;
            if (luma[y * stride + x] != expected) {
                fprintf(stderr, "Luma at (%d,%d): expected %d, got %d\n",
                        x, y, expected, luma[y * stride + x]);
                return -1;
            }
        }
    }
    return 0;
}

static int map_luma(CVPixelBufferRef image) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || CVPixelBufferGetWidth(image) != 64 || CVPixelBufferGetHeight(image) != 64 ||
        CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
        return -1;
    }

    CVMetalTextureCacheRef cache = NULL;
    CVReturn status = CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &cache);
    if (status) return status;

    CVMetalTextureRef view = NULL;
    status = CVMetalTextureCacheCreateTextureFromImage(NULL, cache, image, NULL,
                                                       MTLPixelFormatR8Unorm, 64, 64, 0, &view);
    if (!status) {
        status = verify_pattern(CVMetalTextureGetTexture(view));
        CFRelease(view);
    }
    CFRelease(cache);
    return status;
}

static int checkH264(void) {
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
    return bm_submit_decode_unit(&unit);
}

// Single gray 10-bit 4:2:0 keyframes generated from FFmpeg's color filter.
// HEVC uses libx265 at 128x128 with info=0. AV1 uses libsvtav1 at 3840x2160
// with pred-struct=1. Both encode 505 in the upper ten bits of each luma word.
static uint8_t hevc[] = {
    0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00,
    0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x3c, 0xba, 0x02, 0x40, 0x00, 0x00, 0x00, 0x01,
    0x42, 0x01, 0x01, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03,
    0x00, 0x3c, 0xa0, 0x10, 0x20, 0x20, 0x4d, 0x96, 0xe9, 0x29, 0x30, 0xbc, 0x05, 0xa8, 0x10, 0x10,
    0x48, 0x20, 0x00, 0x00, 0x03, 0x00, 0x20, 0x00, 0x00, 0x07, 0x81, 0x00, 0x00, 0x00, 0x01, 0x44,
    0x01, 0xc0, 0x71, 0x83, 0x12, 0x00, 0x00, 0x01, 0x28, 0x01, 0xad, 0xc8, 0xf4, 0x70, 0xc7, 0xa7,
    0x86, 0x35, 0xfb, 0xcb, 0xe8, 0x12, 0xc4, 0x6e, 0xed, 0x20, 0x07, 0x27, 0x5d, 0xd9, 0x09, 0x64,
    0x0d, 0xf0,
};
static uint8_t av1[] = {
    0x12, 0x00, 0x0a, 0x0f, 0x02, 0x00, 0x00, 0x72, 0x57, 0x7d, 0xff, 0x0d, 0xe2, 0x57, 0xca, 0x81,
    0x01, 0x04, 0x82, 0x32, 0x2b, 0x10, 0x00, 0x86, 0xc0, 0x08, 0x20, 0x41, 0x00, 0x00, 0x00, 0x00,
    0xed, 0x08, 0x76, 0xf9, 0xb6, 0x69, 0xc0, 0x9b, 0x71, 0x75, 0x77, 0x52, 0x9d, 0xef, 0xc1, 0x67,
    0x0c, 0x81, 0xba, 0x66, 0xf6, 0x7e, 0xf8, 0xef, 0x95, 0x6b, 0x4c, 0x96, 0xa1, 0x00, 0xc6, 0x38,
};

static int sendTenBit(int format, bool hdr) {
    bool isAV1 = format == VIDEO_FORMAT_AV1_MAIN10;
    char *data = (char *)(isAV1 ? av1 : hevc);
    int length = isAV1 ? sizeof(av1) : sizeof(hevc);
    LENTRY tail = {NULL, data + 5, length - 5, BUFFER_TYPE_PICDATA};
    LENTRY head = {&tail, data, 5, BUFFER_TYPE_PICDATA};
    DECODE_UNIT unit = {.frameType = FRAME_TYPE_IDR, .fullLength = length, .bufferList = &head, .hdrActive = hdr};
    return bm_submit_decode_unit(&unit);
}

static void *deliver(void *context) {
    STREAM_CONFIGURATION *config = context;
    int format = config->supportedVideoFormats;
    int status = bm_video_setup(format, config->width, config->height, config->fps, config, 0);
    if (!status) {
        if (format == VIDEO_FORMAT_H264) status = checkH264();
        else {
            // Simulate a refresh that spans two decoded frames. Only the
            // newest one should reach the consumer, with its own HDR state.
            status = sendTenBit(format, false);
            if (!status) status = sendTenBit(format, true);
        }
    }
    bm_video_reset();
    return (void *)(intptr_t)status;
}

static bool checkTenBit(CMSampleBufferRef sample, int width, int height) {
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    CMFormatDescriptionRef desc = CMSampleBufferGetFormatDescription(sample);
    CFTypeRef transfer = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_TransferFunction);
    if (!transfer || !CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ||
        CVPixelBufferGetWidth(image) != (size_t)width || CVPixelBufferGetHeight(image) != (size_t)height ||
        CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) return false;
    uint16_t *luma = CVPixelBufferGetBaseAddressOfPlane(image, 0);
    bool ok = luma && (luma[0] >> 6) == 505;
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return ok;
}

static int probe(int format, int width, int height) {
    STREAM_CONFIGURATION config = {.width = width, .height = height, .fps = 120, .supportedVideoFormats = format};
    void *result;
    pthread_t thread;
    if (pthread_create(&thread, NULL, deliver, &config) || pthread_join(thread, &result)) return -1;
    CMSampleBufferRef sample = bm_video_take();
    if (!sample) return -1;
    bool ok = !result && (format == VIDEO_FORMAT_H264 ? map_luma(CMSampleBufferGetImageBuffer(sample)) == 0 :
        checkTenBit(sample, width, height));
    CFRelease(sample);
    return ok ? 0 : -1;
}

int bm_run_callback(void) {
    @autoreleasepool {
        if (probe(VIDEO_FORMAT_H264, 64, 64)) return -1;
        if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
            if (probe(VIDEO_FORMAT_H265_MAIN10, 128, 128)) return -1;
            puts("PASS: HEVC Main 10 hardware decode and HDR metadata");
        }
        if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
            if (probe(VIDEO_FORMAT_AV1_MAIN10, 3840, 2160)) return -1;
            puts("PASS: 4K AV1 Main 10 hardware decode and HDR metadata");
        } else puts("SKIP: AV1 hardware decode unavailable");
        return 0;
    }
}
