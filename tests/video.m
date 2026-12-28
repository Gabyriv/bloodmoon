// Offline checks for the AV1 configuration record and the HDR surface contract.
#import "format.h"
#import "video.h"
#import "upscale.h"
#include "bloodmoon.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>

static id attachment(CVPixelBufferRef image, CFStringRef key) {
    return CFBridgingRelease(CVBufferCopyAttachment(image, key, NULL));
}

static void checkHDR(void) {
    CVPixelBufferRef image = NULL;
    assert(!CVPixelBufferCreate(NULL, 128, 128, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, NULL, &image));
    SS_HDR_METADATA metadata = {
        .displayPrimaries = {{1, 2}, {3, 4}, {5, 6}}, .whitePoint = {7, 8},
        .maxDisplayLuminance = 1000, .minDisplayLuminance = 10,
        .maxContentLightLevel = 1200, .maxFrameAverageLightLevel = 400
    };
    bm_tag_image(image, true, &metadata);
    assert(CFEqual(CGColorSpaceGetName(CVImageBufferGetColorSpace(image)), kCGColorSpaceITUR_2100_PQ));
    const uint8_t mastering[] = {
        0, 3, 0, 4, 0, 5, 0, 6, 0, 1, 0, 2, 0, 7, 0, 8, 0, 0x98, 0x96, 0x80, 0, 0, 0, 10
    };
    const uint8_t light[] = {0x04, 0xb0, 0x01, 0x90};
    assert([attachment(image, kCVImageBufferMasteringDisplayColorVolumeKey)
        isEqual:[NSData dataWithBytes:mastering length:sizeof(mastering)]]);
    assert([attachment(image, kCVImageBufferContentLightLevelInfoKey)
        isEqual:[NSData dataWithBytes:light length:sizeof(light)]]);
    assert([attachment(image, kCVImageBufferColorPrimariesKey) isEqual:(__bridge id)kCVImageBufferColorPrimaries_ITU_R_2020]);
    assert([attachment(image, kCVImageBufferTransferFunctionKey) isEqual:(__bridge id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ]);
    CMVideoFormatDescriptionRef hdr = NULL;
    assert(!CMVideoFormatDescriptionCreateForImageBuffer(NULL, image, &hdr));
    // A decoder can reuse the same surface across HDR frames with missing
    // or partial metadata. Each optional block belongs to the current frame.
    bm_tag_image(image, true, NULL);
    assert(!CMVideoFormatDescriptionMatchesImageBuffer(hdr, image));
    assert(!attachment(image, kCVImageBufferMasteringDisplayColorVolumeKey));
    assert(!attachment(image, kCVImageBufferContentLightLevelInfoKey));
    assert([attachment(image, kCVImageBufferTransferFunctionKey) isEqual:(__bridge id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ]);
    bm_tag_image(image, true, &metadata);
    SS_HDR_METADATA partial = {.maxContentLightLevel = 900};
    bm_tag_image(image, true, &partial);
    assert(!attachment(image, kCVImageBufferMasteringDisplayColorVolumeKey));
    assert(attachment(image, kCVImageBufferContentLightLevelInfoKey));
    partial = metadata;
    partial.maxContentLightLevel = partial.maxFrameAverageLightLevel = 0;
    bm_tag_image(image, true, &partial);
    assert(attachment(image, kCVImageBufferMasteringDisplayColorVolumeKey));
    assert(!attachment(image, kCVImageBufferContentLightLevelInfoKey));
    bm_tag_image(image, true, &metadata);
    bm_tag_image(image, false, NULL);
    assert(CFEqual(CGColorSpaceGetName(CVImageBufferGetColorSpace(image)), kCGColorSpaceITUR_709));
    assert(!CMVideoFormatDescriptionMatchesImageBuffer(hdr, image));
    assert(!attachment(image, kCVImageBufferMasteringDisplayColorVolumeKey));
    assert(!attachment(image, kCVImageBufferContentLightLevelInfoKey));
    assert([attachment(image, kCVImageBufferTransferFunctionKey) isEqual:(__bridge id)kCVImageBufferTransferFunction_ITU_R_709_2]);
    CFRelease(hdr);
    CFRelease(image);
}

// Pin both sides of the bridge to the vendored header. Host and client
// codec masks are different even when their profiles have the same name.
static void checkFormats(void) {
    const struct { int codec, hdr, server, client; } cases[] = {
        {1, 0, SCM_H264, VIDEO_FORMAT_H264},
        {2, 0, SCM_HEVC, VIDEO_FORMAT_H265},
        {2, 1, SCM_HEVC_MAIN10, VIDEO_FORMAT_H265_MAIN10},
        {3, 0, SCM_AV1_MAIN8, VIDEO_FORMAT_AV1_MAIN8},
        {3, 1, SCM_AV1_MAIN10, VIDEO_FORMAT_AV1_MAIN10},
    };
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        int formats = bm_profile(2160, 120, cases[i].codec, cases[i].hdr, 0).formats;
        assert(formats == cases[i].client);
        assert(bm_host_formats(formats, cases[i].server, 2160, 120, 0) == formats);
        assert(!bm_host_formats(formats, SCM_MASK_YUV444, 2160, 120, 0));
    }
}

static void checkAV1(void) {
    // Sequence OBU from the 4K Main 10 probe. Compare with FFmpeg's av1C.
    const uint8_t record[] = {
        0x81, 0x0e, 0x4c, 0, 0x0a, 0x0f, 0x02, 0, 0, 0x72, 0x57, 0x7d, 0xff, 0x0d,
        0xe2, 0x57, 0xca, 0x81, 0x01, 0x04, 0x82
    };
    const uint8_t *seq = record + 4;
    size_t length = sizeof(record) - 4;
    CMVideoFormatDescriptionRef format = bm_create_format(VIDEO_FORMAT_AV1_MAIN10, 3840, 2160, seq, length, NULL, 0, NULL, 0);
    assert(format);
    NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(format,
        kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    assert([atoms[@"av1C"] isEqual:[NSData dataWithBytes:record length:sizeof(record)]]);
    CFRelease(format);
    assert(!bm_create_format(VIDEO_FORMAT_AV1_MAIN10, 1920, 1080, seq, length, NULL, 0, NULL, 0));
    assert(!bm_create_format(VIDEO_FORMAT_AV1_MAIN8, 3840, 2160, seq, length, NULL, 0, NULL, 0));
    assert(!bm_create_format(VIDEO_FORMAT_AV1_MAIN10, 3840, 2160, seq, length - 1, NULL, 0, NULL, 0));
}

// Keep real Core Media surfaces and swap just the AVFoundation sink.
bool LiGetHdrMetadata(PSS_HDR_METADATA metadata) {
    (void)metadata;
    return false;
}

// Complete units that arrived by the time a picture is decoded.
static _Atomic int arrived;
int LiGetPendingVideoFrames(void) { return atomic_load(&arrived); }

@interface TestRenderer : NSObject
@property BOOL ready, needsFlush, rejectNext, failed;
@property int count, flushes;
@property CVPixelBufferRef received;
@end

@implementation TestRenderer
- (id)sampleBufferRenderer { return self; }
- (AVQueuedSampleBufferRenderingStatus)status {
    return _failed ? AVQueuedSampleBufferRenderingStatusFailed : AVQueuedSampleBufferRenderingStatusRendering;
}
- (NSError *)error { return nil; }
- (BOOL)requiresFlushToResumeDecoding { return _needsFlush; }
- (void)flush { _needsFlush = NO; _failed = NO; _flushes++; }
- (BOOL)isReadyForMoreMediaData { return _ready; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)frame {
    assert(_ready);
    if (_rejectNext) {
        _rejectNext = NO;
        _failed = YES;
        return;
    }
    _count++;
    _received = CMSampleBufferGetImageBuffer(frame);
}
@end

@interface FailingScaler : BMUpscaler
@property int attempts;
@end

@implementation FailingScaler
- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source busy:(BOOL *)busy {
    assert(source);
    *busy = NO;
    _attempts++;
    return NULL;
}
@end

static void checkPacing(void) {
    TestRenderer *sink = [TestRenderer new];
    bm_video_attach((id)sink, nil);
    CVPixelBufferRef first = NULL, second = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &first));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &second));
    assert(!bm_video_queue_image(first, false));
    sink.needsFlush = YES;
    for (int i = 0; i < 12; i++) bm_video_present(0);
    assert(!sink.count && !bm_video_frames() && sink.flushes == 1 && bm_video_dropped() == 0);
    assert(bm_video_pacing().busy == 12 && !bm_video_pacing().rejected);
    sink.ready = YES;
    bm_video_present(CACurrentMediaTime() + 0.01);
    bm_video_present(CACurrentMediaTime() - 0.01);
    bm_video_present(0);
    assert(sink.count == 1 && sink.received == first && bm_video_frames() == 1);
    assert(bm_video_dimensions().width == 128 && bm_video_dimensions().height == 128);
    sink.ready = NO;
    assert(!bm_video_queue_image(first, false));
    bm_video_present(0);
    assert(!bm_video_queue_image(second, true));
    assert(bm_video_dropped() == 1);
    bm_video_present(0);
    sink.ready = YES;
    bm_video_present(0);
    assert(sink.count == 2 && bm_video_frames() == 2 && sink.received == second && bm_video_hdr());
    // An empty refresh wakes on arrival. A cancelled or expired refresh
    // never submits after teardown and leaves the newest frame pending.
    bm_video_present(CACurrentMediaTime() + 0.5);
    assert(!bm_video_queue_image(first, false));
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(sink.count == 3 && sink.received == first);
    bm_video_present(CACurrentMediaTime() + 0.5);
    assert(!bm_video_queue_image(second, true));
    bm_video_cancel_wait();
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(sink.count == 3);
    bm_video_present(0);
    assert(sink.count == 4 && sink.received == second);
    bm_video_present(CACurrentMediaTime() - 1);
    assert(!bm_video_queue_image(first, false));
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(sink.count == 4);
    bm_video_reset();
    bm_video_attach(nil, nil);
    assert(!bm_video_take());
    assert(bm_video_dropped() == 1); // Detachment is not a presentation drop.
    bm_video_attach((id)sink, nil);
    assert(!bm_video_dropped() && !bm_video_decoded() && !bm_video_decode_ms());
    assert(!bm_video_dimensions().width && !bm_video_dimensions().height);
    bm_video_attach(nil, nil);
    bm_video_present(CACurrentMediaTime() + 0.01);
    // A scaler failure keeps the session and the original source alive.
    FailingScaler *failed = [FailingScaler new];
    bm_video_attach((id)sink, failed);
    assert(!bm_video_queue_image(first, false));
    bm_video_present(0);
    assert(sink.received == first);
    assert(!bm_video_queue_image(second, false));
    bm_video_present(0);
    assert(sink.received == second && failed.attempts == 1);
    assert(!bm_video_processed());
    bm_video_reset();
    bm_video_attach(nil, nil);
    CFRelease(first);
    CFRelease(second);
}

