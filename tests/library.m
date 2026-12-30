// Drive the real AppKit controls against tests/host.py's temporary loopback
// server. All successful API responses stop before opening a player window.
#import "library.h"
#import "discovery.h"
#import "state.h"
#import "statistics.h"
#import "stream.h"
#import "upscale.h"
#import "video.h"
#import <AVFoundation/AVSampleBufferDisplayLayer.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <assert.h>
#include <fcntl.h>
#include <objc/runtime.h>
#include <sys/stat.h>
#include <unistd.h>

// Capture AppKit's termination reply and control when player teardown completes.
@interface TestApplication : NSApplication
@property NSUInteger replies, terminations;
@property BOOL background;
@end
@implementation TestApplication
- (BOOL)isActive { return !self.background; }
- (void)terminate:(id)sender { (void)sender; self.terminations++; }
- (void)replyToApplicationShouldTerminate:(BOOL)ready {
    assert(ready && NSThread.isMainThread);
    self.replies++;
}
@end

@interface TestPlayer : BMPlayer
@property BOOL disconnected;
@end
@implementation TestPlayer
- (void)disconnect { self.disconnected = YES; }
@end

@interface MovedPlayer : TestPlayer
@property double timeoutAt;
@end
@implementation MovedPlayer
@synthesize timeoutAt;
- (BOOL)stopping { return YES; }
- (BOOL)retryable { return YES; }
- (double)playedSeconds { return 21; }
@end

// It showed a picture, then ended for good.
@interface EndedPlayer : TestPlayer
@end
@implementation EndedPlayer
- (BOOL)stopping { return YES; }
- (BOOL)retryable { return NO; }
- (double)playedSeconds { return 1; }
- (NSString *)failureMessage { return @"Sunshine ended the stream."; }
@end

@interface ThrottledPlayer : TestPlayer
@property BOOL simulatedClose;
@end
@implementation ThrottledPlayer
- (BOOL)stopping { return YES; }
- (BOOL)retryable { return YES; }
- (double)playedSeconds { return 21; }
- (int)resumeKbps { return self.reductions ? 3938 : 5250; }
- (BOOL)closedByUser { return self.simulatedClose; }
@end

// Stand in for a Bonjour search. Each sidebar reload reads the services once.
@interface TestDiscovery : BMDiscovery
@property BOOL browsing;
@property (nonatomic) NSArray<BMEndpoint *> *endpoints;
@property NSString *errorMessage;
@property NSUInteger reads;
@end
@implementation TestDiscovery
@synthesize browsing, endpoints = _found, errorMessage;
- (NSArray<BMEndpoint *> *)endpoints { self.reads++; return _found; }
- (void)stop {
    self.browsing = NO;
    self.endpoints = @[];
    self.errorMessage = nil;
}
@end

@interface BMLibrary (TestQuit)
- (void)sessionClosing;
- (void)sessionEnded:(int)result;
- (void)displayApps:(NSArray<BMApp *> *)apps running:(int)running;
@end

// Report full screen or being uncovered without taking over a real display.
@interface TestWindow : NSWindow
@property BOOL fullScreen, uncovered;
@end
@implementation TestWindow
- (NSWindowOcclusionState)occlusionState {
    return self.uncovered ? NSWindowOcclusionStateVisible : super.occlusionState;
}
- (NSWindowStyleMask)styleMask {
    return super.styleMask | (self.fullScreen ? NSWindowStyleMaskFullScreen : 0);
}
@end

// A synthesized key event finds its window only while a display is attached.
@interface EscapeKey : NSEvent
@property NSWindow *target;
@end
@implementation EscapeKey
- (NSEventType)type { return NSEventTypeKeyDown; }
- (unsigned short)keyCode { return 53; }
- (BOOL)isARepeat { return NO; }
- (NSWindow *)window { return self.target; }
@end

@interface BMPlayer (TestClosing)
- (NSEvent *)routeEvent:(NSEvent *)event;
- (void)finish:(int)result;
@end

static NSUInteger shown;

static void replace(Class class, SEL selector, id block) {
    Method method = class_getInstanceMethod(class, selector);
    assert(method);
    method_setImplementation(method, imp_implementationWithBlock(block));
}

// Keep the real player and library, but stop short of the network and screen.
// The suspended session queue stands in for a host that never acknowledges.
static void holdTeardown(void) {
    // Count requests to take focus without putting a window on the real desktop.
    replace(NSWindow.class, @selector(makeKeyAndOrderFront:), ^(NSWindow *window, id sender) {
        (void)window; (void)sender;
        shown++;
    });
    replace(BMPlayer.class, @selector(configureVideo:screen:), ^NSString *(BMPlayer *player, BMVideoProfile video, NSScreen *screen) {
        (void)player; (void)video; (void)screen;
        return nil;
    });
    replace(BMPlayer.class, @selector(prepare:endpoint:selection:appID:resumeOnly:),
            ^BOOL(BMPlayer *player, BMHost *request, BMEndpoint *host, NSString *name, int app, BOOL resume) {
        (void)player; (void)request; (void)host; (void)name; (void)app; (void)resume;
        return YES;
    });
    replace(BMPlayer.class, NSSelectorFromString(@"openWindow"), ^(BMPlayer *player) {
        TestWindow *window = [[TestWindow alloc] initWithContentRect:NSMakeRect(-4000, -4000, 480, 270)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.delegate = player;
        [player setValue:window forKey:@"window"];
        [window orderBack:nil];
    });
    replace(BMPlayer.class, NSSelectorFromString(@"start:config:"), ^(BMPlayer *player, void *server, void *config) {
        (void)server; (void)config;
        dispatch_queue_t worker = dispatch_queue_create("test.session", DISPATCH_QUEUE_SERIAL);
        dispatch_suspend(worker);
        [player setValue:worker forKey:@"worker"];
    });
}

static NSView *root;

static id find(NSView *view, NSString *key) {
    if ([view.identifier isEqual:key]) return view;
    if ([view isKindOfClass:NSButton.class] && [((NSButton *)view).title isEqual:key]) return view;
    if ([view isKindOfClass:NSTextField.class] && [((NSTextField *)view).stringValue isEqual:key]) return view;
    for (NSView *child in view.subviews) {
        NSView *result = find(child, key);
        if (result) return result;
    }
    return nil;
}

static id waitFor(NSString *key) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!find(root, key) && end.timeIntervalSinceNow > 0) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        [root layoutSubtreeIfNeeded];
    }
    if (!find(root, key)) fprintf(stderr, "Missing UI element %s\n", key.UTF8String);
    assert(find(root, key));
    return find(root, key);
}

static void click(NSString *title) {
    NSButton *button = waitFor(title);
    assert(button.enabled);
    [button performClick:nil];
}

static void drain(void) {
    __block BOOL drained = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ drained = YES; });
    while (!drained) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, true);
}

// The sidebar needs only a private file to list a computer. No request reads it.
static void saveHost(NSString *address, mode_t mode) {
    const char *path = [BMEndpoint parse:address].recordPath.fileSystemRepresentation;
    int file = open(path, O_CREAT | O_WRONLY, 0600);
    assert(file >= 0 && !close(file) && !chmod(path, mode));
}

static void removeHost(NSString *address) {
    assert(!unlink([BMEndpoint parse:address].recordPath.fileSystemRepresentation));
}

static NSArray<NSString *> *sidebarText(NSStackView *hosts) {
    NSMutableArray *text = [NSMutableArray array];
    for (NSView *view in hosts.arrangedSubviews) {
        BOOL row = [view isKindOfClass:NSButton.class];
        NSString *title = row ? [(NSButton *)view title] : [(NSTextField *)view stringValue];
        [text addObject:row && view.menu ? [title stringByAppendingString:@" (paired)"] : title];
        if (row) assert([view.toolTip isEqual:title]);
    }
    return text;
}

@interface BMPlayer (Test)
@property bloodmoon_PlaybackClock playback;
@property dispatch_queue_t worker;
@property id monitor;
@property NSMenu *libraryMenu;
@property (copy) void (^completion)(int result);
- (void)tick:(NSTimer *)timer;
- (void)start:(SERVER_INFORMATION *)server config:(STREAM_CONFIGURATION *)config;
@end

@interface CountingScaler : BMUpscaler
@property int outputs;
@end
@implementation CountingScaler
- (CVPixelBufferRef)copyOutput:(CVPixelBufferRef)source busy:(BOOL *)busy {
    *busy = NO;
    self.outputs++;
    return (CVPixelBufferRef)CFRetain(source);
}
@end

