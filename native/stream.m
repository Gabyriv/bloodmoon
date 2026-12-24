#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import "audio.h"
#import "callback.h"
#import "controls.h"
#import "stream.h"
#import "video.h"

// Moonlight owns a single global connection. Serialize start/stop off the
// main thread and keep the window and connection state on the main thread.
@interface BMPlayer ()
@property NSWindow *window;
@property NSScreen *screen;
@property AVSampleBufferDisplayLayer *layer;
@property CADisplayLink *displayLink;
@property NSProgressIndicator *spinner;
@property BMInput *input;
@property NSTimer *timer;
@property dispatch_queue_t worker;
@property BOOL stopping, connected;
@property int result;
@property NSMenu *libraryMenu;
@property id monitor;
@property (copy) void (^completion)(int result);
@property double lastProgress, lastReport, firstFrame, fps, lastRefresh;
@property uint64_t lastDecoded, lastSubmitted, reportedFrames;
- (void)finish:(int)result;
@end

static __weak BMPlayer *currentPlayer; // Main thread only.

int bm_hardware_formats(void) {
    int formats = 0;
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)) formats |= VIDEO_FORMAT_H264;
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) formats |= VIDEO_FORMAT_H265 | VIDEO_FORMAT_H265_MAIN10;
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) formats |= VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_AV1_MAIN10;
    return formats;
}

static void terminated(int error) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BMPlayer *player = currentPlayer;
        if (error) fprintf(stderr, "Sunshine disconnected (%d).\n", error);
        [player finish:error || !player.firstFrame ? 1 : 0];
    });
}

static void stage_failed(int stage, int error) {
    fprintf(stderr, "Moonlight failed during %s (%d).\n", LiGetStageName(stage), error);
}

// Only Moonlight's serial decoder thread writes these counters. Read them
// after LiStopConnection joins it. Gaps can include recovery and queue drops.
static uint64_t delivered, skipped;
static uint32_t previousFrame;

static int receive_frame(PDECODE_UNIT unit) {
    uint32_t number = (uint32_t)unit->frameNumber;
    uint32_t distance = number - previousFrame;
    if (delivered && distance > 1 && distance <= INT32_MAX) skipped += distance - 1;
    previousFrame = number;
    delivered++;
    return bm_submit_decode_unit(unit);
}

static int start_session(SERVER_INFORMATION *server, STREAM_CONFIGURATION *config, BOOL mute) {
    delivered = skipped = 0;
    CONNECTION_LISTENER_CALLBACKS events;
    LiInitializeConnectionCallbacks(&events);
    events.stageFailed = stage_failed;
    events.connectionTerminated = terminated;
    DECODER_RENDERER_CALLBACKS video;
    LiInitializeVideoCallbacks(&video);
    video.setup = bm_video_setup;
    video.submitDecodeUnit = receive_frame;
    video.cleanup = bm_video_reset;
    AUDIO_RENDERER_CALLBACKS audio = bm_audio_callbacks();
    // Without DIRECT_SUBMIT Moonlight gives each decoder its own thread.
    return LiStartConnection(server, config, &events, &video, mute ? NULL : &audio, config, 0, NULL, 0);
}

@implementation BMPlayer {
    BOOL _didStart; // Accessed only on the session queue.
    SERVER_INFORMATION _server;
    STREAM_CONFIGURATION _config;
}
- (void)openWindow {
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 540)
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                   NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                           backing:NSBackingStoreBuffered defer:NO screen:_screen];
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    _window.title = @"Bloodmoon — Connecting…";
    _window.contentMinSize = NSMakeSize(480, 270);
    _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _window.backgroundColor = NSColor.blackColor;
    NSView *view = _window.contentView;
    view.wantsLayer = YES;
    _layer = [AVSampleBufferDisplayLayer layer];
    if (_config.supportedVideoFormats & VIDEO_FORMAT_MASK_10BIT) {
#if __MAC_OS_X_VERSION_MIN_REQUIRED >= 260000
        _layer.preferredDynamicRange = CADynamicRangeHigh;
#elif __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
        if (@available(macOS 26.0, *)) _layer.preferredDynamicRange = CADynamicRangeHigh;
        else _layer.wantsExtendedDynamicRangeContent = YES;
#else
        _layer.wantsExtendedDynamicRangeContent = YES;
#endif
    }
    _layer.videoGravity = AVLayerVideoGravityResizeAspect;
    _layer.frame = view.bounds;
    _layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [view.layer addSublayer:_layer];
    bm_video_attach(_layer);

    _spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(464, 254, 32, 32)];
    _spinner.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
    _spinner.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    [_spinner startAnimation:nil];
    [view addSubview:_spinner];
    [_window center];
    [_window makeKeyAndOrderFront:nil];
    _displayLink = [_window displayLinkWithTarget:self selector:@selector(displayFrame:)];
    [self updateRefreshRate];
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [NSApp activate];
}

