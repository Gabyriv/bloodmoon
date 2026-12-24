#import "statistics.h"

static NSTextField *field(NSString *text, NSFont *font, NSColor *color, NSRect frame) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = font;
    label.textColor = color;
    return label;
}

@implementation BMStatisticsView {
    NSTextField *_fps;
    NSArray<NSTextField *> *_values;
}

- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0, 0, 244, 190)];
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
                 accent, NSMakeRect(134, 12, 96, 20));
    _fps.alignment = NSTextAlignmentRight;
    [self addSubview:_fps];
    NSArray *names = @[@"Network RTT", @"Decode avg", @"Display wait avg",
                       @"Frame gaps", @"Renderer drops", @"Audio underruns"];
    NSMutableArray *fields = [NSMutableArray array];
    for (NSUInteger i = 0; i < names.count; i++) {
        CGFloat y = 42 + i * 23;
        [self addSubview:field(names[i], [NSFont systemFontOfSize:12], secondary, NSMakeRect(14, y, 112, 18))];
        NSTextField *value = field(@"—", [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium],
                                   NSColor.whiteColor, NSMakeRect(128, y, 102, 18));
        [value setAccessibilityLabel:names[i]];
        value.alignment = NSTextAlignmentRight;
        [self addSubview:value];
        [fields addObject:value];
    }
    _values = fields;
    return self;
}

- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }

- (void)update:(BMStatistics)s {
    _fps.stringValue = [NSString stringWithFormat:@"%.1f fps", s.fps];
    _values[0].stringValue = s.rttMs ? [NSString stringWithFormat:@"%u ms", s.rttMs] : @"—";
    _values[1].stringValue = [NSString stringWithFormat:@"%.2f ms", s.decodeMs];
    _values[2].stringValue = [NSString stringWithFormat:@"%.2f ms", s.waitMs];
    _values[3].stringValue = [NSString stringWithFormat:@"%llu", s.gaps];
    _values[4].stringValue = [NSString stringWithFormat:@"%llu", s.drops];
    _values[5].stringValue = s.hostAudio ? @"On host" : s.underruns < 0 ? @"Unavailable" :
        [NSString stringWithFormat:@"%lld", s.underruns];
}
@end