static void checkBursts(void) {
    TestRenderer *sink = [TestRenderer new];
    sink.ready = YES;
    STREAM_CONFIGURATION cfg = {.fps = 60, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    CVPixelBufferRef a = NULL, b = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &a));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &b));
    // Refresh targets are synthetic. Retry if the test process was
    // descheduled long enough to age out this deliberately fresh burst.
    for (int i = 0; i < 5; i++) {
        bm_video_attach((id)sink, nil);
        assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 60, &cfg, 0));
        double target = CACurrentMediaTime() + 1;
        bm_video_present(target);
        bm_video_input(1, 1000, 2000, 0);
        assert(!bm_video_queue_image(b, false));
        assert(!bm_video_queue_image(a, false));
        assert(!bm_video_queue_image(b, false));
        assert(bm_video_dropped() == 1);
        bm_video_present(target + 1.0 / 60);
        if (!bm_video_pacing().paired) continue;
        assert(sink.received == a && bm_video_frames() == 1);
        bm_video_present(target + 2.0 / 60);
        assert(sink.received == b && bm_video_frames() == 2);
        break;
    }
    assert(bm_video_pacing().paired == 1 && bm_video_dropped() == 1);
    assert(bm_video_pacing().maxWaitMs >= bm_video_average_wait_ms());
    // A busy renderer, a timer fallback and a failed enqueue are three
    // distinct outcomes. None may replay a stale frame on recovery.
    sink.ready = NO;
    assert(!bm_video_queue_image(a, false));
    bm_video_present(0);
    assert(!bm_video_queue_image(b, false));
    sink.ready = YES;
    bm_video_present(0);
    assert(sink.received == b && bm_video_pacing().busy == 1 && bm_video_dropped() == 2);
    assert(!bm_video_queue_image(b, false));
    assert(!bm_video_queue_image(a, false));
    bm_video_present(0);
    assert(sink.received == a && bm_video_dropped() == 3 && !bm_video_take());
    sink.rejectNext = YES;
    assert(!bm_video_queue_image(b, false));
    bm_video_present(0);
    assert(bm_video_pacing().rejected == 1 && bm_video_dropped() == 4 && sink.flushes == 1);
    assert(!bm_video_queue_image(a, false));
    bm_video_present(0);
    assert(bm_video_frames() == 5 && bm_video_decoded() == 9);
    assert(!bm_video_queue_image(a, false));
    assert(!bm_video_queue_image(b, false));
    bm_video_reset();
    bm_video_attach(nil, nil);
    assert(!bm_video_take() && bm_video_pacing().paired == 1);
    bm_video_attach((id)sink, nil);
    assert(!bm_video_pacing().paired && !bm_video_pacing().busy && !bm_video_pacing().maxWaitMs);
    // A full decode queue must not replay stale frames or lose the last
    // image when the display is busy and the source then goes idle.
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 60, &cfg, 0));
    for (int i = 0; i < 14; i++) {
        bm_video_input(i + 1, 1000, 2000, 13 - i);
        assert(!bm_video_queue_image(i == 13 ? b : a, false));
        if (!i) {
            assert(!bm_video_pacing().catchUpDrops);
            bm_video_present(0);
            assert(sink.received == a);
        }
    }
    assert(bm_video_decoded() == 14 && bm_video_dropped() == 12);
    assert(bm_video_pacing().catchUpDrops <= bm_video_dropped());
    sink.ready = NO;
    bm_video_present(0);
    sink.ready = YES;
    bm_video_present(0);
    assert(sink.received == b && bm_video_frames() == 2 && !bm_video_take());
    bm_video_reset();
    bm_video_attach((id)sink, nil);
    assert(!bm_video_pacing().catchUpDrops);
    bm_video_attach(nil, nil);
    CFRelease(a);
    CFRelease(b);
}

