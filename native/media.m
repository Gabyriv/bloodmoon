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

int bm_probe_media(const uint8_t *sps, size_t sps_length, const uint8_t *pps, size_t pps_length,
                   const uint8_t *nal, size_t length) {
    enum { fixtureSize = 26 };
    if (!nal || length != fixtureSize || (nal[0] & 0x1f) != 5) return -1;
    @autoreleasepool {
        const uint8_t *sets[] = {sps, pps};
        const size_t sizes[] = {sps_length, pps_length};
        CMVideoFormatDescriptionRef format = NULL;
        CMBlockBufferRef data = NULL;
        CMSampleBufferRef sample = NULL;
        VTDecompressionSessionRef decoder = NULL;
        NSDictionary *options = @{
            (__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES
        };
        NSDictionary *attributes = @{
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        };

        // CoreMedia expects a big-endian NAL length. The stack buffer is borrowed
        // only for this synchronous decode, with neither async nor reordering enabled.
        uint8_t avcc[4 + fixtureSize] = {0, 0, 0, fixtureSize};
        memcpy(avcc + 4, nal, length);
        const size_t size = sizeof(avcc);
        __block int result = -1;
        OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            NULL, 2, sets, sizes, 4, &format);
        if (status) goto done;
        status = CMBlockBufferCreateWithMemoryBlock(
            NULL, avcc, size, kCFAllocatorNull, NULL, 0, size, 0, &data);
        if (status) goto done;
        status = CMSampleBufferCreateReady(NULL, data, format, 1, 0, NULL, 1, &size, &sample);
        if (status) goto done;
        status = VTDecompressionSessionCreate(NULL, format, (__bridge CFDictionaryRef)options,
                                               (__bridge CFDictionaryRef)attributes, NULL, &decoder);
        if (status) goto done;
        status = VTDecompressionSessionDecodeFrameWithOutputHandler(
            decoder, sample, 0, NULL, ^(OSStatus error, VTDecodeInfoFlags flags,
                                        CVImageBufferRef image, __unused CMTime pts, __unused CMTime duration) {
                if (error) result = error;
                else if (image && !(flags & kVTDecodeInfo_FrameDropped)) result = map_luma(image);
            });

    done:
        if (decoder) {
            VTDecompressionSessionInvalidate(decoder);
            CFRelease(decoder);
        }
        if (sample) CFRelease(sample);
        if (data) CFRelease(data);
        if (format) CFRelease(format);
        if (status || result) fprintf(stderr, "Media probe failed (decode %d, output %d)\n", status, result);
        return status ? status : result;
    }
}
