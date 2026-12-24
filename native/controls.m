#import "controls.h"
#import "controllers.h"
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include <Limelight.h>

// Implemented in src/input.blood.
typedef struct { int16_t x, y; } HostPoint;
extern HostPoint bm_host_point(double x, double y, double width, double height, int32_t dragging);
extern uint16_t bm_virtual_key(uint16_t code);

static const int mouseButtons[] = {BUTTON_LEFT, BUTTON_RIGHT, BUTTON_MIDDLE, BUTTON_X1, BUTTON_X2};

// Preserve subpixel trackpad motion until it amounts to a protocol unit.
static int16_t accumulate(double *remainder, double delta) {
    double value = *remainder + delta;
    *remainder = value - trunc(value);
    return (int16_t)fmax(INT16_MIN, fmin(INT16_MAX, value));
}

static BOOL sideDown(NSEventModifierFlags flags, NSEventModifierFlags combined,
                     BOOL left, unsigned leftMask, unsigned rightMask) {
    if (!(flags & combined)) return NO;
    if (!(flags & (leftMask | rightMask))) return YES;
    return (flags & (left ? leftMask : rightMask)) != 0;
}

@implementation BMInput {
    __weak NSWindow *_window;
    BMControllers *_controllers;
    BOOL _keys[128];
    unsigned _buttons;
    double _moveX, _moveY, _scrollX, _scrollY;
}

- (instancetype)initWithWindow:(NSWindow *)window {
    self = [super init];
    if (self) _window = window;
    return self;
}

- (char)modifiers {
    return ((_keys[kVK_Shift] || _keys[kVK_RightShift]) ? MODIFIER_SHIFT : 0) |
           ((_keys[kVK_Control] || _keys[kVK_RightControl]) ? MODIFIER_CTRL : 0) |
           ((_keys[kVK_Option] || _keys[kVK_RightOption]) ? MODIFIER_ALT : 0) |
           (_keys[kVK_RightCommand] ? MODIFIER_META : 0);
}

- (BOOL)key:(unsigned short)code down:(BOOL)down {
    uint16_t key = bm_virtual_key(code);
    if (!key || code >= sizeof(_keys) / sizeof(_keys[0])) return NO;
    if (_keys[code] == down) return YES;
    _keys[code] = down;
    char modifiers = self.modifiers | (key & 0x100 ? MODIFIER_EXTENDED : 0);
    if (LiSendKeyboardEvent(key & 0xff, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, modifiers))
        _keys[code] = !down;
    return YES;
}

- (void)releaseKeys {
    for (unsigned i = 0; i < 128; i++) {
        if (_keys[i]) [self key:i down:NO];
    }
}

- (BOOL)flagsChanged:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags;
    unsigned short code = event.keyCode;
    // Command shortcuts can suppress keyUp, and their other modifiers should
    // stay local too. Right Command alone is the host's Windows key.
    if (code == kVK_Command || (flags & NX_DEVICELCMDKEYMASK)) {
        [self releaseKeys];
        return NO;
    }
    // The aggregate flag stays set when just one side is released.
    switch (code) {
        case kVK_CapsLock:
            [self key:code down:YES];
            return [self key:code down:NO];
        case kVK_RightCommand:
            if (flags & NX_DEVICERCMDKEYMASK) return [self key:code down:YES];
            [self releaseKeys];
            return YES;
        case kVK_Shift: case kVK_RightShift:
            return [self key:code down:sideDown(flags, NSEventModifierFlagShift, code == kVK_Shift,
                                                 NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK)];
        case kVK_Control: case kVK_RightControl:
            return [self key:code down:sideDown(flags, NSEventModifierFlagControl, code == kVK_Control,
                                                 NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK)];
        case kVK_Option: case kVK_RightOption:
            return [self key:code down:sideDown(flags, NSEventModifierFlagOption, code == kVK_Option,
                                                 NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK)];
        default: return NO;
    }
}

- (void)releaseButtons {
    for (unsigned i = 0; i < sizeof(mouseButtons) / sizeof(mouseButtons[0]); i++) {
        if (_buttons & (1u << i)) LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, mouseButtons[i]);
    }
    _buttons = 0;
    _moveX = _moveY = _scrollX = _scrollY = 0;
}

