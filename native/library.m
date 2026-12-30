#import "library.h"
#import "artwork.h"
#import "discovery.h"
#import "stream.h"
#import "upscale.h"
#import "state.h"

static NSColor *accent(void) {
    return [NSColor colorWithSRGBRed:0.94 green:0.26 blue:0.28 alpha:1];
}

static NSTextField *label(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *field = [NSTextField labelWithString:text];
    field.font = [NSFont systemFontOfSize:size weight:weight];
    field.textColor = color;
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    return field;
}

static NSImage *symbol(NSString *name, CGFloat size) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    return [image imageWithSymbolConfiguration:
        [NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightMedium]];
}

static NSStackView *stack(NSArray<NSView *> *views, BOOL vertical, CGFloat spacing) {
    NSStackView *view = [NSStackView stackViewWithViews:views];
    view.orientation = vertical ? NSUserInterfaceLayoutOrientationVertical : NSUserInterfaceLayoutOrientationHorizontal;
    view.alignment = vertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    view.spacing = spacing;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    return view;
}

static void inset(NSView *parent, NSView *view, CGFloat x, CGFloat y) {
    [parent addSubview:view];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [view.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor constant:x],
        [view.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor constant:-x],
        [view.topAnchor constraintEqualToAnchor:parent.topAnchor constant:y],
        [view.bottomAnchor constraintEqualToAnchor:parent.bottomAnchor constant:-y]
    ]];
}

static NSView *glass(NSView *content, CGFloat radius) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
    if (@available(macOS 26.0, *)) {
        NSGlassEffectView *view = [NSGlassEffectView new];
        view.cornerRadius = radius;
        view.contentView = content;
        return view;
    }
#endif
    NSVisualEffectView *view = [NSVisualEffectView new];
    view.material = NSVisualEffectMaterialSidebar;
    view.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    view.wantsLayer = YES;
    view.layer.cornerRadius = radius;
    view.layer.masksToBounds = YES;
    inset(view, content, 0, 0);
    return view;
}

static NSScrollView *scrollView(NSView *document) {
    NSScrollView *scroll = [NSScrollView new];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.documentView = document;
    return scroll;
}

static NSButton *button(NSString *title, id target, SEL action) {
    NSButton *view = [NSButton buttonWithTitle:title target:target action:action];
    view.controlSize = NSControlSizeLarge;
    [view setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    return view;
}

static NSButton *sidebarButton(NSString *title, NSString *icon, id target, SEL action) {
    NSButton *view = [NSButton buttonWithTitle:title image:symbol(icon, 14) target:target action:action];
    view.bordered = NO;
    view.alignment = NSTextAlignmentLeft;
    view.imageHugsTitle = YES;
    view.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    view.imagePosition = NSImageLeading;
    view.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [view.heightAnchor constraintEqualToConstant:30].active = YES;
    return view;
}

static NSPopUpButton *picker(NSString *name, NSArray<NSString *> *choices, id target, SEL action) {
    NSPopUpButton *menu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [menu addItemsWithTitles:choices];
    [menu setAccessibilityLabel:name];
    menu.identifier = [@"quality." stringByAppendingString:name];
    menu.autoenablesItems = NO;
    menu.target = target;
    menu.action = action;
    [menu.widthAnchor constraintEqualToConstant:172].active = YES;
    return menu;
}

@interface BMHostButton : NSButton
@property BMEndpoint *endpoint;
@end
@implementation BMHostButton
@end

// Views in one app row. The table hands a card that scrolled away to another app.
@interface BMAppCard : NSView
@property NSImageView *icon;
@property NSTextField *title;
@property NSButton *play;
@end
@implementation BMAppCard
@end

@interface BMList : NSStackView
@end
@implementation BMList
- (BOOL)isFlipped { return YES; }
@end

@implementation BMLibrary {
    BMNightSky *_sky;
    NSView *_detail;
    NSStackView *_hosts;
    NSArray *_listed; // What the rows in _hosts show.
    BOOL _reloadQueued;
    NSButton *_add, *_find, *_viewOnly, *_mute, *_relative, *_gamepads;
    NSTextField *_optionsLabel;
    NSString *_credential;
    NSUInteger _saving;
    NSButton *_video, *_hdr, *_adapt, *_upscale, *_sharpen;
    NSPopUpButton *_resolution, *_rate, *_codec, *_bitrate, *_bandwidth;
    NSPopover *_quality;
    NSTextField *_displayInfo, *_budget, *_qualityHint;
    BMVideoProfile _profile;
    NSTextField *_address, *_hint;
    BMDiscovery *_discovery;
    BMEndpoint *_selected;
    NSArray<BMApp *> *_apps;
    int _runningID;
    dispatch_queue_t _worker;
    BMHost *_request;
    BMPlayer *_player;
    BMApp *_sessionApp;
    NSString *_interruptedPairing;
    int _interruptedApp;
    double _interruptedAt;
    NSTimer *_retryTimer;
    int _attempt, _sessionKbps, _reductions;
    double _lostAt, _answeredAt, _timeoutAt; // System uptime.
    BOOL _asleep, _resumeOnWake;
    BOOL _quitting, _disconnecting;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _worker = dispatch_queue_create("bloodmoon.host", DISPATCH_QUEUE_SERIAL);
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
    _discovery = [BMDiscovery new];
    __weak BMLibrary *weakSelf = self;
    _discovery.changed = ^{ [weakSelf queueReload]; };

    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 600)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"Bloodmoon";
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.toolbarStyle = NSWindowToolbarStyleUnified;
    _window.toolbar = [[NSToolbar alloc] initWithIdentifier:@"Library"];
    _window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    _window.contentMinSize = NSMakeSize(790, 510);
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _sky = [BMNightSky new];
    _sky.sidebarWidth = 246;
    _window.contentView = _sky;
    [self buildSidebar];
    [self addComputer:nil];
    [_window center];
    return self;
}

- (BOOL)busy {
    return _request || _sessionApp || _player || _quitting;
}

