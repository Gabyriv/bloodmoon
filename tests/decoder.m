// Exercise the real session and sample construction with a decoder that
// retains input and completes references in reverse order.
#import "video.h"
#import "upscale.h"
#import <VideoToolbox/VideoToolbox.h>
#import <QuartzCore/QuartzCore.h>
#include <Limelight.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>

static double now = 1, decodeDelay;
static CVPixelBufferRef image;
static VTDecompressionOutputHandler pending[6];
static CMSampleBufferRef held[6];
static uint8_t expected[6];
static uint8_t bytes[128 * 1024 + 1];
static int count, visible;
static enum { Success, Reject, Error, Dropped, NoImage, Missing, WaitError } fault;

bool LiGetHdrMetadata(PSS_HDR_METADATA metadata) { (void)metadata; return false; }
CFTimeInterval testMediaTime(void) { return now; }
static int arrived;
int LiGetPendingVideoFrames(void) { return arrived; }

// The bridge links to this definition.
static _Atomic int failures;
OSStatus CMSampleBufferCreateReadyWithImageBuffer(CFAllocatorRef allocator, CVImageBufferRef buffer,
    CMVideoFormatDescriptionRef format, const CMSampleTimingInfo *timing, CMSampleBufferRef *sample) {
    if (atomic_load(&failures)) {
        atomic_fetch_sub(&failures, 1);
        return kCMSampleBufferError_AllocationFailed;
    }
    return CMSampleBufferCreateForImageBuffer(allocator, buffer, true, NULL, NULL, format, timing, sample);
}

static uint8_t firstByte(CMSampleBufferRef sample) {
    uint8_t value;
    assert(!CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(sample), 0, 1, &value));
    return value;
}

OSStatus testDecode(VTDecompressionSessionRef session, CMSampleBufferRef sample,
                    VTDecodeFrameFlags flags, VTDecodeInfoFlags *info, VTDecompressionOutputHandler output) {
    (void)session;
    (void)info;
    char *base;
    assert(!CMBlockBufferGetDataPointer(CMSampleBufferGetDataBuffer(sample), 0, NULL, NULL, &base));
    if (!flags) {
        assert(!count && base == (char *)bytes);
        visible++;
        now += decodeDelay;
        output(0, 0, image, kCMTimeInvalid, kCMTimeInvalid);
        return 0;
    }
    assert(flags == kVTDecodeFrame_EnableAsynchronousDecompression && count < 6 && base != (char *)bytes);
    if (fault == Reject) return kVTVideoDecoderBadDataErr;
    held[count] = (CMSampleBufferRef)CFRetain(sample);
    expected[count] = firstByte(sample);
    pending[count++] = [output copy];
    return 0;
}

OSStatus testWait(VTDecompressionSessionRef session) {
    (void)session;
    while (count) {
        int i = --count;
        assert(firstByte(held[i]) == expected[i]);
        if (i || fault != Missing) {
            pending[i](!i && fault == Error ? kVTVideoDecoderBadDataErr : 0,
                       !i && fault == Dropped ? kVTDecodeInfo_FrameDropped : 0,
                       !i && fault == NoImage ? NULL : image, kCMTimeInvalid, kCMTimeInvalid);
        }
        CFRelease(held[i]);
        pending[i] = nil;
    }
    return fault == WaitError ? kVTInvalidSessionErr : 0;
}

static int sendBytes(int number, int newer, size_t size) {
    // Parameter sets from the 64x64 H.264 fixture in native/media.m.
    static const uint8_t sps[] = {
        0x67, 0x42, 0xc0, 0x0a, 0xda, 0x10, 0x9b, 0x01, 0x10, 0x00, 0x00,
        0x03, 0x00, 0x10, 0x00, 0x00, 0x03, 0x03, 0x20, 0xf1, 0x22, 0x6a
    };
    static const uint8_t pps[] = {0x68, 0xce, 0x03, 0xbc, 0x80};
    bytes[0] = number;
    bm_video_input(number, 0, 0, newer);
    bool idr = number == 1;
    int result = bm_video_decode(NULL, 0, sps, idr ? sizeof(sps) : 0, pps, idr ? sizeof(pps) : 0,
                                 bytes, size, false);
    bytes[0] = 0; // The caller may reuse the input immediately.
    return result;
}

static int sendFrame(int number, int newer) {
    return sendBytes(number, newer, 32);
}

// Its passes stop at the gate, except on the decoder's own thread.
@interface GatedScaler : BMUpscaler
@property (atomic) int outputs, overlapped;
@end

@implementation GatedScaler {
@public
    dispatch_semaphore_t _entered, _gate;
}
- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source busy:(BOOL *)busy {
    (void)source;
    *busy = NO;
    if (!pthread_main_np()) {
        self.overlapped++;
        dispatch_semaphore_signal(_entered);
        dispatch_semaphore_wait(_gate, DISPATCH_TIME_FOREVER);
    }
    CVPixelBufferRef output = NULL;
    assert(!CVPixelBufferCreate(NULL, 128, 128, kCVPixelFormatType_32BGRA, NULL, &output));
    self.outputs++;
    return output;
}
@end

static void startBurst(GatedScaler *scaler) {
    static STREAM_CONFIGURATION cfg = {.width = 64, .height = 64, .fps = 120, .supportedVideoFormats = VIDEO_FORMAT_H264};
    bm_video_attach(nil, scaler);
    assert(!bm_video_setup(VIDEO_FORMAT_H264, 64, 64, 120, &cfg, 0));
    now += 0.1;
    arrived = 10;
    // The rest of the burst arrives while its first picture decodes.
    assert(!sendFrame(1, 0));
    arrived = 0;
    assert(!dispatch_semaphore_wait(scaler->_entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
}

static void openGate(GatedScaler *scaler) {
    dispatch_semaphore_t gate = scaler->_gate;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ dispatch_semaphore_signal(gate); });
}

