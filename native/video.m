#import "video.h"
#include "bloodmoon.h"
#import "format.h"
#import "upscale.h"
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <os/lock.h>
#include <os/signpost.h>
#include <stdatomic.h>

// Only the main thread touches the renderer.
static AVSampleBufferVideoRenderer *renderer;
static uint64_t submitted;
static bool showingHDR, processed;
static CMVideoDimensions dimensions;
static double firstSubmission, lastSubmission, totalWait;
static BMPacingStats pacing;
static double currentDeadline, previousTarget;
static bloodmoon_StandingWait standing;

// Two owned samples at most. The lock protects only the handoff and wake
// request. Never call the renderer or release a surface while holding it.
typedef struct {
    CMSampleBufferRef sample;
    double queued;
    uint32_t number;
    bool paired;
} Frame;
static os_unfair_lock handoff = OS_UNFAIR_LOCK_INIT;
static Frame older, newest;
static double waitingUntil;
static int streamRate;
static bool backpressured;
// Instruments enables these signposts only during a recording. The input
// number is stable throughout the synchronous VideoToolbox output callback.
static os_log_t timeline;
static uint32_t inputNumber;
static int inputPending;
static bloodmoon_CatchUp catchUp;
static _Atomic uint64_t decoded, dropped, surfaceDrops, catchUpDrops;
static int consecutiveMisses; // Serial decoder only.
static _Atomic double meanDecodeMs;
static uint64_t samples; // Serial decoder only, reset before starting it.
static _Atomic int negotiated;
static int width, height;
static BMUpscaler *upscaler; // Installed before start, used only by the serial decoder until stop.
static VTDecompressionSessionRef decoder;
static CMVideoFormatDescriptionRef inputFormat, outputFormat;

void bm_video_input(uint32_t number, uint64_t receivedUs, uint64_t readyUs, int pending) {
    inputNumber = number;
    inputPending = pending;
    if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Frame input",
        "frame %u first packet %llu us complete %llu us", number, receivedUs, readyUs);
}

static void discard(Frame frame, bool count) {
    if (!frame.sample) return;
    if (count) {
        atomic_fetch_add(&dropped, 1);
        if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Replaced", "frame %u", frame.number);
    }
    CFRelease(frame.sample);
}

static void replacePending(Frame frame, bool compatible) {
    os_unfair_lock_lock(&handoff);
    Frame first = older, last = newest;
    bool keep = compatible && !backpressured && streamRate;
    older = keep ? last : (Frame){0};
    newest = frame;
    double expires = waitingUntil;
    waitingUntil = 0;
    os_unfair_lock_unlock(&handoff);
    discard(first, frame.sample != NULL);
    if (!keep) discard(last, frame.sample != NULL);
    if (frame.sample && expires) dispatch_async(dispatch_get_main_queue(), ^{
        if (currentDeadline == expires && CACurrentMediaTime() < expires) bm_video_present(0);
    });
}

void bm_video_attach(AVSampleBufferDisplayLayer *layer, BMUpscaler *scaler) {
    bm_video_cancel_wait();
    upscaler = scaler;
    replacePending((Frame){0}, false);
    previousTarget = 0;
    standing = (bloodmoon_StandingWait){0};
    backpressured = false;
    streamRate = 0;
    inputNumber = 0;
    inputPending = 0;
    catchUp = (bloodmoon_CatchUp){0};
    consecutiveMisses = 0;
    timeline = layer ? os_log_create("io.github.gabyriv.Bloodmoon", OS_LOG_CATEGORY_DYNAMIC_TRACING) : nil;
    renderer = layer.sampleBufferRenderer;
    if (layer) {
        pacing = (BMPacingStats){0};
        submitted = 0;
        firstSubmission = lastSubmission = totalWait = 0;
        showingHDR = processed = false;
        dimensions = (CMVideoDimensions){0};
        atomic_store(&decoded, 0);
        atomic_store(&dropped, 0);
        atomic_store(&surfaceDrops, 0);
        atomic_store(&catchUpDrops, 0);
        atomic_store(&meanDecodeMs, 0);
        samples = 0;
        atomic_store(&negotiated, 0);
    }
}

