#import "video.h"
#include "bloodmoon.h"
#import "format.h"
#import "upscale.h"
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>

// Only the main thread touches the renderer. A single owned frame crosses
// from the decoder to the display link. Never queue behind a slow display.
static AVSampleBufferVideoRenderer *renderer;
static uint64_t submitted;
static bool showingHDR;
static CMVideoDimensions dimensions;
static double firstSubmission, lastSubmission, totalWait;
static _Atomic(CMSampleBufferRef) pending;
// The decoder consumes one wake request. Only the main thread can decide
// whether the originating refresh is still valid when that wake runs.
static _Atomic double waitingUntil;
static double currentDeadline;
static _Atomic uint64_t decoded, dropped;
static _Atomic double meanDecodeMs;
static uint64_t samples; // Serial decoder only, reset before starting it.
static _Atomic int negotiated;
static int width, height;
static BMUpscaler *upscaler; // Installed before start, used only by the serial decoder until stop.
static VTDecompressionSessionRef decoder;
static CMVideoFormatDescriptionRef inputFormat, outputFormat;

static void replacePending(CMSampleBufferRef frame) {
    CMSampleBufferRef old = atomic_exchange(&pending, frame);
    if (old && frame) atomic_fetch_add(&dropped, 1);
    if (old) CFRelease(old);
    double expires = atomic_exchange(&waitingUntil, 0);
    if (frame && expires) dispatch_async(dispatch_get_main_queue(), ^{
        if (currentDeadline == expires && CACurrentMediaTime() < expires) bm_video_present(0);
    });
}

void bm_video_attach(AVSampleBufferDisplayLayer *layer, BMUpscaler *scaler) {
    bm_video_cancel_wait();
    upscaler = scaler;
    replacePending(NULL);
    renderer = layer.sampleBufferRenderer;
    if (layer) {
        submitted = 0;
        firstSubmission = lastSubmission = totalWait = 0;
        showingHDR = false;
        dimensions = (CMVideoDimensions){0};
        atomic_store(&decoded, 0);
        atomic_store(&dropped, 0);
        atomic_store(&meanDecodeMs, 0);
        samples = 0;
        atomic_store(&negotiated, 0);
    }
}

uint64_t bm_video_frames(void) { return submitted; }
uint64_t bm_video_decoded(void) { return atomic_load(&decoded); }
uint64_t bm_video_dropped(void) { return atomic_load(&dropped); }
double bm_video_decode_ms(void) { return atomic_load(&meanDecodeMs); }
int bm_video_format(void) { return atomic_load(&negotiated); }
bool bm_video_hdr(void) { return showingHDR; }
CMVideoDimensions bm_video_dimensions(void) { return dimensions; }

double bm_video_average_fps(void) {
    double duration = lastSubmission - firstSubmission;
    return submitted > 1 && duration > 0 ? (submitted - 1) / duration : 0;
}

double bm_video_average_wait_ms(void) {
    return submitted ? totalWait * 1000 / submitted : 0;
}

CMSampleBufferRef bm_video_take(void) {
    return atomic_exchange(&pending, NULL);
}

static bloodmoon_FrameAction frameAction(void) {
    return bm_frame_action(renderer.status == AVQueuedSampleBufferRenderingStatusFailed,
                          renderer.requiresFlushToResumeDecoding, renderer.readyForMoreMediaData);
}

void bm_video_cancel_wait(void) {
    currentDeadline = 0;
    atomic_store(&waitingUntil, 0);
}

void bm_video_present(double deadline) {
    bm_video_cancel_wait();
    if (!atomic_load(&pending)) {
        if (!renderer || !deadline) return;
        currentDeadline = bm_late_deadline(CACurrentMediaTime(), deadline, lastSubmission);
        if (!currentDeadline) return;
        atomic_store(&waitingUntil, currentDeadline);
        // A frame may have arrived between checking the slot and arming.
        if (!atomic_load(&pending)) return;
        bm_video_cancel_wait();
    }
    bloodmoon_FrameAction action = frameAction();
    if (action == bloodmoon_FrameAction_Flush) {
        [renderer flush];
        action = frameAction();
    }
    if (action != bloodmoon_FrameAction_Submit) return;
    CMSampleBufferRef frame = bm_video_take();
    if (!frame) return;
    [renderer enqueueSampleBuffer:frame];
    if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        atomic_fetch_add(&dropped, 1);
        fprintf(stderr, "Video renderer failed: %s\n", renderer.error.localizedDescription.UTF8String ?: "unknown");
        [renderer flush];
    } else {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(frame);
        dimensions = CMVideoFormatDescriptionGetDimensions(format);
        CFTypeRef transfer = CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_TransferFunction);
        showingHDR = transfer && CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
        lastSubmission = CACurrentMediaTime();
        totalWait += lastSubmission - CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(frame));
        if (!submitted) firstSubmission = lastSubmission;
        submitted++;
    }
    CFRelease(frame);
}

