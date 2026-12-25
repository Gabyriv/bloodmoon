#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// One SDR processor per stream, used serially by the decoder.
@interface BMUpscaler : NSObject
+ (BOOL)supported;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height upscale:(BOOL)scale sharpen:(BOOL)sharpen;
// Only a temporary shortage of output surfaces sets busy.
- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source busy:(BOOL *)busy CF_RETURNS_RETAINED;
@end
