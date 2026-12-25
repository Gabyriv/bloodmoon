#import "upscale.h"
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

static const NSUInteger outWidth = 3840, outHeight = 2160;

// Compile once per stream, without adding a metallib dependency to the CLI.
// Work in perceptual RGB, adding one luma correction to all three channels.
// The range gate suppresses flat-field noise. Limit the correction to
// eight code values and the local luma extrema to avoid halos.
static id<MTLComputePipelineState> detailPipeline(id<MTLDevice> device) {
    NSString *source =
        @"#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "kernel void detail(texture2d<float> src [[texture(0)]],\n"
        "                   texture2d<float, access::write> dest [[texture(1)]],\n"
        "                   uint2 xy [[thread_position_in_grid]]) {\n"
        "    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);\n"
        "    float2 p = float2(xy) + 0.5;\n"
        "    float4 pixel = src.sample(s, p);\n"
        "    float3 weights = float3(0.2126, 0.7152, 0.0722);\n"
        "    float y = dot(pixel.rgb, weights);\n"
        "    float l = dot(src.sample(s, p, int2(-1, 0)).rgb, weights);\n"
        "    float r = dot(src.sample(s, p, int2( 1, 0)).rgb, weights);\n"
        "    float t = dot(src.sample(s, p, int2(0, -1)).rgb, weights);\n"
        "    float b = dot(src.sample(s, p, int2(0,  1)).rgb, weights);\n"
        "    float low = min(y, min(min(l, r), min(t, b)));\n"
        "    float high = max(y, max(max(l, r), max(t, b)));\n"
        "    float amount = 1.2 * smoothstep(0.03, 0.10, high - low);\n"
        "    float change = clamp(amount * (y - 0.25 * (l+r+t+b)), -8.0/255, 8.0/255);\n"
        "    pixel.rgb += clamp(y + change, low, high) - y;\n"
        "    dest.write(pixel, xy);\n"
        "}";
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    id<MTLFunction> kernel = [library newFunctionWithName:@"detail"];
    id<MTLComputePipelineState> result = kernel ? [device newComputePipelineStateWithFunction:kernel error:&error] : nil;
    if (!result) NSLog(@"Could not prepare sharpening: %@", error);
    return result;
}

@implementation BMUpscaler {
    NSUInteger _width, _height;
    id<MTLComputePipelineState> _detail;
    id<MTLTexture> _input;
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

- (BOOL)prepareScaler:(id<MTLDevice>)device width:(NSUInteger)width height:(NSUInteger)height {
    if (width >= outWidth || height >= outHeight || ![MTLFXSpatialScalerDescriptor supportsDevice:device]) return NO;
    MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
    desc.inputWidth = width;
    desc.inputHeight = height;
    desc.outputWidth = outWidth;
    desc.outputHeight = outHeight;
    desc.colorTextureFormat = desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    _scaler = [desc newSpatialScalerWithDevice:device];
    if (!_scaler) return NO;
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
    return _scaler.colorTexture && _scaler.outputTexture;
}

- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height upscale:(BOOL)scale sharpen:(BOOL)sharpen {
    self = [super init];
    if (!self || !width || !height || (!scale && !sharpen)) return nil;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || (scale && ![self prepareScaler:device width:width height:height])) return nil;
    _width = width;
    _height = height;
    if (sharpen) {
        _detail = detailPipeline(device);
        MTLTextureDescriptor *texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
            width:width height:height mipmapped:NO];
        texture.storageMode = MTLStorageModePrivate;
        texture.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        _input = [device newTextureWithDescriptor:texture];
        if (!_detail || !_input) return nil;
    }
    _queue = [device newCommandQueue];
    if (!_queue) return nil;
    _space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _context = [CIContext contextWithMTLCommandQueue:_queue options:@{kCIContextCacheIntermediates: @NO}];
    if (!_space || !_context || CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &_textures)) return nil;

    // A 4K BGRA surface is ~32 MiB. Never let a busy display grow the pool
    // without bound or reuse an IOSurface the renderer is still reading.
    _limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @6};
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferWidthKey: @(scale ? outWidth : width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(scale ? outHeight : height),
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

- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source busy:(BOOL *)busy {
    *busy = NO;
    CGRect crop = CVImageBufferGetCleanRect(source);
    if (crop.size.width != _width || crop.size.height != _height) return NULL;
    CVPixelBufferRef target = NULL;
    CVReturn result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL, _pool,
        (__bridge CFDictionaryRef)_limit, &target);
    if (result) {
        *busy = result == kCVReturnWouldExceedAllocationThreshold;
        return NULL;
    }
    CVMetalTextureRef surface = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, _textures, target, NULL, MTLPixelFormatBGRA8Unorm,
                                                 CVPixelBufferGetWidth(target), CVPixelBufferGetHeight(target),
                                                 0, &surface)) {
        CFRelease(target);
        return NULL;
    }
    id<MTLTexture> output = CVMetalTextureGetTexture(surface);
    CIImage *image = [CIImage imageWithCVPixelBuffer:source];
    id<MTLCommandBuffer> command = [_queue commandBuffer];
    if (!output || !image || !command) {
        CFRelease(surface);
        CFRelease(target);
        return NULL;
    }
    // Core Image describes the clean aperture from the lower left. Metal
    // and the BGRA pixel buffer start at the top row.
    image = [image imageByApplyingTransform:CGAffineTransformMake(1, 0, 0, -1, 0,
        CGRectGetMinY(crop) + CGRectGetMaxY(crop))];
    id<MTLTexture> destination = _scaler ? _scaler.colorTexture : output;
    [_context render:image toMTLTexture:_input ?: destination commandBuffer:command bounds:crop colorSpace:_space];
    if (_detail) {
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) {
            CFRelease(surface);
            CFRelease(target);
            return NULL;
        }
        [encoder setComputePipelineState:_detail];
        [encoder setTexture:_input atIndex:0];
        [encoder setTexture:destination atIndex:1];
        [encoder dispatchThreads:MTLSizeMake(_width, _height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [encoder endEncoding];
    }
    // MetalFX requires a private destination. At source resolution Core
    // Image can render directly into the display surface.
    id<MTLBlitCommandEncoder> blit = nil;
    if (_scaler) {
        [_scaler encodeToCommandBuffer:command];
        blit = [command blitCommandEncoder];
        [blit copyFromTexture:_scaler.outputTexture toTexture:output];
        [blit endEncoding];
    }
    [command commit];
    [command waitUntilCompleted];
    CFRelease(surface);
    if ((_scaler && !blit) || command.status != MTLCommandBufferStatusCompleted) {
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