// AppKit can report the old window's occlusion after another stream starts.
// These players have no window, which reads as not visible.
static void testStoppedPlayer(void) {
    CVPixelBufferRef image = NULL;
    assert(!CVPixelBufferCreate(NULL, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &image));
    NSNotification *note = [NSNotification notificationWithName:NSWindowDidChangeOcclusionStateNotification object:nil];
    BMPlayer *player = [BMPlayer new];
    player.playback = (bloodmoon_PlaybackClock){.first = 1};
    player.worker = dispatch_queue_create("test.session", DISPATCH_QUEUE_SERIAL);
    player.monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                         handler:^NSEvent *(NSEvent *event) { return event; }];
    player.libraryMenu = NSApp.mainMenu;
    __block BOOL finished = NO;
    player.completion = ^(int result) { assert(!result); finished = YES; };
    CountingScaler *scaler = [CountingScaler new];
    bm_video_attach(nil, scaler);
    [player windowDidChangeOcclusionState:note];
    assert(!bm_video_queue_image(image, false) && !scaler.outputs); // Hidden while it plays.
    [player disconnect];
    [player windowDidChangeOcclusionState:note];
    for (int i = 0; i < 200 && !finished; i++)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(finished);
    scaler = [CountingScaler new];
    bm_video_attach(nil, scaler);
    [player windowDidChangeOcclusionState:note];
    assert(!bm_video_queue_image(image, false) && scaler.outputs == 1);
    // Nor can it reveal a hidden stream.
    player.playback = (bloodmoon_PlaybackClock){0};
    bm_video_set_hidden(true);
    [player windowDidChangeOcclusionState:note];
    assert(!bm_video_queue_image(image, false) && scaler.outputs == 1);
    bm_video_reset();
    bm_video_attach(nil, nil);
    CFRelease(image);
}

// Ask macOS what this process holds instead of trusting the player.
static int displayAssertions(void) {
    CFDictionaryRef copy = NULL;
    assert(!IOPMCopyAssertionsByProcess(&copy));
    NSDictionary<NSNumber *, NSArray<NSDictionary *> *> *all = CFBridgingRelease(copy);
    int held = 0;
    for (NSDictionary *assertion in all[@(getpid())])
        held += [assertion[(__bridge id)kIOPMAssertionTypeKey] isEqual:(__bridge id)kIOPMAssertPreventUserIdleDisplaySleep];
    return held;
}

static void uncover(BMPlayer *player, BOOL uncovered) {
    TestWindow *window = [player valueForKey:@"window"];
    window.uncovered = uncovered;
    [player windowDidChangeOcclusionState:
        [NSNotification notificationWithName:NSWindowDidChangeOcclusionStateNotification object:window]];
}

static int ended;

static BMPlayer *awakePlayer(void) {
    BMPlayer *player = [BMPlayer new];
    TestWindow *window = [[TestWindow alloc] initWithContentRect:NSMakeRect(-4000, -4000, 480, 270)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.delegate = player;
    AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
    bm_video_attach(layer, nil);
    [player setValue:window forKey:@"window"];
    [player setValue:layer forKey:@"layer"];
    player.viewOnly = YES;
    player.worker = dispatch_queue_create("test.session", DISPATCH_QUEUE_SERIAL);
    player.monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                         handler:^NSEvent *(NSEvent *event) { return event; }];
    player.libraryMenu = NSApp.mainMenu;
    ended = -1;
    player.completion = ^(int result) { ended = result; };
    return player;
}

static void waitForEnd(int result) {
    for (int i = 0; i < 200 && ended < 0; i++)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(ended == result);
}

// Let the layer receive the first picture before the timer notices it.
static void prepareFirstFrame(BMPlayer *player) {
    double now = CACurrentMediaTime();
    player.playback = (bloodmoon_PlaybackClock){.progress = now, .report = now};
    CVPixelBufferRef image = NULL;
    NSDictionary *options = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    assert(!CVPixelBufferCreate(NULL, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                (__bridge CFDictionaryRef)options, &image));
    assert(!bm_video_queue_image(image, false));
    CFRelease(image);
    bm_video_present(0);
    AVSampleBufferDisplayLayer *layer = [player valueForKey:@"layer"];
    for (int i = 0; i < 200 && !layer.readyForDisplay; i++)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(!player.playback.first && !displayAssertions());
    assert(bm_video_frames() && layer.readyForDisplay);
}

static void showFirstFrame(BMPlayer *player) {
    prepareFirstFrame(player);
    [player tick:nil];
    assert(player.playback.first);
}

// macOS may turn off the display unless someone can be watching a stream.
static void testDisplayAwake(void) {
    assert(!displayAssertions());
    // A terminal error can arrive after the first displayable picture
    // but before the next refresh, click or 100 ms timer tick.
    BMPlayer *brief = awakePlayer();
    [brief setValue:@YES forKey:@"connected"];
    prepareFirstFrame(brief);
    [brief finish:1];
    waitForEnd(1);
    assert(brief.playedSeconds > 0 && !displayAssertions());

    BMPlayer *empty = awakePlayer();
    [empty setValue:@YES forKey:@"connected"];
    [empty finish:1];
    waitForEnd(1);
    assert(!empty.playedSeconds && !displayAssertions());

    BMPlayer *first = awakePlayer();
    uncover(first, YES);
    assert(!displayAssertions()); // Still connecting.
    showFirstFrame(first); // No occlusion change follows.
    assert(displayAssertions() == 1);
    [first tick:nil];
    uncover(first, YES);
    assert(displayAssertions() == 1);
    uncover(first, NO); // Covered and minimized look the same here.
    [first tick:nil];
    assert(!displayAssertions());
    uncover(first, YES);
    assert(displayAssertions() == 1);
    [first finish:1]; // As after a lost connection. Teardown still has to run.
    assert(!displayAssertions());
    uncover(first, YES);
    assert(!displayAssertions());
    waitForEnd(1);

    BMPlayer *second = awakePlayer();
    uncover(second, NO);
    showFirstFrame(second);
    assert(!displayAssertions());
    uncover(second, YES);
    assert(displayAssertions() == 1);
    uncover(first, NO);
    [[first valueForKey:@"window"] close];
    assert(displayAssertions() == 1);
    uncover(second, NO);
    uncover(first, YES);
    assert(!displayAssertions());
    uncover(second, YES);
    assert(displayAssertions() == 1);
    assert([second applicationShouldTerminate:NSApp] == NSTerminateCancel);
    assert(!displayAssertions());
    waitForEnd(0);

    // Moonlight rejects an empty server description before any request.
    BMPlayer *failed = awakePlayer();
    uncover(failed, YES);
    SERVER_INFORMATION server;
    STREAM_CONFIGURATION config;
    LiInitializeServerInformation(&server);
    LiInitializeStreamConfiguration(&config);
    [failed start:&server config:&config];
    waitForEnd(1);
    uncover(failed, YES);
    assert(failed.retryable && !displayAssertions());
}

extern struct sockaddr_storage LocalAddr, RemoteAddr;
extern socklen_t AddrLen;
extern uint16_t RtspPortNumber;

// A stream that has played for `played` seconds and shown nothing new for the
// last `quiet` seconds. Give a check of the host time to finish.
static BOOL leaves(BMPlayer *player, double played, double quiet) {
    for (int i = 0; i < 10 && !player.stopping; i++) {
        double now = CACurrentMediaTime();
        bloodmoon_PlaybackClock clock = player.playback;
        clock.first = played ? now - played : 0;
        clock.report = now;
        clock.progress = now - quiet;
        player.playback = clock;
        [player tick:nil];
        usleep(5000);
    }
    return player.stopping;
}

static void testLostAddress(void) {
    // One port accepts connections and the other refuses them.
    int sockets[2];
    uint16_t ports[2];
    for (int i = 0; i < 2; i++) {
        struct sockaddr_in host = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        AddrLen = sizeof(host);
        sockets[i] = socket(AF_INET, SOCK_STREAM, 0);
        assert(!bind(sockets[i], (struct sockaddr *)&host, AddrLen) &&
               !getsockname(sockets[i], (struct sockaddr *)&host, &AddrLen));
        memcpy(&RemoteAddr, &host, AddrLen);
        ports[i] = ntohs(host.sin_port);
    }
    assert(!listen(sockets[0], 4));
    RtspPortNumber = ports[0];
    struct sockaddr_in *local = (struct sockaddr_in *)&LocalAddr;
    *local = (struct sockaddr_in){.sin_family = AF_INET, .sin_addr.s_addr = htonl(0xc0000201)}; // 192.0.2.1

    BMPlayer *player = awakePlayer();
    player.recovers = YES;
    uncover(player, YES);
    assert(!leaves(player, 0, 5)); // No first frame yet.
    showFirstFrame(player);
    RtspPortNumber = ports[1];
    assert(!leaves(player, 60, 5)); // The address is gone, but nothing else reaches the host.
    RtspPortNumber = ports[0];
    local->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(!leaves(player, 60, 9)); // Silent, with its address in place.
    local->sin_addr.s_addr = htonl(0xc0000201);
    assert(!leaves(player, 60, 2.8) && !leaves(player, 10, 5)); // Too soon, or a new stream.
    player.recovers = NO; // From the terminal nothing would reconnect it.
    assert(!leaves(player, 60, 9));
    player.recovers = YES;
    assert(!player.timeoutAt && leaves(player, 60, 4));
    double left = player.timeoutAt - NSProcessInfo.processInfo.systemUptime;
    assert(player.retryable && left > 7.5 && left <= 8);
    waitForEnd(1);
    memset(&LocalAddr, 0, sizeof(LocalAddr));
    close(sockets[0]);
    close(sockets[1]);
}

