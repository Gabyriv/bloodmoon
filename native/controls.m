#import "controls.h"
#import "controllers.h"
#import <Carbon/Carbon.h>
#include <Limelight.h>

#include "bloodmoon.h"
#include "batch.h"

@implementation BMInput {
    __weak NSWindow *_window;
    short _width, _height;
    BMControllers *_controllers;
    bloodmoon_Keyboard _keyboard;
    unsigned _buttons;
    bloodmoon_KeyEvent _keyUps[sizeof((bloodmoon_Keyboard){0}.down)];
    unsigned _pendingKeyUps;
    unsigned _buttonUps;
    BOOL _insidePicture;
    bloodmoon_HostPoint _lastPoint;
    NSTimeInterval _pointTime;
    bloodmoon_Motion _movement, _scroll;
}

- (instancetype)initWithWindow:(NSWindow *)window width:(short)width height:(short)height gamepads:(BOOL)gamepads {
    self = [super init];
    if (self) {
        _window = window;
        _width = width;
        _height = height;
        _lastPoint.x = -1;
        if (gamepads) _controllers = [BMControllers new];
    }
    return self;
}

- (BOOL)readyForInput {
    if (_buttonUps || _pendingKeyUps) [self retryReleases];
    return !_buttonUps && !_pendingKeyUps;
}

- (BOOL)key:(unsigned short)code down:(BOOL)down flags:(NSEventModifierFlags)flags repeat:(BOOL)repeat {
    bloodmoon_KeyEvent event = bm_key_event(&_keyboard, code, down, flags, repeat);
    if (!event.key) return event.handled;
    if (down && _keyUps[code].key) {
        // The host still holds this key. An up/down pair would lose the
        // new press if only one queue slot has become available.
        _keyUps[code].key = 0;
        _pendingKeyUps--;
        return event.handled;
    }
    if ((down && ![self readyForInput]) ||
        bm_send_key(event.key, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, event.modifiers)) {
        if (down) _keyboard.down[code] = 0;
        else {
            if (!_keyUps[code].key) _pendingKeyUps++;
            _keyUps[code] = event;
        }
    }
    return event.handled;
}

- (BOOL)key:(unsigned short)code down:(BOOL)down {
    return [self key:code down:down flags:0 repeat:NO];
}

- (void)releaseKeys {
    for (unsigned i = 0; i < sizeof(_keyboard.down); i++) {
        if (_keyboard.down[i]) [self key:i down:NO];
    }
}

- (BOOL)syncModifiers:(NSEventModifierFlags)flags changedKey:(int)code {
    bloodmoon_ModifierPlan plan = bm_sync_modifiers(&_keyboard, flags, code);
    if (plan.release) {
        [self releaseKeys];
        return NO;
    }
    const struct { unsigned short code; BOOL down; } keys[] = {
        {kVK_Shift, (plan.shift & 1) != 0}, {kVK_RightShift, (plan.shift & 2) != 0},
        {kVK_Control, (plan.control & 1) != 0}, {kVK_RightControl, (plan.control & 2) != 0},
        {kVK_Option, (plan.option & 1) != 0}, {kVK_RightOption, (plan.option & 2) != 0},
        {kVK_RightCommand, plan.command != 0}
    };
    size_t count = sizeof(keys) / sizeof(keys[0]);
    // One snapshot can contain several presses. Cancel all superseded
    // releases before a new press can flush any of them.
    if (_pendingKeyUps) {
        for (size_t i = 0; i < count; i++) {
            if (keys[i].down && _keyUps[keys[i].code].key) [self key:keys[i].code down:YES];
        }
    }
    for (size_t i = 0; i < count; i++) [self key:keys[i].code down:keys[i].down];
    if (code == kVK_CapsLock) {
        [self key:kVK_CapsLock down:YES];
        return [self key:kVK_CapsLock down:NO];
    }
    return plan.handled;
}