// Hold background output work to run it at a chosen point. The bridge links
// to this definition. Everything else goes straight to libdispatch.
static _Atomic bool holdWork;
static dispatch_block_t heldWork;
static void runBlock(void *context) { ((__bridge_transfer dispatch_block_t)context)(); }
void dispatch_async(dispatch_queue_t queue, dispatch_block_t block) {
    if (atomic_load(&holdWork) && queue != dispatch_get_main_queue()) {
        assert(!heldWork);
        heldWork = [block copy];
    } else dispatch_async_f(queue, (__bridge_retained void *)[block copy], runBlock);
}

static void runHeldWork(void) {
    assert(heldWork);
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), heldWork);
    heldWork = nil;
}

@interface CountingScaler : BMUpscaler
@property (atomic) int outputs;
@property (atomic) BOOL full;
// Set both to stop inside an output pass.
@property (atomic) dispatch_semaphore_t entered, gate;
@property (atomic) CVPixelBufferRef source;
// The last pass ran on the thread that decodes in most of these tests.
@property (atomic) BOOL direct;
@end

@implementation CountingScaler {
    _Atomic int _running;
}
- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source busy:(BOOL *)busy {
    *busy = self.full;
    self.direct = NSThread.isMainThread;
    if (*busy) return NULL;
    assert(!atomic_fetch_add(&_running, 1));
    if (self.gate) {
        dispatch_semaphore_signal(self.entered);
        dispatch_semaphore_wait(self.gate, DISPATCH_TIME_FOREVER);
    }
    CVPixelBufferRef output = NULL;
    assert(!CVPixelBufferCreate(NULL, 128, 128, kCVPixelFormatType_32BGRA, NULL, &output));
    id number = attachment(source, CFSTR("frame"));
    if (number) CVBufferSetAttachment(output, CFSTR("frame"), (__bridge CFTypeRef)number, kCVAttachmentMode_ShouldNotPropagate);
    self.outputs++;
    self.source = source;
    atomic_fetch_sub(&_running, 1);
    return output;
}
@end

