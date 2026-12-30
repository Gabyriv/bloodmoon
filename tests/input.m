// Exercise the native event bridge in a hidden window with Moonlight sends
// captured locally. No global event monitors, network or real gamepad needed.
#import "controls.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <objc/runtime.h>
#include "callback.h"
#include <assert.h>

@interface TestApplication : NSApplication @end
@implementation TestApplication
- (BOOL)isActive { return YES; }
@end
@interface TestWindow : NSWindow
@property BOOL focused;
@end
@implementation TestWindow
- (BOOL)isKeyWindow { return self.focused; }
@end

@interface TestInput : BMInput
@property BOOL locked;
@end
@implementation TestInput
- (BOOL)lockCursor { assert(!self.locked); self.locked = YES; return YES; }
- (void)unlockCursor { assert(self.locked); self.locked = NO; }
@end

@interface Motion : NSEvent
@property NSWindow *target;
@property NSEventType kind;
@property CGEventRef source;
@end
@implementation Motion
- (NSWindow *)window { return self.target; }
- (NSEventType)type { return self.kind; }
- (NSPoint)locationInWindow { return NSMakePoint(480, 360); }
- (CGEventRef)CGEvent { return self.source; }
- (CGFloat)deltaX { return 0.5; }
- (CGFloat)deltaY { return -1.5; }
- (BOOL)hasPreciseScrollingDeltas { return NO; }
- (CGFloat)scrollingDeltaX { return -1; }
- (CGFloat)scrollingDeltaY { return -2; }
@end

static int lastKey, action, mods, keyEvents, button, buttonEvents, x, y;
static int positions;
static bool failSend, failPosition, failController;
static uint16_t mask;
static int slot, arrivals, flags, trigger, stickX, stickY, reports;

int LiSendKeyboardEvent(short key, char event, char modifiers) {
    lastKey = key; action = event; mods = modifiers; keyEvents++;
    return failSend ? -1 : 0;
}
int LiSendMousePositionEvent(short px, short py, short w, short h) {
    assert(w == 3840 && h == 2160);
    positions++;
    if (failPosition) return -1;
    x = px; y = py;
    return 0;
}
int LiSendMouseButtonEvent(char event, int index) {
    button = index; action = event; buttonEvents++;
    return failSend ? -1 : 0;
}
void PltSleepMs(uint32_t ms) { (void)ms; abort(); }
int sendInputPacketOnControlStream(unsigned char *data, unsigned int length, uint8_t channel, uint32_t flags, bool more) {
    (void)data; (void)length; (void)channel; (void)flags; (void)more;
    abort();
}
// callback.o also contains the video entry point, unused by this input test.
int bm_video_format(void) { return 0; }
int LiSendMouseMoveEvent(short dx, short dy) { x = dx; y = dy; return 0; }
int LiSendHighResScrollEvent(short amount) { y = amount; return 0; }
int LiSendHighResHScrollEvent(short amount) { x = amount; return 0; }

int LiSendControllerArrivalEvent(uint8_t number, uint16_t active, uint8_t type,
                                 uint32_t buttons, uint16_t capabilities) {
    (void)type;
    assert((active & (1 << number)) && (buttons & A_FLAG) && (capabilities & LI_CCAP_ANALOG_TRIGGERS));
    if (failController) return -1;
    slot = number; mask = active; arrivals++;
    return 0;
}
int LiSendMultiControllerEvent(uint8_t number, uint16_t active, int pressed,
                               uint8_t lt, uint8_t rt, short lx, short ly, short rx, short ry) {
    (void)rt; (void)rx; (void)ry;
    if (failController) return -1;
    reports++;
    slot = number; mask = active; flags = pressed; trigger = lt; stickX = lx; stickY = ly;
    return 0;
}