int bm_video_setup(int format, int w, int h, int fps, void *context, int flags) {
    (void)flags;
    const STREAM_CONFIGURATION *requested = context;
    if (!requested || !bm_accept_video(requested->supportedVideoFormats, requested->width,
        requested->height, requested->fps, format, w, h, fps)) return -1;
    width = w;
    height = h;
    atomic_store(&negotiated, format);
    return 0;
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

static int configure(CMVideoFormatDescriptionRef next) {
    if (!next) return -1;
    if (inputFormat && CMFormatDescriptionEqual(inputFormat, next)) return 0;
    bm_video_reset();
    inputFormat = (CMVideoFormatDescriptionRef)CFRetain(next);
    OSType pixelFormat = (bm_video_format() & VIDEO_FORMAT_MASK_10BIT) ?
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    NSDictionary *options = @{
        (__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES
    };
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(pixelFormat)
    };
    OSStatus status = VTDecompressionSessionCreate(NULL, next, (__bridge CFDictionaryRef)options,
                                                  (__bridge CFDictionaryRef)attributes, NULL, &decoder);
    if (status) fprintf(stderr, "Could not create hardware video decoder (%d).\n", status);
    return status;
}

static int queueImage(CVPixelBufferRef image) {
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
    atomic_fetch_add(&decoded, 1);
    replacePending(frame);
    return 0;
}

int bm_video_queue_image(CVPixelBufferRef image, bool hdr) {
    SS_HDR_METADATA metadata;
    bm_tag_image(image, hdr, hdr && LiGetHdrMetadata(&metadata) ? &metadata : NULL);
    if (upscaler) {
        CVPixelBufferRef output = hdr ? NULL : [upscaler copyOutput:image];
        if (output) {
            int status = queueImage(output);
            CFRelease(output);
            if (!status) return 0;
        }
        // Keep the session alive and avoid repeatedly changing buffer formats.
        fprintf(stderr, "MetalFX unavailable. Displaying the original stream.\n");
        upscaler = nil;
    }
    return queueImage(image);
}

static int decodeFrame(const uint8_t *sample, size_t length, bool hdr) {
    // Zero flags disable asynchronous decode and frame reordering. The handler
    // completes before VideoToolbox returns, while Blood still owns the bytes.
    CMBlockBufferRef bytes = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, (void *)sample, length, kCFAllocatorNull,
                                          NULL, 0, length, 0, &bytes)) return -1;
    CMSampleBufferRef frame = NULL;
    OSStatus status = CMSampleBufferCreateReady(NULL, bytes, inputFormat, 1, 0, NULL, 1, &length, &frame);
    CFRelease(bytes);
    if (status) return -1;
    __block int result = -1;
    double begin = CACurrentMediaTime();
    status = VTDecompressionSessionDecodeFrameWithOutputHandler(
        decoder, frame, 0, NULL, ^(OSStatus error, VTDecodeInfoFlags flags, CVImageBufferRef image,
                                   __unused CMTime pts, __unused CMTime duration) {
            @autoreleasepool {
                if (error) result = error;
                else if (image && !(flags & kVTDecodeInfo_FrameDropped)) result = bm_video_queue_image(image, hdr);
            }
        });
    double elapsedMs = (CACurrentMediaTime() - begin) * 1000;
    CFRelease(frame);
    if (status || result) {
        fprintf(stderr, "Video frame failed (decode %d, output %d).\n", status, result);
        return -1;
    }
    // Include VideoToolbox's synchronous output callback. Publish one
    // consistent mean, even if the display link samples it during decode.
    double mean = atomic_load_explicit(&meanDecodeMs, memory_order_relaxed);
    atomic_store_explicit(&meanDecodeMs, mean + (elapsedMs - mean) / ++samples, memory_order_relaxed);
    return 0;
}

int bm_video_decode(const uint8_t *config, size_t configLength, const uint8_t *sps, size_t spsLength,
                    const uint8_t *pps, size_t ppsLength, const uint8_t *sample, size_t length, int hdr) {
    @autoreleasepool {
        int format = bm_video_format();
        if (configLength || spsLength || ppsLength) {
            CMVideoFormatDescriptionRef next = bm_create_format(format, width, height, config, configLength,
                                                               sps, spsLength, pps, ppsLength);
            int result = configure(next);
            if (next) CFRelease(next);
            if (result) {
                bm_video_reset();
                return -1;
            }
        }
        if (!decoder || !sample || !length || decodeFrame(sample, length, hdr && (format & VIDEO_FORMAT_MASK_10BIT))) {
            bm_video_reset();
            return -1;
        }
        return 0;
    }
}