static void runMain(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static bool shows(TestRenderer *sink, int count) {
    for (int i = 0; i < 400 && sink.count < count; i++) runMain(0.005);
    return sink.count == count;
}

// A hidden window decodes everything but only processes what the timer can
// show. The last image must survive a pause and be current when revealed.
static void checkHidden(void) {
    TestRenderer *sink = [TestRenderer new];
    sink.ready = YES;
    CountingScaler *scaler = [CountingScaler new];
    STREAM_CONFIGURATION cfg = {.fps = 120, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    CVPixelBufferRef a = NULL, b = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &a));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &b));
    bm_video_attach((id)sink, scaler);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    assert(!bm_video_queue_image(a, false));
    bm_video_present(0);
    assert(sink.count == 1 && scaler.outputs == 1);
    bm_video_set_hidden(true);
    for (int i = 0; i < 12; i++) assert(!bm_video_queue_image(i == 11 ? b : a, false));
    assert(scaler.outputs == 1 && bm_video_decoded() == 13);
    // One timer tick shows the newest image even if no other frame arrives.
    double begin = CACurrentMediaTime();
    bm_video_present(0);
    assert(shows(sink, 2) && scaler.outputs == 2 && scaler.source == b && bm_video_processed());
    assert(!bm_video_dropped() && bm_video_pacing().hiddenSkips == 11 && bm_video_decoded() == 13);
    assert(!bm_video_queue_image(a, false));
    // A display link that keeps running cannot ask for more. Skip this on a
    // machine that took a whole timer interval to get here.
    bm_video_present(0);
    runMain(0.005);
    if (CACurrentMediaTime() - begin < 0.07) assert(scaler.outputs == 2 && sink.count == 2);
    // Showing the window needs neither a timer nor another decoded frame.
    bm_video_set_hidden(false);
    assert(shows(sink, 3) && scaler.outputs == 3 && scaler.source == a);
    bm_video_set_hidden(false);
    runMain(0.02);
    assert(sink.count == 3 && scaler.outputs == 3);
    // Only the window state can defer work. A visible stream is processed
    // in full however long the main thread takes to refresh it.
    runMain(0.12);
    for (int i = 0; i < 3; i++) assert(!bm_video_queue_image(a, false));
    assert(scaler.outputs == 6);
    bm_video_present(0);
    // A decoder reset while hidden does not lose the last good image.
    bm_video_set_hidden(true);
    assert(!bm_video_queue_image(b, false));
    bm_video_reset();
    bm_video_set_hidden(false);
    assert(shows(sink, 5) && scaler.source == b);
    // A frame decoded after the window returns always ends up on top.
    for (int i = 0; i < 20; i++) {
        bm_video_set_hidden(true);
        assert(!bm_video_queue_image(a, false));
        bm_video_set_hidden(false);
        assert(!bm_video_queue_image(b, false));
        runMain(0.002);
        bm_video_present(0);
        runMain(0.002);
        assert(scaler.source == b && !bm_video_take());
    }
    // Keep the last image if every output surface is in use.
    bm_video_set_hidden(true);
    assert(!bm_video_queue_image(a, false));
    uint64_t drops = bm_video_dropped();
    int count = sink.count;
    scaler.full = YES;
    bm_video_set_hidden(false);
    runMain(0.02);
    assert(sink.count == count);
    scaler.full = NO;
    bm_video_present(0);
    assert(shows(sink, count + 1) && scaler.source == a && bm_video_dropped() == drops);
    // HDR has no processing to save and keeps the direct path.
    bm_video_set_hidden(true);
    assert(!bm_video_queue_image(a, false));
    assert(!bm_video_queue_image(b, true));
    int outputs = scaler.outputs;
    bm_video_present(0);
    assert(sink.count == count + 2 && sink.received == b && scaler.outputs == outputs && bm_video_hdr());
    // Teardown can overlap a request. Nothing reaches the old renderer.
    assert(!bm_video_queue_image(a, false));
    bm_video_set_hidden(false);
    bm_video_reset();
    bm_video_attach(nil, nil);
    runMain(0.02);
    assert(sink.count == count + 2 && !bm_video_take());
    // A stream without processing also keeps the direct path.
    bm_video_attach((id)sink, nil);
    assert(!bm_video_pacing().hiddenSkips);
    bm_video_set_hidden(true);
    assert(!bm_video_queue_image(a, false));
    bm_video_present(0);
    assert(sink.count == count + 3 && sink.received == a && !bm_video_pacing().hiddenSkips);
    bm_video_reset();
    bm_video_attach(nil, nil);
    CFRelease(a);
    CFRelease(b);
    puts("PASS: hidden output work, current image after a pause and surface pressure");
}