static void testSidebar(BMLibrary *library) {
    NSString *none = @"Paired computers appear here.", *searching = @"Searching the local network…";
    NSStackView *hosts = [library valueForKey:@"hosts"];
    TestDiscovery *search = [TestDiscovery new];
    search.changed = [[library valueForKey:@"discovery"] changed];
    [library setValue:search forKey:@"discovery"];
    void (^expect)(NSArray *) = ^(NSArray *text) {
        search.changed();
        drain();
        if (![sidebarText(hosts) isEqual:text]) NSLog(@"Unexpected sidebar %@", sidebarText(hosts));
        assert([sidebarText(hosts) isEqual:text]);
    };
    expect(@[@"My computers", none]);
    saveHost(@"studio.local", 0600);
    saveHost(@"den.local", 0600);
    NSArray *both = @[@"My computers", @"den.local (paired)", @"studio.local (paired)"];
    expect(both);

    // A new screen keeps the rows and updates what depends on it.
    NSButton *den = find(hosts, @"den.local"), *studio = find(hosts, @"studio.local");
    assert([library.window makeFirstResponder:den]);
    expect(both);
    assert(library.window.firstResponder == den);
    [library setValue:[BMEndpoint parse:@"den.local"] forKey:@"selected"];
    [library setValue:[BMHost new] forKey:@"request"];
    expect(both);
    assert(!den.enabled && !studio.enabled);
    assert([den.contentTintColor isEqual:NSColor.systemOrangeColor] && !studio.contentTintColor);
    [library setValue:[BMEndpoint parse:@"studio.local"] forKey:@"selected"];
    [library setValue:nil forKey:@"request"];
    expect(both);
    assert(den.enabled && studio.enabled);
    assert([studio.contentTintColor isEqual:NSColor.systemOrangeColor] && !den.contentTintColor);
    click(@"Add Computer");
    assert(find(hosts, @"den.local") == den && find(hosts, @"studio.local") == studio);
    assert(!den.contentTintColor && !studio.contentTintColor);
    NSMenuItem *forget = [den.menu itemAtIndex:0];
    assert([[forget.representedObject address] isEqual:@"den.local"] && forget.target == library);

    // Only a different kind of screen needs another background.
    NSView *sky = library.window.contentView;
    [sky.layer displayIfNeeded];
    assert(sky.layer && !sky.layer.needsDisplay);
    click(@"Add Computer");
    assert(!sky.layer.needsDisplay);
    [library setValue:[BMEndpoint parse:@"studio.local"] forKey:@"selected"];
    [library displayApps:@[] running:0];
    assert(sky.layer.needsDisplay);
    [sky.layer displayIfNeeded];
    click(@"Add Computer");
    assert(sky.layer.needsDisplay);

    // Records can change between reloads, including while a computer is nearby.
    search.browsing = YES;
    search.endpoints = @[[BMEndpoint parse:@"attic.local"], [BMEndpoint parse:@"den.local"]];
    NSArray *near = [both arrayByAddingObjectsFromArray:@[@"Nearby", @"attic.local"]];
    expect(near);
    saveHost(@"attic.local", 0600);
    expect(@[@"My computers", @"attic.local (paired)", both[1], both[2], @"Nearby", searching]);
    removeHost(@"attic.local");
    expect(near);
    saveHost(@"den.local", 0644);
    expect(@[@"My computers", both[2], @"Nearby", @"attic.local", @"den.local"]);
    saveHost(@"den.local", 0600);
    expect(near);
    removeHost(@"den.local");
    removeHost(@"studio.local");
    expect(@[@"My computers", none, @"Nearby", @"attic.local", @"den.local"]);

    // Every service in a burst calls back. The sidebar reloads once, with the last state.
    NSMutableArray *found = [NSMutableArray array], *names = [NSMutableArray array];
    search.reads = 0;
    for (int i = 10; i < 74; ++i) {
        [names addObject:[NSString stringWithFormat:@"host-%d.local", i]];
        [found addObject:[BMEndpoint parse:names.lastObject]];
        search.endpoints = found.copy;
        search.changed();
    }
    drain();
    assert(search.reads == 1);
    expect([@[@"My computers", none, @"Nearby"] arrayByAddingObjectsFromArray:names]);
    while (found.count) {
        [found removeLastObject];
        search.endpoints = found.copy;
        search.changed();
    }
    expect(@[@"My computers", none, @"Nearby", searching]);

    // A stopped, failed or restarted search replaces the queued result.
    search.endpoints = @[[BMEndpoint parse:@"attic.local"]];
    search.changed();
    click(@"Stop Searching");
    assert(find(root, @"Find Nearby") && hosts.arrangedSubviews.count == 2);
    expect(@[@"My computers", none]);
    search.changed();
    search.errorMessage = @"Bonjour unavailable.";
    expect(@[@"My computers", none, @"Nearby", search.errorMessage]);
    search.changed();
    [search stop];
    search.browsing = YES;
    expect(@[@"My computers", none, @"Nearby", searching]);

    // A change behind a stream waits for the library to come back.
    [library setValue:[BMEndpoint parse:@"studio.local"] forKey:@"selected"];
    BMPlayer *player = [BMPlayer new];
    [player setValue:@"The stream ended." forKey:@"failureMessage"];
    search.endpoints = @[[BMEndpoint parse:@"attic.local"]];
    search.changed();
    [library setValue:player forKey:@"player"];
    search.reads = 0;
    drain();
    search.changed();
    drain();
    assert(!search.reads);
    [library sessionEnded:1];
    assert(find(root, player.failureMessage) && ![library valueForKey:@"player"]);
    assert([sidebarText(hosts) isEqual:(@[@"My computers", none, @"Nearby", @"attic.local"])]);
    // While Moonlight is still disconnecting, the library is already visible.
    [library setValue:player forKey:@"player"];
    [library sessionClosing];
    search.endpoints = @[[BMEndpoint parse:@"den.local"]];
    expect(@[@"My computers", none, @"Nearby", @"den.local"]);
    [library sessionEnded:1];
    [library setValue:nil forKey:@"selected"];
    search.endpoints = @[];
    expect(@[@"My computers", none, @"Nearby", searching]);

    // A queued reload must not outlive or retain its library.
    __weak BMLibrary *released;
    @autoreleasepool {
        BMLibrary *other = [BMLibrary new];
        released = other;
        [(BMDiscovery *)[other valueForKey:@"discovery"] changed]();
    }
    assert(!released);
    drain();
}

static NSArray<BMApp *> *makeApps(int count, int first, NSString *prefix) {
    NSMutableArray *apps = [NSMutableArray array];
    for (int i = 0; i < count; ++i) {
        // Mix in a desktop, two apps with one name, and a name wider than the row.
        NSString *name = [NSString stringWithFormat:@"%@ %d", prefix, i];
        if (i % 7 == 1) name = @"desktop";
        if (i % 7 == 2 || i % 7 == 3) name = @"Twin";
        if (i % 7 == 4) name = [name stringByPaddingToLength:400 withString:@" and a long name" startingAtIndex:0];
        BMApp *app = [BMApp new];
        [app setValue:name forKey:@"name"];
        [app setValue:@(first + i) forKey:@"identifier"];
        [apps addObject:app];
    }
    return apps;
}

// Check every visible row, then press its button. Return the cards on screen.
static NSArray<NSView *> *checkRows(BMLibrary *library, NSArray<BMApp *> *apps, int running, NSMutableArray *started) {
    [root layoutSubtreeIfNeeded];
    NSTableView *table = find(root, @"apps");
    assert(table.numberOfRows == (NSInteger)apps.count);
    NSMutableArray *cards = [NSMutableArray array];
    NSRange rows = [table rowsInRect:table.visibleRect];
    assert(rows.length);
    for (NSUInteger row = rows.location; row < NSMaxRange(rows); ++row) {
        BMApp *app = apps[row];
        BOOL resume = running && app.identifier == running;
        NSString *verb = resume ? @"Resume" : @"Play";
        NSView *card = [table viewAtColumn:0 row:row makeIfNecessary:YES];
        [cards addObject:card];
        NSTextField *title = find(card, app.name);
        NSButton *play = find(card, verb);
        assert(title && [title.toolTip isEqual:app.name]);
        assert(play && play.enabled == (resume || !running) && !play.state && (play.bezelColor != nil) == resume);
        NSString *spoken = [NSString stringWithFormat:@"%@ %@", verb, app.name];
        assert([play.accessibilityLabel isEqual:spoken]);
        NSImageView *icon = nil;
        for (NSView *view in title.superview.subviews)
            if ([view isKindOfClass:NSImageView.class]) icon = (NSImageView *)view;
        assert([icon.contentTintColor isEqual:resume ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor]);
        NSString *symbol = [app.name isEqual:@"desktop"] ? @"display" : @"gamecontroller";
        NSString *described = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil].accessibilityDescription;
        assert(described && [icon.image.accessibilityDescription isEqual:described]);

        [started removeAllObjects];
        [play performClick:nil];
        if (play.enabled) assert([started isEqual:(@[@(app.identifier), @(resume)])]);
        else assert(!started.count);
        [library setValue:[BMHost new] forKey:@"request"]; // Busy: the same press does nothing.
        [started removeAllObjects];
        [play performClick:nil];
        assert(!started.count);
        [library setValue:nil forKey:@"request"];
    }
    return cards;
}

static void scrollTo(CGFloat y) {
    NSTableView *table = find(root, @"apps");
    NSClipView *clip = (NSClipView *)table.superview;
    [clip scrollToPoint:NSMakePoint(0, MAX(0, MIN(y, NSHeight(table.frame) - NSHeight(clip.bounds))))];
    [table.enclosingScrollView reflectScrolledClipView:clip];
    [root layoutSubtreeIfNeeded];
}