- (void)buildSidebar {
    NSImageView *mark = [NSImageView imageViewWithImage:BMMoonMark(30)];
    NSTextField *name = label(@"Bloodmoon", 19, NSFontWeightBold, NSColor.labelColor);
    NSStackView *brand = stack(@[mark, name], NO, 8);
    _add = sidebarButton(@"Add Computer", @"plus.circle", self, @selector(addComputer:));
    _find = sidebarButton(@"Find Nearby", @"dot.radiowaves.left.and.right", self, @selector(find:));
    _find.toolTip = @"Look for Sunshine computers on this local network using Bonjour";
    _hosts = [BMList new];
    _hosts.orientation = NSUserInterfaceLayoutOrientationVertical;
    _hosts.alignment = NSLayoutAttributeLeading;
    _hosts.spacing = 3;
    _hosts.translatesAutoresizingMaskIntoConstraints = NO;
    NSScrollView *list = scrollView(_hosts);
    [_hosts.widthAnchor constraintEqualToAnchor:list.contentView.widthAnchor].active = YES;
    _viewOnly = [NSButton checkboxWithTitle:@"View only" target:self action:@selector(changeQuality:)];
    _viewOnly.toolTip = @"Disable keyboard, pointer and gamepad control";
    _mute = [NSButton checkboxWithTitle:@"Audio on host" target:self action:@selector(changeQuality:)];
    _relative = [NSButton checkboxWithTitle:@"Relative mouse" target:self action:@selector(changeQuality:)];
    _relative.toolTip = @"Use relative motion after you click to take control (⌘G)";
    _gamepads = [NSButton checkboxWithTitle:@"Forward gamepads" target:self action:@selector(changeQuality:)];
    _gamepads.state = NSControlStateValueOn;
    _gamepads.toolTip = @"Turn off to use the keyboard and mouse without sending gamepads to this computer";
    _mute.toolTip = @"Skip playback on this Mac and request audio on the computer";
    _video = sidebarButton(@"", @"slider.horizontal.3", self, @selector(showQuality:));
    _video.identifier = @"quality";
    _video.toolTip = @"Video quality";
    [self buildQuality];
    NSBox *divider = [NSBox new];
    divider.boxType = NSBoxSeparator;
    _optionsLabel = label(@"Stream options", 12, NSFontWeightSemibold, NSColor.secondaryLabelColor);
    NSStackView *options = stack(@[_optionsLabel, _video, _viewOnly, _relative, _gamepads, _mute], YES, 9);
    [options setCustomSpacing:3 afterView:options.arrangedSubviews.firstObject];
    NSStackView *column = stack(@[brand, _add, _find, list, divider, options], YES, 4);
    [column setCustomSpacing:20 afterView:brand];
    [column setCustomSpacing:22 afterView:_find];
    [column setCustomSpacing:16 afterView:divider];
    [column setCustomSpacing:12 afterView:list];
    for (NSView *view in @[_add, _find, list, divider]) {
        [view.widthAnchor constraintEqualToAnchor:column.widthAnchor].active = YES;
    }
    NSView *panel = [NSView new];
    [panel addSubview:column];
    [NSLayoutConstraint activateConstraints:@[
        [column.topAnchor constraintEqualToAnchor:panel.topAnchor constant:42],
        [column.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:19],
        [column.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [column.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-23],
    ]];
    NSView *sidebar = glass(panel, 22);
    sidebar.translatesAutoresizingMaskIntoConstraints = NO;
    [_sky addSubview:sidebar];
    [NSLayoutConstraint activateConstraints:@[
        [sidebar.topAnchor constraintEqualToAnchor:_sky.topAnchor constant:10],
        [sidebar.bottomAnchor constraintEqualToAnchor:_sky.bottomAnchor constant:-10],
        [sidebar.leadingAnchor constraintEqualToAnchor:_sky.leadingAnchor constant:10],
        [sidebar.widthAnchor constraintEqualToConstant:_sky.sidebarWidth - 14]
    ]];
}

- (void)buildQuality {
    SEL change = @selector(changeQuality:);
    _resolution = picker(@"Resolution", @[@"Auto", @"720p", @"1080p", @"1440p", @"4K"], self, change);
    [_resolution itemAtIndex:0].tag = 0;
    [_resolution itemAtIndex:1].tag = 720;
    [_resolution itemAtIndex:2].tag = 1080;
    [_resolution itemAtIndex:3].tag = 1440;
    [_resolution itemAtIndex:4].tag = 2160;
    _resolution.toolTip = @"Auto matches the source to your link speed and frame rate. Fixed sizes stay fixed.";
    [_resolution selectItemWithTag:1080];
    _rate = picker(@"Frame rate", @[@"60 fps", @"120 fps"], self, change);
    _codec = picker(@"Codec", @[@"Automatic", @"H.264", @"HEVC", @"AV1"], self, change);
    _bitrate = picker(@"Bitrate", @[@"Auto"], self, change);
    for (NSNumber *mbps in @[@3, @5, @7, @10, @20, @35, @50, @75, @100, @150]) {
        [_bitrate addItemWithTitle:[NSString stringWithFormat:@"%@ Mbps", mbps]];
        _bitrate.lastItem.tag = mbps.integerValue;
    }
    _bandwidth = picker(@"Link speed", @[@"Unrestricted"], self, change);
    for (NSNumber *mbps in @[@3, @5, @8, @10, @15, @20, @30, @50, @80, @100, @150, @200]) {
        [_bandwidth addItemWithTitle:[NSString stringWithFormat:@"%@ Mbps", mbps]];
        _bandwidth.lastItem.tag = mbps.integerValue;
    }
    _bandwidth.toolTip = @"Select the total connection speed. Bloodmoon reserves headroom for overhead and bursts.";
    _adapt = [NSButton checkboxWithTitle:@"Adapt bitrate" target:self action:change];
    _adapt.toolTip = @"After sustained loss, briefly reconnect to the same app at a lower bitrate, at most twice.";
    _budget = label(@"", 12, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _qualityHint = label(@"", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _hdr = [NSButton checkboxWithTitle:@"Enable HDR" target:self action:change];
    _upscale = [NSButton checkboxWithTitle:@"MetalFX to 4K" target:self action:change];
    _upscale.toolTip = @"Upscale SDR sources below 4K on this Mac. Native 4K passes through.";
    _sharpen = [NSButton checkboxWithTitle:@"Sharpen details" target:self action:change];
    _sharpen.toolTip = @"Increase edge contrast on this Mac before optional upscaling. May emphasize compression artifacts.";
    _displayInfo = label(@"", 12, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[[NSTextField labelWithString:@"Link speed"], _bandwidth],
        @[[NSTextField labelWithString:@"Resolution"], _resolution],
        @[[NSTextField labelWithString:@"Frame rate"], _rate],
        @[[NSTextField labelWithString:@"Codec"], _codec],
        @[[NSTextField labelWithString:@"Bitrate"], _bitrate],
        @[NSGridCell.emptyContentView, _adapt],
        @[NSGridCell.emptyContentView, _hdr],
        @[NSGridCell.emptyContentView, _upscale],
        @[NSGridCell.emptyContentView, _sharpen]
    ]];
    grid.columnSpacing = 22;
    grid.rowSpacing = 10;
    grid.yPlacement = NSGridCellPlacementCenter;
    NSStackView *content = stack(@[label(@"Video quality", 16, NSFontWeightSemibold, NSColor.labelColor),
        grid, _budget, _qualityHint, _displayInfo], YES, 12);
    NSView *panel = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 336, 434)];
    panel.appearance = _window.appearance;
    inset(panel, content, 20, 20);
    _quality = [NSPopover new];
    _quality.behavior = NSPopoverBehaviorTransient;
    _quality.contentViewController = [NSViewController new];
    _quality.contentViewController.view = panel;
    [self changeQuality:nil];
}