static void checkControllerRetries(BMInput *input) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    GCController *one = [GCController controllerWithExtendedGamepad];
    GCController *two = [GCController controllerWithExtendedGamepad];
    GCExtendedGamepad *pad = one.extendedGamepad;
    uint16_t original = mask;
    int before = arrivals;
    failController = true;
    [center postNotificationName:GCControllerDidConnectNotification object:one];
    [pad.buttonA setValue:1];
    assert(arrivals == before && mask == original);
    failController = false;
    [input retryReleases];
    int first = slot;
    assert(arrivals == before + 1 && flags == A_FLAG && mask == (original | (1 << first)));

    GCExtendedGamepadValueChangedHandler stale = pad.valueChangedHandler;
    failController = true;
    [pad.buttonA setValue:0];
    stale(pad, pad.buttonA);
    [pad.leftThumbstick setValueForXAxis:1 yAxis:0];
    assert(flags == A_FLAG);
    failController = false;
    [input retryReleases];
    assert(!flags && stickX == 32767);

    // Replacement must first clear the slot, then send the new device's
    // current state. A late event from the old handler cannot modify it.
    failController = true;
    [center postNotificationName:GCControllerDidDisconnectNotification object:one];
    [two.extendedGamepad.buttonY setValue:1];
    [center postNotificationName:GCControllerDidConnectNotification object:two];
    int sent = reports;
    failController = false;
    [input retryReleases];
    stale(pad, pad.buttonA);
    [input retryReleases];
    assert(slot == first && arrivals == before + 2 && reports == sent + 2);
    assert(flags == Y_FLAG && !stickX);

    failController = true;
    [input releaseControl];
    assert(!two.extendedGamepad.valueChangedHandler);
    failController = false;
    [input retryReleases];
    assert(!mask && !flags);
}

static void checkControllers(void) {
    GCController *a = [GCController controllerWithExtendedGamepad];
    GCController *b = [GCController controllerWithExtendedGamepad];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    int before = arrivals;
    uint16_t original = mask;
    [center postNotificationName:GCControllerDidConnectNotification object:a];
    int first = slot;
    [center postNotificationName:GCControllerDidConnectNotification object:a];
    [center postNotificationName:GCControllerDidConnectNotification object:b];
    int second = slot;
    assert(first != second && arrivals == before + 2);
    assert(mask == (original | (1 << first) | (1 << second)));
    GCExtendedGamepad *pad = a.extendedGamepad;
    [pad.buttonA setValue:1];
    [pad.leftTrigger setValue:0.5];
    [pad.leftThumbstick setValueForXAxis:0.75 yAxis:-1];
    GCExtendedGamepadValueChangedHandler stale = pad.valueChangedHandler;
    assert(stale);
    stale(pad, pad.buttonA);
    assert(slot == first && flags == A_FLAG && trigger == 128 && stickX == 24575 && stickY == -32768);
    [center postNotificationName:GCControllerDidDisconnectNotification object:a];
    assert(!pad.valueChangedHandler && !flags && mask == (original | (1 << second)));
    [b.extendedGamepad.buttonY setValue:1];
    b.extendedGamepad.valueChangedHandler(b.extendedGamepad, b.extendedGamepad.buttonY);
    stale(pad, pad.buttonA);
    assert(slot == second && flags == Y_FLAG);
    // Leave B connected to exercise forced removal on release.
}