static void testRows(BMLibrary *library) {
    NSMutableArray *started = [NSMutableArray array];
    replace(BMLibrary.class, NSSelectorFromString(@"connectSession:recovering:"), ^(BMLibrary *target, BOOL resume, BOOL recovering) {
        assert(!recovering);
        BMApp *app = [target valueForKey:@"sessionApp"];
        [started addObjectsFromArray:@[@(app.identifier), @(resume)]];
        [target setValue:nil forKey:@"sessionApp"];
    });
    [library setValue:[BMEndpoint parse:@"studio.local"] forKey:@"selected"];
    for (NSNumber *count in @[@5, @50, @500, @5000]) {
        NSArray *apps = makeApps(count.intValue, 1000, @"App"), *other = makeApps(count.intValue / 2 + 1, 9000, @"Other");
        // Nothing running, the first app, and an app this host does not list.
        for (NSNumber *running in @[@0, @1000, @7, @0]) {
            [library displayApps:apps running:running.intValue];
            NSMutableSet *cards = [NSMutableSet set]; // Retained, so an address cannot repeat.
            NSUInteger visible = checkRows(library, apps, running.intValue, started).count;
            for (NSNumber *y in @[@40, @300, @700, @1100, @1500, @1900, @(CGFLOAT_MAX), @(count.intValue * 35), @300, @0]) {
                scrollTo(y.doubleValue);
                [cards addObjectsFromArray:checkRows(library, apps, running.intValue, started)];
            }
            // Building new cards while scrolling drops frames.
            if (cards.count > 3 * visible + 3) NSLog(@"%@ apps used %lu cards for %lu rows", count, cards.count, visible);
            assert(cards.count <= 3 * visible + 3);
        }
        [library displayApps:other running:9000];
        checkRows(library, other, 9000, started);
        scrollTo(CGFLOAT_MAX);
        checkRows(library, other, 9000, started);
    }
    // The running app moves to the top. Its old neighbors must not keep its button.
    NSArray<BMApp *> *apps = makeApps(50, 1000, @"App");
    [library displayApps:apps running:1030];
    NSMutableArray *ordered = apps.mutableCopy;
    [ordered removeObjectAtIndex:30];
    [ordered insertObject:apps[30] atIndex:0];
    checkRows(library, ordered, 1030, started);
    scrollTo(1500);
    checkRows(library, ordered, 1030, started);
    scrollTo(0);
    checkRows(library, ordered, 1030, started);

    // One press leaves a button's state on. The next app to use the card starts with it off.
    [library displayApps:apps running:0];
    [root layoutSubtreeIfNeeded];
    [(NSButton *)find([(NSTableView *)find(root, @"apps") viewAtColumn:0 row:0 makeIfNecessary:YES], @"Play") performClick:nil];
    for (NSNumber *y in @[@700, @1400, @2100, @0]) {
        scrollTo(y.doubleValue);
        checkRows(library, apps, 0, started);
    }
}

static void settle(void) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

static BMPlayer *startStream(BMLibrary *library) {
    NSTableView *apps = waitFor(@"apps");
    [(NSButton *)find([apps viewAtColumn:0 row:0 makeIfNecessary:YES], @"Resume") performClick:nil];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:4];
    while (![library valueForKey:@"player"] && end.timeIntervalSinceNow > 0) settle();
    BMPlayer *player = [library valueForKey:@"player"];
    assert(player && player.recovers && [[player valueForKey:@"window"] isVisible]);
    return player;
}

static void escape(BMPlayer *player) {
    EscapeKey *event = [EscapeKey new];
    event.target = [player valueForKey:@"window"];
    assert(![player routeEvent:event]);
}

// The library is back, but nothing in it can reach the host or quit by accident.
static void assertDisconnecting(BMLibrary *library, BMPlayer *player, NSTableView *apps) {
    TestApplication *application = (TestApplication *)NSApp;
    assert(find(root, @"Disconnecting…") && [library valueForKey:@"player"] == player);
    assert(![[player valueForKey:@"window"] isVisible]);
    assert(!find(root, @"Cancel") && !find(root, @"apps"));
    for (NSString *name in @[@"Add Computer", @"quality", @"View only", @"Relative mouse", @"Forward gamepads", @"Audio on host",
                             [[library valueForKey:@"selected"] address]]) {
        NSButton *control = nil;
        for (NSView *view in [[library valueForKey:@"hosts"] arrangedSubviews]) {
            if ([view isKindOfClass:NSButton.class] && [((NSButton *)view).title isEqual:name]) control = (NSButton *)view;
        }
        if (!control) control = find(root, name);
        assert(control && !control.enabled);
    }
    NSDictionary *settings = [library valueForKey:@"settings"];
    for (NSString *action in @[@"addComputer:", @"refresh:", @"retry:", @"connect:", @"cancel:", @"forget:", @"editAddress:"])
        [NSApp sendAction:NSSelectorFromString(action) to:library from:nil];
    [NSApp sendAction:NSSelectorFromString(@"playSelected:") to:library from:apps];
    NSMenuItem *forget = [[NSMenuItem alloc] initWithTitle:@"" action:NSSelectorFromString(@"forget:") keyEquivalent:@""];
    assert(![(id)library validateMenuItem:forget]);
    NSUInteger terminations = application.terminations;
    [library.window performClose:nil];
    assert(![library windowShouldClose:library.window] && application.terminations == terminations);
    assert(![library.window standardWindowButton:NSWindowCloseButton].enabled);
    settle();
    assert(find(root, @"Disconnecting…") && ![library valueForKey:@"request"] && !library.window.attachedSheet);
    assert([settings isEqual:[library valueForKey:@"settings"]]);
}

extern _Atomic int bm_test_lookup, bm_test_connects, bm_test_waiting, bm_test_lose;
static int launches;

static double uptime(void) { return NSProcessInfo.processInfo.systemUptime; }

