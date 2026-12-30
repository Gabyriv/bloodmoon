#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import "audio.h"
#import "batch.h"
#import "callback.h"
#import "controls.h"
#import "stream.h"
#import "statistics.h"
#import "network.h"
#import "video.h"
#import "upscale.h"

// Moonlight owns a single global connection. Serialize start/stop off the
// main thread and keep the window and connection state on the main thread.
@interface BMPlayer ()
@property NSWindow *window;
@property NSScreen *screen;
@property AVSampleBufferDisplayLayer *layer;
@property CADisplayLink *displayLink;
@property NSProgressIndicator *spinner;
@property BMInput *input;
@property BMStatisticsView *statistics;
@property NSTimer *timer;
@property dispatch_queue_t worker;
@property BOOL connected;
@property (readwrite) BOOL stopping, retryable;
@property (readwrite) NSString *failureMessage;
@property int result;
@property NSMenu *libraryMenu;
@property id monitor;
@property (copy) void (^completion)(int result);
@property double lastRefresh;
@property bloodmoon_PlaybackClock playback;
- (double)playbackStart;
- (void)finish:(int)result;
- (void)recordSetupFailure;
@end

// Only the main thread changes the active player. Retain the target before
// dispatching a callback so a queued event cannot stop a subsequent session.
static __weak BMPlayer *currentPlayer;

int bm_hardware_formats(void) {
    int formats = 0;
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)) formats |= VIDEO_FORMAT_H264;
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) formats |= VIDEO_FORMAT_H265 | VIDEO_FORMAT_H265_MAIN10;
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) formats |= VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_AV1_MAIN10;
    return formats;
}

static void terminated(int error) {
    BMPlayer *player = currentPlayer;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!player || player != currentPlayer || player.stopping) return;
        if (error) fprintf(stderr, "Sunshine disconnected (%d).\n", error);
        switch (error) {
            case ML_ERROR_GRACEFUL_TERMINATION:
                if (player.playbackStart) [player finish:0];
                else {
                    player.failureMessage = @"Sunshine closed the stream before video started.";
                    [player finish:1];
                }
                return;
            case ML_ERROR_PROTECTED_CONTENT:
                player.failureMessage = @"Sunshine can’t capture protected content. Close the protected window and try again.";
                break;
            case ML_ERROR_FRAME_CONVERSION:
                player.failureMessage = @"The host couldn’t convert the video. Check its resolution or turn off HDR.";
                break;
            case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
                player.failureMessage = @"Sunshine stopped early. Check display capture and encoder settings on the host.";
                break;
            case ML_ERROR_NO_VIDEO_TRAFFIC:
                player.failureMessage = @"No video arrived. Check the connection and the host’s firewall.";
                player.retryable = YES;
                break;
            case ML_ERROR_NO_VIDEO_FRAME:
                player.failureMessage = @"Incomplete video frames. Try a lower bitrate or a more stable network.";
                player.retryable = YES;
                break;
            default:
                player.failureMessage = @"The stream was interrupted. Check the network and Sunshine on the host.";
                player.retryable = YES;
        }
        [player finish:1];
    });
}

static void stage_failed(int stage, int error) {
    const char *name = LiGetStageName(stage);
    fprintf(stderr, "Moonlight failed during %s (%d).\n", name, error);
    BMPlayer *player = currentPlayer;
    NSString *message = [NSString stringWithFormat:@"Couldn’t complete %@ (%d). Check Sunshine and the network.",
                                                    @(name), error];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!player || player != currentPlayer) return;
        // The user may have already closed the window. Remember which
        // stage stopped before cleanup releases the session URL.
        if (stage == STAGE_RTSP_HANDSHAKE) [player recordSetupFailure];
        if (!player.stopping) player.failureMessage = message;
    });
}

static int receive_frame(PDECODE_UNIT unit) {
    bm_network_frame(unit);
    bm_video_input((uint32_t)unit->frameNumber, unit->receiveTimeUs, unit->enqueueTimeUs, LiGetPendingVideoFrames());
    return bm_submit_decode_unit(unit);
}

