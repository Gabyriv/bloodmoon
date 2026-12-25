#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// One MetalFX scaler per stream, used serially by the decoder.
@interface BMUpscaler : NSObject
+ (BOOL)supported;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height;
- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source CF_RETURNS_RETAINED;
@end
