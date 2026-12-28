#import "video.h"
#include "bloodmoon.h"
#import "format.h"
#import "upscale.h"
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <os/lock.h>
#include <os/signpost.h>
#include <pthread.h>
#include <stdatomic.h>

// Only the main thread touches the renderer.
static AVSampleBufferVideoRenderer *renderer;
static uint64_t submitted;
static bool showingHDR, processed;
static CMVideoDimensions dimensions;
static double firstSubmission, lastSubmission, totalWait;
static BMPacingStats pacing;
static double currentDeadline, previousTarget;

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
static os_log_t timeline;
// The input fields stay stable through synchronous output. Reference
// completions may run on other threads and never read these fields.
static uint32_t inputNumber;
static int inputPending;
static double inputStart;
static _Atomic uint32_t decodeHistory;
static bloodmoon_CatchUp catchUp;
static _Atomic uint64_t decoded, dropped, surfaceDrops, catchUpDrops, hiddenSkips;
static _Atomic double meanDecodeMs;
static uint64_t samples; // Serial decoder only, reset before starting it.
static _Atomic int negotiated;
static int width, height;
static VTDecompressionSessionRef decoder;
static CMVideoFormatDescriptionRef inputFormat;
// The serial decoder owns the batch. Only the success count is shared
// with VideoToolbox. Its asynchronous handlers never publish an image.
enum { MaxReferences = 6, MaxReferenceBytes = 128 * 1024 };
static unsigned references;
static double referenceTime;
static _Atomic unsigned completedReferences;
// The serial decoder does the output work, or its overlap queue during a deep
// burst, or a background queue for the image a hidden window left behind.
// Held during a GPU pass, so the main thread takes it only to attach and
// detach. Before detaching, the session queue's reset has already waited for
// a pass in progress.
static pthread_mutex_t outputLock = PTHREAD_MUTEX_INITIALIZER;
static BMUpscaler *upscaler;
static CMVideoFormatDescriptionRef outputFormat;
static int consecutiveMisses;
static CVPixelBufferRef deferred;
static uint32_t deferredNumber;
static uint64_t session; // Changed on the main thread with outputLock held.
static _Atomic bool hidden, hasDeferred;
// Set on the main thread. A cancelled request never starts output work. One
// already in progress can finish but never presents.
static _Atomic uint64_t outputRequest;
static uint64_t requests;
static double lastOutput;
// Only the serial decoder starts and joins the overlapped output, so one at
// most is in flight. It never holds outputLock while joining.
static dispatch_queue_t overlapQueue;
static dispatch_semaphore_t overlapDone;
static bool overlapping;
static int overlapStatus; // Written before the signal, read after the wait.

void bm_video_input(uint32_t number, uint64_t receivedUs, uint64_t readyUs, int pending) {
    inputNumber = number;
    inputPending = pending;
    inputStart = pending ? 0 : CACurrentMediaTime();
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

// Call with outputLock.
static void setDeferred(CVPixelBufferRef image, uint32_t number, bool skipped) {
    if (deferred && skipped) atomic_fetch_add(&hiddenSkips, 1);
    if (image) CFRetain(image);
    if (deferred) CFRelease(deferred);
    deferred = image;
    deferredNumber = number;
    atomic_store(&hasDeferred, image != NULL);
}

void bm_video_attach(AVSampleBufferDisplayLayer *layer, BMUpscaler *scaler) {
    bm_video_cancel_wait();
    pthread_mutex_lock(&outputLock);
    session++;
    upscaler = scaler;
    consecutiveMisses = 0;
    setDeferred(NULL, 0, false);
    pthread_mutex_unlock(&outputLock);
    atomic_store(&hidden, false);
    lastOutput = 0;
    replacePending((Frame){0}, false);
    previousTarget = 0;
    backpressured = false;
    streamRate = 0;
    inputNumber = 0;
    inputPending = 0;
    inputStart = 0;
    atomic_store(&decodeHistory, 0);
    catchUp = (bloodmoon_CatchUp){0};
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
        atomic_store(&hiddenSkips, 0);
        atomic_store(&meanDecodeMs, 0);
        samples = 0;
        atomic_store(&negotiated, 0);
    }
}

uint64_t bm_video_frames(void) { return submitted; }
double bm_video_first_submission(void) { return submitted ? firstSubmission : 0; }
BMPacingStats bm_video_pacing(void) {
    BMPacingStats stats = pacing;
    stats.surfaceDrops = atomic_load(&surfaceDrops);
    stats.catchUpDrops = atomic_load(&catchUpDrops);
    stats.hiddenSkips = atomic_load(&hiddenSkips);
    return stats;
}
uint64_t bm_video_decoded(void) { return atomic_load(&decoded); }
uint64_t bm_video_dropped(void) { return atomic_load(&dropped); }
double bm_video_decode_ms(void) { return atomic_load(&meanDecodeMs); }
uint32_t bm_video_decode_history(void) { return atomic_load_explicit(&decodeHistory, memory_order_relaxed); }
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