// After the window returns, a frame that is dropped itself must not take the
// kept image with it. The host may pause before sending another.
static void checkKeptImage(void) {
    static STREAM_CONFIGURATION cfg = {.fps = 60, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    CVPixelBufferRef a = NULL, b = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &a));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &b));
    TestRenderer *sink = [TestRenderer new];
    sink.ready = YES;
    for (int catchUp = 0; catchUp < 2; catchUp++) {
        CountingScaler *scaler;
        bool dropped = false;
        // A stalled machine can miss the source interval in which a frame
        // is skipped to catch up. Try again.
        for (int i = 0; i < 20 && !dropped; i++) {
            heldWork = nil;
            scaler = [CountingScaler new];
            bm_video_attach((id)sink, scaler);
            assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 60, &cfg, 0));
            bm_video_input(1, 0, 0, 2);
            assert(!bm_video_queue_image(a, false));
            bm_video_present(0);
            bm_video_set_hidden(true);
            assert(!bm_video_queue_image(b, false));
            atomic_store(&holdWork, true);
            bm_video_set_hidden(false);
            atomic_store(&holdWork, false);
            scaler.full = !catchUp;
            bm_video_input(3, 0, 0, catchUp);
            assert(!bm_video_queue_image(a, false));
            scaler.full = NO;
            BMPacingStats stats = bm_video_pacing();
            dropped = catchUp ? stats.catchUpDrops : stats.surfaceDrops;
        }
        assert(dropped && bm_video_dropped() == 1);
        int count = sink.count;
        runHeldWork();
        assert(shows(sink, count + 1) && scaler.source == b && !bm_video_pacing().hiddenSkips);
    }
    bm_video_reset();
    bm_video_attach(nil, nil);
    CFRelease(a);
    CFRelease(b);
    puts("PASS: kept image when the frame after a return is dropped");
}

static CountingScaler *hiddenSession(TestRenderer *sink, bool gated, CVPixelBufferRef image) {
    static STREAM_CONFIGURATION cfg = {.fps = 120, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    CountingScaler *scaler = [CountingScaler new];
    if (gated) {
        scaler.entered = dispatch_semaphore_create(0);
        scaler.gate = dispatch_semaphore_create(0);
    }
    bm_video_attach((id)sink, scaler);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    bm_video_set_hidden(true);
    assert(!bm_video_queue_image(image, false));
    return scaler;
}

static void *resetVideo(void *finished) {
    bm_video_reset();
    atomic_store((_Atomic bool *)finished, true);
    return NULL;
}

// Output work can outlive its request and even its session. It must not
// process or show anything for the next one, nor block a disconnect.
static void checkSessions(void) {
    CVPixelBufferRef a = NULL, b = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &a));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &b));
    TestRenderer *before = [TestRenderer new], *after = [TestRenderer new];
    before.ready = after.ready = YES;

    // Replace the session while its output pass is running.
    CountingScaler *old = hiddenSession(before, true, a);
    bm_video_present(0);
    dispatch_semaphore_wait(old.entered, DISPATCH_TIME_FOREVER);
    dispatch_semaphore_t gate = old.gate;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ dispatch_semaphore_signal(gate); });
    CountingScaler *next = hiddenSession(after, false, b);
    assert(old.outputs == 1);
    runMain(0.02);
    assert(!before.count && !after.count && !next.outputs);
    bm_video_present(0);
    assert(shows(after, 1) && next.outputs == 1 && next.source == b && old.outputs == 1);

    // Replace it before the pass has started.
    atomic_store(&holdWork, true);
    old = hiddenSession(before, false, a);
    bm_video_present(0);
    atomic_store(&holdWork, false);
    bm_video_attach(nil, nil);
    next = hiddenSession(after, false, b);
    runHeldWork();
    assert(!old.outputs && !next.outputs);
    runMain(0.02);
    assert(!before.count && after.count == 1 && !bm_video_pacing().hiddenSkips);
    bm_video_present(0);
    assert(shows(after, 2) && next.outputs == 1 && next.source == b);

    // Disconnecting cancels a pass that has not started.
    atomic_store(&holdWork, true);
    old = hiddenSession(before, false, a);
    bm_video_present(0);
    atomic_store(&holdWork, false);
    bm_video_cancel_wait();
    runHeldWork();
    assert(!old.outputs);
    // The session queue's reset waits for one that has. The main thread does
    // not, and detaches only after the reset.
    old = hiddenSession(before, true, a);
    bm_video_present(0);
    dispatch_semaphore_wait(old.entered, DISPATCH_TIME_FOREVER);
    bm_video_cancel_wait();
    _Atomic bool finished = false;
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, resetVideo, &finished));
    runMain(0.02);
    assert(!atomic_load(&finished));
    dispatch_semaphore_signal(old.gate);
    assert(!pthread_join(thread, NULL) && atomic_load(&finished));
    bm_video_attach(nil, nil);
    runMain(0.02);
    assert(!before.count && after.count == 2);
    CFRelease(a);
    CFRelease(b);
    puts("PASS: output work across sessions and disconnects");
}

@interface OrderedRenderer : TestRenderer
@property int last;
@end

@implementation OrderedRenderer
- (void)enqueueSampleBuffer:(CMSampleBufferRef)frame {
    [super enqueueSampleBuffer:frame];
    int number = [attachment(CMSampleBufferGetImageBuffer(frame), CFSTR("frame")) intValue];
    assert(number > _last);
    _last = number;
}
@end

enum { DecodedFrames = 200 };
static void *decodeFrames(void *unused) {
    (void)unused;
    for (int i = 1; i <= DecodedFrames; i++) @autoreleasepool {
        CVPixelBufferRef image = NULL;
        assert(!CVPixelBufferCreate(NULL, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &image));
        CVBufferSetAttachment(image, CFSTR("frame"), (__bridge CFTypeRef)@(i), kCVAttachmentMode_ShouldNotPropagate);
        bm_video_input(i, 0, 0, 0);
        // About half of these overlap the next one.
        atomic_store(&arrived, i % 8);
        assert(!bm_video_queue_image(image, false));
        CFRelease(image);
        usleep(2000);
    }
    atomic_store(&arrived, 0);
    return NULL;
}