static int start_session(SERVER_INFORMATION *server, STREAM_CONFIGURATION *config, BOOL mute, BOOL wake) {
    bm_network_reset(config->fps);
    bm_input_reset();
    CONNECTION_LISTENER_CALLBACKS events;
    LiInitializeConnectionCallbacks(&events);
    events.stageFailed = stage_failed;
    events.connectionStatusUpdate = bm_network_status;
    events.connectionTerminated = terminated;
    DECODER_RENDERER_CALLBACKS video;
    LiInitializeVideoCallbacks(&video);
    video.setup = bm_video_setup;
    video.submitDecodeUnit = receive_frame;
    video.cleanup = bm_video_reset;
    AUDIO_RENDERER_CALLBACKS audio = bm_audio_callbacks();
    // Keep video on its serial decoder thread. Audio submits directly.
    bm_allow_wake(wake);
    int result = LiStartConnection(server, config, &events, &video, mute ? NULL : &audio, config, 0, NULL, 0);
    bm_allow_wake(false);
    return result;
}

@implementation BMPlayer {
    BOOL _recovering;
    uint32_t _lastRTT;
    bloodmoon_Traffic _traffic;
    bloodmoon_Congestion _congestion;
    int _bandwidth;
    BOOL _suggestedRate;
    BOOL _upscale, _sharpen;
    BMUpscaler *_scaler;
    BMNetwork _network;
    uint64_t _initialFrames;
    BOOL _didStart; // Accessed only on the session queue.
    id<NSObject> _activity; // Held only while a visible stream plays.
    SERVER_INFORMATION _server;
    STREAM_CONFIGURATION _config;
}

- (void)recordSetupFailure {
    const char *url = _server.rtspSessionUrl;
    _failedEncryptedSetup = url && !strncmp(url, "rtspenc://", 10);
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
    bm_video_attach(_layer, _scaler);
    _scaler = nil;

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
    bloodmoon_RefreshRange range = bm_refresh_range(_config.fps, (int)_window.screen.maximumFramesPerSecond);
    _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(range.minimum, range.preferred, range.preferred);
}

- (void)windowDidChangeScreen:(NSNotification *)note {
    (void)note;
    [self updateRefreshRate];
}

// A terminal callback can beat the first refresh or timer tick. Count a
// submitted, displayable picture without starting input during teardown.
- (double)playbackStart {
    if (_playback.first) return _playback.first;
    double submitted = _connected ? bm_video_first_submission() : 0;
    return submitted && _layer.readyForDisplay ? submitted : 0;
}

// The first frame can become visible between 100 ms timer ticks. Use the
// same startup path on a refresh or a click, keeping the timer as fallback.
- (void)startIfReady {
    if (!_playback.first && !_stopping && self.playbackStart)
        [self tick:nil];
}

// Covering or minimizing the window, locking the screen and display sleep
// all clear this state. Startup always takes the visible path. Closing the
// window of a stopped player must not hide or reveal the next one.
- (BOOL)updateVisibility {
    BOOL visible = (_window.occlusionState & NSWindowOcclusionStateVisible) != 0;
    if (!_stopping) bm_video_set_hidden(!visible && _playback.first);
    [self updateActivity:visible];
    return visible;
}

// Watching a stream needs no local input, so macOS would let the display
// sleep. In offscreen tests, the video layer's own setting outlived a hidden
// window and took two seconds to turn off. An activity ends at once.
- (void)updateActivity:(BOOL)visible {
    BOOL watching = visible && _playback.first && !_stopping;
    if (watching == (_activity != nil)) return;
    if (watching) {
        _activity = [NSProcessInfo.processInfo
            beginActivityWithOptions:NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled reason:@"Streaming"];
    } else {
        [NSProcessInfo.processInfo endActivity:_activity];
        _activity = nil;
    }
}

- (void)windowDidChangeOcclusionState:(NSNotification *)note {
    (void)note;
    [self updateVisibility];
}

- (void)displayFrame:(CADisplayLink *)link {
    _lastRefresh = link.timestamp;
    if (!_stopping) [_input retryReleases];
    bm_video_present(link.targetTimestamp);
    [self startIfReady];
}

