// Offline checks for the AV1 configuration record and the HDR surface contract.
#import "format.h"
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

int main(void) {
    @autoreleasepool {
        checkAV1();
        checkHDR();
        puts("PASS: AV1 configuration, HDR10 metadata and SDR transitions");
    }
}