uint64_t bm_video_frames(void) { return submitted; }
BMPacingStats bm_video_pacing(void) {
    BMPacingStats stats = pacing;
    stats.surfaceDrops = atomic_load(&surfaceDrops);
    stats.catchUpDrops = atomic_load(&catchUpDrops);
    return stats;
}
uint64_t bm_video_decoded(void) { return atomic_load(&decoded); }
uint64_t bm_video_dropped(void) { return atomic_load(&dropped); }
double bm_video_decode_ms(void) { return atomic_load(&meanDecodeMs); }
int bm_video_format(void) { return atomic_load(&negotiated); }
bool bm_video_hdr(void) { return showingHDR; }
bool bm_video_processed(void) { return processed; }
CMVideoDimensions bm_video_dimensions(void) { return dimensions; }

double bm_video_average_fps(void) {
    double duration = lastSubmission - firstSubmission;
    return submitted > 1 && duration > 0 ? (submitted - 1) / duration : 0;
}

double bm_video_average_wait_ms(void) {
    return submitted ? totalWait * 1000 / submitted : 0;
}

static Frame takeFrame(double now, double deadline, double refresh) {
    os_unfair_lock_lock(&handoff);
    Frame first = older;
    older = (Frame){0};
    bool canPair = !backpressured && first.sample && refresh > 0;
    backpressured = false;
    if (canPair && bm_keep_burst(streamRate, first.queued, newest.queued, now, refresh)) {
        os_unfair_lock_unlock(&handoff);
        first.paired = true;
        return first;
    }
    Frame last = newest;
    newest = (Frame){0};
    // Catch up by accepting one more frame in this refresh. The wake runs
    // on the main queue, so it cannot overtake the frame being returned.
    double expires = bm_late_deadline(now, deadline, now);
    if (last.sample && expires && bm_standing_wait(&standing, streamRate, now, now - last.queued, refresh)) {
        currentDeadline = waitingUntil = expires;
    }
    os_unfair_lock_unlock(&handoff);
    discard(first, true);
    return last;
}

CMSampleBufferRef bm_video_take(void) {
    return takeFrame(0, 0, 0).sample;
}

// Retire only the optional slot. A busy renderer must keep the newest
// sample for the next refresh even if the stream pauses here.
static bool retireOlder(bool busy) {
    os_unfair_lock_lock(&handoff);
    if (busy) backpressured = true;
    Frame frame = older;
    older = (Frame){0};
    os_unfair_lock_unlock(&handoff);
    if (!frame.sample) return false;
    discard(frame, true);
    return true;
}

static bloodmoon_FrameAction frameAction(void) {
    return bm_frame_action(renderer.status == AVQueuedSampleBufferRenderingStatusFailed,
                          renderer.requiresFlushToResumeDecoding, renderer.readyForMoreMediaData);
}

void bm_video_cancel_wait(void) {
    currentDeadline = 0;
    os_unfair_lock_lock(&handoff);
    waitingUntil = 0;
    os_unfair_lock_unlock(&handoff);
}