// Decode on its own thread as in the app while the window comes and goes.
// Thread Sanitizer covers the handoff between the three threads here.
static void checkVisibilityChanges(void) {
    OrderedRenderer *sink = [OrderedRenderer new];
    sink.ready = YES;
    bm_video_attach((id)sink, [CountingScaler new]);
    STREAM_CONFIGURATION cfg = {.fps = 120, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    pthread_t decoder;
    assert(!pthread_create(&decoder, NULL, decodeFrames, NULL));
    for (int i = 0; bm_video_decoded() < DecodedFrames; i++) {
        bm_video_set_hidden(i % 8 < 5);
        bm_video_present(i % 2 ? 0 : CACurrentMediaTime() + 0.008);
        runMain(0.005);
    }
    assert(!pthread_join(decoder, NULL));
    bm_video_set_hidden(false);
    for (int i = 0; i < 400 && sink.last < DecodedFrames; i++) {
        runMain(0.005);
        bm_video_present(0);
    }
    assert(sink.last == DecodedFrames);
    bm_video_reset();
    bm_video_attach(nil, nil);
    puts("PASS: frame order and current image across visibility changes");
}

typedef struct {
    CVPixelBufferRef image;
    bool hdr;
    _Atomic bool finished;
} Next;

static void *queueNext(void *context) {
    Next *next = context;
    assert(!bm_video_queue_image(next->image, next->hdr));
    atomic_store(&next->finished, true);
    return NULL;
}

// Queue an image whose output pass stops inside the GPU work.
static CountingScaler *overlapSession(TestRenderer *sink, CVPixelBufferRef image) {
    static STREAM_CONFIGURATION cfg = {.fps = 120, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    CountingScaler *scaler = [CountingScaler new];
    scaler.entered = dispatch_semaphore_create(0);
    scaler.gate = dispatch_semaphore_create(0);
    bm_video_attach((id)sink, scaler);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    atomic_store(&arrived, 4);
    assert(!bm_video_queue_image(image, false));
    atomic_store(&arrived, 0);
    dispatch_semaphore_wait(scaler.entered, DISPATCH_TIME_FOREVER);
    return scaler;
}

// A deep burst leaves one GPU pass running while the decoder goes on. No
// later image, window change, reset or disconnect may get ahead of it.
static void checkOverlap(void) {
    CVPixelBufferRef a = NULL, b = NULL, large = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &a));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &b));
    assert(!CVPixelBufferCreate(NULL, 256, 128, format, NULL, &large));
    TestRenderer *sink = [TestRenderer new];
    sink.ready = YES;

    // Overlap only processed SDR at 120 fps with more than three newer units.
    const struct { int fps, newer; bool overlaps; } cases[] = {{120, 0, false}, {120, 3, false}, {60, 30, false}, {120, 4, true}};
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        CountingScaler *scaler = [CountingScaler new];
        STREAM_CONFIGURATION cfg = {.fps = cases[i].fps, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
        bm_video_attach((id)sink, scaler);
        assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, cfg.fps, &cfg, 0));
        atomic_store(&arrived, cases[i].newer);
        assert(!bm_video_queue_image(a, false));
        bm_video_reset();
        assert(scaler.outputs == 1 && scaler.direct == !cases[i].overlaps && bm_video_decoded() == 1);
        CFRelease(bm_video_take());
        assert(!bm_video_queue_image(b, true) && scaler.outputs == 1);
        CMSampleBufferRef frame = bm_video_take();
        assert(CMSampleBufferGetImageBuffer(frame) == b);
        CFRelease(frame);
        bm_video_set_hidden(true);
        assert(!bm_video_queue_image(a, false) && scaler.outputs == 1);
        bm_video_reset();
    }

    // The next image waits, whether it is processed, HDR, another size or
    // kept for a hidden window. The earlier output never replaces it.
    enum { Processed, HDR, Size, Hidden, Cases };
    for (int i = 0; i < Cases; i++) {
        int count = sink.count;
        CountingScaler *scaler = overlapSession(sink, a);
        assert(!bm_video_decoded() && !bm_video_take());
        if (i == Hidden) bm_video_set_hidden(true);
        Next next = {.image = i == Size ? large : b, .hdr = i == HDR};
        pthread_t thread;
        assert(!pthread_create(&thread, NULL, queueNext, &next));
        runMain(0.02);
        assert(!atomic_load(&next.finished) && !scaler.outputs);
        dispatch_semaphore_t gate = scaler.gate;
        scaler.gate = nil;
        dispatch_semaphore_signal(gate);
        assert(!pthread_join(thread, NULL) && bm_video_decoded() == 2);
        assert(scaler.outputs == (i == Processed || i == Size ? 2 : 1));
        bm_video_present(0);
        assert(shows(sink, count + 1));
        assert(i == HDR ? sink.received == b : scaler.source == next.image);
        assert(!bm_video_take() && bm_video_dropped() == 1 && !bm_video_pacing().hiddenSkips);
        bm_video_reset();
    }

    // A request for the image kept while hidden cannot join a running pass.
    CountingScaler *scaler = [CountingScaler new];
    scaler.entered = dispatch_semaphore_create(0);
    scaler.gate = dispatch_semaphore_create(0);
    STREAM_CONFIGURATION cfg = {.fps = 120, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    bm_video_attach((id)sink, scaler);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    bm_video_set_hidden(true);
    assert(!bm_video_queue_image(a, false));
    atomic_store(&holdWork, true);
    bm_video_set_hidden(false);
    atomic_store(&holdWork, false);
    atomic_store(&arrived, 4);
    assert(!bm_video_queue_image(b, false));
    atomic_store(&arrived, 0);
    dispatch_semaphore_wait(scaler.entered, DISPATCH_TIME_FOREVER);
    int count = sink.count;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), heldWork);
    heldWork = nil;
    runMain(0.02);
    assert(sink.count == count && !scaler.outputs);
    dispatch_semaphore_signal(scaler.gate);
    assert(shows(sink, count + 1) && scaler.outputs == 1 && scaler.source == b);
    assert(bm_video_pacing().hiddenSkips == 1 && !bm_video_take());
    bm_video_reset();

    // An armed refresh wakes for the finished output, unless cancelled.
    for (int cancel = 0; cancel < 2; cancel++) {
        scaler = overlapSession(sink, a);
        dispatch_semaphore_signal(scaler.gate);
        bm_video_reset();
        bm_video_present(0);
        count = sink.count;
        atomic_store(&arrived, 4);
        assert(!bm_video_queue_image(b, false));
        atomic_store(&arrived, 0);
        dispatch_semaphore_wait(scaler.entered, DISPATCH_TIME_FOREVER);
        bm_video_present(CACurrentMediaTime() + 0.5);
        if (cancel) bm_video_cancel_wait();
        dispatch_semaphore_signal(scaler.gate);
        bm_video_reset();
        runMain(0.02);
        assert(sink.count == count + !cancel);
    }

    // A full pool and a failed processor behave as in the direct path.
    scaler = [CountingScaler new];
    scaler.full = YES;
    bm_video_attach((id)sink, scaler);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    atomic_store(&arrived, 4);
    for (int i = 0; i < 4; i++) assert(!bm_video_queue_image(a, false));
    bm_video_reset();
    assert(bm_video_pacing().surfaceDrops == 3 && bm_video_dropped() == 3 && bm_video_decoded() == 4);
    bm_video_present(0);
    assert(sink.received == a && !bm_video_processed());
    FailingScaler *failed = [FailingScaler new];
    bm_video_attach((id)sink, failed);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 120, &cfg, 0));
    assert(!bm_video_queue_image(a, false) && !bm_video_queue_image(b, false));
    atomic_store(&arrived, 0);
    bm_video_present(0);
    assert(sink.received == b && failed.attempts == 1 && bm_video_decoded() == 2);

    // The session queue's reset waits for the pass and the main thread does
    // not. Detaching then leaves nothing to show or run.
    count = sink.count;
    scaler = overlapSession(sink, a);
    bm_video_cancel_wait();
    _Atomic bool finished = false;
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, resetVideo, &finished));
    runMain(0.02);
    assert(!atomic_load(&finished));
    long retained = CFGetRetainCount(a);
    dispatch_semaphore_signal(scaler.gate);
    assert(!pthread_join(thread, NULL) && atomic_load(&finished));
    assert(CFGetRetainCount(a) == retained - 1);
    bm_video_attach(nil, nil);
    runMain(0.02);
    assert(sink.count == count && !bm_video_take());
    CFRelease(a);
    CFRelease(b);
    CFRelease(large);
    puts("PASS: one overlapped output, its order, window changes, failures and teardown");
}