- (void)updateRefreshRate {
    float peak = _window.screen.maximumFramesPerSecond ?: _config.fps;
    float rate = fminf(peak, _config.fps);
    _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(fminf(60, rate), rate, rate);
}

- (void)windowDidChangeScreen:(NSNotification *)note {
    (void)note;
    [self updateRefreshRate];
}

- (void)displayFrame:(CADisplayLink *)link {
    _lastRefresh = link.timestamp;
    bm_video_present();
}

- (NSString *)videoDescription {
    int format = bm_video_format();
    NSString *codec = (format & VIDEO_FORMAT_MASK_AV1) ? @"AV1" :
        (format & VIDEO_FORMAT_MASK_H265) ? @"HEVC" : @"H.264";
    NSString *range = (format & VIDEO_FORMAT_MASK_10BIT) ? (bm_video_hdr() ? @" HDR" : @" 10-bit SDR") : @"";
    return [NSString stringWithFormat:@"%dx%d %@%@", _config.width, _config.height, codec, range];
}

- (void)updateTitle {
    if (!_firstFrame || _stopping) return;
    NSString *controls = _viewOnly ? @"View only" : @"Click video to take control";
    if (_input.controlling) controls = _input.relative ? @"Relative mouse  ·  ⌘I to release" :
                                                       @"⌘I to release  ·  ⌘G for relative mouse";
    NSString *rate = _fps ? [NSString stringWithFormat:@"  ·  %.0f fps", _fps] : @"";
    _window.title = [NSString stringWithFormat:@"Bloodmoon — %@%@  ·  %@", self.videoDescription, rate, controls];
}

- (void)releaseControl:(id)sender {
    (void)sender;
    [_input releaseControl];
    [self updateTitle];
}

- (void)toggleRelative:(id)sender {
    (void)sender;
    [_input toggleRelative];
    [self updateTitle];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(toggleRelative:)) {
        item.state = _input.relative ? NSControlStateValueOn : NSControlStateValueOff;
    }
    return _input.controlling;
}

- (void)windowDidResignKey:(NSNotification *)note { [self releaseControl:note]; }
- (void)applicationDidResignActive:(NSNotification *)note { [self releaseControl:note]; }
- (void)windowWillMiniaturize:(NSNotification *)note { [self releaseControl:note]; }