void bm_video_present(double deadline) {
    if (!renderer) return;
    double now = CACurrentMediaTime();
    if (deadline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Display refresh",
        "time to target %.3f ms", (deadline - now) * 1000);
    double refresh = previousTarget ? deadline - previousTarget : 0;
    if (deadline) previousTarget = deadline;
    double expires = bm_late_deadline(now, deadline, lastSubmission);
    os_unfair_lock_lock(&handoff);
    bool ready = newest.sample != NULL;
    currentDeadline = waitingUntil = ready ? 0 : expires;
    os_unfair_lock_unlock(&handoff);
    if (!ready) return;
    bloodmoon_FrameAction action = frameAction();
    if (action == bloodmoon_FrameAction_Flush) {
        refresh = 0;
        [renderer flush];
        action = frameAction();
    }
    if (action != bloodmoon_FrameAction_Submit) {
        retireOlder(true);
        pacing.busy++;
        os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Renderer busy");
        return;
    }
    now = CACurrentMediaTime();
    Frame selected = takeFrame(now, deadline, now < deadline ? refresh : 0);
    CMSampleBufferRef frame = selected.sample;
    if (!frame) return;
    [renderer enqueueSampleBuffer:frame];
    if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        atomic_fetch_add(&dropped, 1);
        pacing.rejected++;
        os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Rejected", "frame %u", selected.number);
        retireOlder(true);
        fprintf(stderr, "Video renderer failed: %s\n", renderer.error.localizedDescription.UTF8String ?: "unknown");
        [renderer flush];
    } else {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(frame);
        processed = CMFormatDescriptionGetMediaSubType(format) == kCVPixelFormatType_32BGRA;
        dimensions = CMVideoFormatDescriptionGetDimensions(format);
        CFTypeRef transfer = CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_TransferFunction);
        showingHDR = transfer && CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
        lastSubmission = CACurrentMediaTime();
        double wait = lastSubmission - selected.queued;
        os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Submitted",
            "frame %u wait %.3f ms paired %d", selected.number, wait * 1000, selected.paired);
        if (selected.paired) pacing.paired++;
        totalWait += wait;
        pacing.maxWaitMs = fmax(pacing.maxWaitMs, wait * 1000);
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
    os_unfair_lock_lock(&handoff);
    streamRate = fps;
    os_unfair_lock_unlock(&handoff);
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

static int queueImage(CVPixelBufferRef image, bool allowPair) {
    bool compatible = outputFormat && CMVideoFormatDescriptionMatchesImageBuffer(outputFormat, image);
    if (!compatible) {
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
    if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Queued", "frame %u", inputNumber);
    replacePending((Frame){.sample = frame, .queued = CMTimeGetSeconds(timing.presentationTimeStamp),
                           .number = inputNumber}, compatible && allowPair);
    return 0;
}

int bm_video_queue_image(CVPixelBufferRef image, bool hdr) {
    // Every encoded reference has reached VideoToolbox. Skip only output
    // work when the serial decoder already has newer complete units.
    bloodmoon_CatchUpAction action = bm_catch_up(&catchUp, inputPending, streamRate, CACurrentMediaTime());
    if (action == bloodmoon_CatchUpAction_Skip) {
        atomic_fetch_add(&decoded, 1);
        atomic_fetch_add(&dropped, 1);
        atomic_fetch_add(&catchUpDrops, 1);
        if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Catch up",
                                             "frame %u pending %d", inputNumber, inputPending);
        return 0;
    }
    bool allowPair = action == bloodmoon_CatchUpAction_Normal;
    SS_HDR_METADATA metadata;
    bm_tag_image(image, hdr, hdr && LiGetHdrMetadata(&metadata) ? &metadata : NULL);
    if (upscaler) {
        BOOL busy = NO;
        CVPixelBufferRef output = hdr ? NULL : [upscaler copyOutput:image busy:&busy];
        // A new output would replace the oldest pending frame anyway.
        if (!output && busy && retireOlder(false)) output = [upscaler copyOutput:image busy:&busy];
        // Never block the decoder waiting for the display. A short burst
        // can fill the pool. Persistent pressure still falls back to SDR
        // source surfaces so a display starved of buffers can make progress.
        if (!output && busy && ++consecutiveMisses <= 3) {
            atomic_fetch_add(&decoded, 1);
            atomic_fetch_add(&dropped, 1);
            atomic_fetch_add(&surfaceDrops, 1);
            if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Pool busy", "frame %u", inputNumber);
            return 0;
        }
        consecutiveMisses = 0;
        if (output) {
            int status = queueImage(output, allowPair);
            CFRelease(output);
            if (!status) return 0;
        }
        // Keep the session alive and avoid repeatedly changing buffer formats.
        fprintf(stderr, "Video processing unavailable. Displaying the original stream.\n");
        upscaler = nil;
    }
    return queueImage(image, allowPair);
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
                else if (image && !(flags & kVTDecodeInfo_FrameDropped)) {
                    if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Decoded", "frame %u", inputNumber);
                    result = bm_video_queue_image(image, hdr);
                }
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