- (NSString *)videoMode {
    int format = bm_video_format();
    NSString *codec = (format & VIDEO_FORMAT_MASK_AV1) ? @"AV1" :
        (format & VIDEO_FORMAT_MASK_H265) ? @"HEVC" : @"H.264";
    NSString *range = (format & VIDEO_FORMAT_MASK_10BIT) ? (bm_video_hdr() ? @" HDR" : @" 10-bit SDR") : @"";
    CMVideoDimensions size = bm_video_dimensions();
    if (_upscale && size.width == 3840 && size.height == 2160) {
        return [NSString stringWithFormat:@"%dx%d %@ → 4K MetalFX", _config.width, _config.height, codec];
    }
    return [NSString stringWithFormat:@"%dx%d %@%@", size.width, size.height, codec, range];
}

- (NSString *)videoDescription {
    NSString *detail = !_sharpen ? @"" : bm_video_processed() ? @" · Sharpened" : @" · Sharpening off";
    return [NSString stringWithFormat:@"%@%@%@", self.videoMode,
            _upscale && !bm_video_processed() ? @" · MetalFX off" : @"", detail];
}

- (void)updateTitle {
    if (!_playback.first || _stopping) return;
    NSString *controls = _viewOnly ? @"View only" : @"Click video to take control";
    if (_input.controlling) {
        if (!_input.relative) controls = @"⌘I to release  ·  ⌘G for relative mouse";
        else controls = _input.rawMotion ? @"Raw mouse  ·  ⌘I to release" : @"Relative mouse  ·  ⌘I to release";
    }
    NSString *rate = _playback.fps ? [NSString stringWithFormat:@"  ·  %.0f fps", _playback.fps] : @"";
    _window.title = [NSString stringWithFormat:@"Bloodmoon — %@%@  ·  %@", self.videoDescription, rate, controls];
}

// Only call Moonlight between successful start and stop. Keep measuring
// while the overlay is hidden or the display link is suspended.
- (void)sampleNetwork:(double)now {
    RTP_VIDEO_STATS video;
    RTP_AUDIO_STATS audio;
    LiGetRTPVideoStats(&video);
    LiGetRTPAudioStats(&audio);
    _network = bm_network_snapshot();
    bm_traffic(&_traffic, now, video.byteCountReceived, audio.byteCountReceived, _network.delivery.frames);
    uint32_t rtt;
    if (LiGetEstimatedRttInfo(&rtt, NULL)) _lastRTT = rtt;
}

- (void)updateStatistics {
    if (!_showStatistics || !_connected || _stopping || !_playback.first) return;
    if (!_statistics) {
        _statistics = [BMStatisticsView new];
        [_window.contentView addSubview:_statistics];
    }
    bloodmoon_Delivery d = _network.delivery;
    BMPacingStats timing = bm_video_pacing();
    [_statistics setVideoDescription:[NSString stringWithFormat:@"%@  ·  %d fps  ·  %g Mbps requested",
                                     self.videoMode, _config.fps, _config.bitrate / 1000.0]];
    [_statistics update:(BMStatistics){
        .fps = _playback.report > _playback.first ? _playback.fps : bm_video_average_fps(),
        .decodeMs = bm_video_decode_ms(),
        .incoming = _traffic.fps, .mbps = _traffic.mbps, .jitterMs = d.jitter_ms, .hostMs = d.host_ms,
        .missing = _network.loss.missing, .shortBlocks = _network.loss.short_blocks, .poor = _network.poor,
        .waitMs = bm_video_average_wait_ms(), .rttMs = _lastRTT, .gaps = d.gaps,
        .paired = timing.paired, .busy = timing.busy, .maxWaitMs = timing.maxWaitMs,
        .pauses = d.pauses, .catchUpDrops = timing.catchUpDrops,
        .rejected = timing.rejected, .surfaceDrops = timing.surfaceDrops,
        .drops = bm_video_dropped(), .hostAudio = _mute, .underruns = bm_audio_underruns(),
        .queuedFrames = bm_audio_queued_frames(), .silentFrames = bm_audio_silent_frames()
    }];
}

- (void)toggleStatistics:(id)sender {
    (void)sender;
    _showStatistics = !_showStatistics;
    if (_showStatistics) [self updateStatistics];
    else {
        [_statistics removeFromSuperview];
        _statistics = nil;
    }
}