static Frame takeFrame(double now, double refresh) {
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
    os_unfair_lock_unlock(&handoff);
    discard(first, true);
    return last;
}

CMSampleBufferRef bm_video_take(void) {
    return takeFrame(0, 0).sample;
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
    atomic_store(&outputRequest, 0);
    os_unfair_lock_lock(&handoff);
    waitingUntil = 0;
    os_unfair_lock_unlock(&handoff);
}

enum { OutputBusy = 1 };
static int processImage(CVPixelBufferRef image, bool hdr, bool allowPair, uint32_t number);

static void outputDeferred(uint64_t owner, uint64_t request) {
    pthread_mutex_lock(&outputLock);
    // It may be the last image before a pause. Keep it if the pool is full.
    if (owner == session && request == atomic_load(&outputRequest) && deferred &&
        processImage(deferred, false, false, deferredNumber) != OutputBusy) setDeferred(NULL, 0, false);
    pthread_mutex_unlock(&outputLock);
}

// Process the image a hidden window left behind and present it when ready,
// without blocking the main thread. A newer decoded frame takes its place.
static bool requestOutput(double now) {
    if (!atomic_load(&hasDeferred) || atomic_load(&outputRequest) ||
        !bm_output_due(atomic_load(&hidden), now, lastOutput)) return false;
    lastOutput = now;
    uint64_t owner = session, request = ++requests;
    atomic_store(&outputRequest, request);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        @autoreleasepool { outputDeferred(owner, request); }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (request != atomic_load(&outputRequest)) return;
            // Present before allowing another request, however slow the GPU is.
            bm_video_present(0);
            atomic_store(&outputRequest, 0);
        });
    });
    return true;
}

void bm_video_set_hidden(bool value) {
    if (atomic_exchange(&hidden, value) && !value) requestOutput(CACurrentMediaTime());
}

