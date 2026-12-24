#import "controllers.h"
#import <GameController/GameController.h>
#include <Limelight.h>

extern int16_t bm_stick(float value);
extern uint8_t bm_trigger(float value);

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
    uint16_t _mask;
    id _connected, _disconnected;
}

- (void)send:(GCExtendedGamepad *)pad at:(int)slot {
    if (_devices[slot].extendedGamepad != pad) return;
    LiSendMultiControllerEvent(slot, _mask, buttons(pad, false),
        bm_trigger(pad.leftTrigger.value), bm_trigger(pad.rightTrigger.value),
        bm_stick(pad.leftThumbstick.xAxis.value), bm_stick(pad.leftThumbstick.yAxis.value),
        bm_stick(pad.rightThumbstick.xAxis.value), bm_stick(pad.rightThumbstick.yAxis.value));
}

- (void)connect:(GCController *)device {
    GCExtendedGamepad *pad = device.extendedGamepad;
    if (!_connected || !pad) return;
    int slot = -1;
    for (int i = 0; i < Slots; i++) {
        if (_devices[i] == device) return;
        if (!_devices[i] && slot < 0) slot = i;
    }
    if (slot < 0) return;
    uint16_t mask = _mask | (1u << slot);
    if (LiSendControllerArrivalEvent(slot, mask, controllerType(pad), buttons(pad, true),
                                     LI_CCAP_ANALOG_TRIGGERS)) return;
    _mask = mask;
    _devices[slot] = device;
    __weak BMControllers *owner = self;
    pad.valueChangedHandler = ^(GCExtendedGamepad *current, GCControllerElement *element) {
        (void)element;
        [owner send:current at:slot];
    };
    [self send:pad at:slot];
}

- (void)removeSlot:(int)slot {
    _devices[slot].extendedGamepad.valueChangedHandler = nil;
    _devices[slot] = nil;
    _mask &= ~(1u << slot);
    LiSendMultiControllerEvent(slot, _mask, 0, 0, 0, 0, 0, 0, 0);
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