- (void)releaseControl:(id)sender {
    (void)sender;
    [_input releaseControl];
    [self updateTitle];
}

- (void)toggleRelative:(id)sender {
    (void)sender;
    if (!_input.controlling) return;
    [_input toggleRelative];
    _relativeMouse = _input.relative;
    if (_relativeChanged) _relativeChanged(_relativeMouse);
    [self updateTitle];
}

- (void)toggleRawMotion:(id)sender {
    (void)sender;
    if (!_input.relative) return;
    _input.rawMotion = !_input.rawMotion;
    [self updateTitle];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(toggleStatistics:)) {
        item.state = _showStatistics ? NSControlStateValueOn : NSControlStateValueOff;
        return !_stopping;
    }
    if (item.action == @selector(toggleRelative:)) {
        item.state = _input.relative ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (item.action == @selector(toggleRawMotion:)) {
        item.state = _input.rawMotion ? NSControlStateValueOn : NSControlStateValueOff;
        return _input.relative;
    }
    return _input.controlling;
}

- (void)windowDidResignKey:(NSNotification *)note { [self releaseControl:note]; }
- (void)applicationDidResignActive:(NSNotification *)note { [self releaseControl:note]; }
- (void)windowWillMiniaturize:(NSNotification *)note { [self releaseControl:note]; }

- (NSEvent *)routeEvent:(NSEvent *)event {
    if (_stopping) return event;
    if (!_input && event.type == NSEventTypeLeftMouseDown) [self startIfReady];
    BOOL wasControlling = _input.controlling;
    if ([_input handleEvent:event]) {
        if (wasControlling != _input.controlling) {
            if (_input.controlling && _relativeMouse) [_input toggleRelative];
            [self updateTitle];
        }
        return nil;
    }
    if (!_input.controlling && event.type == NSEventTypeKeyDown && event.keyCode == 53 &&
        !event.isARepeat && event.window == _window) {
        [self finish:0];
        [self closedInApp];
        return nil;
    }
    return event;
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    if (!_stopping) [_input retryReleases];
    double now = CACurrentMediaTime();
    if (now - _traffic.last >= 1.0) {
        BMNetwork previous = _network;
        double elapsed = now - _traffic.last;
        [self sampleNetwork:now];
        if (_bandwidth && _playback.first && !_suggestedRate) {
            int rate = bm_backoff(&_congestion, _config.bitrate, _reductions, now - _playback.first, elapsed,
                _network.loss.short_blocks - previous.loss.short_blocks,
                _network.loss.unseen - previous.loss.unseen,
                _network.delivery.gaps - previous.delivery.gaps, _network.poor);
            if (rate && _adaptBitrate) {
                _resumeKbps = rate;
                _retryable = YES;
                fprintf(stderr, "Sustained network loss. Resuming at %d kbps.\n", rate);
                [self finish:0];
                return;
            }
            if (rate && _showStatistics) {
                _suggestedRate = YES;
                fprintf(stderr, "Sustained network loss. Try --bitrate %d on the next connection.\n", rate / 1000);
            }
        }
    }
    BOOL visible = [self updateVisibility];
    if (bm_refresh_due(now, _lastRefresh)) bm_video_present(0);
    bloodmoon_PlaybackEvent event = bm_tick(&_playback, now, bm_video_frames(), bm_video_decoded(),
        _seconds, _layer.readyForDisplay, visible, _window.miniaturized);
    if (event == bloodmoon_PlaybackEvent_Start) {
        [self updateActivity:visible];
        [_spinner stopAnimation:nil];
        [_spinner removeFromSuperview];
        if (!_viewOnly) {
            _input = [[BMInput alloc] initWithWindow:_window width:_config.width height:_config.height
                                            gamepads:!_disableGamepads];
        }
        [self updateTitle];
        [self updateStatistics];
        fprintf(stderr, "Playing %s. Requested %dx%d at %d fps and %g Mbps. Command-W disconnects.\n",
                self.videoDescription.UTF8String, _config.width, _config.height, _config.fps, _config.bitrate / 1000.0);
        if (_bandwidth) fprintf(stderr, "Link budget %d Mbps, %d-byte video packet budget.\n", _bandwidth, _config.packetSize);
        if (_input) fprintf(stderr, "Click the video to take control. Command-I releases input. "
                                    "Command-G toggles relative mouse mode.\n");
    } else if (event == bloodmoon_PlaybackEvent_Rate) {
        [self updateTitle];
        [self updateStatistics];
    } else if (event == bloodmoon_PlaybackEvent_Timeout) {
        _failureMessage = @"No playable video for 12 seconds. Check the network or lower the bitrate.";
        _retryable = YES;
        fprintf(stderr, "No playable video for 12 seconds.\n");
        [self finish:1];
    } else if (event == bloodmoon_PlaybackEvent_Done) {
        [self finish:0];
    }
    if (_recovers && !_stopping) [self checkAddress:now];
}