- (NSEvent *)routeEvent:(NSEvent *)event {
    if (_stopping) return event;
    BOOL wasControlling = _input.controlling;
    if ([_input handleEvent:event]) {
        if (wasControlling != _input.controlling) [self updateTitle];
        return nil;
    }
    if (!_input.controlling && event.type == NSEventTypeKeyDown && event.keyCode == 53 &&
        !event.isARepeat && event.window == _window) {
        [self finish:0];
        return nil;
    }
    return event;
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    double now = CACurrentMediaTime();
    // AppKit suspends the display link for an offscreen window. Keep the
    // first-frame handshake and timed runs alive without an unbounded queue.
    if (now - _lastRefresh > 0.1) bm_video_present();
    uint64_t frames = bm_video_frames();
    uint64_t decoded = bm_video_decoded();
    // While visible, a stuck renderer must time out even if the decoder is
    // healthy. An obscured window may stop receiving refresh callbacks.
    BOOL visible = (_window.occlusionState & NSWindowOcclusionStateVisible) != 0;
    if (frames != _lastSubmitted || (!visible && decoded != _lastDecoded)) {
        _lastProgress = now;
    }
    _lastSubmitted = frames;
    _lastDecoded = decoded;
    if (!_firstFrame && frames && _layer.readyForDisplay) {
        [_spinner stopAnimation:nil];
        [_spinner removeFromSuperview];
        _firstFrame = _lastReport = now;
        _reportedFrames = frames;
        if (!_viewOnly) _input = [[BMInput alloc] initWithWindow:_window width:_config.width height:_config.height];
        [self updateTitle];
        fprintf(stderr, "Playing %s. Requested %d fps at %d Mbps. Command-W disconnects.\n",
                self.videoDescription.UTF8String, _config.fps, _config.bitrate / 1000);
        if (_input) fprintf(stderr, "Click the video to take control. Command-I releases input. "
                                    "Command-G toggles relative mouse mode.\n");
    }
    if (!_firstFrame && _window.miniaturized) _lastReport = now;
    if (now - _lastProgress > 12 || (!_firstFrame && now - _lastReport > 12)) {
        fprintf(stderr, "No playable video for 12 seconds.\n");
        [self finish:1];
        return;
    }
    if (_firstFrame && now - _lastReport >= 1) {
        _fps = (frames - _reportedFrames) / (now - _lastReport);
        [self updateTitle];
        _reportedFrames = frames;
        _lastReport = now;
    }
    if (_seconds && _firstFrame && now - _firstFrame >= _seconds) [self finish:0];
}

- (void)finish:(int)result {
    if (_stopping) return;
    _stopping = YES;
    [_input releaseControl];
    _result = result;
    [_timer invalidate];
    [_displayLink invalidate];
    _displayLink = nil;
    _window.title = @"Bloodmoon — Disconnecting…";
    if (!_connected) LiInterruptConnection();
    dispatch_async(_worker, ^{
        // LiStartConnection unwinds its own resources on failure.
        if (self->_didStart) LiStopConnection();
        dispatch_async(dispatch_get_main_queue(), ^{
            bm_video_attach(nil);
            [self.window orderOut:nil];
            currentPlayer = nil;
            [NSEvent removeMonitor:self.monitor];
            self.monitor = nil;
            NSApp.mainMenu = self.libraryMenu;
            bm_host_cleanup();
            fprintf(stderr, "Moonlight delivered %llu frames (%llu skipped sequence numbers). "
                            "Decoded %llu, submitted %llu to the renderer (%.1f fps). "
                            "Skipped %llu after decode. Mean display wait %.2f ms.\n",
                    delivered, skipped, bm_video_decoded(), bm_video_frames(), bm_video_average_fps(),
                    bm_video_decoded() - bm_video_frames(), bm_video_average_wait_ms());
            fprintf(stderr, "Disconnected. No quit request was sent to the host.\n");
            self.completion(self.result);
            self.completion = nil;
        });
    });
}

- (void)start:(SERVER_INFORMATION *)server config:(STREAM_CONFIGURATION *)config {
    _worker = dispatch_queue_create("bloodmoon.session", DISPATCH_QUEUE_SERIAL);
    dispatch_async(_worker, ^{
        int status = start_session(server, config, self.mute);
        self->_didStart = status == 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.stopping) return;
            if (status) {
                fprintf(stderr, "Could not start Moonlight (%d).\n", status);
                [self finish:1];
                return;
            }
            self.connected = YES;
            self.lastProgress = self.lastReport = CACurrentMediaTime();
            self.timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(tick:)
                                                   userInfo:nil repeats:YES];
            [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
        });
    });
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self finish:0];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    [self finish:0];
    return NSTerminateCancel;
}

- (void)disconnect {
    [self finish:0];
}

