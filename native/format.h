#pragma once

#import <CoreMedia/CoreMedia.h>
#include <Limelight.h>

// Validate the raw parameter sets before creating a hardware decoder.
CMVideoFormatDescriptionRef bm_create_format(int format, int width, int height,
    const uint8_t *config, size_t configLength, const uint8_t *sps, size_t spsLength,
    const uint8_t *pps, size_t ppsLength) CF_RETURNS_RETAINED;
void bm_tag_image(CVPixelBufferRef image, bool hdr, const SS_HDR_METADATA *metadata);