// Does nothing while pictures arrive.
- (void)checkAddress:(double)now {
    double quiet = now - _playback.progress;
    double left = bm_host_moved(_playback.first && bm_look_elsewhere(now - _playback.first, quiet)) ?
        bm_leave_address(quiet) : 0;
    if (left <= 0) return;
    _timeoutAt = NSProcessInfo.processInfo.systemUptime + left;
    _failureMessage = @"This Mac’s network address changed. Check the network and try again.";
    _retryable = YES;
    fprintf(stderr, "This Mac's network address changed. Reconnecting.\n");
    [self finish:1];
}

- (void)finish:(int)result {
    if (_stopping) return;
    if (_connected) [self sampleNetwork:CACurrentMediaTime()];
    _stopping = YES;
    [self updateActivity:NO];
    double first = self.playbackStart;
    _playedSeconds = first ? CACurrentMediaTime() - first : 0;
    [_input releaseControl];
    _result = result;
    [_timer invalidate];
    bm_host_moved(false);
    [_displayLink invalidate];
    bm_video_cancel_wait();
    _displayLink = nil;
    _window.title = @"Bloodmoon — Disconnecting…";
    if (!_connected) LiInterruptConnection();
    dispatch_async(_worker, ^{
        // LiStartConnection unwinds its own resources on failure.
        if (self->_didStart) LiStopConnection();
        dispatch_async(dispatch_get_main_queue(), ^{
            bm_video_attach(nil, nil);
            [self.window orderOut:nil];
            currentPlayer = nil;
            [NSEvent removeMonitor:self.monitor];
            self.monitor = nil;
            NSApp.mainMenu = self.libraryMenu;
            bm_host_cleanup();
            BMNetwork final = bm_network_snapshot();
            fprintf(stderr, "Moonlight delivered %llu frames (%llu skipped sequence numbers). "
                            "Decoded %llu, submitted %llu to the renderer (%.1f fps). "
                            "Skipped %llu after decode. Mean display wait %.2f ms.\n",
                    final.delivery.frames, final.delivery.gaps, bm_video_decoded(), bm_video_frames(), bm_video_average_fps(),
                    bm_video_decoded() - bm_video_frames(), bm_video_average_wait_ms());
            if (self.showStatistics && bm_video_frames()) {
                fprintf(stderr, "Mean decode %.2f ms. Renderer drops %llu. ", bm_video_decode_ms(), bm_video_dropped());
                if (self->_lastRTT) fprintf(stderr, "Last network RTT %u ms.\n", self->_lastRTT);
                else fprintf(stderr, "Network RTT unavailable.\n");
                BMPacingStats timing = bm_video_pacing();
                fprintf(stderr, "Burst frames %llu. Replaced %llu, rejected %llu, no surface %llu. "
                                "Renderer busy %llu times. Max display wait %.2f ms.\n",
                        timing.paired, bm_video_dropped() - timing.rejected - timing.surfaceDrops - timing.catchUpDrops,
                        timing.rejected, timing.surfaceDrops, timing.busy, timing.maxWaitMs);
                fprintf(stderr, "Delivery pauses %llu. Decode queue overflows %llu. Skipped %llu while catching up.\n",
                        final.delivery.pauses, final.overflows, timing.catchUpDrops);
                bloodmoon_Traffic t = self->_traffic;
                double duration = t.last - t.first;
                if (duration > 0) {
                    fprintf(stderr, "Received media %.2f Mbps average, %.2f Mbps peak interval. "
                                    "Incoming %.1f fps. Frame jitter %.2f ms. ",
                            t.bytes * 0.000008 / duration, t.peak, (t.frames - self->_initialFrames) / duration, final.delivery.jitter_ms);
                    if (final.delivery.samples) fprintf(stderr, "Host processing %.2f ms average.\n", final.delivery.host_ms);
                    else fprintf(stderr, "Host processing unavailable.\n");
                    fprintf(stderr, "Video packet gaps %llu (%llu between blocks). FEC shortfalls %llu.\n",
                            final.loss.missing, final.loss.unseen, final.loss.short_blocks);
                }
            }
            fprintf(stderr, "Disconnected. No quit request was sent to the host.\n");
            self.completion(self.result);
            self.completion = nil;
        });
    });
}

