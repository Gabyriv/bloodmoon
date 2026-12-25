#import "statistics.h"

static const CGFloat panelHeight = 305, compactHeight = 250;

static NSTextField *field(NSString *text, NSFont *font, NSColor *color, NSRect frame) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = font;
    label.textColor = color;
    return label;
}

@implementation BMStatisticsView {
    NSTextField *_fps, *_warning, *_video;
    NSArray<NSTextField *> *_labels, *_values;
}

- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0, 0, 448, panelHeight)];
    if (!self) return nil;
    self.identifier = @"stream.statistics";
    self.wantsLayer = YES;
    self.layer.cornerRadius = 14;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.backgroundColor = [NSColor colorWithSRGBRed:0.045 green:0.047 blue:0.074 alpha:0.91].CGColor;
    self.layer.borderWidth = 1;
    self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.15].CGColor;
    self.layer.zPosition = 1;
    self.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
    NSColor *secondary = [NSColor colorWithWhite:0.81 alpha:1];
    NSColor *accent = [NSColor colorWithSRGBRed:1 green:0.63 blue:0.32 alpha:1];
    [self addSubview:field(@"Stream statistics", [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
                           NSColor.whiteColor, NSMakeRect(14, 13, 120, 19))];
    _fps = field(@"—", [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightSemibold],
                 accent, NSMakeRect(318, 12, 116, 20));
    _fps.alignment = NSTextAlignmentRight;
    [self addSubview:_fps];
    _warning = field(@"", [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                     accent, NSMakeRect(145, 13, 166, 19));
    _warning.alignment = NSTextAlignmentCenter;
    [self addSubview:_warning];
    _video = field(@"", [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                   NSColor.whiteColor, NSMakeRect(14, 38, 420, 18));
    [_video setAccessibilityLabel:@"Video source and output"];
    [self addSubview:_video];
    NSArray *names = @[@"Incoming", @"Media rate", @"Network RTT", @"Frame jitter", @"Packet gaps", @"FEC shortfalls",
                       @"Frame gaps", @"Delivery pauses", @"Audio underruns", @"Audio queue",
                       @"Host avg", @"Decode avg", @"Display wait avg", @"Display wait max", @"Burst frames",
                       @"Renderer busy", @"Renderer drops", @"Catch-up skips", @"Rejected / pool", @"Silence added"];
    NSMutableArray *labels = [NSMutableArray array], *fields = [NSMutableArray array];
    for (NSString *name in names) {
        NSTextField *label = field(name, [NSFont systemFontOfSize:12], secondary, NSZeroRect);
        [self addSubview:label];
        [labels addObject:label];
        NSTextField *value = field(@"—", [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium],
                                   NSColor.whiteColor, NSZeroRect);
        [value setAccessibilityLabel:name];
        value.alignment = NSTextAlignmentRight;
        [self addSubview:value];
        [fields addObject:value];
    }
    _labels = labels;
    _values = fields;
    [self layoutRows];
    return self;
}

- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }

- (void)layoutRows {
    // Share the extra height above, between and below the ten 18-point rows.
    CGFloat gap = (NSHeight(self.bounds) - compactHeight) / 11;
    for (NSUInteger i = 0; i < _values.count; i++) {
        CGFloat x = i < 10 ? 14 : 236;
        CGFloat y = round(60 + gap + (i % 10) * (18 + gap));
        _labels[i].frame = NSMakeRect(x, y, 104, 18);
        _values[i].frame = NSMakeRect(x + 104, y, 94, 18);
    }
}

- (void)viewDidMoveToSuperview {
    [super viewDidMoveToSuperview];
    if (self.superview) [self resizeWithOldSuperviewSize:NSZeroSize];
}

- (void)resizeWithOldSuperviewSize:(NSSize)oldSize {
    (void)oldSize;
    CGFloat available = NSHeight(self.superview.bounds);
    // Leave 10 points on each side at the player's 270-point minimum.
    CGFloat height = MIN(panelHeight, MAX(compactHeight, available - 20));
    CGFloat top = MIN(14, floor((available - height) / 2));
    BOOL changed = height != NSHeight(self.frame);
    self.frame = NSMakeRect(14, available - height - top, NSWidth(self.frame), height);
    if (changed) [self layoutRows];
}

- (void)setVideoDescription:(NSString *)description {
    _video.stringValue = description;
}

- (void)update:(BMStatistics)s {
    _fps.stringValue = [NSString stringWithFormat:@"%.1f fps", s.fps];
    _warning.stringValue = s.poor ? @"Poor connection" : @"";
    _values[0].stringValue = [NSString stringWithFormat:@"%.1f fps", s.incoming];
    _values[1].stringValue = [NSString stringWithFormat:@"%.2f Mbps", s.mbps];
    _values[2].stringValue = s.rttMs ? [NSString stringWithFormat:@"%u ms", s.rttMs] : @"—";
    _values[3].stringValue = [NSString stringWithFormat:@"%.2f ms", s.jitterMs];
    _values[4].stringValue = [NSString stringWithFormat:@"%llu", s.missing];
    _values[5].stringValue = [NSString stringWithFormat:@"%llu", s.shortBlocks];
    _values[6].stringValue = [NSString stringWithFormat:@"%llu", s.gaps];
    _values[7].stringValue = [NSString stringWithFormat:@"%llu", s.pauses];
    _values[8].stringValue = s.hostAudio ? @"On host" : s.underruns < 0 ? @"Unavailable" :
        [NSString stringWithFormat:@"%lld", s.underruns];
    BOOL local = !s.hostAudio && s.underruns >= 0;
    _values[9].stringValue = local ? [NSString stringWithFormat:@"%.1f ms", s.queuedFrames / 48.0] : @"—";
    _values[10].stringValue = s.hostMs ? [NSString stringWithFormat:@"%.2f ms", s.hostMs] : @"—";
    _values[11].stringValue = [NSString stringWithFormat:@"%.2f ms", s.decodeMs];
    _values[12].stringValue = [NSString stringWithFormat:@"%.2f ms", s.waitMs];
    _values[13].stringValue = [NSString stringWithFormat:@"%.2f ms", s.maxWaitMs];
    _values[14].stringValue = [NSString stringWithFormat:@"%llu", s.paired];
    _values[15].stringValue = [NSString stringWithFormat:@"%llu", s.busy];
    _values[16].stringValue = [NSString stringWithFormat:@"%llu", s.drops];
    _values[17].stringValue = [NSString stringWithFormat:@"%llu", s.catchUpDrops];
    _values[18].stringValue = [NSString stringWithFormat:@"%llu / %llu", s.rejected, s.surfaceDrops];
    _values[19].stringValue = !local ? @"—" : s.silentFrames < 48000 ?
        [NSString stringWithFormat:@"%.1f ms", s.silentFrames / 48.0] :
        [NSString stringWithFormat:@"%.2f s", s.silentFrames / 48000.0];
}
@end
