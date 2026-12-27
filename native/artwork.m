#import "artwork.h"
#import <QuartzCore/QuartzCore.h>

static NSColor *color(unsigned rgb, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255) / 255.0 green:((rgb >> 8) & 255) / 255.0
                                 blue:(rgb & 255) / 255.0 alpha:alpha];
}

static void moon(NSPoint center, CGFloat radius) {
    NSRect disc = NSMakeRect(center.x - radius, center.y - radius, 2 * radius, 2 * radius);
    NSBezierPath *path = [NSBezierPath bezierPathWithOvalInRect:disc];
    NSGradient *glow = [[NSGradient alloc] initWithStartingColor:color(0xff533b, 0.42)
                                                    endingColor:color(0xff6245, 0)];
    [glow drawFromCenter:center radius:radius toCenter:center radius:3.2 * radius options:0];
    NSGradient *light = [[NSGradient alloc] initWithColors:@[color(0xf23552, 1),
        color(0xff6346, 1), color(0xffbd83, 1)]];
    [light drawInBezierPath:path angle:78];
    [NSGraphicsContext saveGraphicsState];
    [path addClip];
    NSBezierPath *shade = [NSBezierPath bezierPathWithOvalInRect:
        NSOffsetRect(disc, radius * 0.34, radius * 0.23)];
    [[[NSGradient alloc] initWithStartingColor:color(0xb91d50, 0.48)
                                  endingColor:color(0x611747, 0.85)] drawInBezierPath:shade angle:74];
    [NSGraphicsContext restoreGraphicsState];
    [color(0xffce9b, 0.45) setStroke];
    path.lineWidth = radius * 0.009;
    [path stroke];
}

NSImage *BMMoonMark(CGFloat size) {
    return [NSImage imageWithSize:NSMakeSize(size, size) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(rect, size * 0.06, size * 0.06)] addClip];
        moon(NSMakePoint(NSMidX(rect), NSMidY(rect)), size * 0.44);
        return YES;
    }];
}

// Repeatable noise keeps the stars and ridge lines stable during redraws.
static CGFloat sample(uint32_t *seed) {
    *seed = 1664525u * *seed + 1013904223u;
    return (*seed >> 8) / 16777216.0;
}

static void landscape(NSRect bounds, NSPoint focus, CGFloat radius, CGFloat depth) {
    const CGFloat width = NSWidth(bounds), horizon = focus.y - radius * 0.95;
    [color(0x101019, 1) setFill];
    NSRectFill(bounds);
    NSRect sky = NSMakeRect(0, horizon - depth * 0.22, width, NSHeight(bounds) - horizon + depth * 0.22);
    NSGradient *dusk = [[NSGradient alloc] initWithColors:@[color(0xeb6352, 1), color(0x853751, 1),
        color(0x412341, 1), color(0x211931, 1), color(0x141425, 1)]];
    [dusk drawInRect:sky angle:90];

    uint32_t seed = 419;
    for (int i = 0; i < 165; i++) {
        CGFloat x = sample(&seed) * width;
        CGFloat y = horizon + sample(&seed) * (NSHeight(bounds) - horizon);
        CGFloat d = sample(&seed) * 1.35 + 0.35;
        [color(0xffebe0, sample(&seed) * 0.66 + 0.12) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x, y, d, d)] fill];
    }
    moon(focus, radius);
    // Wisps of cloud crossing the moon and a distant, brighter horizon.
    for (int i = 0; i < 13; i++) {
        CGFloat x = focus.x + (sample(&seed) - 0.5) * 7 * radius;
        CGFloat y = focus.y - sample(&seed) * radius;
        CGFloat w = (0.6 + sample(&seed) * 2) * radius;
        [color(0xff9575, 0.1 + sample(&seed) * 0.18) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - w / 2, y, w, radius * 0.04)] fill];
    }

    const unsigned layers[] = {0x91405a, 0x5b2e4c, 0x39233e, 0x221a30, 0x101019};
    for (int i = 0; i < 5; i++) {
        NSBezierPath *ridge = [NSBezierPath bezierPath];
        [ridge moveToPoint:NSZeroPoint];
        CGFloat jitter = 0;
        for (int j = 0; j <= 400; j++) {
            CGFloat x = width * j / 400;
            CGFloat t = (x - focus.x) / depth;
            jitter = jitter * 0.86 + (sample(&seed) - 0.5) * 0.033;
            CGFloat y = horizon + depth * (0.05 - i * 0.112 + 0.155 * fmin(1.8, fabs(t)) +
                0.086 * sin(t * 4 + i * 2.5) + 0.046 * cos(t * 8.4 - i) + jitter);
            [ridge lineToPoint:NSMakePoint(x, y)];
        }
        [ridge lineToPoint:NSMakePoint(width, 0)];
        [ridge closePath];
        [color(layers[i], 1) setFill];
        [ridge fill];
    }
}

