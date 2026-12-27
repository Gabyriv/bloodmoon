#import "controllers.h"
#import <GameController/GameController.h>
#include <Limelight.h>

#include "bloodmoon.h"

static uint32_t buttons(GCExtendedGamepad *pad, bool supported) {
    uint32_t flags = 0;
#define MAP(button, bit) if (supported ? pad.button != nil : pad.button.isPressed) flags |= bit
    MAP(buttonA, A_FLAG);
    MAP(buttonB, B_FLAG);
    MAP(buttonX, X_FLAG);
    MAP(buttonY, Y_FLAG);
    MAP(dpad.up, UP_FLAG);
    MAP(dpad.down, DOWN_FLAG);
    MAP(dpad.left, LEFT_FLAG);
    MAP(dpad.right, RIGHT_FLAG);
    MAP(leftShoulder, LB_FLAG);
    MAP(rightShoulder, RB_FLAG);
    MAP(leftThumbstickButton, LS_CLK_FLAG);
    MAP(rightThumbstickButton, RS_CLK_FLAG);
    MAP(buttonMenu, PLAY_FLAG);
    MAP(buttonOptions, BACK_FLAG);
    MAP(buttonHome, SPECIAL_FLAG);
#undef MAP
    return flags;
}

static uint8_t controllerType(GCExtendedGamepad *pad) {
    if ([pad isKindOfClass:GCXboxGamepad.class]) return LI_CTYPE_XBOX;
    if ([pad isKindOfClass:GCDualShockGamepad.class] || [pad isKindOfClass:GCDualSenseGamepad.class])
        return LI_CTYPE_PS;
    return LI_CTYPE_UNKNOWN;
}

// Sunshine indexes the controller mask by slot. Never move another player's
// controller when one disconnects. All handling runs on the main queue.
enum { Slots = 16 };

@implementation BMControllers {
    GCController *_devices[Slots];
    uint16_t _mask, _joining, _pending;
    id _connected, _disconnected;
}

// A rejected update may be the last event from this device. Remember
// which slots need work and sample the current controls on each retry.
- (BOOL)sendSlot:(int)slot {
    uint16_t bit = 1u << slot;
    if ((_pending & bit) && !(_mask & bit)) {
        // Finish removing the old controller before reusing its slot.
        if (LiSendMultiControllerEvent(slot, _mask, 0, 0, 0, 0, 0, 0, 0)) return NO;
        _pending &= ~bit;
    }
    GCExtendedGamepad *pad = _devices[slot].extendedGamepad;
    if (!pad) return YES;
    if (_joining & bit) {
        if (LiSendControllerArrivalEvent(slot, _mask | bit, controllerType(pad), buttons(pad, true),
                                         LI_CCAP_ANALOG_TRIGGERS)) return NO;
        _joining &= ~bit;
        _mask |= bit;
    }
    int error = LiSendMultiControllerEvent(slot, _mask, buttons(pad, false),
        bm_trigger(pad.leftTrigger.value), bm_trigger(pad.rightTrigger.value),
        bm_stick(pad.leftThumbstick.xAxis.value), bm_stick(pad.leftThumbstick.yAxis.value),
        bm_stick(pad.rightThumbstick.xAxis.value), bm_stick(pad.rightThumbstick.yAxis.value));
    if (error) _pending |= bit;
    else _pending &= ~bit;
    return !error;
}

- (void)retryPending {
    uint16_t work = _joining | _pending;
    for (int i = 0; work && i < Slots; i++) {
        if ((work & (1u << i)) && ![self sendSlot:i]) return;
    }
}

- (void)connect:(GCController *)device {
    GCExtendedGamepad *pad = device.extendedGamepad;
    if (!_connected || !pad) return;
    for (int i = 0; i < Slots; i++) {
        if (_devices[i] == device) return;
    }
    bloodmoon_GamepadSlot arrival = bm_join_gamepad(_mask | _joining);
    int slot = arrival.index;
    if (slot < 0) return;
    _joining |= 1u << slot;
    _devices[slot] = device;
    __weak BMControllers *owner = self;
    pad.valueChangedHandler = ^(GCExtendedGamepad *current, GCControllerElement *element) {
        (void)element;
        BMControllers *strong = owner;
        if (strong && strong->_devices[slot].extendedGamepad == current) [strong sendSlot:slot];
    };
    [self sendSlot:slot];
}

- (void)removeSlot:(int)slot {
    _devices[slot].extendedGamepad.valueChangedHandler = nil;
    _devices[slot] = nil;
    uint16_t bit = 1u << slot;
    _mask &= ~bit;
    _joining &= ~bit;
    _pending |= bit;
    [self sendSlot:slot];
}

- (void)disconnect:(GCController *)device {
    if (!device) return;
    for (int i = 0; i < Slots; i++) {
        if (_devices[i] == device) [self removeSlot:i];
    }
}

- (void)start {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __weak BMControllers *owner = self;
    _connected = [center addObserverForName:GCControllerDidConnectNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { [owner connect:note.object]; }];
    _disconnected = [center addObserverForName:GCControllerDidDisconnectNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { [owner disconnect:note.object]; }];
    for (GCController *device in GCController.controllers) [self connect:device];
}

- (void)stop {
    if (!_connected) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:_connected];
    [center removeObserver:_disconnected];
    _connected = _disconnected = nil;
    for (int i = 0; i < Slots; i++) {
        if (_devices[i]) [self removeSlot:i];
    }
}
@end