// References keep reaching VideoToolbox during a GPU pass. The next visible
// picture, a keyframe and a reset wait for it and report its failure.
static void checkOverlap(void) {
    GatedScaler *scaler = [GatedScaler new];
    scaler->_entered = dispatch_semaphore_create(0);
    scaler->_gate = dispatch_semaphore_create(0);
    uint64_t decoded = bm_video_decoded(), dropped = bm_video_dropped();
    startBurst(scaler);
    for (int i = 2; i <= 5; i++) assert(!sendFrame(i, 11 - i) && count == i - 1);
    assert(!scaler.outputs && !bm_video_take() && bm_video_decoded() == decoded);
    now += 0.01;
    openGate(scaler);
    assert(!sendFrame(6, 2) && scaler.outputs == 2 && scaler.overlapped == 1 && !count);
    assert(bm_video_decoded() == decoded + 6 && bm_video_dropped() == dropped + 5);
    CFRelease(bm_video_take());

    // A failure of both the output and its fallback ends the chain at the
    // next visible picture. A fresh keyframe recovers at once.
    for (int keyframe = 0; keyframe < 2; keyframe++) {
        int before = scaler.outputs;
        decoded = bm_video_decoded();
        startBurst(scaler);
        atomic_store(&failures, 2);
        assert(!sendFrame(2, 5) && !sendFrame(3, 4));
        now += 0.01;
        openGate(scaler);
        if (!keyframe) assert(sendFrame(4, 3) && scaler.outputs == before + 1 && sendFrame(5, 2));
        assert(!sendFrame(1, 0) && !atomic_load(&failures));
        assert(bm_video_decoded() == decoded + 3);
        CFRelease(bm_video_take());
    }

    startBurst(scaler);
    assert(!sendFrame(2, 5) && count == 1);
    openGate(scaler);
    int before = scaler.outputs;
    bm_video_reset();
    assert(scaler.outputs == before + 1 && !count);
    bm_video_attach(nil, nil);
    assert(!bm_video_take());
    puts("PASS: references during a GPU pass, its failure and teardown");
}

int main(void) {
    @autoreleasepool {
        assert(!CVPixelBufferCreate(NULL, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    NULL, &image));
        STREAM_CONFIGURATION cfg = {.width = 64, .height = 64, .fps = 120, .supportedVideoFormats = VIDEO_FORMAT_H264};
        bm_video_attach(nil, nil);
        assert(!bm_video_setup(VIDEO_FORMAT_H264, 64, 64, 120, &cfg, 0));
        assert(!sendFrame(1, 10) && visible == 1);
        for (int i = 2; i <= 7; i++) {
            assert(!sendFrame(i, 11 - i));
            assert(count == (i - 1) % 6);
        }
        assert(!count && visible == 1 && bm_video_decoded() == 7 && bm_video_dropped() == 6);
        assert(!sendFrame(8, 3) && count == 1);
        assert(!sendFrame(9, 2) && !sendFrame(10, 1) && count == 3);
        decodeDelay = 0.001;
        assert(!sendFrame(11, 0) && !count && visible == 2 && bm_video_decoded() == 11);
        assert(bm_video_decode_history() == 1);
        assert(bm_video_pacing().catchUpDrops == 9);
        CMSampleBufferRef last = bm_video_take();
        assert(last);
        CFRelease(last);

        assert(!sendFrame(12, 2) && !count);
        assert(!sendBytes(13, 8, sizeof(bytes)) && !count);
        assert(!sendBytes(14, 7, sizeof(bytes) - 1) && count == 1);
        bm_video_set_hidden(true);
        assert(!sendFrame(15, 6) && !count);
        bm_video_set_hidden(false);
        assert(!sendFrame(16, 5) && count == 1);
        now += 0.01;
        assert(!sendFrame(17, 4) && !count);
        assert(bm_video_decode_history() == 1);
        decodeDelay = 0.003;
        assert(!sendFrame(18, 0) && bm_video_decode_history() == 2);
        decodeDelay = 0;

        for (fault = Reject; fault <= WaitError; fault++) {
            now += 0.1;
            assert(!sendFrame(1, 6));
            int before = visible;
            if (fault == Reject) {
                assert(sendFrame(2, 5));
            } else {
                assert(!sendFrame(2, 5) && !sendFrame(3, 4) && count == 2);
                assert(sendFrame(4, 0));
            }
            assert(!count && visible == before && sendFrame(5, 0));
        }
        // A fresh keyframe doesn't need any of the failed references.
        fault = Error;
        now += 0.1;
        assert(!sendFrame(1, 6) && !sendFrame(2, 5) && count == 1);
        assert(!sendFrame(1, 0) && !count);
        fault = Success;
        now += 0.1;
        assert(!sendFrame(1, 6) && !sendFrame(2, 5) && count == 1);
        bm_video_reset();
        assert(!count && !bm_video_decode_history());
        cfg.fps = 60;
        assert(!bm_video_setup(VIDEO_FORMAT_H264, 64, 64, 60, &cfg, 0));
        now += 0.1;
        assert(!sendFrame(1, 6) && !sendFrame(2, 5) && !count);
        decodeDelay = 0.001;
        assert(!sendFrame(1, 0) && !bm_video_decode_history());
        assert(!sendFrame(2, 0) && bm_video_decode_history() == 1);
        bm_video_reset();
        assert(!bm_video_decode_history());
        bm_video_attach(nil, nil);
        checkOverlap();
        CFRelease(image);
        puts("PASS: reference lifetime, bounded batches, ordering, errors and teardown");
    }
}