- (BOOL)lockCursor {
    if (CGAssociateMouseAndMouseCursorPosition(false) != kCGErrorSuccess) return NO;
    // Anchor inside our window even when invoked from the menu bar.
    NSRect bounds = _window.contentView.bounds;
    NSPoint center = [_window convertPointToScreen:NSMakePoint(NSMidX(bounds), NSMidY(bounds))];
    center.y = NSMaxY(NSScreen.screens.firstObject.frame) - center.y;
    if (CGWarpMouseCursorPosition(center) != kCGErrorSuccess) {
        CGAssociateMouseAndMouseCursorPosition(true);
        return NO;
    }
    [NSCursor hide];
    return YES;
}

- (void)unlockCursor {
    CGAssociateMouseAndMouseCursorPosition(true);
    [NSCursor unhide];
}

- (void)toggleRelative {
    if (!_controlling) return;
    [self releaseButtons];
    if (_relative) {
        [self unlockCursor];
        _relative = NO;
    } else {
        _relative = [self lockCursor];
        if (!_relative) fprintf(stderr, "Could not capture the pointer. Using absolute motion.\n");
    }
}

- (void)releaseControl {
    if (!_controlling) return;
    if (_relative) [self toggleRelative];
    else [self releaseButtons];
    [self releaseKeys];
    memset(_keys, 0, sizeof(_keys));
    [_controllers stop];
    _controllers = nil;
    _window.acceptsMouseMovedEvents = NO;
    _controlling = NO;
}

- (BOOL)handleEvent:(NSEvent *)event {
    if (event.window != _window || !_window.keyWindow || !NSApp.active) return NO;
    switch (event.type) {
        case NSEventTypeFlagsChanged:
            return _controlling && [self flagsChanged:event];
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp:
            if (!_controlling || ((event.modifierFlags & NSEventModifierFlagCommand) &&
                                   !_keys[kVK_RightCommand])) return NO;
            return event.isARepeat || [self key:event.keyCode down:event.type == NSEventTypeKeyDown];
        default: break;
    }

    HostPoint pos = {0};
    if (!_relative) {
        NSView *view = _window.contentView;
        NSPoint p = [view convertPoint:event.locationInWindow fromView:nil];
        if (!_buttons && !NSPointInRect(p, view.bounds)) return NO;
        pos = bm_host_point(p.x, p.y, NSWidth(view.bounds), NSHeight(view.bounds), _buttons != 0);
        if (pos.x < 0) return NO;
    }
    if (!_controlling) {
        if (event.type != NSEventTypeLeftMouseDown) return NO;
        _controlling = YES;
        _window.acceptsMouseMovedEvents = YES;
        _controllers = [BMControllers new];
        [_controllers start];
        return YES; // The first click only takes control.
    }

    switch (event.type) {
        case NSEventTypeMouseMoved:
        case NSEventTypeLeftMouseDragged:
        case NSEventTypeRightMouseDragged:
        case NSEventTypeOtherMouseDragged:
            if (_relative) {
                short x = accumulate(&_moveX, event.deltaX);
                short y = accumulate(&_moveY, event.deltaY);
                if (x || y) LiSendMouseMoveEvent(x, y);
            } else {
                LiSendMousePositionEvent(pos.x, pos.y, 1920, 1080);
            }
            return YES;
        case NSEventTypeScrollWheel: {
            double scale = event.hasPreciseScrollingDeltas ? 3 : 120;
            short y = accumulate(&_scrollY, event.scrollingDeltaY * scale);
            short x = accumulate(&_scrollX, -event.scrollingDeltaX * scale);
            if (y) LiSendHighResScrollEvent(y);
            if (x) LiSendHighResHScrollEvent(x);
            return YES;
        }
        case NSEventTypeLeftMouseDown: case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown:
        case NSEventTypeLeftMouseUp: case NSEventTypeRightMouseUp: case NSEventTypeOtherMouseUp: {
            NSUInteger i;
            if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeLeftMouseUp) i = 0;
            else if (event.type == NSEventTypeRightMouseDown || event.type == NSEventTypeRightMouseUp) i = 1;
            else if (event.buttonNumber >= 2) i = event.buttonNumber;
            else return NO;
            if (i >= sizeof(mouseButtons) / sizeof(mouseButtons[0])) return NO;
            BOOL down = event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
                        event.type == NSEventTypeOtherMouseDown;
            unsigned bit = 1u << i;
            if (!!(_buttons & bit) == down) return YES;
            if (!_relative) LiSendMousePositionEvent(pos.x, pos.y, 1920, 1080);
            if (!LiSendMouseButtonEvent(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, mouseButtons[i]))
                _buttons ^= bit;
            return YES;
        }
        default: return NO;
    }
}
@end