- (BOOL)position:(bloodmoon_HostPoint)point at:(NSTimeInterval)time {
    if (bm_repeat_point(&_lastPoint, &point, time - _pointTime)) return YES;
    if (LiSendMousePositionEvent(point.x, point.y, _width, _height)) {
        _lastPoint.x = -1;
        return NO;
    }
    _lastPoint = point;
    _pointTime = time;
    return YES;
}

- (void)button:(bloodmoon_ButtonChange)change down:(BOOL)down {
    if (bm_mouse_button(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, change.button)) {
        if (down) return;
        _buttonUps |= 1u << change.button;
    }
    _buttons = change.mask;
}

// A full input queue can reject an up even after accepting the down.
// Retain at most one release per control. Stop on the first rejection.
- (void)retryReleases {
    for (int i = BUTTON_LEFT; _buttonUps && i <= BUTTON_X2; i++) {
        if (!(_buttonUps & (1u << i))) continue;
        if (bm_mouse_button(BUTTON_ACTION_RELEASE, i)) return;
        _buttonUps &= ~(1u << i);
    }
    for (unsigned i = 0; _pendingKeyUps && i < sizeof(_keyboard.down); i++) {
        bloodmoon_KeyEvent key = _keyUps[i];
        if (!key.key) continue;
        if (bm_send_key(key.key, KEY_ACTION_UP, key.modifiers)) return;
        _keyUps[i].key = 0;
        _pendingKeyUps--;
    }
    [_controllers retryPending];
}