// Only semantic values are persisted. Combo box indexes for resolution,
// bitrate and frame rate would change when new choices are inserted.
- (NSDictionary *)settings {
    return @{@"height": @(_resolution.selectedTag), @"fps": @(_rate.indexOfSelectedItem ? 120 : 60),
             @"codec": @(_codec.indexOfSelectedItem), @"mbps": @(_bitrate.selectedTag),
             @"bandwidth": @(_bandwidth.selectedTag), @"adapt": @(_adapt.state), @"upscale": @(_upscale.state),
             @"sharpen": @(_sharpen.state),
             @"hdr": @(_hdr.state), @"viewOnly": @(_viewOnly.state), @"hostAudio": @(_mute.state),
             @"relative": @(_relative.state), @"gamepads": @(_gamepads.state)};
}

static int setting(NSDictionary *settings, NSString *name) {
    id value = settings[name];
    if (![value isKindOfClass:NSNumber.class]) return -1;
    NSData *digits = [[value stringValue] dataUsingEncoding:NSUTF8StringEncoding];
    return bm_number(digits.bytes, digits.length);
}

- (void)restoreSettings:(NSDictionary *)saved {
    int height = setting(saved, @"height"), fps = setting(saved, @"fps");
    int codec = setting(saved, @"codec"), mbps = setting(saved, @"mbps");
    BOOL hdr = setting(saved, @"hdr") == 1;
    int bandwidth = setting(saved, @"bandwidth");
    if (bandwidth < 0 || ![_bandwidth.menu itemWithTag:bandwidth]) bandwidth = 0;
    int source = !height && bandwidth ? 2160 : height;
    if (!bm_profile(source, fps, codec, hdr, mbps).formats || ![_bitrate.menu itemWithTag:mbps]) {
        height = 1080;
        fps = 60;
        codec = mbps = 0;
        hdr = NO;
    }
    [_resolution selectItemWithTag:height];
    [_rate selectItemAtIndex:fps == 120 ? 1 : 0];
    [_codec selectItemAtIndex:codec];
    [_bitrate selectItemWithTag:mbps];
    [_bandwidth selectItemWithTag:bandwidth];
    _adapt.state = bandwidth && setting(saved, @"adapt") == 1;
    _hdr.state = hdr;
    _upscale.state = setting(saved, @"upscale") == 1;
    _sharpen.state = setting(saved, @"sharpen") == 1;
    _viewOnly.state = setting(saved, @"viewOnly") == 1;
    _mute.state = setting(saved, @"hostAudio") == 1;
    _relative.state = setting(saved, @"relative") == 1;
    // Older profiles always forwarded gamepads.
    _gamepads.state = setting(saved, @"gamepads") != 0;
    [self changeQuality:nil];
    [self savedStatus:YES];
}

- (void)savedStatus:(BOOL)saved {
    _optionsLabel.stringValue = saved ? @"Stream options" : @"Settings not saved";
    _optionsLabel.textColor = saved ? NSColor.secondaryLabelColor : NSColor.systemOrangeColor;
    _optionsLabel.toolTip = saved ? nil : @"Check the saved host and folder permissions.";
}

// Stream teardown and settings writes run on different queues. Their
// completions meet on the main thread, where the last one can allow quit.
- (BOOL)readyToQuit {
    return !_request && !_player && !_saving;
}

- (void)finishQuitIfReady {
    if (_quitting && self.readyToQuit) [NSApp replyToApplicationShouldTerminate:YES];
}

- (void)saveSettings {
    if (!_credential || !_selected) return;
    BMEndpoint *host = _selected;
    NSString *credential = _credential;
    NSDictionary *settings = self.settings;
    _saving++;
    dispatch_async(_worker, ^{
        BOOL saved = BMStoreSettings(host, credential, settings);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_saving--;
            if ([credential isEqual:self->_credential]) [self savedStatus:saved];
            [self finishQuitIfReady];
        });
    });
}

- (void)changeQuality:(id)sender {
    _relative.enabled = _gamepads.enabled = !self.busy && !_viewOnly.state;
    NSScreen *screen = _window.screen ?: NSScreen.mainScreen;
    BOOL edr = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1;
    int hardware = bm_hardware_formats();
    int codec = (int)_codec.indexOfSelectedItem;
    for (int index = 1; index < _codec.numberOfItems; ++index) {
        int requested = bm_profile(1080, 60, index, (int)_hdr.state, 0).formats;
        [_codec itemAtIndex:index].enabled = bm_local_formats(requested, hardware, edr) > 0;
    }
    int hdrFormats = bm_profile(1080, 60, codec, 1, 0).formats;
    _hdr.enabled = _hdr.state || bm_local_formats(hdrFormats, hardware, edr) > 0;
    _hdr.toolTip = @"Requires an HDR display and a 10-bit HEVC or AV1 host";
    _displayInfo.stringValue = [NSString stringWithFormat:@"This display   ·   Up to %ld Hz   ·   %@",
        (long)screen.maximumFramesPerSecond, edr ? @"HDR" : @"SDR"];
    int fps = _rate.indexOfSelectedItem ? 120 : 60;
    int mbps = (int)_bitrate.selectedTag;
    int bandwidth = (int)_bandwidth.selectedTag;
    NSMenuItem *fit = [_resolution.menu itemWithTag:0];
    fit.enabled = bandwidth != 0;
    if (!bandwidth && !_resolution.selectedTag) [_resolution selectItemWithTag:_profile.height ?: 1080];
    int height = (int)_resolution.selectedTag; // Zero selects Auto, up to 4K.
    _upscale.enabled = height < 2160 && !_hdr.state && BMUpscaler.supported;
    if (!_upscale.enabled) _upscale.state = NSControlStateValueOff;
    else if (!height && sender == _resolution) _upscale.state = NSControlStateValueOn;
    _sharpen.enabled = !_hdr.state;
    if (!_sharpen.enabled) _sharpen.state = NSControlStateValueOff;
    BMVideoProfile suggested = bm_profile(height ?: 2160, fps, codec, (int)_hdr.state, 0);
    BMVideoProfile automatic = bm_limit_video(&suggested, bandwidth, 0, 0);
    [_bitrate itemAtIndex:0].title = [NSString stringWithFormat:@"Auto · %g Mbps", automatic.kbps / 1000.0];
    [_bitrate synchronizeTitleAndSelectedItem];
    BMVideoProfile requested = mbps ? bm_profile(height ?: 2160, fps, codec, (int)_hdr.state, mbps) : suggested;
    _profile = bm_limit_video(&requested, bandwidth, height && _upscale.state, (int)_sharpen.state);
    BMVideoProfile matched = bm_fit_video(&_profile, (int)_upscale.state);
    if (!height) _profile = matched;
    NSString *size = matched.height == 2160 ? @"4K" : [NSString stringWithFormat:@"%dp", matched.height];
    fit.title = bandwidth ? [@"Auto · " stringByAppendingString:size] : @"Auto · Set link speed";
    [_resolution synchronizeTitleAndSelectedItem];
    _adapt.enabled = bandwidth && _profile.kbps > 1500;
    if (!_adapt.enabled) _adapt.state = NSControlStateValueOff;
    _budget.stringValue = bandwidth ? [NSString stringWithFormat:@"Requesting %g Mbps on a %d Mbps link",
        _profile.kbps / 1000.0, bandwidth] : @"Set a link speed to unlock Auto resolution.";
    BOOL constrained = bandwidth && height > matched.height;
    _qualityHint.textColor = constrained ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor;
    if (constrained) {
        _qualityHint.stringValue = [NSString stringWithFormat:@"Motion may blur. Try Auto at %@.", size];
    } else if (_adapt.state) {
        _qualityHint.stringValue = height ? @"Adaptation briefly reconnects after sustained loss." :
            @"On sustained loss, reconnect at a lower rate or size.";
    } else {
        _qualityHint.stringValue = fps == 120 ? @"Try 60 fps for more detail during fast motion." :
            @"Higher frame rates need more bandwidth.";
    }
    _video.title = [NSString stringWithFormat:@"%@ · %@%@", height ? _resolution.titleOfSelectedItem : size,
        _rate.titleOfSelectedItem, _hdr.state ? @" · HDR" : _profile.upscale ? @" → 4K" : @""];
    [_video setAccessibilityLabel:[@"Video quality, " stringByAppendingString:_video.title]];
    if (sender) [self saveSettings];
}

