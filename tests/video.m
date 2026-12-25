// Offline checks for the AV1 configuration record and the HDR surface contract.
#import "format.h"
#import "video.h"
#include "bloodmoon.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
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
@property BOOL ready, needsFlush;
@property int count, flushes;
@property CVPixelBufferRef received;
@end

@implementation TestRenderer
- (id)sampleBufferRenderer { return self; }
- (AVQueuedSampleBufferRenderingStatus)status { return AVQueuedSampleBufferRenderingStatusRendering; }
- (BOOL)requiresFlushToResumeDecoding { return _needsFlush; }
- (void)flush { _needsFlush = NO; _flushes++; }
- (BOOL)isReadyForMoreMediaData { return _ready; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)frame {
    assert(_ready);
    _count++;
    _received = CMSampleBufferGetImageBuffer(frame);
}
@end

static void checkPacing(void) {
    TestRenderer *sink = [TestRenderer new];
    bm_video_attach((id)sink);
    CVPixelBufferRef first = NULL, second = NULL;
    OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &first));
    assert(!CVPixelBufferCreate(NULL, 128, 128, format, NULL, &second));
    assert(!bm_video_queue_image(first, false));
    sink.needsFlush = YES;
    for (int i = 0; i < 12; i++) bm_video_present(0);
    assert(!sink.count && !bm_video_frames() && sink.flushes == 1 && bm_video_dropped() == 0);
    sink.ready = YES;
    assert(bm_video_present(CACurrentMediaTime() + 0.01) == 0);
    assert(bm_video_present(CACurrentMediaTime() - 0.01) == 0);
    assert(bm_video_present(0) == 0);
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
    assert(!bm_video_queue_image(first, false));
    bm_video_reset();
    bm_video_attach(nil);
    assert(!bm_video_take());
    assert(bm_video_dropped() == 1); // Detachment is not a presentation drop.
    bm_video_attach((id)sink);
    assert(!bm_video_dropped() && !bm_video_decoded() && !bm_video_decode_ms());
    assert(!bm_video_dimensions().width && !bm_video_dimensions().height);
    bm_video_attach(nil);
    assert(bm_video_present(CACurrentMediaTime() + 0.01) == 0);
    CFRelease(first);
    CFRelease(second);
}

int main(void) {
    @autoreleasepool {
        checkFormats();
        checkAV1();
        checkHDR();
        checkPacing();
        puts("PASS: AV1 configuration, HDR10 metadata, SDR transitions and busy renderer recovery");
    }
}