@implementation BMNightSky {
    NSView *_stretched; // Stands in for the drawing while the window is dragged larger or smaller.
}

// Drawing every step of a live resize costs more than a frame. AppKit redraws
// a growing view whatever its redraw policy, so stretch one picture instead.
- (void)setFrameSize:(NSSize)size {
    if (self.inLiveResize && !_stretched && !NSEqualSizes(size, self.frame.size)) [self stretch];
    [super setFrameSize:size];
}

- (void)stretch {
    // Compact scenery hangs from the top at a fixed height. Below it is plain.
    NSRect rect = self.bounds;
    if (_compact) rect = NSMakeRect(0, NSHeight(rect) - 200, NSWidth(rect), 200);
    NSBitmapImageRep *picture = NSIsEmptyRect(self.bounds) ? nil : [self bitmapImageRepForCachingDisplayInRect:rect];
    NSGraphicsContext *context = picture ? [NSGraphicsContext graphicsContextWithBitmapImageRep:picture] : nil;
    if (!context) return;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = context;
    NSAffineTransform *transform = [NSAffineTransform transform];
    [transform translateXBy:0 yBy:-NSMinY(rect)];
    [transform concat];
    [self drawRect:self.bounds];
    [NSGraphicsContext restoreGraphicsState];
    _stretched = [[NSView alloc] initWithFrame:rect];
    _stretched.autoresizingMask = NSViewWidthSizable | (_compact ? NSViewMinYMargin : NSViewHeightSizable);
    _stretched.layer = [CALayer layer];
    _stretched.layer.contents = (__bridge id)picture.CGImage;
    _stretched.wantsLayer = YES;
    [self addSubview:_stretched positioned:NSWindowBelow relativeTo:nil];
    self.needsDisplay = YES;
}

// A plain layer needs no backing store of its own behind the stretched picture.
- (BOOL)wantsUpdateLayer { return _stretched != nil; }

- (void)updateLayer {
    self.layer.contents = nil;
    self.layer.backgroundColor = color(0x101019, 1).CGColor;
}

- (void)redraw {
    [_stretched removeFromSuperview];
    _stretched = nil;
    self.layer.backgroundColor = nil;
    self.needsDisplay = YES;
}

- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    if (_stretched) [self redraw];
}

- (void)setCompact:(BOOL)compact {
    if (_compact == compact) return;
    _compact = compact;
    [self redraw];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGFloat w = NSWidth(self.bounds) - _sidebarWidth, h = NSHeight(self.bounds);
    CGFloat depth = _compact ? 123 : h * 0.36;
    NSPoint focus = NSMakePoint(_sidebarWidth + w * (_compact ? 0.78 : 0.5),
                                h - depth * (_compact ? 0.60 : 0.61));
    landscape(self.bounds, focus, depth * 0.30, depth);
    if (_compact) {
        [[[NSGradient alloc] initWithStartingColor:color(0x101019, 0.92)
                                      endingColor:color(0x101019, 0.05)]
            drawInRect:NSMakeRect(0, 0, NSWidth(self.bounds), h) angle:0];
    }
}
@end

#ifdef BM_BUILD_ICON
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        for (int size = 16; size <= 512; size *= 2) {
            if (size == 64) continue;
            for (int scale = 1; scale <= 2; scale++) {
                int pixels = size * scale;
                NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                    pixelsWide:pixels pixelsHigh:pixels bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
                    isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
                [NSGraphicsContext saveGraphicsState];
                NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
                NSAffineTransform *transform = [NSAffineTransform transform];
                [transform scaleBy:pixels / 512.0];
                [transform concat];
                NSRect rect = NSMakeRect(0, 0, 512, 512);
                [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:108 yRadius:108] addClip];
                landscape(rect, NSMakePoint(256, 292), 145, 320);
                [NSGraphicsContext restoreGraphicsState];
                NSString *name = [NSString stringWithFormat:@"icon_%dx%d%@.png", size, size, scale == 2 ? @"@2x" : @""];
                NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                if (![png writeToFile:[@(argv[1]) stringByAppendingPathComponent:name] atomically:YES]) return 1;
            }
        }
    }
    return 0;
}
#endif
