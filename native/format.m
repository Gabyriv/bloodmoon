#import "format.h"
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <dav1d/dav1d.h>

// AV1 Main profile, 4:2:0. Use dav1d only for the sequence header. The
// complete temporal unit still goes to VideoToolbox for hardware decode.
static CMVideoFormatDescriptionRef av1Format(const uint8_t *obu, size_t length, int width, int height, bool tenBit) {
    Dav1dSequenceHeader seq;
    if (!obu || !length || dav1d_parse_sequence_header(&seq, obu, length) ||
        seq.profile != 0 || seq.layout != DAV1D_PIXEL_LAYOUT_I420 || seq.hbd != tenBit ||
        seq.max_width != width || seq.max_height != height || !seq.num_operating_points) return NULL;
    const struct Dav1dSequenceHeaderOperatingPoint *op = &seq.operating_points[0];
    // AV1CodecConfigurationRecord, followed by the original sequence header OBU.
    uint8_t record[] = {0x81, (uint8_t)((op->major_level - 2) * 4 + op->minor_level),
        (uint8_t)((op->tier << 7) | (seq.hbd << 6) | 0x0c | seq.chr), 0};
    NSMutableData *data = [NSMutableData dataWithBytes:record length:sizeof(record)];
    [data appendBytes:obu length:length];
    NSDictionary *extensions = @{
        (__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: @{@"av1C": data}
    };
    CMVideoFormatDescriptionRef desc = NULL;
    if (CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_AV1, width, height,
                                       (__bridge CFDictionaryRef)extensions, &desc)) return NULL;
    return desc;
}

CMVideoFormatDescriptionRef bm_create_format(int format, int width, int height,
    const uint8_t *config, size_t configLength, const uint8_t *sps, size_t spsLength,
    const uint8_t *pps, size_t ppsLength) {
    if (format == VIDEO_FORMAT_AV1_MAIN8 || format == VIDEO_FORMAT_AV1_MAIN10) {
        return av1Format(config, configLength, width, height, format == VIDEO_FORMAT_AV1_MAIN10);
    }
    if (!sps || !pps || !spsLength || !ppsLength) return NULL;
    const uint8_t *sets[] = {config, sps, pps};
    const size_t sizes[] = {configLength, spsLength, ppsLength};
    CMVideoFormatDescriptionRef desc = NULL;
    if (format == VIDEO_FORMAT_H264) {
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets + 1, sizes + 1, 4, &desc)) return NULL;
    } else if (format == VIDEO_FORMAT_H265 || format == VIDEO_FORMAT_H265_MAIN10) {
        if (!config || !configLength ||
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, sets, sizes, 4, NULL, &desc)) return NULL;
    } else return NULL;
    NSNumber *depth = (__bridge NSNumber *)CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_BitsPerComponent);
    if (depth && depth.intValue != (format == VIDEO_FORMAT_H265_MAIN10 ? 10 : 8)) {
        fprintf(stderr, "Unexpected video bit depth (%d).\n", depth.intValue);
        CFRelease(desc);
        return NULL;
    }
    // The coded picture may be padded out to a block boundary. Only accept
    // that padding when the clean aperture still matches the requested mode.
    CMVideoDimensions coded = CMVideoFormatDescriptionGetDimensions(desc);
    CGSize visible = CMVideoFormatDescriptionGetPresentationDimensions(desc, false, true);
    if (visible.width != width || visible.height != height || coded.width < width || coded.width >= width + 64 ||
        coded.height < height || coded.height >= height + 64) {
        fprintf(stderr, "Expected %dx%d video, received %.0fx%.0f.\n", width, height, visible.width, visible.height);
        CFRelease(desc);
        return NULL;
    }
    return desc;
}

static void attach(CVPixelBufferRef image, CFStringRef key, const void *bytes, size_t length) {
    NSData *data = [NSData dataWithBytes:bytes length:length];
    CVBufferSetAttachment(image, key, (__bridge CFDataRef)data, kCVAttachmentMode_ShouldPropagate);
}

void bm_tag_image(CVPixelBufferRef image, bool hdr, const SS_HDR_METADATA *metadata) {
    // A 10-bit session can carry an SDR desktop. Follow the host's per-frame
    // HDR signal and never carry stale mastering metadata onto SDR frames.
    CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, hdr ?
        kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, hdr ?
        kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, hdr ?
        kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
    // Without an explicit RGB space AVFoundation can restore the decoder's
    // original primaries when the host switches dynamic range in place.
    CGColorSpaceRef space = CGColorSpaceCreateWithName(hdr ? kCGColorSpaceITUR_2100_PQ : kCGColorSpaceITUR_709);
    if (space) {
        CVBufferSetAttachment(image, kCVImageBufferCGColorSpaceKey, space, kCVAttachmentMode_ShouldPropagate);
        CGColorSpaceRelease(space);
    }
    // Pooled surfaces may carry either optional block from an earlier frame.
    if (hdr && metadata && metadata->maxDisplayLuminance) {
        // ST 2086 uses GBR order, big endian, luminance in 1/10000 nit.
        uint16_t values[12];
        for (int i = 0; i < 3; i++) {
            int rgb = (i + 1) % 3;
            values[2*i] = CFSwapInt16HostToBig(metadata->displayPrimaries[rgb].x);
            values[2*i+1] = CFSwapInt16HostToBig(metadata->displayPrimaries[rgb].y);
        }
        values[6] = CFSwapInt16HostToBig(metadata->whitePoint.x);
        values[7] = CFSwapInt16HostToBig(metadata->whitePoint.y);
        uint32_t luminance[] = {CFSwapInt32HostToBig(metadata->maxDisplayLuminance * 10000u),
                                CFSwapInt32HostToBig(metadata->minDisplayLuminance)};
        memcpy(values + 8, luminance, sizeof(luminance));
        attach(image, kCVImageBufferMasteringDisplayColorVolumeKey, values, sizeof(values));
    } else {
        CVBufferRemoveAttachment(image, kCVImageBufferMasteringDisplayColorVolumeKey);
    }
    if (hdr && metadata && (metadata->maxContentLightLevel || metadata->maxFrameAverageLightLevel)) {
        uint16_t levels[] = {CFSwapInt16HostToBig(metadata->maxContentLightLevel),
                             CFSwapInt16HostToBig(metadata->maxFrameAverageLightLevel)};
        attach(image, kCVImageBufferContentLightLevelInfoKey, levels, sizeof(levels));
    } else {
        CVBufferRemoveAttachment(image, kCVImageBufferContentLightLevelInfoKey);
    }
}