static void run(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static void waitUntil(NSString *key, double seconds) {
    double end = uptime() + seconds;
    while (!find(root, key) && uptime() < end) run(0.02);
    waitFor(key);
}

// Have tests/host.py change its host, and wait until it has.
static void tell(const char *request) {
    char reply[8];
    puts(request);
    assert(!fflush(stdout) && fgets(reply, sizeof(reply), stdin));
}

// Lose the host during sleep, then find it again. tests/host.py decides how it
// fails in each mode and checks its own record of what arrived.
static void testReturn(BMLibrary *library, NSString *mode, BMEndpoint *endpoint) {
    TestApplication *application = (TestApplication *)NSApp;
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    NSArray<NSString *> *words = [mode componentsSeparatedByString:@"-"];
    NSString *act = words[1], *phase = words.lastObject;
    const BOOL silent = [words containsObject:@"ignore"];
    Method method = class_getInstanceMethod(BMHost.class,
        @selector(launch:selection:appID:resumeOnly:hostAudio:config:server:));
    int (*launch)(id, SEL, id, id, int, BOOL, BOOL, void *, void *) = (void *)method_getImplementation(method);
    SEL name = method_getName(method);
    method_setImplementation(method, imp_implementationWithBlock(
        ^int(BMHost *host, id a, id b, int c, BOOL d, BOOL e, void *f, void *g) {
            launches++;
            return launch(host, name, a, b, c, d, e, f, g);
        }));

    if ([act isEqual:@"early"]) {
        // The stream left a lost address and this host refuses every /resume.
        // That may end the recovery only once the stream would have timed out.
        waitFor(@"apps");
        tell("down");
        MovedPlayer *player = [MovedPlayer new];
        player.timeoutAt = uptime() + 2.6;
        [library setValue:[[library valueForKey:@"apps"] firstObject] forKey:@"sessionApp"];
        [library setValue:@(uptime()) forKey:@"answeredAt"];
        [library setValue:player forKey:@"player"];
        [library setValue:@YES forKey:@"disconnecting"]; // Keep the library's window off the desktop.
        [library sessionEnded:1];
        while (!find(root, @"Connection failed") && uptime() < player.timeoutAt + 3) {
            assert([[library valueForKey:@"lostAt"] doubleValue] == player.timeoutAt);
            assert([[library valueForKey:@"attempt"] intValue] == 1);
            run(0.02);
        }
        waitFor(@"Sunshine request failed (XML status 503).");
        assert(uptime() > player.timeoutAt && launches == 3 && ![[library valueForKey:@"timeoutAt"] doubleValue]);
        // A stream that resumed in time and then ended is not retried until then.
        for (int ended = 0; ended < 2; ended++) {
            player = [MovedPlayer new];
            player.timeoutAt = uptime() + 5;
            [library setValue:[[library valueForKey:@"apps"] firstObject] forKey:@"sessionApp"];
            [library setValue:@(uptime()) forKey:@"answeredAt"];
            [library setValue:ended ? [EndedPlayer new] : player forKey:@"player"];
            [library setValue:@YES forKey:@"disconnecting"];
            [library sessionEnded:1];
            assert(([[library valueForKey:@"attempt"] intValue] == 1) == !ended);
        }
        waitFor(@"Sunshine ended the stream.");
        run(1.2);
        assert(launches == 3 && ![[library valueForKey:@"timeoutAt"] doubleValue]);
        return;
    }
    NSTableView *apps = waitFor(@"apps");
    NSButton *start = find([apps viewAtColumn:0 row:0 makeIfNecessary:YES], @"Resume");
    [start sendAction:start.action to:start.target];
    [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
    waitFor(@"Waiting for wake…");
    launches = bm_test_connects = 0;
    tell("down");
    // Target the named read. Either socket can connect first.
    const BOOL one = [@[@"refuse", @"drop"] containsObject:act] && [@[@"applist", @"serverinfo"] containsObject:phase];
    if (one) bm_test_lose = ([phase isEqual:@"applist"] ? 1 : 2) * ([act isEqual:@"drop"] ? -1 : 1);
    if ([phase isEqual:@"name"]) bm_test_lookup = 1;
    if ([phase isEqual:@"lookup"]) bm_test_lookup = 2;
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
    waitFor(@"Reconnecting in 1 s…");
    // Skip ahead: to the last tries of the search, or to the end of the limit.
    double skip = [act isEqual:@"late"] ? (silent ? 30 : 29.5) : [act isEqual:@"over"] ? 77.8 : 0;
    if (skip) [library setValue:@(uptime() - skip) forKey:@"lostAt"];
    // The first attempt can end between two looks at the screen in these.
    BOOL brief = one || [@[@"lose", @"over", @"lag"] containsObject:act] || ([act isEqual:@"refuse"] && [phase isEqual:@"resume"]);
    if (!brief) waitFor(@"Reconnecting…");
    NSButton *cancel = find(root, @"Cancel");
    assert(cancel.enabled);

    NSString *end = @"Sunshine request failed (XML status 503).";
    if ([@[@"cancel", @"quit", @"sleep"] containsObject:act]) {
        tell("reached");
        run(0.55); // Just after a refused try, so most of the pause is left.
        assert(find(root, @"Reconnecting…") && find(root, @"Cancel") == cancel);
        double begin = uptime();
        if ([act isEqual:@"cancel"]) {
            click(@"Cancel");
            waitFor(@"address");
        } else if ([act isEqual:@"quit"]) {
            assert([library applicationShouldTerminate:application] == NSTerminateLater);
            while (!application.replies && uptime() < begin + 4) run(0.02);
            assert(application.replies == 1);
        } else {
            [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
            waitFor(@"Waiting for wake…");
        }
        assert(uptime() - begin < 0.25);
        bm_test_lookup = 0;
        tell("answer");
        run(1.2);
        tell("quiet"); // Nothing may arrive after any of the three.
        if (![act isEqual:@"sleep"]) return;
        [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
    } else if ([act isEqual:@"stall"] || ([act isEqual:@"refuse"] && [phase isEqual:@"resume"])) {
        // Sunshine had the connection, or it wasn't a read. The schedule decides.
        waitFor(@"Reconnecting in 2 s…");
        assert(launches == 1);
        tell("answer");
    } else if ([act isEqual:@"late"] && [phase isEqual:@"last"]) {
        // The host returns with the search still on, but nearly over.
        while (uptime() - [[library valueForKey:@"lostAt"] doubleValue] < (silent ? 31.6 : 31.2)) run(0.02);
        assert(find(root, @"Reconnecting…") && find(root, @"Cancel") == cancel && launches == 1);
        tell("answer");
    } else if ([act isEqual:@"late"] || [act isEqual:@"never"]) {
        // The search is over. Each later attempt makes one try after its delay.
        waitUntil(@"Reconnecting in 2 s…", 40);
        int searched = bm_test_connects;
        assert(launches == 1 && searched <= 2 * (silent ? 7 : 63));
        if ([phase isEqual:@"wake"]) {
            [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
            [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
            waitFor(@"Reconnecting in 1 s…");
            waitFor(@"Reconnecting…");
            run(1.3);
            assert(find(root, @"Reconnecting…") && launches == 2 && bm_test_connects > searched + 2 * !silent);
            tell("answer");
        } else {
            int missed = 3;
            if ([act isEqual:@"late"]) {
                NSString *delay = [NSString stringWithFormat:@"Reconnecting in %@ s…", phase];
                waitUntil(delay, 20);
                missed = launches - 1;
                tell("answer");
            }
            waitUntil(@"Connection failed", 40);
            BOOL found = [act isEqual:@"late"];
            assert(launches == 1 + missed + found && bm_test_connects == searched + 2 * missed + 3 * found);
        }
    } else if (!one && ![act isEqual:@"never"] && ![act isEqual:@"over"] && ![act isEqual:@"slow"] && ![act isEqual:@"lose"] &&
               ![act isEqual:@"lag"]) {
        run(1.3);
        // One steady message, with the same button, however many tries fail.
        assert(find(root, @"Reconnecting…") && find(root, @"Cancel") == cancel && launches == 1);
        if ([phase isEqual:@"pairing"]) {
            // Forget the host and pair again while the library is looking for it.
            NSDictionary *identity = BMLoadPairing(endpoint, NULL, NULL);
            assert(identity && BMForgetHost(endpoint, NULL) && BMSavePairing(endpoint, identity, NULL));
            waitFor(@"This pairing changed. Refresh the app list before reconnecting.");
            tell("answer");
            return;
        }
        bm_test_lookup = 0;
        tell("answer");
        if ([phase isEqual:@"key"]) end = @"Server identity changed. Verify the host before pairing again.";
        if ([phase isEqual:@"idle"]) end = @"No app is running. Refresh the app list to launch it.";
        if ([phase isEqual:@"other"]) end = @"Another app is active. Resume it or quit it in Sunshine before switching apps.";
    }
    // The host changed apps after it sent its state, while the app list was late.
    if ([act isEqual:@"lag"]) end = @"Another app is active. Resume it or quit it in Sunshine before switching apps.";
    if ([act isEqual:@"never"] || [act isEqual:@"over"]) end = silent ?
        @"The request timed out. Check Sunshine and try again." :
        @"Couldn’t reach Sunshine. Check the address, local network access and host status.";
    waitUntil(@"Connection failed", 30);
    waitFor(end);
    if (one) assert(!bm_test_lose && launches == 1); // Lost the named read, then looked again at once.
    double waited = uptime() - [[library valueForKey:@"lostAt"] doubleValue];
    if ([act isEqual:@"never"]) assert(waited > (silent ? 64 : 45) && waited < (silent ? 67 : 48));
    // The limit is over for every attempt. No backoff follows.
    if ([act isEqual:@"over"]) assert(launches == 1 && bm_test_connects == 2 && waited < (silent ? 85 : 80));
}

// Load, play and reconnect with a name that has several addresses. Before each
// step tests/host.py can change what answers. It checks what arrived where.
extern _Atomic int bm_test_gap, bm_test_silent, bm_test_hurry;
static void testAddresses(NSString *mode) {
    if ([mode hasPrefix:@"address-none"]) {
        // Cancel while addresses or a lookup are still silent, then let it run out of time.
        for (int stop = 1; stop >= 0; stop--) {
            BMHost *request = [BMHost new];
            __block double cancelled = 0;
            if (stop) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_global_queue(0, 0), ^{
                cancelled = uptime();
                request.cancelled = YES;
            });
            double begin = uptime();
            assert(![request library:BMEndpoint.saved.firstObject]);
            double end = uptime();
            if (stop) assert(cancelled && end - cancelled < 0.75);
            else assert(request.retryable && end - begin > 4.5 && end - begin < 9);
        }
        return;
    }
    // One name with two ports is two computers.
    for (BMEndpoint *endpoint in BMEndpoint.saved) {
        tell("library");
        BMHost *library = [BMHost new];
        NSArray<BMApp *> *apps = [library library:endpoint];
        if ([mode isEqual:@"address-key"]) {
            assert(!apps && !library.retryable && [library.errorMessage hasPrefix:@"Server identity changed."]);
            return;
        }
        assert(apps.count == 2);
        const int silent = (int)[endpoint.name componentsSeparatedByString:@"x"].count - 1;
        for (int again = 0; again < 2; again++) {
            tell(again ? "resume" : "launch");
            bm_test_gap = INT_MAX;
            bm_test_silent = 0;
            STREAM_CONFIGURATION config;
            LiInitializeStreamConfiguration(&config);
            config.width = 1920;
            config.height = 1080;
            config.fps = 60;
            config.supportedVideoFormats = VIDEO_FORMAT_H264;
            SERVER_INFORMATION server;
            BMHost *request = [BMHost new];
            request.expectedCredential = library.credential;
            request.recovering = again;
            request.lostAt = uptime();
            // The host gets this /launch or /resume but its reply is lost or late.
            const BOOL drop = [mode hasPrefix:@"address-drop"], stall = [mode hasPrefix:@"address-stall"];
            bm_test_hurry = stall;
            int status = [request launch:endpoint selection:@"Desktop" appID:42 resumeOnly:again hostAudio:NO
                                  config:&config server:&server];
            if (drop || stall) {
                assert(status && request.retryable && bm_test_silent == 2 * silent);
                continue;
            }
            if (again && [mode hasPrefix:@"address-lost"]) {
                assert(status && request.retryable); // A recovery leaves this to its schedule.
                continue;
            }
            assert(!status);
            printf("peer %s\n", server.address);
            bm_host_cleanup();
            if ([mode hasPrefix:@"address-late"] || [mode hasPrefix:@"address-lost"]) continue;
            // Only the two reads may wait for a silent address, and IPv6
            // keeps libcurl's full head start there.
            assert(bm_test_silent <= 2 * silent && (!silent || bm_test_silent));
            if ([endpoint.name hasPrefix:@"6x-4"]) assert(bm_test_gap >= 150);
            if (again && [mode isEqual:@"address-reuse"]) {
                // The same object must look the name up again for its next job.
                bm_test_silent = 0;
                assert([request library:endpoint].count == 2 && bm_test_silent);
            }
        }
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 3 && getenv("BLOODMOON_STATE_DIR"));
        NSString *mode = @(argv[1]), *address = @(argv[2]);
        BMEndpoint *endpoint = [BMEndpoint parse:address];
        if ([mode hasPrefix:@"address-"]) {
            assert(BMEndpoint.saved.count);
            if (![mode isEqual:@"address-forget"]) testAddresses(mode);
            for (BMEndpoint *saved in BMEndpoint.saved) assert(BMForgetHost(saved, NULL));
            return 0;
        }
        assert(([@[@"127.0.0.1", @"localhost", @"studio.test"] containsObject:endpoint.name]));
        if ([mode hasPrefix:@"read-"]) {
            BMHost *request = [BMHost new];
            NSArray<BMApp *> *apps = [request library:endpoint];
            if ([mode isEqual:@"read-both"]) {
                assert(apps.count == 2 && !request.errorMessage && !request.runningID);
            } else {
                assert(!apps && request.errorMessage);
            }
            return 0;
        }
        if ([mode hasPrefix:@"play-"]) {
            // The same reads before a launch. Each failure keeps its message and stops there.
            STREAM_CONFIGURATION config;
            LiInitializeStreamConfiguration(&config);
            config.width = 1920;
            config.height = 1080;
            config.fps = 60;
            config.supportedVideoFormats = VIDEO_FORMAT_H264;
            SERVER_INFORMATION server;
            BMHost *request = [BMHost new];
            assert([request launch:endpoint selection:@"Desktop" appID:42 resumeOnly:NO hostAudio:NO
                            config:&config server:&server]);
            NSString *message = [mode hasSuffix:@"-both"] ? @"Sunshine request failed (XML status 503)." :
                [mode hasSuffix:@"-revoked"] ? @"Sunshine does not recognize this client." :
                @"Couldn’t reach Sunshine. Check the address, local network access and host status.";
            assert([request.errorMessage isEqual:message]);
            assert(request.retryable == [mode hasSuffix:@"-disconnect"]);
            return 0;
        }
        if ([mode isEqual:@"peer"]) {
            assert([endpoint.name isEqual:@"localhost"]);
            STREAM_CONFIGURATION config;
            LiInitializeStreamConfiguration(&config);
            config.width = 1920;
            config.height = 1080;
            config.fps = 60;
            config.supportedVideoFormats = VIDEO_FORMAT_H264;
            SERVER_INFORMATION server;
            assert(![[BMHost new] launch:endpoint selection:@"Desktop" appID:42 resumeOnly:NO hostAudio:NO
                                  config:&config server:&server]);
            assert(!strcmp(server.address, "127.0.0.1"));
            bm_host_cleanup();
            return 0;
        }
        TestApplication *application = (TestApplication *)[TestApplication sharedApplication];
        [NSApp finishLaunching];
        __attribute__((objc_precise_lifetime)) BMLibrary *library = [BMLibrary new];
        root = library.window.contentView;
        [root layoutSubtreeIfNeeded];
        NSTextField *field = waitFor(@"address");
        field.stringValue = @"https://example.invalid/path";
        click(@"Connect");
        assert(find(root, @"address") == field);

        if ([mode isEqual:@"sidebar"]) {
            testSidebar(library);
            testStoppedPlayer();
            testDisplayAwake();
            testLostAddress();
            return 0;
        }
        if ([mode isEqual:@"rows"]) {
            testRows(library);
            return 0;
        }
        if ([mode isEqual:@"late-cleanup"]) {
            bm_test_lookup = 3;
            click(address);
            double deadline = uptime() + 5;
            while (!bm_test_waiting && uptime() < deadline) run(0.01);
            assert(bm_test_waiting);
            NSTableView *apps = waitFor(@"apps");
            assert(apps.numberOfRows == 2 && bm_test_waiting);
            bm_test_lookup = 0;
            assert(BMForgetHost(endpoint, NULL));
            return 0;
        }
        if ([mode isEqual:@"cancel-lookup"]) {
            BOOL paired = endpoint.paired;
            bm_test_lookup = 2;
            if (paired) click(address);
            else {
                field.stringValue = address;
                click(@"Connect");
            }
            double deadline = uptime() + 5;
            while (!bm_test_waiting && uptime() < deadline) run(0.01);
            assert(bm_test_waiting);
            double begin = uptime();
            click(@"Cancel");
            waitFor(@"address");
            assert(uptime() - begin < 0.75 && bm_test_waiting);
            bm_test_lookup = 0;
            if (paired) {
                // Load over a fresh connection while the old resolver sleeps.
                click(address);
                NSTableView *apps = waitFor(@"apps");
                assert(apps.numberOfRows == 2 && bm_test_waiting);
                assert(BMForgetHost(endpoint, NULL));
            }
            return 0;
        }
        if ([mode isEqual:@"cancel"]) {
            BMStatisticsView *overlay = [BMStatisticsView new];
            [overlay setVideoDescription:@"1920x1080 H.264 → 4K MetalFX  ·  120 fps  ·  7 Mbps requested"];
            [overlay update:(BMStatistics){ .fps = 119.9, .decodeMs = 3.21, .rttMs = 24, .underruns = 17,
                .poor = YES, .incoming = 120, .mbps = 6.95, .jitterMs = 1.22, .missing = 37, .hostMs = 4.21,
                .paired = 91, .busy = 31, .rejected = 19, .surfaceDrops = 5, .maxWaitMs = 11.72,
                .queuedFrames = 7032, .silentFrames = 60000, .pauses = 26, .catchUpDrops = 283 }];
            assert(find(overlay, @"1920x1080 H.264 → 4K MetalFX  ·  120 fps  ·  7 Mbps requested"));
            assert(find(overlay, @"26") && find(overlay, @"283"));
            assert(find(overlay, @"119.9 fps") && find(overlay, @"3.21 ms") && find(overlay, @"24 ms"));
            assert(find(overlay, @"Poor connection") && find(overlay, @"6.95 Mbps") && find(overlay, @"120.0 fps"));
            assert(find(overlay, @"1.22 ms") && find(overlay, @"4.21 ms") && find(overlay, @"37"));
            assert(find(overlay, @"17") && ![overlay hitTest:NSMakePoint(10, 20)]);
            assert(find(overlay, @"146.5 ms") && find(overlay, @"1.25 s"));
            assert(find(overlay, @"91") && find(overlay, @"31") && find(overlay, @"19 / 5") && find(overlay, @"11.72 ms"));
            // Toggle statistics at the minimum size, then enlarge and shrink with them visible.
            NSView *player = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 480, 270)];
            NSView *heading = find(overlay, @"Stream statistics");
            NSRect headingFrame = heading.frame;
            [player addSubview:overlay];
            for (NSNumber *height in @[@270, @305, @540, @270]) {
                [player setFrameSize:NSMakeSize(480, height.doubleValue)];
                assert(NSContainsRect(player.bounds, overlay.frame));
                assert(heading && NSEqualRects(heading.frame, headingFrame));
                for (NSView *label in overlay.subviews) {
                    assert(NSContainsRect(overlay.bounds, label.frame));
                    for (NSView *other in overlay.subviews)
                        assert(label == other || !NSIntersectsRect(label.frame, other.frame));
                }
            }
            [overlay update:(BMStatistics){ .hostAudio = YES }];
            assert(find(overlay, @"On host") && find(overlay, @"—") && !find(overlay, @"17"));
            assert(!find(overlay, @"146.5 ms") && !find(overlay, @"1.25 s"));
            [overlay update:(BMStatistics){ .underruns = 1, .silentFrames = 504 }];
            assert(find(overlay, @"10.5 ms"));
            [overlay update:(BMStatistics){ .underruns = -1, .silentFrames = 504 }];
            assert(find(overlay, @"Unavailable") && !find(overlay, @"10.5 ms"));
            assert(!BMEndpoint.saved.count);
            field.stringValue = address;
            click(@"Connect");
            NSTextField *pin = waitFor(@"pairingPIN");
            assert(pin.stringValue.length == 4);
            click(@"Cancel");
            // The loopback server sends no PIN response. Cancellation must
            // wake the transfer without waiting for the next progress tick.
            double cancelled = NSProcessInfo.processInfo.systemUptime;
            assert([[(NSTextField *)waitFor(@"address") stringValue] isEqual:address]);
            assert(NSProcessInfo.processInfo.systemUptime - cancelled < 0.75);
            assert(!find(root, @"pairingPIN") && !BMEndpoint.saved.count);
            return 0;
        }

        assert(BMEndpoint.saved.count == 1);
        if ([mode isEqual:@"forget"]) {
            // Exercise the sidebar even for a host that is offline.
            [library.window setFrameOrigin:NSMakePoint(-4000, -4000)];
            [library.window orderBack:nil];
            BMEndpoint *host = [BMEndpoint parse:address];
            NSDictionary *record = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:host.recordPath]
                                                                         error:NULL];
            assert(!BMStoreSettings(host, NSUUID.UUID.UUIDString, @{}));
            NSButton *row = waitFor(address);
            for (NSString *action in @[@"Cancel", @"Forget Host"]) {
                [row.menu performActionForItemAtIndex:0];
                NSWindow *sheet = library.window.attachedSheet;
                NSButton *choice = find(sheet.contentView, action);
                assert(choice);
                [choice performClick:nil];
                NSDate *end = [NSDate dateWithTimeIntervalSinceNow:4];
                while (library.window.attachedSheet && end.timeIntervalSinceNow > 0)
                    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
                assert(!library.window.attachedSheet);
                if ([action isEqual:@"Cancel"]) assert(BMEndpoint.saved.count == 1);
            }
            waitFor(@"address");
            assert(!BMEndpoint.saved.count && !find(root, address));
            assert(!BMStoreSettings(host, record[@"credential"], @{}) && !host.paired);
            return 0;
        }
        if ([mode isEqual:@"changed-pairing"]) {
            BMHost *request = [BMHost new];
            request.expectedCredential = NSUUID.UUID.UUIDString;
            assert(![request library:[BMEndpoint parse:address]]);
            assert(!request.retryable && [request.errorMessage containsString:@"pairing changed"]);
            return 0;
        }
        click(address);
        if ([mode isEqual:@"identity"]) {
            waitFor(@"Server identity changed. Verify the host before pairing again.");
            assert(!find(root, @"pairingPIN"));
            return 0;
        }
        NSTableView *apps = waitFor(@"apps");
        assert(apps.numberOfRows == 2);
        if ([mode hasPrefix:@"back-"]) {
            testReturn(library, mode, endpoint);
            assert(!library.window.visible && BMForgetHost(endpoint, NULL));
            printf("launches %d\n", launches);
            return 0;
        }
        NSView *row = [apps viewAtColumn:0 row:0 makeIfNecessary:YES];
        if ([mode hasPrefix:@"quit-"]) {
            // Hold writes on the real host queue so the ordering is deterministic.
            dispatch_queue_t worker = [library valueForKey:@"worker"];
            dispatch_suspend(worker);
            click(@"Audio on host");
            click(@"Relative mouse");
            TestPlayer *player = [TestPlayer new];
            [library setValue:player forKey:@"player"];
            assert([library applicationShouldTerminate:application] == NSTerminateLater);
            assert(player.disconnected && !application.replies);
            BOOL stopped = [mode isEqual:@"quit-stop-first"];
            if (stopped) [library sessionEnded:0];
            assert(!application.replies);
            dispatch_resume(worker);
            NSDate *end = [NSDate dateWithTimeIntervalSinceNow:4];
            while ([[library valueForKey:@"saving"] unsignedIntegerValue] && end.timeIntervalSinceNow > 0)
                [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            assert(![[library valueForKey:@"saving"] unsignedIntegerValue]);
            if (!stopped) {
                assert(!application.replies);
                [library sessionEnded:0];
            }
            assert(application.replies == 1);
            return 0;
        }
        if ([mode hasPrefix:@"closing"]) {
            holdTeardown();
            NSMenu *menu = NSApp.mainMenu = [NSMenu new];
            if ([mode isEqual:@"closing-quit"]) {
                // Quit while the library waits, then again before teardown ends.
                BMPlayer *player = startStream(library);
                [[player valueForKey:@"window"] performClose:nil];
                assert(shown == 1);
                assertDisconnecting(library, player, apps);
                assert([library applicationShouldTerminate:application] == NSTerminateLater);
                assert([library applicationShouldTerminate:application] == NSTerminateLater);
                settle();
                assert(!application.replies);
                dispatch_resume([player valueForKey:@"worker"]);
                NSDate *end = [NSDate dateWithTimeIntervalSinceNow:4];
                while (!application.replies && end.timeIntervalSinceNow > 0) settle();
                settle();
                assert(application.replies == 1 && shown == 1 && ![library valueForKey:@"player"]);
                return 0;
            }
            NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
            for (NSString *way in @[@"close", @"escape", @"twice", @"sleep", @"ended", @"asleep", @"ended-close",
                                    @"background", @"full-screen"]) {
                apps = waitFor(@"apps");
                shown = 0;
                // Carry the host's setting through a real player setup,
                // including the automatic resume after wake.
                BOOL ignorePads = [way isEqual:@"asleep"];
                NSButton *gamepads = waitFor(@"Forward gamepads");
                if (gamepads.state == ignorePads) click(@"Forward gamepads");
                BMPlayer *player = startStream(library);
                assert(!player.viewOnly && player.disableGamepads == ignorePads);
                TestWindow *stream = [player valueForKey:@"window"];
                BOOL prompt = YES;
                if ([way isEqual:@"escape"]) escape(player);
                else if ([way isEqual:@"ended"] || [way isEqual:@"asleep"]) {
                    // The host or the Mac ended this one. Leave the desktop alone.
                    if ([way isEqual:@"asleep"]) [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
                    else [player finish:0];
                    prompt = NO;
                } else {
                    if ([way isEqual:@"ended-close"]) {
                        [player finish:1];
                        assert(!shown && stream.visible);
                    }
                    application.background = [way isEqual:@"background"];
                    stream.fullScreen = [way isEqual:@"full-screen"];
                    prompt = !application.background && !stream.fullScreen;
                    [stream performClose:nil];
                    if ([way isEqual:@"twice"]) {
                        [stream close];
                        [player disconnect];
                    }
                }
                assert(player.stopping && shown == prompt);
                if (prompt) assertDisconnecting(library, player, apps);
                else assert(!find(root, @"Disconnecting…"));
                if ([way isEqual:@"sleep"]) {
                    [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
                    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
                    assertDisconnecting(library, player, apps);
                }
                settle();
                assert([library valueForKey:@"player"] == player && NSApp.mainMenu != menu);
                dispatch_resume([player valueForKey:@"worker"]);
                if ([way isEqual:@"asleep"]) {
                    waitFor(@"Waiting for wake…");
                    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
                    waitFor(@"Reconnecting in 1 s…");
                    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:4];
                    while (![library valueForKey:@"player"] && end.timeIntervalSinceNow > 0) settle();
                    player = [library valueForKey:@"player"];
                    assert(player && shown == 1 && player.disableGamepads);
                    escape(player);
                    dispatch_resume([player valueForKey:@"worker"]);
                    shown--;
                }
                waitFor(@"apps");
                // Completion shows the library only if it was not already back.
                assert(shown == 1 && ![library valueForKey:@"player"] && !stream.visible);
                assert(NSApp.mainMenu == menu && !find(root, @"Disconnecting…"));
                assert([library.window standardWindowButton:NSWindowCloseButton].enabled);
                application.background = NO;
            }
            assert(![library windowShouldClose:library.window] && application.terminations == 1);
            return 0;
        }
        if ([mode isEqual:@"busy"]) {
            NSButton *play = find(row, @"Play");
            assert(play && !play.enabled);
            return 0;
        }
        if ([mode hasPrefix:@"setup-"]) {
            // End two user-initiated attempts. The first is closed during
            // setup. The second fails with Sunshine still holding the first.
            for (int i = 0; i < 2; i++) {
                TestPlayer *player = [TestPlayer new];
                BOOL handshake = i ? ![mode isEqual:@"setup-late"] : ![mode isEqual:@"setup-ordinary"];
                [player setValue:@(handshake) forKey:@"failedEncryptedSetup"];
                [player setValue:@(!i) forKey:@"closedByUser"];
                [player setValue:@YES forKey:@"retryable"];
                [player setValue:@"Setup failed" forKey:@"failureMessage"];
                [library setValue:player forKey:@"player"];
                [library setValue:@YES forKey:@"disconnecting"]; // Keep the library offscreen.
                [library setValue:[[library valueForKey:@"apps"] firstObject] forKey:@"sessionApp"];
                double age = i ? 0 : ([mode isEqual:@"setup-expired"] ? 12 : 1);
                [library setValue:@(NSProcessInfo.processInfo.systemUptime - age) forKey:@"answeredAt"];
                if (i && [mode isEqual:@"setup-changed"]) [library setValue:@"other" forKey:@"credential"];
                if (i && [mode isEqual:@"setup-other"]) [library setValue:@43 forKey:@"runningID"];
                [library sessionEnded:1];
                if (!i) {
                    waitFor(@"apps");
                    assert(![library valueForKey:@"sessionApp"] && ![library valueForKey:@"retryTimer"]);
                }
            }
            NSTimer *timer = [library valueForKey:@"retryTimer"];
            if ([mode isEqual:@"setup-cancel"] || [mode isEqual:@"setup-retry"]) {
                assert(timer.valid && timer.fireDate.timeIntervalSinceNow > 0);
                assert(![library valueForKey:@"interruptedPairing"]);
                if ([mode isEqual:@"setup-cancel"]) {
                    click(@"Cancel");
                    [timer fire];
                    waitFor(@"address");
                    assert(![library valueForKey:@"sessionApp"] && ![library valueForKey:@"retryTimer"]);
                    return 0;
                }
                [timer fire];
                assert(((BMHost *)[library valueForKey:@"request"]).recovering);
                waitFor(@"Sunshine request failed (XML status 503).");
            } else {
                assert(!timer);
                waitFor(@"Setup failed");
            }
            assert(![library valueForKey:@"retryTimer"] && ![library valueForKey:@"sessionApp"]);
            return 0;
        }
        if ([mode hasPrefix:@"adapt-"]) {
            assert([(NSButton *)[library valueForKey:@"adapt"] state]);
            ThrottledPlayer *player = [ThrottledPlayer new];
            [library setValue:[[library valueForKey:@"apps"] firstObject] forKey:@"sessionApp"];
            [library setValue:player forKey:@"player"];
            // A rate change already started teardown. Wake can arrive on either side of its completion.
            NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
            BOOL sleep = [mode hasPrefix:@"adapt-sleep"];
            BOOL wokeEarly = [mode isEqual:@"adapt-sleep-early-wake"];
            if (wokeEarly) {
                // Interrupt the second and last reduction with an early wake.
                player.reductions = 1;
                [library setValue:@1 forKey:@"reductions"];
                [library setValue:@5250 forKey:@"sessionKbps"];
            }
            if (sleep) {
                [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
                assert(player.disconnected);
                if (wokeEarly) [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
                assert(![library valueForKey:@"retryTimer"]);
            }
            player.simulatedClose = [mode hasSuffix:@"-close"];
            [library sessionEnded:0];
            if (sleep && !wokeEarly) {
                assert(![library valueForKey:@"retryTimer"]);
                if (!player.simulatedClose) waitFor(@"Waiting for wake…");
                [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
            }
            if (player.simulatedClose) {
                waitFor(@"apps");
                assert(![library valueForKey:@"retryTimer"] && ![library valueForKey:@"sessionApp"]);
                assert(![[library valueForKey:@"sessionKbps"] intValue] && ![[library valueForKey:@"reductions"] intValue]);
                return 0;
            }
            assert([[library valueForKey:@"sessionKbps"] intValue] == player.resumeKbps);
            assert([[library valueForKey:@"reductions"] intValue] == player.reductions + 1);
            NSString *rate = [mode hasSuffix:@"-auto"] ? @"720p · 5.25" : wokeEarly ? @"3.938" : @"5.25";
            waitFor([NSString stringWithFormat:@"Resuming at %@ Mbps in %@ s…", rate, sleep ? @"1" : @"0.5"]);
            if ([mode isEqual:@"adapt-cancel"]) {
                click(@"Cancel");
                waitFor(@"address");
                assert(![library valueForKey:@"retryTimer"] && ![[library valueForKey:@"sessionKbps"] intValue]);
                return 0;
            }
            waitFor(@"Connection failed");
            waitFor([mode isEqual:@"adapt-replaced"] ? @"No matching Sunshine app. Check the app list." :
                @"Sunshine request failed (XML status 503).");
            assert(![[library valueForKey:@"sessionKbps"] intValue] && ![[library valueForKey:@"reductions"] intValue]);
            return 0;
        }
        BOOL quality = [mode isEqual:@"quality"];
        BOOL idle = [mode isEqual:@"idle"] || [mode isEqual:@"replaced"] || [mode isEqual:@"restored"] || quality;
        NSButton *start = find(row, idle ? @"Play" : @"Resume");
        assert(start.enabled);
        NSButton *audio = waitFor(@"Audio on host");
        NSButton *input = waitFor(@"View only");
        NSButton *relative = waitFor(@"Relative mouse");
        NSButton *gamepads = waitFor(@"Forward gamepads");
        if ([mode isEqual:@"restored"]) {
            assert(!gamepads.state && !gamepads.enabled);
            assert([(NSButton *)[library valueForKey:@"sharpen"] state]);
            assert(audio.state && input.state && relative.state && !relative.enabled);
            assert([[(NSButton *)waitFor(@"quality") title] isEqual:@"4K · 120 fps"]);
            assert([[(NSPopUpButton *)[library valueForKey:@"bandwidth"] titleOfSelectedItem] isEqual:@"10 Mbps"]);
            assert([(NSButton *)[library valueForKey:@"adapt"] state]);
            click(@"Add Computer");
            assert(![(NSButton *)[library valueForKey:@"sharpen"] state]);
            assert(![(NSButton *)[library valueForKey:@"adapt"] state]);
            assert(!audio.state && !input.state && !relative.state && relative.enabled);
            assert(gamepads.state && gamepads.enabled);
            assert([[(NSButton *)waitFor(@"quality") title] isEqual:@"1080p · 60 fps"]);
            click(address);
            waitFor(@"apps");
            assert(audio.state && input.state && relative.state && !relative.enabled);
            assert(!gamepads.state && !gamepads.enabled);
            return 0;
        }
        if ([mode isEqual:@"idle"]) assert(input.state && !relative.enabled);
        if (!audio.state) click(@"Audio on host");
        if (quality) {
            if (input.state) click(@"View only");
            assert(gamepads.state && gamepads.enabled);
            [library.window setContentSize:library.window.contentMinSize];
            [root layoutSubtreeIfNeeded];
            for (NSButton *option in @[input, relative, gamepads, audio]) {
                assert(NSContainsRect(root.bounds, [option convertRect:option.bounds toView:root]));
                assert(NSWidth(option.bounds) >= floor(option.intrinsicContentSize.width));
            }
            click(@"Forward gamepads");
            click(@"Relative mouse");
        }
        if (!input.state) click(@"View only");
        assert(!gamepads.enabled);
        if (quality) assert(!gamepads.state);
        if ([mode isEqual:@"auto"]) {
            NSPopUpButton *menu = [library valueForKey:@"resolution"];
            NSPopUpButton *link = [library valueForKey:@"bandwidth"];
            NSButton *summary = waitFor(@"quality");
            NSButton *scale = [library valueForKey:@"upscale"];
            assert([summary.title isEqual:@"4K · 120 fps"]);
            NSTextField *hint = [library valueForKey:@"qualityHint"];
            assert([hint.stringValue containsString:@"1080p"]);
            [menu selectItemWithTag:0];
            [menu sendAction:menu.action to:menu.target];
            assert([menu.titleOfSelectedItem isEqual:@"Auto · 1080p"]);
            assert([summary.title hasPrefix:@"1080p · 120 fps"] && scale.state == BMUpscaler.supported);
            [link selectItemWithTag:0];
            [link sendAction:link.action to:link.target];
            assert(menu.selectedTag == 1080 && ![menu itemAtIndex:0].enabled);
            [link selectItemWithTag:10];
            [link sendAction:link.action to:link.target];
            [menu selectItemWithTag:0];
            [menu sendAction:menu.action to:menu.target];
            [(NSButton *)[library valueForKey:@"adapt"] performClick:nil];
        }
        if (quality) {
            NSButton *summary = waitFor(@"quality");
            assert([summary.title isEqual:@"1080p · 60 fps"]);
            NSPopover *popover = [library valueForKey:@"quality"];
            NSView *options = popover.contentViewController.view;
            NSButton *sharpen = find(options, @"Sharpen details");
            assert(sharpen && !sharpen.state && sharpen.enabled);
            [sharpen performClick:nil];
            assert(sharpen.state);
            NSButton *hdr = find(options, @"Enable HDR");
            if (hdr.enabled) {
                [hdr performClick:nil];
                assert(!sharpen.enabled && !sharpen.state);
                [hdr performClick:nil];
                [sharpen performClick:nil];
            }
            NSButton *upscale = find(options, @"MetalFX to 4K");
            assert(upscale && !upscale.state && upscale.enabled == BMUpscaler.supported);
            if (upscale.enabled) {
                [upscale performClick:nil];
                assert(upscale.state && [summary.title hasSuffix:@"→ 4K"]);
            }
            for (NSString *name in @[@"quality.Resolution", @"quality.Frame rate"]) {
                NSPopUpButton *menu = find(options, name);
                assert(menu);
                [menu selectItemAtIndex:menu.numberOfItems - 1];
                [menu sendAction:menu.action to:menu.target];
            }
            assert([summary.title isEqual:@"4K · 120 fps"]);
            assert(!upscale.enabled && !upscale.state && sharpen.enabled && sharpen.state);
            NSPopUpButton *bitrate = find(options, @"quality.Bitrate");
            assert([bitrate.titleOfSelectedItem isEqual:@"Auto · 100 Mbps"]);
            NSPopUpButton *link = find(options, @"quality.Link speed");
            NSButton *adapt = find(options, @"Adapt bitrate");
            assert(!adapt.enabled && !adapt.state);
            [link selectItemWithTag:10];
            [link sendAction:link.action to:link.target];
            assert(adapt.enabled && !adapt.state && [bitrate.titleOfSelectedItem isEqual:@"Auto · 7 Mbps"]);
            assert(find(options, @"Requesting 7 Mbps on a 10 Mbps link"));
            [adapt performClick:nil];
            assert(adapt.state);
        }
        if ([mode hasPrefix:@"wake"]) {
            // Exercise the real session transitions without sleeping the Mac.
            [start sendAction:start.action to:start.target];
            NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
            [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
            waitFor(@"Waiting for wake…");
            [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
            [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
            waitFor(@"Reconnecting in 1 s…");
            if ([mode isEqual:@"wake-cancel"]) {
                click(@"Cancel");
                waitFor(@"address");
                [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.2]];
                assert(find(root, @"address") && !find(root, @"Cancel"));
                return 0;
            }
            if ([mode isEqual:@"wake-retry"]) waitFor(@"Reconnecting in 2 s…");
        } else [start performClick:nil];
        waitFor(@"Connection failed");
        if ([mode isEqual:@"stale"] || [mode isEqual:@"wake-idle"]) waitFor(@"No app is running. Refresh the app list to launch it.");
        else if ([mode isEqual:@"replaced"]) waitFor(@"No matching Sunshine app. Check the app list.");
        else waitFor(@"Sunshine request failed (XML status 503).");
        click(@"Edit Address");
        assert([[(NSTextField *)waitFor(@"address") stringValue] isEqual:address]);
        assert(!library.window.visible);
    }
}