- (void)releaseButtons {
    for (unsigned i = 0; i < 5; i++) {
        bloodmoon_ButtonChange change = bm_button(_buttons, i, NO);
        if (change.button > 0) [self button:change down:NO];
    }
    _buttons = 0;
    _insidePicture = NO;
    _lastPoint.x = -1;
    _movement = _scroll = (bloodmoon_Motion){0};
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

- (void)setRawMotion:(BOOL)rawMotion {
    if (_rawMotion == rawMotion) return;
    _rawMotion = rawMotion;
    _movement = (bloodmoon_Motion){0};
}

- (void)moveRelative:(NSEvent *)event {
    // Stay on the same event stream as button transitions. Some devices
    // and synthesized events supply only the ordinary AppKit deltas.
    CGEventRef source = _rawMotion ? event.CGEvent : NULL;
    double dx = 0, dy = 0;
    if (source) {
        dx = CGEventGetDoubleValueField(source, kCGEventUnacceleratedPointerMovementX);
        dy = CGEventGetDoubleValueField(source, kCGEventUnacceleratedPointerMovementY);
    }
    if (!dx && !dy) {
        dx = event.deltaX;
        dy = event.deltaY;
    }
    bloodmoon_HostPoint delta = bm_motion(&_movement, dx, dy, NO, NO);
    if (delta.x || delta.y) LiSendMouseMoveEvent(delta.x, delta.y);
}

- (void)releaseControl {
    if (!_controlling) return;
    [_controllers stop];
    [self retryReleases];
    if (_relative) [self toggleRelative];
    else [self releaseButtons];
    [self releaseKeys];
    _keyboard = (bloodmoon_Keyboard){0};
    _window.acceptsMouseMovedEvents = NO;
    _controlling = NO;
}

- (BOOL)handleEvent:(NSEvent *)event {
    if (event.window != _window || !_window.keyWindow || !NSApp.active) return NO;
    switch (event.type) {
        case NSEventTypeFlagsChanged:
            return _controlling && [self syncModifiers:event.modifierFlags changedKey:event.keyCode];
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp:
            return _controlling && [self key:event.keyCode down:event.type == NSEventTypeKeyDown
                                          flags:event.modifierFlags repeat:event.isARepeat];
        default: break;
    }

    bloodmoon_HostPoint pos = {0};
    if (!_relative) {
        NSView *view = _window.contentView;
        NSPoint p = [view convertPoint:event.locationInWindow fromView:nil];
        BOOL wasInside = _insidePicture;
        // A drag or release can cross the bar and the window in one event.
        pos = NSPointInRect(p, view.bounds)
            ? bm_host_point(p.x, p.y, NSWidth(view.bounds), NSHeight(view.bounds), _width, _height, NO)
            : (bloodmoon_HostPoint){.x = -1};
        // Physical location is independent of the last successful send.
        _insidePicture = pos.x >= 0;
        if (!_insidePicture) {
            // The capture click and a rejected press can produce a local
            // drag or up without a corresponding button held on the PC.
            const NSEventMask exits = NSEventMaskMouseMoved |
                NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged |
                NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp;
            BOOL leaving = _controlling && wasInside && (exits & NSEventMaskFromType(event.type));
            if (_buttons || leaving) {
                pos = bm_host_point(p.x, p.y, NSWidth(view.bounds), NSHeight(view.bounds), _width, _height, YES);
            }
            if (!_buttons || pos.x < 0) {
                if (pos.x >= 0 && [self readyForInput]) [self position:pos at:event.timestamp];
                _lastPoint.x = -1;
                return NO;
            }
        }
    }
    if (!_controlling) {
        if (event.type != NSEventTypeLeftMouseDown) return NO;
        _controlling = YES;
        [self syncModifiers:event.modifierFlags changedKey:-1];
        _window.acceptsMouseMovedEvents = YES;
        [_controllers start];
        return YES; // The first click only takes control.
    }

    switch (event.type) {
        case NSEventTypeMouseMoved:
        case NSEventTypeLeftMouseDragged:
        case NSEventTypeRightMouseDragged:
        case NSEventTypeOtherMouseDragged:
            if (![self readyForInput]) return YES;
            if (_relative) {
                [self moveRelative:event];
            } else {
                [self position:pos at:event.timestamp];
            }
            return YES;
        case NSEventTypeScrollWheel: {
            if (![self readyForInput]) return YES;
            bloodmoon_HostPoint delta = bm_motion(&_scroll, event.scrollingDeltaX, event.scrollingDeltaY,
                                                  YES, event.hasPreciseScrollingDeltas);
            if (delta.y) LiSendHighResScrollEvent(delta.y);
            if (delta.x) LiSendHighResHScrollEvent(delta.x);
            return YES;
        }
        case NSEventTypeLeftMouseDown: case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown:
        case NSEventTypeLeftMouseUp: case NSEventTypeRightMouseUp: case NSEventTypeOtherMouseUp: {
            NSUInteger i;
            if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeLeftMouseUp) i = 0;
            else if (event.type == NSEventTypeRightMouseDown || event.type == NSEventTypeRightMouseUp) i = 1;
            else if (event.buttonNumber >= 2) i = event.buttonNumber;
            else return NO;
            BOOL down = event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
                        event.type == NSEventTypeOtherMouseDown;
            bloodmoon_ButtonChange change = bm_button(_buttons, i, down);
            if (change.button <= 0) return change.button == 0;
            // Coalesce a re-press before retrying the old release or
            // spending the last queue slot on an absolute position.
            unsigned bit = 1u << change.button;
            if (down && (_buttonUps & bit)) {
                _buttonUps &= ~bit;
                _buttons = change.mask;
                return YES;
            }
            // No new position or click may overtake a rejected up. Still
            // deliver (or retain) another button's release at this point.
            if (down && ![self readyForInput]) return YES;
            // Never press at a stale coordinate or strand a held button if
            // the position could not be queued.
            if (!_relative && !_buttonUps && !_pendingKeyUps) {
                if (![self position:pos at:event.timestamp] && down) return YES;
            }
            [self button:change down:down];
            if (!_insidePicture && !_buttons) _lastPoint.x = -1;
            return YES;
        }
        default: return NO;
    }
}
@end
