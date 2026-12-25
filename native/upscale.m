#import "upscale.h"
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

static const NSUInteger outWidth = 3840, outHeight = 2160;

@implementation BMUpscaler {
    id<MTLCommandQueue> _queue;
    CIContext *_context;
    id<MTLFXSpatialScaler> _scaler;
    CVMetalTextureCacheRef _textures;
    CVPixelBufferPoolRef _pool;
    NSDictionary *_limit;
    CGColorSpaceRef _space;
}

+ (BOOL)supported {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    return device && [MTLFXSpatialScalerDescriptor supportsDevice:device];
}

- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height {
    self = [super init];
    if (!self || !width || !height || width >= outWidth || height >= outHeight) return nil;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || ![MTLFXSpatialScalerDescriptor supportsDevice:device]) return nil;
    MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
    desc.inputWidth = width;
    desc.inputHeight = height;
    desc.outputWidth = outWidth;
    desc.outputHeight = outHeight;
    desc.colorTextureFormat = desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    _scaler = [desc newSpatialScalerWithDevice:device];
    if (!_scaler) return nil;
    _scaler.inputContentWidth = width;
    _scaler.inputContentHeight = height;
    MTLTextureDescriptor *texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:desc.colorTextureFormat
        width:width height:height mipmapped:NO];
    texture.storageMode = MTLStorageModePrivate;
    texture.usage = _scaler.colorTextureUsage | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    _scaler.colorTexture = [device newTextureWithDescriptor:texture];
    texture.width = outWidth;
    texture.height = outHeight;
    texture.usage = _scaler.outputTextureUsage;
    _scaler.outputTexture = [device newTextureWithDescriptor:texture];
    if (!_scaler.colorTexture || !_scaler.outputTexture) return nil;
    _queue = [device newCommandQueue];
    if (!_queue) return nil;
    _space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _context = [CIContext contextWithMTLCommandQueue:_queue options:@{kCIContextCacheIntermediates: @NO}];
    if (!_space || !_context || CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &_textures)) return nil;

    // Each BGRA surface is ~32 MiB. Never let a busy display grow the pool
    // without bound or reuse an IOSurface the renderer is still reading.
    _limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @6};
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferWidthKey: @(outWidth),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(outHeight),
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, &_pool)) return nil;
    return self;
}

- (void)dealloc {
    if (_pool) CFRelease(_pool);
    if (_textures) CFRelease(_textures);
    if (_space) CGColorSpaceRelease(_space);
}

- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source {
    CGRect crop = CVImageBufferGetCleanRect(source);
    if (crop.size.width != _scaler.inputContentWidth || crop.size.height != _scaler.inputContentHeight) return NULL;
    CIImage *image = [CIImage imageWithCVPixelBuffer:source];
    id<MTLCommandBuffer> command = [_queue commandBuffer];
    if (!image || !command) return NULL;
    CVPixelBufferRef target = NULL;
    if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL, _pool, (__bridge CFDictionaryRef)_limit,
                                                            &target)) return NULL;
    CVMetalTextureRef surface = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, _textures, target, NULL, MTLPixelFormatBGRA8Unorm,
                                                 outWidth, outHeight, 0, &surface)) {
        CFRelease(target);
        return NULL;
    }
    // Core Image converts tagged YUV into perceptual RGB. MetalFX requires
    // a private destination, so blit its result into the display surface.
    // Core Image describes the clean aperture from the lower left. Metal
    // and the BGRA pixel buffer start at the top row.
    image = [image imageByApplyingTransform:CGAffineTransformMake(1, 0, 0, -1, 0,
        CGRectGetMinY(crop) + CGRectGetMaxY(crop))];
    [_context render:image toMTLTexture:_scaler.colorTexture commandBuffer:command bounds:crop colorSpace:_space];
    [_scaler encodeToCommandBuffer:command];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    id<MTLTexture> output = CVMetalTextureGetTexture(surface);
    if (output && blit) [blit copyFromTexture:_scaler.outputTexture toTexture:output];
    [blit endEncoding];
    [command commit];
    [command waitUntilCompleted];
    CFRelease(surface);
    if (!blit || !output || command.status != MTLCommandBufferStatusCompleted) {
        CFRelease(target);
        return NULL;
    }
    CVBufferSetAttachment(target, kCVImageBufferCGColorSpaceKey, _space, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(target, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(target, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
                          kCVAttachmentMode_ShouldPropagate);
    return target;
}
@end