- (void)showQuality:(NSButton *)sender {
    [self changeQuality:nil];
    [_quality showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMaxX];
}

- (void)appendHostView:(NSView *)view {
    [_hosts addArrangedSubview:view];
    [view.widthAnchor constraintEqualToAnchor:_hosts.widthAnchor].active = YES;
}

- (void)appendHosts:(NSArray<BMEndpoint *> *)hosts title:(NSString *)title empty:(NSString *)empty {
    NSTextField *header = label(title, 12, NSFontWeightSemibold, NSColor.secondaryLabelColor);
    [self appendHostView:header];
    [_hosts setCustomSpacing:8 afterView:header];
    if (!hosts.count) {
        NSTextField *message = [NSTextField wrappingLabelWithString:empty];
        message.textColor = NSColor.secondaryLabelColor;
        message.font = [NSFont systemFontOfSize:12];
        [self appendHostView:message];
    }
    for (BMEndpoint *endpoint in hosts) {
        BMHostButton *row = [BMHostButton buttonWithTitle:endpoint.address image:symbol(@"desktopcomputer", 14)
            target:self action:@selector(selectHost:)];
        row.endpoint = endpoint;
        row.toolTip = endpoint.address;
        row.alignment = NSTextAlignmentLeft;
        row.imageHugsTitle = YES;
        row.lineBreakMode = NSLineBreakByTruncatingMiddle;
        row.bordered = NO;
        [row.heightAnchor constraintEqualToConstant:30].active = YES;
        [self appendHostView:row];
    }
}

- (void)reloadSidebar {
    _add.enabled = !self.busy;
    _video.enabled = _viewOnly.enabled = _mute.enabled = !self.busy;
    _relative.enabled = _gamepads.enabled = !self.busy && !_viewOnly.state;
    _add.contentTintColor = _selected ? nil : NSColor.systemOrangeColor;
    _find.title = _discovery.browsing ? @"Stop Searching" : @"Find Nearby";
    NSArray<BMEndpoint *> *saved = BMEndpoint.saved;
    NSMutableArray<BMEndpoint *> *nearby;
    if (_discovery.browsing || _discovery.errorMessage) {
        nearby = [NSMutableArray array];
        for (BMEndpoint *endpoint in _discovery.endpoints) {
            if (!endpoint.paired) [nearby addObject:endpoint];
        }
    }
    // Every screen change reloads the sidebar, usually with the same computers.
    NSArray *listed = @[[saved valueForKey:@"address"], [nearby valueForKey:@"address"] ?: NSNull.null,
                        _discovery.errorMessage ?: @""];
    if (![listed isEqual:_listed]) {
        _listed = listed;
        for (NSView *view in _hosts.arrangedSubviews.copy) [view removeFromSuperview];
        [self appendHosts:saved title:@"My computers" empty:@"Paired computers appear here."];
        if (nearby) {
            [_hosts setCustomSpacing:22 afterView:_hosts.arrangedSubviews.lastObject];
            [self appendHosts:nearby title:@"Nearby" empty:_discovery.errorMessage ?: @"Searching the local network…"];
        }
    }
    for (BMHostButton *row in _hosts.arrangedSubviews) {
        if ([row isKindOfClass:BMHostButton.class]) [self updateHost:row];
    }
}

- (void)updateHost:(BMHostButton *)row {
    BMEndpoint *endpoint = row.endpoint;
    row.enabled = !self.busy;
    row.contentTintColor = [endpoint.address isEqual:_selected.address] ? NSColor.systemOrangeColor : nil;
    if (!endpoint.paired) {
        row.menu = nil;
    } else if (!row.menu) {
        row.menu = [NSMenu new];
        NSMenuItem *forget = [row.menu addItemWithTitle:@"Forget Host…" action:@selector(forget:) keyEquivalent:@""];
        forget.target = self;
        forget.representedObject = endpoint;
    }
}

// Bonjour reports each service separately. Show a burst of them with one
// reload, which reads the current search when it runs.
// The library is hidden during a stream, and every way back rebuilds the
// sidebar, so a change that arrives behind the video waits for that.
- (void)queueReload {
    if (_reloadQueued) return;
    _reloadQueued = YES;
    __weak BMLibrary *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        BMLibrary *library = weakSelf;
        if (!library) return;
        library->_reloadQueued = NO;
        if (library->_player && !library->_disconnecting) return;
        [library reloadSidebar];
    });
}

