#import "video.h"
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>

static AVSampleBufferDisplayLayer *display;
static AVSampleBufferVideoRenderer *renderer;
static _Atomic uint64_t decoded, submitted;
static double firstSubmission, lastSubmission;
static VTDecompressionSessionRef decoder;
static CMVideoFormatDescriptionRef inputFormat, outputFormat;

void bm_video_attach(AVSampleBufferDisplayLayer *layer) {
    display = layer;
    renderer = display.sampleBufferRenderer;
    if (layer) {
        atomic_store(&submitted, 0);
        atomic_store(&decoded, 0);
    }
}

uint64_t bm_video_frames(void) {
    return atomic_load(&submitted);
}

uint64_t bm_video_decoded(void) {
    return atomic_load(&decoded);
}

double bm_video_average_fps(void) {
    uint64_t count = bm_video_frames();
    double duration = lastSubmission - firstSubmission;
    return count > 1 && duration > 0 ? (count - 1) / duration : 0;
}

void bm_video_reset(void) {
    if (decoder) {
        VTDecompressionSessionInvalidate(decoder);
        CFRelease(decoder);
        decoder = NULL;
    }
    if (inputFormat) CFRelease(inputFormat);
    if (outputFormat) CFRelease(outputFormat);
    inputFormat = outputFormat = NULL;
}

static int configure(const uint8_t *sps, size_t sps_length, const uint8_t *pps, size_t pps_length) {
    if (!sps || !pps || !sps_length || !pps_length) return -1;
    const uint8_t *sets[] = {sps, pps};
    const size_t sizes[] = {sps_length, pps_length};
    CMVideoFormatDescriptionRef next = NULL;
    if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &next)) return -1;
    if (inputFormat && CMFormatDescriptionEqual(inputFormat, next)) {
        CFRelease(next);
        return 0;
    }

    bm_video_reset();
    inputFormat = next;
    // The coded frame may include eight cropped rows for macroblock alignment.
    CMVideoDimensions coded = CMVideoFormatDescriptionGetDimensions(next);
    CGSize visible = CMVideoFormatDescriptionGetPresentationDimensions(next, false, true);
    if (coded.width != 1920 || (coded.height != 1080 && coded.height != 1088) ||
        visible.width != 1920 || visible.height != 1080) {
        fprintf(stderr, "Expected 1920x1080 H.264, received %.0fx%.0f\n", visible.width, visible.height);
        return -1;
    }

    NSDictionary *options = @{
        (__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES
    };
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    OSStatus status = VTDecompressionSessionCreate(NULL, next, (__bridge CFDictionaryRef)options,
                                                  (__bridge CFDictionaryRef)attributes, NULL, &decoder);
    if (status) fprintf(stderr, "Could not create hardware H.264 decoder (%d)\n", status);
    return status;
}

static int present(CVPixelBufferRef image) {
    // Only the renderer receives worker-thread messages. DisplayImmediately replaces
    // queued images. Drop a decoded frame under backpressure without losing references.
    if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed || renderer.requiresFlushToResumeDecoding) {
        [renderer flush];
    }
    atomic_fetch_add(&decoded, 1);
    if (!renderer.readyForMoreMediaData) return 0;
    if (!outputFormat || !CMVideoFormatDescriptionMatchesImageBuffer(outputFormat, image)) {
        if (outputFormat) CFRelease(outputFormat);
        outputFormat = NULL;
        if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, image, &outputFormat)) return -1;
    }

    CMSampleTimingInfo timing = {kCMTimeInvalid, CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid};
    CMSampleBufferRef frame = NULL;
    if (CMSampleBufferCreateReadyWithImageBuffer(NULL, image, outputFormat, &timing, &frame)) return -1;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(frame, true);
    if (!attachments) {
        CFRelease(frame);
        return -1;
    }
    CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0),
                         kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    [renderer enqueueSampleBuffer:frame];
    CFRelease(frame);
    if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        fprintf(stderr, "Video renderer failed: %s\n", renderer.error.localizedDescription.UTF8String ?: "unknown");
        [renderer flush];
        return -1;
    }
    lastSubmission = CACurrentMediaTime();
    if (atomic_fetch_add(&submitted, 1) == 0) firstSubmission = lastSubmission;
    return 0;
}

static int decode_frame(const uint8_t *avcc, size_t length) {
    // Zero flags disable asynchronous decode and frame reordering. The handler
    // completes before VideoToolbox returns, while Blood still owns the bytes.
    CMBlockBufferRef bytes = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, (void *)avcc, length, kCFAllocatorNull,
                                          NULL, 0, length, 0, &bytes)) return -1;
    CMSampleBufferRef frame = NULL;
    OSStatus status = CMSampleBufferCreateReady(NULL, bytes, inputFormat, 1, 0, NULL, 1, &length, &frame);
    CFRelease(bytes);
    if (status) return -1;
    __block int result = -1;
    status = VTDecompressionSessionDecodeFrameWithOutputHandler(
        decoder, frame, 0, NULL, ^(OSStatus error, VTDecodeInfoFlags flags, CVImageBufferRef image,
                                   __unused CMTime pts, __unused CMTime duration) {
            @autoreleasepool {
                if (error) result = error;
                else if (image && !(flags & kVTDecodeInfo_FrameDropped)) result = present(image);
            }
        });
    CFRelease(frame);
    if (status || result) {
        fprintf(stderr, "H.264 frame failed (decode %d, output %d)\n", status, result);
        return -1;
    }
    return 0;
}

int bm_video_decode(const uint8_t *sps, size_t sps_length, const uint8_t *pps, size_t pps_length,
                    const uint8_t *avcc, size_t length) {
    @autoreleasepool {
        if (!renderer || !avcc || length < 5 ||
            ((sps_length || pps_length) && configure(sps, sps_length, pps, pps_length)) ||
            !decoder || decode_frame(avcc, length)) {
            bm_video_reset();
            return -1;
        }
        return 0;
    }
}