void bm_video_present(double deadline) {
    if (!renderer) return;
    double now = CACurrentMediaTime();
    if (requestOutput(now)) return;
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
    Frame selected = takeFrame(now, now < deadline ? refresh : 0);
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

static void recordDecode(double seconds, unsigned count) {
    double mean = atomic_load_explicit(&meanDecodeMs, memory_order_relaxed);
    samples += count;
    atomic_store_explicit(&meanDecodeMs, mean + (seconds * 1000 - count * mean) / samples, memory_order_relaxed);
}

// Wait for the batch before publishing a dependent picture. An incomplete
// batch takes the same keyframe recovery path as a synchronous decode error.
static bool finishReferences(void) {
    if (!references) return true;
    double begin = CACurrentMediaTime();
    OSStatus status = VTDecompressionSessionWaitForAsynchronousFrames(decoder);
    unsigned count = references;
    references = 0;
    double seconds = referenceTime + (CACurrentMediaTime() - begin);
    referenceTime = 0;
    unsigned completed = atomic_exchange(&completedReferences, 0);
    if (status || completed != count) return false;
    recordDecode(seconds, count);
    atomic_fetch_add(&decoded, count);
    atomic_fetch_add(&dropped, count);
    atomic_fetch_add(&catchUpDrops, count);
    return true;
}

// Every later picture joins first, except a reference in a batch. A failure
// then takes the same keyframe recovery path as a synchronous one.
static bool finishOutput(void) {
    if (!overlapping) return true;
    dispatch_semaphore_wait(overlapDone, DISPATCH_TIME_FOREVER);
    overlapping = false;
    return !overlapStatus;
}

void bm_video_reset(void) {
    finishOutput();
    inputStart = 0;
    atomic_store(&decodeHistory, 0);
    if (decoder) {
        finishReferences();
        VTDecompressionSessionInvalidate(decoder);
        atomic_store(&completedReferences, 0);
        CFRelease(decoder);
        decoder = NULL;
    }
    if (inputFormat) CFRelease(inputFormat);
    inputFormat = NULL;
    pthread_mutex_lock(&outputLock);
    if (outputFormat) CFRelease(outputFormat);
    outputFormat = NULL;
    pthread_mutex_unlock(&outputLock);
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

static int queueImage(CVPixelBufferRef image, bool allowPair, uint32_t number) {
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
    if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Queued", "frame %u", number);
    replacePending((Frame){.sample = frame, .queued = CMTimeGetSeconds(timing.presentationTimeStamp),
                           .number = number}, compatible && allowPair);
    return 0;
}

// Call with outputLock.
static int outputImage(CVPixelBufferRef image, bool hdr, bool allowPair, uint32_t number) {
    int status = processImage(image, hdr, allowPair, number);
    if (status && status != OutputBusy) return status;
    atomic_fetch_add(&decoded, 1);
    // Only a queued frame replaces the image kept for the window's
    // return. The host may pause after one that was skipped.
    if (!status) setDeferred(NULL, 0, true);
    else {
        atomic_fetch_add(&dropped, 1);
        atomic_fetch_add(&surfaceDrops, 1);
        if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Pool busy", "frame %u", number);
    }
    return 0;
}

static void startOutput(CVPixelBufferRef image, bool allowPair) {
    if (!overlapQueue) {
        overlapDone = dispatch_semaphore_create(0);
        overlapQueue = dispatch_queue_create("io.github.gabyriv.Bloodmoon.output",
            dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INTERACTIVE, 0));
    }
    uint32_t number = inputNumber;
    CFRetain(image);
    overlapping = true;
    dispatch_async(overlapQueue, ^{
        @autoreleasepool {
            pthread_mutex_lock(&outputLock);
            overlapStatus = outputImage(image, false, allowPair, number);
            pthread_mutex_unlock(&outputLock);
        }
        CFRelease(image);
        dispatch_semaphore_signal(overlapDone);
    });
}

static int queueDecoded(CVPixelBufferRef image, bool hdr) {
    // Every encoded reference has reached VideoToolbox. Skip only output
    // work when the serial decoder already has newer complete units.
    bloodmoon_CatchUpAction action = bm_catch_up(&catchUp, inputPending, streamRate, CACurrentMediaTime());
    if (action == bloodmoon_CatchUpAction_Skip) {
        atomic_fetch_add(&dropped, 1);
        atomic_fetch_add(&catchUpDrops, 1);
        atomic_fetch_add(&decoded, 1);
        if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Catch up",
                                             "frame %u pending %d", inputNumber, inputPending);
        return 0;
    }
    bool allowPair = action == bloodmoon_CatchUpAction_Normal;
    SS_HDR_METADATA metadata;
    bm_tag_image(image, hdr, hdr && LiGetHdrMetadata(&metadata) ? &metadata : NULL);
    // Read the queue again: a burst often arrives while its first picture
    // decodes. With more than three newer units, the next one can start a
    // reference batch while the GPU works on this image.
    if (upscaler && !hdr && streamRate == 120 && LiGetPendingVideoFrames() > 3) {
        startOutput(image, allowPair);
        return 0;
    }
    return outputImage(image, hdr, allowPair, inputNumber);
}

int bm_video_queue_image(CVPixelBufferRef image, bool hdr) {
    if (!finishOutput()) return -1;
    pthread_mutex_lock(&outputLock);
    int status = 0;
    // HDR and unprocessed streams have no GPU work to save.
    if (upscaler && !hdr && atomic_load(&hidden)) {
        bm_tag_image(image, false, NULL);
        setDeferred(image, inputNumber, true);
        atomic_fetch_add(&decoded, 1);
        if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Hidden", "frame %u", inputNumber);
    } else status = queueDecoded(image, hdr);
    pthread_mutex_unlock(&outputLock);
    return status;
}

static int processImage(CVPixelBufferRef image, bool hdr, bool allowPair, uint32_t number) {
    if (upscaler) {
        BOOL busy = NO;
        CVPixelBufferRef output = hdr ? NULL : [upscaler copyOutput:image busy:&busy];
        // A new output would replace the oldest pending frame anyway.
        if (!output && busy && retireOlder(false)) output = [upscaler copyOutput:image busy:&busy];
        // Never block the decoder waiting for the display. A short burst
        // can fill the pool. Persistent pressure still falls back to SDR
        // source surfaces so a display starved of buffers can make progress.
        if (!output && busy && ++consecutiveMisses <= 3) return OutputBusy;
        consecutiveMisses = 0;
        if (output) {
            int status = queueImage(output, allowPair, number);
            CFRelease(output);
            if (!status) return 0;
        }
        // Keep the session alive and avoid repeatedly changing buffer formats.
        fprintf(stderr, "Video processing unavailable. Displaying the original stream.\n");
        upscaler = nil;
    }
    return queueImage(image, allowPair, number);
}