- (void)resetDetail:(BOOL)compact {
    [_detail removeFromSuperview];
    _address = _hint = nil;
    _apps = nil;
    if (_sky.compact != compact) {
        _sky.compact = compact;
        _sky.needsDisplay = YES;
    }
    _detail = [NSView new];
    _detail.translatesAutoresizingMaskIntoConstraints = NO;
    [_sky addSubview:_detail];
    [NSLayoutConstraint activateConstraints:@[
        [_detail.leadingAnchor constraintEqualToAnchor:_sky.leadingAnchor constant:_sky.sidebarWidth],
        [_detail.trailingAnchor constraintEqualToAnchor:_sky.trailingAnchor],
        [_detail.topAnchor constraintEqualToAnchor:_sky.topAnchor],
        [_detail.bottomAnchor constraintEqualToAnchor:_sky.bottomAnchor],
    ]];
    [self reloadSidebar];
}

- (void)message:(NSString *)title text:(NSString *)text controls:(NSArray<NSView *> *)controls {
    [self resetDetail:NO];
    NSTextField *heading = label(title, 27, NSFontWeightBold, NSColor.labelColor);
    NSTextField *subtitle = [NSTextField wrappingLabelWithString:text];
    subtitle.font = [NSFont systemFontOfSize:14];
    subtitle.alignment = NSTextAlignmentCenter;
    subtitle.textColor = NSColor.secondaryLabelColor;
    NSStackView *content = stack(@[heading, subtitle], YES, 9);
    content.alignment = NSLayoutAttributeCenterX;
    [content setCustomSpacing:23 afterView:subtitle];
    for (NSView *view in controls) [content addArrangedSubview:view];
    [_detail addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.widthAnchor constraintEqualToConstant:452],
        [content.centerXAnchor constraintEqualToAnchor:_detail.centerXAnchor],
        [NSLayoutConstraint constraintWithItem:content attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual
                                        toItem:_detail attribute:NSLayoutAttributeCenterY multiplier:1.38 constant:0],
        [heading.widthAnchor constraintLessThanOrEqualToAnchor:content.widthAnchor],
        [subtitle.widthAnchor constraintEqualToAnchor:content.widthAnchor]
    ]];
}

- (void)addComputer:(id)sender {
    (void)sender;
    if (self.busy) return;
    _selected = nil;
    _credential = nil;
    [self restoreSettings:nil];
    NSTextField *address = [NSTextField new];
    address.identifier = @"address";
    address.placeholderString = @"Hostname or IPv4 address";
    address.font = [NSFont systemFontOfSize:15];
    address.bordered = NO;
    address.drawsBackground = NO;
    address.focusRingType = NSFocusRingTypeNone;
    address.target = self;
    address.action = @selector(connect:);
    [address setAccessibilityLabel:@"Sunshine host address"];
    NSButton *connect = button(@"Connect", self, @selector(connect:));
    connect.bezelColor = accent();
    connect.keyEquivalent = @"\r";
    NSImageView *icon = [NSImageView imageViewWithImage:symbol(@"desktopcomputer", 17)];
    icon.contentTintColor = NSColor.secondaryLabelColor;
    NSStackView *row = stack(@[icon, address, connect], NO, 12);
    row.distribution = NSStackViewDistributionFill;
    [address setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [address setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSView *container = [NSView new];
    row.edgeInsets = NSEdgeInsetsMake(0, 8, 0, 0);
    inset(container, row, 9, 9);
    NSView *form = glass(container, 24);
    [form.widthAnchor constraintEqualToConstant:444].active = YES;
    [form.heightAnchor constraintEqualToConstant:56].active = YES;
    NSTextField *hint = label(@"For a custom port, use a name like studio.local:48989.", 12,
                              NSFontWeightRegular, NSColor.secondaryLabelColor);
    [self message:@"Add a computer" text:@"Enter the address of a computer running Sunshine." controls:@[form, hint]];
    _address = address;
    _hint = hint;
    [_window makeFirstResponder:address];
}

- (void)find:(id)sender {
    (void)sender;
    if (_discovery.browsing) [_discovery stop];
    else [_discovery startOnInterface:0];
    [self reloadSidebar];
}

- (void)handleHost:(BMEndpoint *)host event:(bloodmoon_HostEvent)event {
    if (self.busy) return;
    switch (bm_host_task(event, host.paired)) {
        case bloodmoon_HostTask_Fill:
            [self addComputer:nil];
            _address.stringValue = host.address;
            [_address selectText:nil];
            break;
        case bloodmoon_HostTask_Pair:
            _credential = nil;
            _selected = host;
            [self pair];
            break;
        case bloodmoon_HostTask_Library:
            if (![_selected.address isEqual:host.address] || !_credential) {
                _credential = nil;
                [self restoreSettings:nil];
            }
            _selected = host;
            [self loadApps];
            break;
        default:
            [self reloadSidebar];
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(forget:)) {
        BMEndpoint *host = item.representedObject ?: _selected;
        return !self.busy && host.paired && !_window.attachedSheet;
    }
    return YES;
}

- (void)forget:(id)sender {
    BMEndpoint *host = [sender isKindOfClass:NSMenuItem.class] ? [sender representedObject] : nil;
    host = host ?: _selected;
    if (!host.paired || self.busy || _window.attachedSheet) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Forget this host?";
    alert.informativeText = [NSString stringWithFormat:
        @"Remove the pairing and stream settings for %@ from this Mac? Sunshine and its running apps won’t change.",
        host.address];
    [alert addButtonWithTitle:@"Cancel"].keyEquivalent = @"\e";
    [alert addButtonWithTitle:@"Forget Host"].hasDestructiveAction = YES;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertSecondButtonReturn || self.busy) return;
        self->_selected = host;
        BMHost *request = self->_request = [BMHost new];
        [self message:@"Forgetting host…" text:host.address controls:@[]];
        dispatch_async(self->_worker, ^{
            int status = [request forget:host];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self finished:request]) return;
                if (status) [self error:request.errorMessage];
                else [self addComputer:nil];
            });
        });
    }];
}

- (void)selectHost:(BMHostButton *)sender {
    [self handleHost:sender.endpoint event:bloodmoon_HostEvent_Select];
}

- (void)editAddress:(id)sender {
    (void)sender;
    NSString *previous = _selected.address;
    [self addComputer:nil];
    _address.stringValue = previous ?: @"";
    [_address selectText:nil];
}