static void checkDetail(void) {
    if (!MTLCreateSystemDefaultDevice()) return;
    BMUpscaler *processor = [[BMUpscaler alloc] initWithWidth:128 height:128 upscale:NO sharpen:YES];
    assert(processor);
    CVPixelBufferRef image = NULL;
    NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    assert(!CVPixelBufferCreate(NULL, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                (__bridge CFDictionaryRef)attrs, &image));
    // A blurred rising edge and a hard falling edge, with flat gray below.
    const uint8_t ramp[] = {48,48,48,48,58,88,136,166,176,176,176,176,176,48,48,48};
    assert(!CVPixelBufferLockBaseAddress(image, 0));
    for (int p = 0; p < 2; p++) {
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(image, p);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(image, p);
        for (int y = 0; y < 128 / (p + 1); y++) {
            for (int x = 0; x < 128; x++) base[y * stride + x] = p ? 128 : y < 64 ? ramp[x % 16] : 160;
        }
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    TestRenderer *sink = [TestRenderer new];
    sink.ready = YES;
    bm_video_attach((id)sink, processor);
    assert(!bm_video_queue_image(image, false));
    bm_video_present(0);
    assert(bm_video_processed() && bm_video_dimensions().width == 128 && bm_video_dimensions().height == 128);
    // Hold a second sample while reading its pixels. The mock renderer
    // borrows its buffer only during enqueue.
    assert(!bm_video_queue_image(image, false));
    CMSampleBufferRef frame = bm_video_take();
    assert(frame);
    CVPixelBufferRef out = CMSampleBufferGetImageBuffer(frame);
    assert(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_32BGRA);
    assert(!CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
    size_t stride = CVPixelBufferGetBytesPerRow(out);
    uint8_t *row = (uint8_t *)CVPixelBufferGetBaseAddress(out) + 32 * stride;
    int low = row[4], high = row[40];
    assert(low < 45 && high > 160 && row[64 * stride] > 140);
    assert(row[6 * 4] - row[5 * 4] > 0.41 * (high - low));
    assert(abs(row[12 * 4] - high) <= 1 && abs(row[13 * 4] - low) <= 1);
    for (int i = 0; i < 16; i++) assert(row[i * 4] >= low - 1 && row[i * 4] <= high + 1);
    CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
    CFRelease(frame);
    bm_video_reset();
    bm_video_attach(nil, nil);
    // Hold real pool surfaces to exercise both retry and fallback, without
    // relying on how long this machine's renderer holds an IOSurface.
    processor = [[BMUpscaler alloc] initWithWidth:128 height:128 upscale:NO sharpen:YES];
    bm_video_attach((id)sink, processor);
    STREAM_CONFIGURATION cfg = {.fps = 60, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 60, &cfg, 0));
    CVPixelBufferRef held[6];
    BOOL busy;
    for (int i = 0; i < 4; i++) @autoreleasepool {
        held[i] = [processor copyOutput:image busy:&busy];
        assert(held[i] && !busy);
    }
    for (int i = 0; i < 3; i++) @autoreleasepool {
        assert(!bm_video_queue_image(image, false));
    }
    assert(bm_video_dropped() == 1 && !bm_video_pacing().surfaceDrops);
    bm_video_present(0);
    assert(bm_video_processed());
    for (int i = 4; i < 6; i++) @autoreleasepool {
        held[i] = [processor copyOutput:image busy:&busy];
        assert(held[i] && !busy);
    }
    assert(!bm_video_queue_image(image, false));
    assert(!bm_video_take() && bm_video_pacing().surfaceDrops == 1);
    CFRelease(held[5]);
    @autoreleasepool {
        assert(!bm_video_queue_image(image, false));
        bm_video_present(0);
        assert(bm_video_processed());
    }
    held[5] = [processor copyOutput:image busy:&busy];
    assert(held[5] && !busy);
    for (int i = 0; i < 4; i++) assert(!bm_video_queue_image(image, false));
    bm_video_present(0);
    assert(!bm_video_processed() && sink.received == image && bm_video_pacing().surfaceDrops == 4);
    for (int i = 0; i < 6; i++) CFRelease(held[i]);
    bm_video_reset();
    bm_video_attach(nil, nil);
    CFRelease(image);
    puts("PASS: native SDR sharpening, soft edge contrast, flat fields and hard edge bounds");
}

// A vertically asymmetric NV12 chart catches a flipped Metal texture and
// checks that the scaler preserves orientation, black level and channels.
static void checkUpscale(void) {
    if (!BMUpscaler.supported) {
        puts("SKIP: MetalFX spatial scaling unavailable on this device");
        return;
    }
    assert(![[BMUpscaler alloc] initWithWidth:3840 height:2160 upscale:YES sharpen:NO]);
    for (int h = 720; h <= 1440; h += 360) @autoreleasepool {
        int w = h * 16 / 9;
        BMUpscaler *scaler = [[BMUpscaler alloc] initWithWidth:w height:h upscale:YES sharpen:h == 1080];
        assert(scaler);
        CVPixelBufferRef image = NULL;
        NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
        assert(!CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    (__bridge CFDictionaryRef)attrs, &image));
        assert(!CVPixelBufferLockBaseAddress(image, 0));
        for (int p = 0; p < 2; p++) {
            uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(image, p);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(image, p);
            for (int y = 0; y < h / (p + 1); y++) {
                for (int x = 0; x < w; x++) {
                    int luma = x < w / 2 ? (y < h / 2 ? 16 : 235) : 81;
                    int chroma = x < w / 2 ? 128 : (x % 2 ? 240 : 90);
                    base[y * stride + x] = p ? chroma : luma;
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(image, 0);
        bm_video_attach((id)[TestRenderer new], scaler);
        assert(!bm_video_queue_image(image, false));
        CMSampleBufferRef frame = bm_video_take();
        assert(frame);
        CVPixelBufferRef out = CMSampleBufferGetImageBuffer(frame);
        assert(CVPixelBufferGetWidth(out) == 3840 && CVPixelBufferGetHeight(out) == 2160);
        assert(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_32BGRA);
        assert([attachment(out, kCVImageBufferTransferFunctionKey) isEqual:(__bridge id)kCVImageBufferTransferFunction_sRGB]);
        assert(!CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
        size_t stride = CVPixelBufferGetBytesPerRow(out);
        uint8_t *black = (uint8_t *)CVPixelBufferGetBaseAddress(out) + stride * 540 + 960 * 4;
        uint8_t *red = black + 1920 * 4, *white = black + 1080 * stride;
        assert(black[0] < 10 && black[1] < 10 && black[2] < 10 && black[3] == 255);
        assert(white[0] > 245 && white[1] > 245 && white[2] > 245);
        assert(red[0] < 30 && red[1] < 30 && red[2] > 225);
        CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
        CFRelease(frame);
        CFRelease(image);
        bm_video_reset();
        bm_video_attach(nil, nil);
    }
    puts("PASS: MetalFX 720p, 1080p and 1440p to 4K, color and orientation");
}

int main(void) {
    @autoreleasepool {
        checkFormats();
        checkAV1();
        checkHDR();
        checkPacing();
        checkBursts();
        checkHidden();
        checkKeptImage();
        checkSessions();
        checkVisibilityChanges();
        checkOverlap();
        checkDetail();
        checkUpscale();
        puts("PASS: AV1 configuration, HDR10 metadata, SDR transitions and busy renderer recovery");
    }
}