int main(void) {
    @autoreleasepool {
        assert(!bm_wake_mouse(1, 1) && !x && !y);
        bm_allow_wake(true);
        assert(!bm_wake_mouse(1, 1) && x == 1 && y == 1);
        bm_allow_wake(false);
        assert(!bm_wake_mouse(-1, -1) && x == 1 && y == 1);
        x = y = 0;
        [TestApplication sharedApplication];
        TestWindow *window = [[TestWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 720)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        // Limit this process to synthetic controllers, including on capture.
        GCController *attached = [GCController controllerWithExtendedGamepad];
        __block NSArray *devices = @[];
        method_setImplementation(class_getClassMethod(GCController.class, @selector(controllers)),
            imp_implementationWithBlock(^NSArray *(id owner) { (void)owner; return devices; }));
        __block TestInput *input = [[TestInput alloc] initWithWindow:window width:3840 height:2160 gamepads:YES];
        __block NSUInteger clickFlags = 0;
        BOOL (^mouse)(NSEventType, double, double) = ^BOOL(NSEventType type, double px, double py) {
            return [input handleEvent:[NSEvent mouseEventWithType:type location:NSMakePoint(px, py)
                modifierFlags:clickFlags timestamp:0 windowNumber:window.windowNumber context:nil
                eventNumber:0 clickCount:1 pressure:1]];
        };
        BOOL (^key)(NSEventType, int, NSUInteger) = ^BOOL(NSEventType type, int code, NSUInteger modifiers) {
            return [input handleEvent:[NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:modifiers
                timestamp:0 windowNumber:window.windowNumber context:nil characters:@""
                charactersIgnoringModifiers:@"" isARepeat:NO keyCode:code]];
        };
        assert(!mouse(NSEventTypeLeftMouseDown, 480, 360)); // Background.
        window.focused = YES;
        assert(!mouse(NSEventTypeLeftMouseDown, 480, 40)); // Outside the picture.
        assert(!key(NSEventTypeKeyDown, kVK_ANSI_A, 0) && !keyEvents);
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360) && input.controlling);
        assert(mouse(NSEventTypeLeftMouseUp, 480, 360) && !buttonEvents);
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360) && button == BUTTON_LEFT);
        assert(x == 1920 && y == 1080 && action == BUTTON_ACTION_PRESS);
        assert(mouse(NSEventTypeLeftMouseUp, 980, 0) && action == BUTTON_ACTION_RELEASE);
        assert(x == 3839 && y == 2159);
        assert(mouse(NSEventTypeMouseMoved, 480, 360) && positions == 3);
        assert(mouse(NSEventTypeRightMouseDown, 480, 360) && button == BUTTON_RIGHT);
        assert(mouse(NSEventTypeRightMouseUp, 480, 360) && action == BUTTON_ACTION_RELEASE);
        assert(positions == 3 && buttonEvents == 4);
        Motion *motion = [Motion new];
        motion.target = window;
        motion.kind = NSEventTypeScrollWheel;
        assert([input handleEvent:motion] && x == 120 && y == -240);
        [input toggleRelative];
        assert(input.relative && input.locked);
        motion.kind = NSEventTypeMouseMoved;
        assert([input handleEvent:motion] && x == 0 && y == -1);
        assert([input handleEvent:motion] && x == 1 && y == -2);
        // Synthetic Core Graphics data stays in this process. No system
        // event posting, device permissions or cursor movement.
        CGEventRef source = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointZero, kCGMouseButtonLeft);
        CGEventSetIntegerValueField(source, kCGEventUnacceleratedPointerMovementX, -7);
        motion.source = source;
        assert(!input.rawMotion && [input handleEvent:motion] && x == 0 && y == -1);
        input.rawMotion = YES;
        assert([input handleEvent:motion] && x == -7 && !y);
        CGEventSetIntegerValueField(source, kCGEventUnacceleratedPointerMovementY, 3);
        motion.kind = NSEventTypeLeftMouseDragged;
        assert([input handleEvent:motion] && x == -7 && y == 3);
        CGEventSetIntegerValueField(source, kCGEventUnacceleratedPointerMovementX, 0);
        CGEventSetIntegerValueField(source, kCGEventUnacceleratedPointerMovementY, 0);
        assert([input handleEvent:motion] && x == 0 && y == -1);
        motion.source = NULL;
        CFRelease(source);
        assert([input handleEvent:motion] && x == 1 && y == -2);
        assert([input handleEvent:motion] && x == 0 && y == -1);
        input.rawMotion = NO;
        assert([input handleEvent:motion] && x == 0 && y == -1);
        assert(!key(NSEventTypeKeyDown, kVK_ANSI_W, NSEventModifierFlagCommand) && !keyEvents);
        NSUInteger cmd = NSEventModifierFlagCommand | NX_DEVICELCMDKEYMASK;
        assert(!key(NSEventTypeFlagsChanged, kVK_Shift, cmd | NSEventModifierFlagShift) && !keyEvents);
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, NSEventModifierFlagCommand | NX_DEVICERCMDKEYMASK));
        assert(lastKey == 0x5c && mods == (MODIFIER_META | MODIFIER_EXTENDED));
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, 0) && action == KEY_ACTION_UP);
        assert(key(NSEventTypeKeyDown, kVK_Escape, 0) && lastKey == 0x1b);
        assert(key(NSEventTypeKeyUp, kVK_Escape, 0) && action == KEY_ACTION_UP);
        NSUInteger shift = NSEventModifierFlagShift | NX_DEVICERSHIFTKEYMASK;
        assert(key(NSEventTypeFlagsChanged, kVK_RightShift, shift));
        assert(key(NSEventTypeFlagsChanged, kVK_Shift, shift | NX_DEVICELSHIFTKEYMASK));
        assert(key(NSEventTypeFlagsChanged, kVK_Shift, shift) && action == KEY_ACTION_UP);
        // Releasing the host's Windows key must leave held Shift and W down.
        NSUInteger win = NSEventModifierFlagCommand | NX_DEVICERCMDKEYMASK;
        assert(key(NSEventTypeKeyDown, kVK_ANSI_W, shift));
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, shift | win));
        int withWin = keyEvents;
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, shift));
        assert(keyEvents == withWin + 1 && lastKey == 0x5c && action == KEY_ACTION_UP);
        assert(key(NSEventTypeKeyUp, kVK_ANSI_W, shift));
        assert(keyEvents == withWin + 2 && lastKey == 'W' && mods == MODIFIER_SHIFT);
        assert(key(NSEventTypeKeyDown, kVK_ANSI_KeypadEnter, shift));
        assert(lastKey == 0x0d && mods == (MODIFIER_EXTENDED | MODIFIER_SHIFT));
        checkControllers();
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        int before = keyEvents;
        window.focused = NO;
        [input releaseControl];
        [input releaseControl];
        assert(keyEvents == before + 2 && buttonEvents == 6 && !input.controlling);
        assert(!input.relative && !input.locked && !mask && !flags);
        assert(!key(NSEventTypeKeyDown, kVK_ANSI_A, 0));
        // Reacquire while holding modifiers that went down outside the window.
        window.focused = YES;
        NSUInteger ctrl = NSEventModifierFlagControl | NX_DEVICELCTLKEYMASK;
        NSUInteger alt = NSEventModifierFlagOption | NX_DEVICERALTKEYMASK;
        clickFlags = shift | ctrl | alt | win;
        before = keyEvents;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeLeftMouseUp, 480, 360) && buttonEvents == 6);
        assert(keyEvents == before + 4);
        assert(key(NSEventTypeKeyDown, kVK_ANSI_A, clickFlags));
        assert(lastKey == 'A' && mods == (MODIFIER_SHIFT | MODIFIER_CTRL | MODIFIER_ALT | MODIFIER_META));
        assert(key(NSEventTypeKeyUp, kVK_ANSI_A, clickFlags));
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, shift | ctrl | alt));
        assert(key(NSEventTypeFlagsChanged, kVK_RightOption, shift | ctrl) && lastKey == 0xa5);
        assert(key(NSEventTypeFlagsChanged, kVK_Control, shift) && lastKey == 0xa2);
        assert(key(NSEventTypeFlagsChanged, kVK_RightShift, 0) && lastKey == 0xa1 && !mods);
        assert(keyEvents == before + 10);
        [input releaseControl];
        // A device without side bits must not synthesize two presses or leave
        // the fallback key held when the physical right key is released.
        clickFlags = NSEventModifierFlagShift;
        before = keyEvents;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(keyEvents == before + 1 && lastKey == 0xa0);
        assert(key(NSEventTypeFlagsChanged, kVK_RightShift, 0));
        assert(keyEvents == before + 2 && lastKey == 0xa0 && action == KEY_ACTION_UP);
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, NSEventModifierFlagCommand));
        assert(lastKey == 0x5c && action == KEY_ACTION_DOWN);
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, 0) && action == KEY_ACTION_UP);
        // Without device bits, releasing right Command while left stays down
        // must keep Mac shortcuts local, regardless of the press order.
        NSUInteger command = NSEventModifierFlagCommand;
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, command));
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, command));
        assert(lastKey == 0x5c && action == KEY_ACTION_UP);
        before = keyEvents;
        assert(!key(NSEventTypeFlagsChanged, kVK_RightCommand, command));
        assert(!key(NSEventTypeKeyDown, kVK_ANSI_I, command) && keyEvents == before);
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, 0));
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, command));
        assert(!key(NSEventTypeFlagsChanged, kVK_RightCommand, command));
        assert(!key(NSEventTypeFlagsChanged, kVK_RightCommand, command));
        assert(!key(NSEventTypeKeyDown, kVK_ANSI_Q, command) && keyEvents == before);
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, 0));
        // Releasing left first restores the still-held right Command.
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, cmd));
        assert(!key(NSEventTypeFlagsChanged, kVK_RightCommand, cmd | win));
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, command));
        assert(keyEvents == before + 1 && lastKey == 0x5c && action == KEY_ACTION_DOWN);
        assert(key(NSEventTypeKeyDown, kVK_ANSI_S, command) && mods == MODIFIER_META);
        assert(key(NSEventTypeKeyUp, kVK_ANSI_S, command));
        assert(key(NSEventTypeFlagsChanged, kVK_RightCommand, 0));
        assert(keyEvents == before + 4 && lastKey == 0x5c && action == KEY_ACTION_UP);
        [input releaseControl];
        // Capture mid-chord has no side information. Keep shortcuts local.
        clickFlags = command;
        before = keyEvents;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(!key(NSEventTypeFlagsChanged, kVK_RightCommand, command));
        assert(!key(NSEventTypeKeyDown, kVK_ANSI_W, command) && keyEvents == before);
        assert(!key(NSEventTypeFlagsChanged, kVK_Command, 0));
        [input releaseControl];
        // A rejected send must allow a second attempt on the same key or button.
        clickFlags = 0;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        int oldButtons = buttonEvents, oldKeys = keyEvents;
        failSend = true;
        assert(key(NSEventTypeKeyDown, kVK_ANSI_D, 0));
        assert(mouse(NSEventTypeRightMouseDown, 480, 360));
        failSend = false;
        assert(key(NSEventTypeKeyDown, kVK_ANSI_D, 0));
        assert(mouse(NSEventTypeRightMouseDown, 480, 360));
        assert(keyEvents == oldKeys + 2 && buttonEvents == oldButtons + 2);
        failSend = true;
        assert(key(NSEventTypeKeyUp, kVK_ANSI_D, 0));
        assert(mouse(NSEventTypeRightMouseUp, 480, 360));
        failSend = false;
        [input releaseControl];
        assert(keyEvents == oldKeys + 4 && buttonEvents == oldButtons + 4);
        assert(lastKey == 'D' && action == KEY_ACTION_UP && button == BUTTON_RIGHT);
        // A new capture and a change of mouse mode both start without a
        // known position. Only repeats of a successful send can be skipped.
        int sent = positions;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeMouseMoved, 480, 360) && positions == sent + 1);
        [input toggleRelative];
        [input toggleRelative];
        assert(mouse(NSEventTypeMouseMoved, 480, 360) && positions == sent + 2);
        assert(!mouse(NSEventTypeMouseMoved, 480, -1) && x == 1920 && y == 2159);
        assert(!mouse(NSEventTypeMouseMoved, 525, -2) && positions == sent + 3);
        assert(mouse(NSEventTypeMouseMoved, 480, 360) && positions == sent + 4);
        oldButtons = buttonEvents;
        failPosition = true;
        assert(mouse(NSEventTypeLeftMouseDown, 481, 360) && buttonEvents == oldButtons);
        failPosition = false;
        assert(mouse(NSEventTypeLeftMouseDown, 481, 360) && buttonEvents == oldButtons + 1);
        assert(x == 1924 && positions == sent + 6);
        assert(mouse(NSEventTypeLeftMouseDragged, 981, 0) && x == 3839 && y == 2159);
        assert(mouse(NSEventTypeLeftMouseDragged, 982, 0) && positions == sent + 7);
        failPosition = true;
        assert(mouse(NSEventTypeLeftMouseUp, 470, 360) && buttonEvents == oldButtons + 2);
        assert(action == BUTTON_ACTION_RELEASE);
        failPosition = false;
        [input releaseControl];
        assert(buttonEvents == oldButtons + 2);
        // A release rejected during focus loss must make it to the host
        // even if no more local input occurs.
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeRightMouseDown, 480, 360));
        assert(key(NSEventTypeKeyDown, kVK_ANSI_KeypadEnter, 0));
        failSend = true;
        window.focused = NO;
        [input releaseControl];
        oldButtons = buttonEvents;
        oldKeys = keyEvents;
        failSend = false;
        [input retryReleases];
        [input retryReleases];
        assert(buttonEvents == oldButtons + 1 && button == BUTTON_RIGHT);
        assert(keyEvents == oldKeys + 1 && lastKey == 0x0d && mods == MODIFIER_EXTENDED);
        // A re-press before the queue drains means the host should
        // continue holding the button and key until the new release.
        window.focused = YES;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(key(NSEventTypeKeyDown, kVK_ANSI_W, 0));
        failSend = true;
        assert(mouse(NSEventTypeLeftMouseUp, 480, 360));
        sent = positions;
        assert(mouse(NSEventTypeMouseMoved, 590, 360) && positions == sent);
        assert(key(NSEventTypeKeyUp, kVK_ANSI_W, 0));
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(key(NSEventTypeKeyDown, kVK_ANSI_W, 0));
        oldButtons = buttonEvents;
        oldKeys = keyEvents;
        failSend = false;
        [input retryReleases];
        assert(buttonEvents == oldButtons && keyEvents == oldKeys);
        [input releaseControl];
        assert(buttonEvents == oldButtons + 1 && keyEvents == oldKeys + 1);
        // Even if a slot opens just before the re-press, don't consume
        // it on an up while the new down might still be rejected.
        for (int relative = 0; relative <= 1; relative++) {
            assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
            if (relative) [input toggleRelative];
            assert(mouse(NSEventTypeRightMouseDown, 480, 360));
            assert(key(NSEventTypeFlagsChanged, kVK_RightShift, shift));
            assert(key(NSEventTypeKeyDown, kVK_ANSI_D, 0));
            failSend = true;
            assert(mouse(NSEventTypeRightMouseUp, 480, 360));
            assert(key(NSEventTypeKeyUp, kVK_ANSI_D, 0));
            assert(key(NSEventTypeFlagsChanged, kVK_RightShift, 0));
            oldButtons = buttonEvents;
            oldKeys = keyEvents;
            sent = positions;
            failSend = false;
            assert(mouse(NSEventTypeRightMouseDown, 540, 360));
            assert(key(NSEventTypeFlagsChanged, kVK_RightShift, shift));
            assert(key(NSEventTypeKeyDown, kVK_ANSI_D, 0));
            [input retryReleases];
            assert(buttonEvents == oldButtons && keyEvents == oldKeys && positions == sent);
            [input releaseControl];
            assert(buttonEvents == oldButtons + 1 && keyEvents == oldKeys + 2);
        }
        // When the left release is still blocked, neither another click
        // nor a right release can move the host pointer. Keep both ups.
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        failSend = true;
        assert(mouse(NSEventTypeLeftMouseUp, 480, 360));
        sent = positions;
        assert(mouse(NSEventTypeRightMouseDown, 525, 360));
        assert(positions == sent && button == BUTTON_LEFT && action == BUTTON_ACTION_RELEASE);
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360)); // Same hold.
        failSend = false;
        assert(mouse(NSEventTypeRightMouseDown, 480, 360));
        failSend = true;
        assert(mouse(NSEventTypeLeftMouseUp, 480, 360));
        assert(mouse(NSEventTypeRightMouseUp, 530, 360));
        assert(positions == sent);
        failSend = false;
        oldButtons = buttonEvents;
        [input retryReleases];
        assert(buttonEvents == oldButtons + 2 && action == BUTTON_ACTION_RELEASE);

        // A click must follow the pending modifier release, including when
        // the first attempt occurs before space is available.
        assert(key(NSEventTypeFlagsChanged, kVK_RightShift, shift));
        failSend = true;
        assert(key(NSEventTypeFlagsChanged, kVK_RightShift, 0));
        oldButtons = buttonEvents;
        assert(mouse(NSEventTypeRightMouseDown, 545, 360));
        assert(buttonEvents == oldButtons && positions == sent);
        oldKeys = keyEvents;
        failSend = false;
        assert(mouse(NSEventTypeRightMouseDown, 545, 360));
        assert(keyEvents == oldKeys + 1 && lastKey == 0xa1 && action == BUTTON_ACTION_PRESS);
        assert(mouse(NSEventTypeRightMouseUp, 545, 360));

        // Mouse-up may arrive before the next refresh. Suppress its
        // position only while a real release is still outstanding.
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeRightMouseDown, 480, 360));
        assert(key(NSEventTypeKeyDown, kVK_ANSI_W, 0));
        assert(key(NSEventTypeKeyDown, kVK_ANSI_D, 0));
        failSend = true;
        assert(key(NSEventTypeKeyUp, kVK_ANSI_W, 0));
        assert(key(NSEventTypeKeyUp, kVK_ANSI_D, 0));
        failSend = false;
        sent = positions;
        oldKeys = keyEvents;
        assert(key(NSEventTypeKeyDown, kVK_ANSI_W, 0));
        assert(mouse(NSEventTypeRightMouseUp, 520, 360) && positions == sent);
        assert(key(NSEventTypeKeyDown, kVK_ANSI_D, 0));
        assert(mouse(NSEventTypeLeftMouseUp, 565, 360) && positions == sent + 1 && x > 1920);
        [input retryReleases];
        assert(keyEvents == oldKeys);
        assert(key(NSEventTypeKeyUp, kVK_ANSI_W, 0));
        assert(key(NSEventTypeKeyUp, kVK_ANSI_D, 0));

        // A fresh Shift press and re-press of a still-held Option can
        // appear together. Only Shift should need a free queue slot.
        assert(key(NSEventTypeFlagsChanged, kVK_RightOption, alt));
        failSend = true;
        assert(key(NSEventTypeFlagsChanged, kVK_RightOption, 0));
        oldKeys = keyEvents;
        failSend = false;
        assert(key(NSEventTypeFlagsChanged, kVK_RightShift, shift | alt));
        [input retryReleases];
        assert(keyEvents == oldKeys + 1 && lastKey == 0xa1 && action == KEY_ACTION_DOWN);
        assert(mods == (MODIFIER_SHIFT | MODIFIER_ALT));
        [input releaseControl];
        assert(keyEvents == oldKeys + 3 && action == KEY_ACTION_UP);
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));

        // A jump across the picture boundary sends one last absolute
        // point. Motion and clicks wholly within a bar stay local.
        sent = positions;
        oldButtons = buttonEvents;
        // During the capture click or after a rejected press, AppKit
        // reports a drag and up even though the host holds no button.
        assert(!mouse(NSEventTypeLeftMouseDragged, 400, 45) && x == 1600 && y == 2159);
        assert(!mouse(NSEventTypeLeftMouseUp, 430, 40));
        assert(positions == sent + 1 && buttonEvents == oldButtons);
        failSend = true;
        assert(mouse(NSEventTypeRightMouseDown, 475, 350));
        failSend = false;
        oldButtons = buttonEvents;
        assert(!mouse(NSEventTypeRightMouseUp, 440, 660) && x == 1760 && y == 0);
        assert(buttonEvents == oldButtons);

        // AppKit can deliver the first drag or up beyond the entire window.
        [input releaseControl];
        sent = positions;
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(!mouse(NSEventTypeLeftMouseDragged, 420, -10) && x == 1680 && y == 2159);
        assert(!mouse(NSEventTypeLeftMouseUp, 485, -15));
        assert(positions == sent + 1 && buttonEvents == oldButtons);
        failSend = true;
        assert(mouse(NSEventTypeRightMouseDown, 475, 350));
        failSend = false;
        sent = positions;
        oldButtons = buttonEvents;
        assert(!mouse(NSEventTypeRightMouseUp, 980, 370) && x == 3839 && y == 1040);
        assert(!mouse(NSEventTypeRightMouseDown, 990, 380));
        assert(!mouse(NSEventTypeRightMouseUp, 990, 380));
        assert(positions == sent + 1 && buttonEvents == oldButtons);

        // A missed in-picture move invalidates deduplication, not the
        // cursor's location. The next exit can still reach the edge.
        failPosition = true;
        assert(mouse(NSEventTypeMouseMoved, 450, 350));
        failPosition = false;
        sent = positions;
        assert(!mouse(NSEventTypeMouseMoved, 450, 45) && x == 1800 && y == 2159);
        assert(positions == sent + 1);
        sent = positions;
        assert(!mouse(NSEventTypeMouseMoved, 400, 45) && positions == sent);
        assert(mouse(NSEventTypeMouseMoved, 480, 110) && y == 2080);
        assert(!mouse(NSEventTypeMouseMoved, 495, 60) && x == 1980 && y == 2159);
        assert(!mouse(NSEventTypeMouseMoved, 555, 50));
        assert(!mouse(NSEventTypeLeftMouseDown, 555, 50));
        assert(!mouse(NSEventTypeLeftMouseUp, 555, 50));
        assert(positions == sent + 2 && buttonEvents == oldButtons);
        assert(mouse(NSEventTypeMouseMoved, 480, 110) && positions == sent + 3);
        assert(mouse(NSEventTypeMouseMoved, 480, 610));
        assert(!mouse(NSEventTypeMouseMoved, 480, 660) && y == 0);

        // A drag can still follow the boundary, but releasing in a bar
        // must not start another exit on the next hover.
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        assert(mouse(NSEventTypeLeftMouseDragged, 400, 60) && x == 1600 && y == 2159);
        assert(mouse(NSEventTypeLeftMouseUp, 450, 60) && x == 1800 && action == BUTTON_ACTION_RELEASE);
        sent = positions;
        assert(!mouse(NSEventTypeMouseMoved, 480, 60) && positions == sent);

        // Never move the pointer past an unsent release.
        assert(mouse(NSEventTypeLeftMouseDown, 480, 360));
        failSend = true;
        assert(mouse(NSEventTypeLeftMouseUp, 480, 360));
        sent = positions;
        assert(!mouse(NSEventTypeMouseMoved, 480, 50) && positions == sent);
        failSend = false;
        [input retryReleases];
        assert(action == BUTTON_ACTION_RELEASE);
        assert(!mouse(NSEventTypeMouseMoved, 475, 50) && positions == sent);

        [window setContentSize:NSMakeSize(1440, 720)];
        assert(mouse(NSEventTypeMouseMoved, 120, 360));
        assert(!mouse(NSEventTypeMouseMoved, 50, 365) && x == 0);
        assert(mouse(NSEventTypeMouseMoved, 1280, 360));
        assert(!mouse(NSEventTypeMouseMoved, 1410, 355) && x == 3839);

        checkControllerRetries(input);
        // Ignoring gamepads covers both a connected device and a later
        // Bluetooth arrival, including across release and recapture.
        devices = @[attached];
        input = [[TestInput alloc] initWithWindow:window width:3840 height:2160 gamepads:NO];
        GCController *hotplug = [GCController controllerWithExtendedGamepad];
        int joins = arrivals, updates = reports;
        clickFlags = 0;
        for (int i = 0; i < 2; i++) {
            int oldKeys = keyEvents, oldPositions = positions;
            assert(mouse(NSEventTypeLeftMouseDown, 480, 360) && input.controlling);
            [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:hotplug];
            assert(!attached.extendedGamepad.valueChangedHandler && !hotplug.extendedGamepad.valueChangedHandler);
            assert(mouse(NSEventTypeMouseMoved, 540, 360) && positions == oldPositions + 1);
            assert(key(NSEventTypeKeyDown, kVK_ANSI_A, 0) && key(NSEventTypeKeyUp, kVK_ANSI_A, 0));
            assert(keyEvents == oldKeys + 2);
            [input releaseControl];
            [input retryReleases];
            assert(arrivals == joins && reports == updates);
        }
        puts("PASS: capture, drag, scroll, relative mouse, held modifiers, gamepad hotplug and focus release");
    }
}