- (void)connect:(id)sender {
    (void)sender;
    if (self.busy || !_address) return;
    NSString *value = [_address.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    _selected = [BMEndpoint parse:value];
    if (!_selected) {
        _hint.stringValue = @"Enter a DNS name or IPv4 address and an optional port from 1 to 65535.";
        _hint.textColor = NSColor.systemOrangeColor;
        [_address selectText:nil];
        return;
    }
    [self handleHost:_selected event:bloodmoon_HostEvent_Confirm];
}

- (void)progress:(NSString *)title pin:(NSString *)pin {
    NSButton *cancel = button(@"Cancel", self, @selector(cancel:));
    cancel.keyEquivalent = @"\e";
    if (pin) {
        NSTextField *digits = label(pin, 42, NSFontWeightSemibold, NSColor.labelColor);
        digits.font = [NSFont monospacedDigitSystemFontOfSize:42 weight:NSFontWeightSemibold];
        digits.identifier = @"pairingPIN";
        [digits setAccessibilityLabel:@"Pairing PIN"];
        [self message:title text:[NSString stringWithFormat:
            @"On %@, open Sunshine’s PIN page and enter this code for Bloodmoon.", _selected.address]
            controls:@[digits, cancel]];
    } else {
        NSProgressIndicator *spinner = [NSProgressIndicator new];
        spinner.style = NSProgressIndicatorStyleSpinning;
        spinner.controlSize = NSControlSizeSmall;
        [spinner startAnimation:nil];
        [self message:title text:_selected.address controls:@[stack(@[spinner, cancel], NO, 12)]];
    }
}

- (void)cancel:(id)sender {
    (void)sender;
    if (_player) return;
    [self clearSession];
    if (!_request) {
        [self editAddress:nil];
        return;
    }
    _request.cancelled = YES;
    [self message:@"Cancelling…" text:_selected.address controls:@[]];
}

- (BOOL)finished:(BMHost *)request {
    _request = nil;
    if (_quitting) {
        [self finishQuitIfReady];
        return NO;
    }
    if (request.cancelled) {
        [self editAddress:nil];
        return NO;
    }
    return YES;
}

- (void)error:(NSString *)message {
    NSButton *retry = button(_selected.paired ? @"Refresh Apps" : @"Pair Again", self, @selector(retry:));
    retry.bezelColor = accent();
    NSTextField *host = label(_selected.address, 13, NSFontWeightMedium, NSColor.secondaryLabelColor);
    host.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [host.widthAnchor constraintLessThanOrEqualToConstant:444].active = YES;
    [self message:@"Connection failed" text:message ?: @"Check that Sunshine is running and try again."
         controls:@[host, stack(@[button(@"Edit Address", self, @selector(editAddress:)), retry], NO, 12)]];
}

- (void)retry:(id)sender {
    (void)sender;
    if (!_selected) return;
    [self handleHost:_selected event:bloodmoon_HostEvent_Confirm];
}

- (void)pair {
    BMEndpoint *host = _selected;
    BMHost *request = _request = [BMHost new];
    [self progress:@"Requesting a PIN…" pin:nil];
    dispatch_async(_worker, ^{
        int status = [request pair:host showPIN:^(NSString *pin) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_request == request && !request.cancelled) [self progress:@"Pair with Sunshine" pin:pin];
            });
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self finished:request]) return;
            if (status) [self error:request.errorMessage];
            else [self loadAppsAfterPairing:YES];
        });
    });
}

- (void)refresh:(id)sender {
    (void)sender;
    [self handleHost:_selected event:bloodmoon_HostEvent_Refresh];
}

- (void)loadApps {
    [self loadAppsAfterPairing:NO];
}

- (void)loadAppsAfterPairing:(BOOL)pairedNow {
    BMEndpoint *host = _selected;
    BMHost *request = _request = [BMHost new];
    [self progress:@"Loading apps…" pin:nil];
    dispatch_async(_worker, ^{
        NSArray *apps = [request library:host];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self finished:request]) return;
            if (request.credential && ![request.credential isEqual:self->_credential]) {
                self->_credential = request.credential;
                if (pairedNow) [self saveSettings];
                else [self restoreSettings:request.settings];
            }
            if (!apps) [self error:request.errorMessage];
            else [self displayApps:apps running:request.runningID];
        });
    });
}

- (void)displayApps:(NSArray<BMApp *> *)apps running:(int)running {
    [self resetDetail:YES];
    NSMutableArray *ordered = apps.mutableCopy;
    for (BMApp *app in apps) {
        if (app.identifier != running) continue;
        [ordered removeObject:app];
        [ordered insertObject:app atIndex:0];
        break;
    }
    _apps = ordered;
    _runningID = running;
    NSTextField *name = label(_selected.address, 25, NSFontWeightBold, NSColor.labelColor);
    name.lineBreakMode = NSLineBreakByTruncatingMiddle;
    name.toolTip = _selected.address;
    NSButton *refresh = [NSButton buttonWithImage:symbol(@"arrow.clockwise", 16) target:self action:@selector(refresh:)];
    refresh.toolTip = @"Refresh apps (⌘R)";
    [refresh setAccessibilityLabel:@"Refresh apps"];
    NSButton *forget = [NSButton buttonWithImage:symbol(@"minus.circle", 16) target:self action:@selector(forget:)];
    forget.identifier = @"forget";
    forget.toolTip = @"Forget Host…";
    [forget setAccessibilityLabel:@"Forget Host"];
    NSStackView *title = stack(@[name, refresh, forget], NO, 10);
    NSString *status = @"Paired   ·   Choose an app to play";
    if (running) status = _apps.firstObject.identifier == running ?
        @"Session active   ·   Resume to reconnect" : @"Close the current app in Sunshine before switching.";
    NSTextField *subtitle = [NSTextField wrappingLabelWithString:status];
    subtitle.textColor = NSColor.secondaryLabelColor;

    NSTableView *table = [NSTableView new];
    table.headerView = nil;
    table.identifier = @"apps";
    table.backgroundColor = NSColor.clearColor;
    table.style = NSTableViewStylePlain;
    table.rowHeight = 62;
    table.intercellSpacing = NSMakeSize(0, 8);
    table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    table.allowsEmptySelection = YES;
    table.doubleAction = @selector(playSelected:);
    table.target = self;
    [table setAccessibilityLabel:@"Sunshine applications"];
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"app"];
    column.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:column];
    table.delegate = self;
    table.dataSource = self;
    NSScrollView *list = scrollView(table);
    NSTextField *caption = label(apps.count ? @"Applications" : @"No apps available. Add an app in Sunshine, then refresh.",
                                 15, NSFontWeightSemibold, NSColor.labelColor);
    NSStackView *content = stack(@[title, subtitle, caption, list], YES, 8);
    [content setCustomSpacing:50 afterView:subtitle];
    content.edgeInsets = NSEdgeInsetsMake(67, 40, 24, 40);
    inset(_detail, content, 0, 0);
    [NSLayoutConstraint activateConstraints:@[
        [title.widthAnchor constraintLessThanOrEqualToAnchor:_detail.widthAnchor constant:-80],
        [subtitle.widthAnchor constraintEqualToAnchor:_detail.widthAnchor constant:-80],
        [list.widthAnchor constraintEqualToAnchor:_detail.widthAnchor constant:-80],
    ]];
    [table reloadData];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table {
    (void)table;
    return _apps.count;
}

