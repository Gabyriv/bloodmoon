// Exercise the real session and sample construction with a decoder that
// retains input and completes references in reverse order.
#import "video.h"
#import <VideoToolbox/VideoToolbox.h>
#import <QuartzCore/QuartzCore.h>
#include <Limelight.h>
#include <assert.h>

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
        CFRelease(image);
        puts("PASS: reference lifetime, bounded batches, ordering, errors and teardown");
    }
}