- (void)start:(SERVER_INFORMATION *)server config:(STREAM_CONFIGURATION *)config {
    _worker = dispatch_queue_create("bloodmoon.session", DISPATCH_QUEUE_SERIAL);
    dispatch_async(_worker, ^{
        int status = start_session(server, config, self.mute, !self.viewOnly && !self->_recovering);
        self->_didStart = status == 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.stopping) return;
            if (status) {
                self.retryable = YES;
                if (!self.failureMessage) self.failureMessage = @"Couldn’t start the stream. Check Sunshine and the network.";
                fprintf(stderr, "Could not start Moonlight (%d).\n", status);
                [self finish:1];
                return;
            }
            self.connected = YES;
            double now = CACurrentMediaTime();
            [self sampleNetwork:now];
            self->_initialFrames = self->_traffic.frames;
            self.playback = (bloodmoon_PlaybackClock){.progress = now, .report = now};
            self.timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(tick:)
                                                   userInfo:nil repeats:YES];
            [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
        });
    });
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    _closedByUser = YES;
    _retryable = NO;
    [self finish:0];
    [self closedInApp];
}

// Teardown can wait seconds for a host that vanished. Hand over the screen now.
// Full screen waits for completion so that its Space never changes twice, and
// an inactive app stays in the background.
- (void)closedInApp {
    if (!_closing || !NSApp.active || (_window.styleMask & NSWindowStyleMaskFullScreen)) return;
    void (^closing)(void) = _closing;
    _closing = nil;
    [_window orderOut:nil];
    closing();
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
    _upscale = profile.upscale != 0;
    _sharpen = profile.sharpen != 0;
    if (_upscale || _sharpen) {
        _scaler = [[BMUpscaler alloc] initWithWidth:_config.width height:_config.height
                                           upscale:_upscale sharpen:_sharpen];
        if (!_scaler) return @"Video processing is unavailable on this Mac. Turn off MetalFX and sharpening to play.";
    }
    _bandwidth = profile.bandwidth;
    _config.packetSize = _bandwidth ? 1024 : 1392;
    _config.streamingRemotely = _bandwidth ? STREAM_CFG_REMOTE : STREAM_CFG_AUTO;
    _config.supportedVideoFormats = formats;
    _config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    _config.colorSpace = COLORSPACE_REC_709;
    _config.colorRange = COLOR_RANGE_LIMITED;
    _config.encryptionFlags = ENCFLG_ALL;
    return nil;
}

- (BOOL)prepare:(BMHost *)request endpoint:(BMEndpoint *)endpoint selection:(NSString *)selection
          appID:(int)appID resumeOnly:(BOOL)resumeOnly {
    _recovering = request.recovering;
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
        [actions addItemWithTitle:@"Raw Mouse Motion" action:@selector(toggleRawMotion:) keyEquivalent:@"G"].target = self;
        [actions addItem:NSMenuItem.separatorItem];
    }
    [actions addItemWithTitle:@"Stream Statistics" action:@selector(toggleStatistics:) keyEquivalent:@"s"].target = self;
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
              int mute, int view_only, int statistics, const BMVideoProfile *profile) {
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
        player.showStatistics = statistics != 0;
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