- (BMAppCard *)newCard {
    BMAppCard *card = [BMAppCard new];
    card.identifier = @"card";
    card.wantsLayer = YES;
    card.layer.cornerRadius = 13;
    card.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.065].CGColor;
    card.icon = [NSImageView new];
    [card.icon.widthAnchor constraintEqualToConstant:34].active = YES;
    card.title = label(@"", 15, NSFontWeightMedium, NSColor.labelColor);
    [card.title setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    card.play = button(@"Play", self, @selector(play:));
    card.play.image = symbol(@"play.fill", 11);
    card.play.imagePosition = NSImageLeading;
    card.play.imageHugsTitle = YES;
    [card.play.widthAnchor constraintEqualToConstant:108].active = YES;
    NSStackView *items = stack(@[card.icon, card.title, card.play], NO, 14);
    items.distribution = NSStackViewDistributionFill;
    inset(card, items, 16, 4);
    return card;
}

// A reused card still shows its previous app. Set everything that depends on the row.
- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    (void)column;
    BMApp *app = _apps[row];
    BMSessionAction action = bm_session_action(_runningID, app.identifier, NO);
    BMAppCard *card = [table makeViewWithIdentifier:@"card" owner:nil] ?: [self newCard];
    card.icon.image = symbol(
        [app.name caseInsensitiveCompare:@"Desktop"] == NSOrderedSame ? @"display" : @"gamecontroller", 23);
    card.icon.contentTintColor = action == BMResume ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor;
    card.title.stringValue = app.name;
    card.title.toolTip = app.name;
    card.play.title = action == BMResume ? @"Resume" : @"Play";
    card.play.enabled = action != BMHostBusy;
    card.play.state = NSControlStateValueOff;
    card.play.tag = row;
    card.play.bezelColor = action == BMResume ? accent() : nil;
    [card.play setAccessibilityLabel:[NSString stringWithFormat:@"%@ %@", card.play.title, app.name]];
    return card;
}

- (void)playSelected:(NSTableView *)table {
    [self startApp:table.clickedRow];
}

- (void)play:(NSButton *)sender {
    [self startApp:sender.tag];
}

- (void)clearSession {
    [_retryTimer invalidate];
    _retryTimer = nil;
    _resumeOnWake = NO;
    _attempt = _sessionKbps = _reductions = 0;
    _timeoutAt = 0;
    _sessionApp = nil;
}

- (void)willSleep:(NSNotification *)notification {
    (void)notification;
    _asleep = YES;
    if (!_sessionApp || _quitting || (_player.stopping && !_player.retryable)) return;
    _resumeOnWake = YES;
    [_retryTimer invalidate];
    _retryTimer = nil;
    _request.cancelled = YES;
    // Stop releases all captured keys and controllers before the network
    // worker runs. Do not start another connection until teardown finishes.
    [_player disconnect];
}

- (void)didWake:(NSNotification *)notification {
    (void)notification;
    _asleep = NO;
    [self recoverAfterSleep];
}

- (void)recoverAfterSleep {
    if (!_resumeOnWake || !_sessionApp || _quitting || _player || _request) return;
    if (_asleep) {
        [self progress:@"Waiting for wake…" pin:nil];
        return;
    }
    _resumeOnWake = NO;
    [self recover:bm_reconnect(_attempt, 0, 0, NO, YES) reason:nil];
}

- (double)waited {
    return NSProcessInfo.processInfo.systemUptime - _lostAt;
}

- (BMVideoProfile)sessionVideo {
    BMVideoProfile video = _profile;
    if (_sessionKbps) {
        video.kbps = MIN(video.kbps, _sessionKbps);
        if (!_resolution.selectedTag) video = bm_fit_video(&video, (int)_upscale.state);
    }
    return video;
}

- (void)recoverAfter:(double)played retryable:(BOOL)retryable reason:(NSString *)reason {
    bloodmoon_Reconnect plan = bm_early_retry(_timeoutAt - NSProcessInfo.processInfo.systemUptime);
    if (!plan.attempt) plan = bm_reconnect(_attempt, played, self.waited, retryable, NO);
    [self recover:plan reason:reason];
}

- (void)recover:(bloodmoon_Reconnect)plan reason:(NSString *)reason {
    if (!plan.attempt) {
        [self clearSession];
        [self error:reason];
        return;
    }
    _attempt = plan.attempt;
    // An early start must not end the search for the host any sooner.
    if (_attempt == 1) _lostAt = MAX(NSProcessInfo.processInfo.systemUptime, _timeoutAt);
    NSString *title = _sessionKbps ?
        [NSString stringWithFormat:@"Resuming at %g Mbps in %g s…", _sessionKbps / 1000.0, plan.delay] :
        [NSString stringWithFormat:@"Reconnecting in %g s…", plan.delay];
    if (_sessionKbps && !_resolution.selectedTag) {
        BMVideoProfile video = self.sessionVideo;
        title = [NSString stringWithFormat:@"Resuming at %dp · %g Mbps in %g s…", video.height, video.kbps / 1000.0, plan.delay];
    }
    [self progress:title pin:nil];
    [self resumeAfter:plan.delay];
}

- (void)resumeAfter:(double)delay {
    __weak BMLibrary *weakSelf = self;
    _retryTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        BMLibrary *library = weakSelf;
        if (!library || library->_retryTimer != timer) return;
        library->_retryTimer = nil;
        if (library->_sessionApp && !library->_quitting && !library->_asleep) {
            [library connectSession:YES recovering:YES];
        }
    }];
}

- (void)startApp:(NSInteger)row {
    if (self.busy || _asleep || row < 0 || (NSUInteger)row >= _apps.count) return;
    BMApp *app = _apps[row];
    BMSessionAction action = bm_session_action(_runningID, app.identifier, NO);
    if (action == BMHostBusy) return;
    _sessionApp = app;
    [self connectSession:action == BMResume recovering:NO];
}