- (NSString *)configureVideo:(BMVideoProfile)profile screen:(NSScreen *)screen {
    int formats = bm_local_formats(profile.formats, bm_hardware_formats(),
                                   screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1);
    if (!formats) return @"This Mac cannot decode the selected codec in hardware. Choose Automatic or another codec.";
    if (formats < 0) {
        return @"HDR needs a compatible display. Enable HDR in Displays settings or select SDR.";
    }
    LiInitializeStreamConfiguration(&_config);
    _screen = screen;
    _config.width = profile.height * 16 / 9;
    _config.height = profile.height;
    _config.fps = profile.fps;
    _config.bitrate = profile.kbps;
    _config.clientRefreshRateX100 = (int)screen.maximumFramesPerSecond * 100;
    _config.packetSize = 1392;
    _config.streamingRemotely = STREAM_CFG_AUTO;
    _config.supportedVideoFormats = formats;
    _config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    _config.colorSpace = COLORSPACE_REC_709;
    _config.colorRange = COLOR_RANGE_LIMITED;
    _config.encryptionFlags = ENCFLG_ALL;
    return nil;
}

- (BOOL)prepare:(BMHost *)request endpoint:(BMEndpoint *)endpoint selection:(NSString *)selection
          appID:(int)appID resumeOnly:(BOOL)resumeOnly {
    LiInitializeServerInformation(&_server);
    return [request launch:endpoint selection:selection appID:appID resumeOnly:resumeOnly
                hostAudio:_mute config:&_config server:&_server] == 0;
}

- (void)play:(void (^)(int))completion {
    currentPlayer = self;
    _completion = completion;
    _libraryMenu = NSApp.mainMenu;
    NSMenu *menu = [NSMenu new];
    NSMenu *actions = [NSMenu new];
    if (!_viewOnly) {
        [actions addItemWithTitle:@"Release Control" action:@selector(releaseControl:) keyEquivalent:@"i"].target = self;
        [actions addItemWithTitle:@"Relative Mouse" action:@selector(toggleRelative:) keyEquivalent:@"g"].target = self;
        [actions addItem:NSMenuItem.separatorItem];
    }
    [actions addItemWithTitle:@"Disconnect" action:@selector(performClose:) keyEquivalent:@"w"];
    [actions addItemWithTitle:@"Quit Bloodmoon" action:@selector(terminate:) keyEquivalent:@"q"];
    [menu addItemWithTitle:@"Bloodmoon" action:nil keyEquivalent:@""].submenu = actions;
    NSApp.mainMenu = menu;
    [self openWindow];
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged |
        NSEventMaskMouseMoved | NSEventMaskScrollWheel |
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown |
        NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp |
        NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged;
    if (_viewOnly) mask = NSEventMaskKeyDown;
    _monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        return [self routeEvent:event];
    }];
    [self start:&_server config:&_config];
}
@end

int bm_stream(const char *host, int port, const char *app, int seconds, int resume_only,
              int mute, int view_only, const BMVideoProfile *profile) {
    @autoreleasepool {
        BMPlayer *player = [BMPlayer new];
        NSString *error = [player configureVideo:*profile screen:NSScreen.mainScreen];
        if (error) {
            fprintf(stderr, "%s\n", error.UTF8String);
            return 1;
        }
        player.seconds = seconds;
        player.mute = mute != 0;
        player.viewOnly = view_only != 0;
        if (![player prepare:[BMHost new] endpoint:BMCLIEndpoint(host, port)
                   selection:app && *app ? @(app) : @"Desktop" appID:0 resumeOnly:resume_only != 0]) return 1;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSApp.delegate = player;
        dispatch_source_t interrupt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0,
                                                            dispatch_get_main_queue());
        void (*previous)(int) = signal(SIGINT, SIG_IGN);
        dispatch_source_set_event_handler(interrupt, ^{ [player finish:0]; });
        dispatch_resume(interrupt);
        [player play:^(int result) {
            (void)result;
            [NSApp stop:nil];
            // Wake the application loop even if no more input events arrive.
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                      location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
                      context:nil subtype:0 data1:0 data2:0] atStart:NO];
        }];
        [NSApp run];
        dispatch_source_cancel(interrupt);
        signal(SIGINT, previous);
        NSApp.delegate = nil;
        return player.result;
    }
}
