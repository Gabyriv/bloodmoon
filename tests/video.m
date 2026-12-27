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

// Replace the clock in video.m to replay exact refresh and decode times.
static double fakeNow;
CFTimeInterval CACurrentMediaTime(void) {
    return fakeNow ?: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}
CMTime CMClockGetTime(CMClockRef clock) {
    (void)clock;
    return CMTimeMakeWithSeconds(CACurrentMediaTime(), NSEC_PER_SEC);
}

static void queueAt(double now, CVPixelBufferRef image) {
    fakeNow = now;
    assert(!bm_video_queue_image(image, false));
}

static void drainWakes(void) {
    __block bool done = false;
    dispatch_async(dispatch_get_main_queue(), ^{ done = true; });
    while (!done) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, true);
}

// Begin with one frame waiting, then decode each new one halfway between
// steady 60 Hz refreshes. Stop after a refresh, before its frame arrives.
// Return the first refresh that also took the frame arriving after it.
static int replayWaiting(TestRenderer *sink, CVPixelBufferRef image, int refreshes) {
    STREAM_CONFIGURATION cfg = {.fps = 60, .width = 128, .height = 128, .supportedVideoFormats = VIDEO_FORMAT_H264};
    bm_video_attach((id)sink, nil);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 128, 128, 60, &cfg, 0));
    sink.count = 0;
    int first = 0;
    for (int i = 0; i <= refreshes; i++) {
        double refresh = 100 + i / 60.0;
        queueAt(refresh - 0.5 / 60, image);
        drainWakes();
        if (!first && sink.count == i + 1) first = i - 1;
        fakeNow = refresh;
        bm_video_present(refresh + 1.0 / 60);
        assert(sink.count == i + 1);
    }
    return first;
}

static void checkWaiting(void) {
    TestRenderer *sink = [TestRenderer new];
    sink.ready = YES;
    CVPixelBufferRef image = NULL;
    assert(!CVPixelBufferCreate(NULL, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &image));
    // One frame that waits must not delay every later one by a refresh.
    int extra = replayWaiting(sink, image, 120);
    assert(extra >= 15 && extra <= 17);
    assert(bm_video_frames() == 121 && !bm_video_dropped());
    assert(bm_video_average_wait_ms() < 2);
    // A disconnect, a new refresh and the deadline all revoke that wake.
    double refresh = 100 + extra / 60.0;
    replayWaiting(sink, image, extra);
    bm_video_cancel_wait();
    queueAt(refresh + 0.008, image);
    drainWakes();
    assert(sink.count == extra + 1);
    replayWaiting(sink, image, extra);
    queueAt(refresh + 0.008, image);
    bm_video_cancel_wait();
    drainWakes();
    assert(sink.count == extra + 1);
    replayWaiting(sink, image, extra);
    queueAt(refresh + 0.008, image);
    bm_video_attach(nil, nil);
    drainWakes();
    assert(sink.count == extra + 1);
    replayWaiting(sink, image, extra);
    queueAt(refresh + 0.008, image);
    fakeNow = refresh + 1.0 / 60;
    bm_video_present(refresh + 2.0 / 60);
    assert(sink.count == extra + 2);
    queueAt(refresh + 0.018, image);
    drainWakes();
    assert(sink.count == extra + 2);
    replayWaiting(sink, image, extra);
    queueAt(refresh + 0.016, image);
    drainWakes();
    assert(sink.count == extra + 1);
    // The same frame inside the deadline proves that the wake was armed.
    replayWaiting(sink, image, extra);
    queueAt(refresh + 0.008, image);
    drainWakes();
    assert(sink.count == extra + 2);
    bm_video_reset();
    bm_video_attach(nil, nil);
    fakeNow = 0;
    CFRelease(image);
    puts("PASS: a waiting frame delays only itself, and its wake ends with the refresh or session");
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
        checkWaiting();
        checkDetail();
        checkUpscale();
        puts("PASS: AV1 configuration, HDR10 metadata, SDR transitions and busy renderer recovery");
    }
}