- (void)connectSession:(BOOL)resumeOnly recovering:(BOOL)recovering {
    BMPlayer *player = [BMPlayer new];
    BMVideoProfile video = self.sessionVideo;
    player.adaptBitrate = _adapt.state == NSControlStateValueOn;
    player.reductions = _reductions;
    player.recovers = YES;
    NSString *error = [player configureVideo:video screen:_window.screen ?: NSScreen.mainScreen];
    if (error) { [self clearSession]; [self error:error]; return; }
    BMEndpoint *host = _selected;
    BMApp *app = _sessionApp;
    BMHost *request = _request = [BMHost new];
    request.expectedCredential = _credential;
    // A delayed resume must never send startup mouse moves. The retry
    // after a cancelled setup deliberately has no outage attempt number.
    request.recovering = recovering;
    request.lostAt = _attempt ? _lostAt : NSProcessInfo.processInfo.systemUptime;
    player.mute = _mute.state == NSControlStateValueOn;
    player.viewOnly = _viewOnly.state == NSControlStateValueOn;
    player.relativeMouse = _relative.state == NSControlStateValueOn;
    player.disableGamepads = _gamepads.state != NSControlStateValueOn;
    __weak BMLibrary *weakSelf = self;
    player.relativeChanged = ^(BOOL relative) {
        BMLibrary *library = weakSelf;
        if (!library) return;
        library->_relative.state = relative;
        [library saveSettings];
    };
    player.closing = ^{ [weakSelf sessionClosing]; };
    // One attempt can look for the host many times. Keep a single message up.
    NSString *title = request.recovering ? @"Reconnecting…" :
        resumeOnly ? @"Resuming session…" : @"Starting stream…";
    [self progress:title pin:nil];
    dispatch_async(_worker, ^{
        BOOL ready = [player prepare:request endpoint:host selection:app.name appID:app.identifier resumeOnly:resumeOnly];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ready && request.cancelled) bm_host_cleanup();
            if (self->_resumeOnWake && !self->_quitting) {
                self->_request = nil;
                [self recoverAfterSleep];
                return;
            }
            if (![self finished:request]) return;
            if (!ready) {
                [self recoverAfter:0 retryable:request.retryable reason:request.errorMessage];
                return;
            }
            self->_player = player;
            self->_answeredAt = NSProcessInfo.processInfo.systemUptime;
            [self.window orderOut:nil];
            [player play:^(int result) { [self sessionEnded:result]; }];
        });
    });
}

// The user closed the stream but Moonlight is still stopping. Keep _player so
// the library stays busy, and offer no action until sessionEnded: runs.
- (void)sessionClosing {
    if (_quitting) return;
    [self showDisconnecting:YES];
    [self message:@"Disconnecting…" text:_selected.address controls:@[]];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)showDisconnecting:(BOOL)disconnecting {
    _disconnecting = disconnecting;
    [_window standardWindowButton:NSWindowCloseButton].enabled = !disconnecting;
}

// A close never schedules a connection. Remember the interrupted setup
// only for the next Play of this running app on the same pairing. The
// first try is immediate, even on hosts that have shorter timeouts.
- (double)setupDelay:(BMPlayer *)player result:(int)result {
    BOOL same = [_interruptedPairing isEqual:_credential] && _interruptedApp == _sessionApp.identifier;
    _interruptedPairing = nil;
    if (!player.failedEncryptedSetup || _resumeOnWake || !_sessionApp) return 0;
    if (!result) {
        _interruptedPairing = _credential;
        _interruptedApp = _sessionApp.identifier;
        _interruptedAt = _answeredAt;
        return 0;
    }
    if (!same || _runningID != _sessionApp.identifier) return 0;
    return bm_setup_retry(_attempt, _answeredAt - _interruptedAt,
                          NSProcessInfo.processInfo.systemUptime - _interruptedAt);
}

- (void)sessionEnded:(int)result {
    BMPlayer *player = _player;
    _player = nil;
    // The host had answered, so this time doesn't count as waiting for it.
    _lostAt += NSProcessInfo.processInfo.systemUptime - _answeredAt;
    // Once it showed a picture, the old session can't be why it failed.
    if (player.playedSeconds > 0) _timeoutAt = 0;
    if (_quitting) {
        [self finishQuitIfReady];
        return;
    }
    // Do not take focus again if the library is already back.
    if (_disconnecting) [self showDisconnecting:NO];
    else [self.window makeKeyAndOrderFront:nil];
    int nextKbps = player.resumeKbps;
    if (player.closedByUser) {
        // A close during asynchronous sleep/transport teardown wins.
        _resumeOnWake = NO;
        nextKbps = 0;
        result = 0;
    } else if (nextKbps) {
        // Sleep can change when we resume, but the reduction still counts.
        _sessionKbps = nextKbps;
        _reductions++;
    }
    double delay = [self setupDelay:player result:result];
    if (_resumeOnWake) {
        [self recoverAfterSleep];
    } else if (delay > 0) {
        // Use the same cancellable timer, without starting another retry
        // sequence if this final attempt fails before playback.
        [self progress:@"Waiting for Sunshine to clear the previous connection…" pin:nil];
        [self resumeAfter:delay];
    } else if (nextKbps) {
        [self recover:bm_after_reduction(player.playedSeconds) reason:nil];
    } else if (result) {
        if (player.timeoutAt) _timeoutAt = player.timeoutAt;
        [self recoverAfter:player.playedSeconds retryable:player.retryable reason:player.failureMessage];
    } else {
        [self clearSession];
        [self loadApps];
    }
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    // A second Command-W was meant for the stream. Command-Q still quits.
    if (!_disconnecting) [NSApp terminate:nil];
    return NO;
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    [_player applicationDidResignActive:notification];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    [_discovery stop];
    [self clearSession];
    if (self.readyToQuit) return NSTerminateNow;
    _quitting = YES;
    _request.cancelled = YES;
    [_player disconnect];
    return NSTerminateLater;
}
@end

static void installMenus(BMLibrary *library) {
    NSMenu *main = [NSMenu new];
    NSMenu *app = [NSMenu new];
    [app addItemWithTitle:@"About Bloodmoon" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Hide Bloodmoon" action:@selector(hide:) keyEquivalent:@"h"];
    [app addItemWithTitle:@"Quit Bloodmoon" action:@selector(terminate:) keyEquivalent:@"q"];
    [main addItemWithTitle:@"Bloodmoon" action:nil keyEquivalent:@""].submenu = app;
    NSMenu *file = [[NSMenu alloc] initWithTitle:@"File"];
    [file addItemWithTitle:@"Add Computer" action:@selector(addComputer:) keyEquivalent:@"n"].target = library;
    [file addItemWithTitle:@"Refresh" action:@selector(refresh:) keyEquivalent:@"r"].target = library;
    [file addItemWithTitle:@"Forget Host…" action:@selector(forget:) keyEquivalent:@""].target = library;
    [file addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
    [main addItemWithTitle:@"File" action:nil keyEquivalent:@""].submenu = file;
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [main addItemWithTitle:@"Edit" action:nil keyEquivalent:@""].submenu = edit;
    NSApp.mainMenu = main;
}

int bm_bundled(void) {
    @autoreleasepool {
        return [NSBundle.mainBundle.bundleIdentifier isEqual:@"io.github.gabyriv.Bloodmoon"];
    }
}

int bm_library(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        // NSApplication.delegate and menu targets do not retain the library.
        __attribute__((objc_precise_lifetime)) BMLibrary *library = [BMLibrary new];
        NSApp.delegate = library;
        installMenus(library);
        [library.window makeKeyAndOrderFront:nil];
        [NSApp activate];
        [NSApp run];
        return 0;
    }
}