// Consult the existing pacing policy without advancing the output clock.
// Start only with at least three newer units and never wait for one to arrive.
static bool referenceOnly(size_t length, bool keyframe) {
    if (streamRate != 120 || keyframe || inputPending <= 0 || (!references && inputPending < 3) ||
        length > MaxReferenceBytes || atomic_load(&hidden)) return false;
    bloodmoon_CatchUp next = catchUp;
    if (bm_catch_up(&next, inputPending, streamRate, CACurrentMediaTime()) != bloodmoon_CatchUpAction_Skip)
        return false;
    catchUp = next;
    return true;
}

static int decodeFrame(const uint8_t *sample, size_t length, bool hdr, bool keyframe) {
    bool skip = referenceOnly(length, keyframe);
    if (!skip && !finishReferences()) return -1;
    // Blood reclaims the input on return. Only outstanding references
    // need a copy, up to 768 KiB total. Visible frames still borrow it.
    CMBlockBufferRef bytes = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, skip ? NULL : (void *)sample, length,
                                          skip ? kCFAllocatorDefault : kCFAllocatorNull,
                                          NULL, 0, length, 0, &bytes)) return -1;
    CMSampleBufferRef frame = NULL;
    OSStatus status = skip ? CMBlockBufferReplaceDataBytes(sample, bytes, 0, length) : 0;
    if (!status) status = CMSampleBufferCreateReady(NULL, bytes, inputFormat, 1, 0, NULL, 1, &length, &frame);
    CFRelease(bytes);
    if (status) return -1;
    if (skip) {
        double begin = CACurrentMediaTime();
        status = VTDecompressionSessionDecodeFrameWithOutputHandler(
            decoder, frame, kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
            ^(OSStatus error, VTDecodeInfoFlags flags, CVImageBufferRef image,
              __unused CMTime pts, __unused CMTime duration) {
                if (!error && image && !(flags & kVTDecodeInfo_FrameDropped))
                    atomic_fetch_add(&completedReferences, 1);
            });
        if (!status) referenceTime += CACurrentMediaTime() - begin;
        CFRelease(frame);
        if (status) return -1;
        if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Catch up",
                                             "frame %u pending %d", inputNumber, inputPending);
        if (++references == MaxReferences && !finishReferences()) return -1;
        return 0;
    }
    // Zero flags guarantee synchronous output while the current input
    // number, HDR state and borrowed bytes are still valid.
    __block int result = -1;
    double begin = CACurrentMediaTime();
    status = VTDecompressionSessionDecodeFrameWithOutputHandler(
        decoder, frame, 0, NULL, ^(OSStatus error, VTDecodeInfoFlags flags, CVImageBufferRef image,
                                   __unused CMTime pts, __unused CMTime duration) {
            @autoreleasepool {
                if (error) result = error;
                else if (image && !(flags & kVTDecodeInfo_FrameDropped)) {
                    // Sample ordinary pictures before the optional GPU pass.
                    // Overlapped frames would give a misleadingly short time.
                    if (inputStart && !keyframe) {
                        uint32_t history = bm_decode_window(bm_video_decode_history(), CACurrentMediaTime() - inputStart);
                        atomic_store_explicit(&decodeHistory, history, memory_order_relaxed);
                    }
                    if (timeline) os_signpost_event_emit(timeline, OS_SIGNPOST_ID_EXCLUSIVE, "Decoded", "frame %u", inputNumber);
                    result = bm_video_queue_image(image, hdr);
                }
            }
        });
    double elapsed = CACurrentMediaTime() - begin;
    CFRelease(frame);
    if (status || result) {
        fprintf(stderr, "Video frame failed (decode %d, output %d).\n", status, result);
        return -1;
    }
    // Include VideoToolbox's synchronous output callback. Publish one
    // consistent mean, even if the display link samples it during decode.
    recordDecode(elapsed, 1);
    return 0;
}

int bm_video_decode(const uint8_t *config, size_t configLength, const uint8_t *sps, size_t spsLength,
                    const uint8_t *pps, size_t ppsLength, const uint8_t *sample, size_t length, int hdr) {
    @autoreleasepool {
        int format = bm_video_format();
        bool keyframe = configLength || spsLength || ppsLength;
        if (keyframe) {
            // A fresh keyframe can recover a failed batch immediately,
            // even if its parameter sets match the old session.
            if (!finishReferences() || !finishOutput()) bm_video_reset();
            CMVideoFormatDescriptionRef next = bm_create_format(format, width, height, config, configLength,
                                                               sps, spsLength, pps, ppsLength);
            int result = configure(next);
            if (next) CFRelease(next);
            if (result) {
                bm_video_reset();
                return -1;
            }
        }
        if (!decoder || !sample || !length ||
            decodeFrame(sample, length, hdr && (format & VIDEO_FORMAT_MASK_10BIT), keyframe)) {
            bm_video_reset();
            return -1;
        }
        return 0;
    }
}
