// Exercise the real bridge, batching and Moonlight queue. Hold the sender
// on its startup packet and count only what reaches the transport boundary.
#import "controllers.h"
#import "batch.h"
#import <GameController/GameController.h>
#import <objc/runtime.h>
#include <Limelight-internal.h>
#undef NDEBUG
#include <assert.h>

static dispatch_semaphore_t started, resumeSender, drained;
enum { QueueCapacity = 150 }; // MAX_QUEUED_INPUT_PACKETS in the pinned core
static int packets, count;
static char sequence[16];
static uint8_t type;
static uint16_t capabilities;

int observeInput(unsigned char *data, unsigned int length, uint8_t channel, uint32_t flags, bool more) {
    (void)flags; (void)more;
    NV_INPUT_HEADER header;
    assert(length >= sizeof(header));
    memcpy(&header, data, sizeof(header));
    if (header.magic == LE32(ENABLE_HAPTICS_MAGIC)) {
        dispatch_semaphore_signal(started);
        dispatch_semaphore_wait(resumeSender, DISPATCH_TIME_FOREVER);
        return 0;
    }
    if (channel == CTRL_CHANNEL_GAMEPAD_BASE) {
        assert(count < (int)sizeof(sequence) - 1);
        if (header.magic == LE32(SS_CONTROLLER_ARRIVAL_MAGIC)) {
            SS_CONTROLLER_ARRIVAL_PACKET packet;
            assert(length == sizeof(packet));
            memcpy(&packet, data, length);
            type = packet.type;
            capabilities = LE16(packet.capabilities);
            sequence[count++] = '+';
        } else {
            NV_MULTI_CONTROLLER_PACKET packet;
            assert(header.magic == LE32(MULTI_CONTROLLER_MAGIC) && length == sizeof(packet));
            memcpy(&packet, data, length);
            assert(!packet.controllerNumber && LE16(packet.activeGamepadMask) <= 1);
            assert(!packet.buttonFlags || LE16(packet.buttonFlags) == B_FLAG);
            sequence[count++] = !packet.activeGamepadMask ? '-' : packet.buttonFlags ? 'B' : '0';
        }
    } else assert(channel == CTRL_CHANNEL_KEYBOARD);
    if (++packets == QueueCapacity) dispatch_semaphore_signal(drained);
    return 0;
}

static BMControllers *start(BOOL sunshine) {
    started = dispatch_semaphore_create(0);
    resumeSender = dispatch_semaphore_create(0);
    drained = dispatch_semaphore_create(0);
    count = packets = 0;
    bm_input_reset();
    AppVersionQuad[3] = sunshine ? -1 : 0;
    assert(!initializeInputStream() && !startInputStream());
    dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
    BMControllers *controllers = [BMControllers new];
    [controllers start];
    return controllers;
}

static void finish(BMControllers *controllers, const char *expected) {
    [controllers stop];
    assert(!stopInputStream());
    destroyInputStream();
    sequence[count] = 0;
    if (strcmp(sequence, expected)) fprintf(stderr, "Expected %s, got %s\n", expected, sequence);
    assert(!strcmp(sequence, expected));
}

static void fillQueue(int freeSlots) {
    for (int i = 0; i < QueueCapacity - freeSlots; i++)
        assert(!bm_send_key('A', i % 2 ? KEY_ACTION_UP : KEY_ACTION_DOWN, 0));
}

int main(void) {
    @autoreleasepool {
        alarm(15);
        // Never attach handlers to a physical controller on the testing Mac.
        method_setImplementation(class_getClassMethod(GCController.class, @selector(controllers)),
            imp_implementationWithBlock(^NSArray *(id owner) { (void)owner; return @[]; }));
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        GCController *pad = [GCController controllerWithExtendedGamepad];
        __block NSString *category = @"Switch Pro Controller";
        method_setImplementation(class_getInstanceMethod(pad.class, @selector(productCategory)),
            imp_implementationWithBlock(^NSString *(id owner) { (void)owner; return category; }));
        for (int sunshine = 0; sunshine <= 1; sunshine++) {
            // A neutral controller disappears and comes back before the sender
            // can read its state. Consecutive axes may batch, a removal may not.
            BMControllers *controllers = start(sunshine);
            [center postNotificationName:GCControllerDidConnectNotification object:pad];
            for (int i = 0; i < 16; i++)
                assert(!LiSendMultiControllerEvent(0, 1, 0, 0, 0, i, 0, 0, 0));
            [center postNotificationName:GCControllerDidDisconnectNotification object:pad];
            [center postNotificationName:GCControllerDidConnectNotification object:pad];
            [controllers stop];
            dispatch_semaphore_signal(resumeSender);
            finish(controllers, sunshine ? "+0-+0-" : "0-0-");
            if (sunshine) assert(type == LI_CTYPE_NINTENDO && !capabilities);
        }

        // One free slot accepts the typed arrival but rejects the state.
        // Zero free slots reject both. Either way the user changes a button
        // before the retry, and Sunshine must see one arrival and that button.
        for (int freeSlots = 0; freeSlots <= 1; freeSlots++) {
            category = freeSlots ? @"Nintendo Switch Joy-Con (L/R)" : @"Other Pro Controller";
            BMControllers *controllers = start(YES);
            fillQueue(freeSlots);
            [center postNotificationName:GCControllerDidConnectNotification object:pad];
            [pad.extendedGamepad.buttonB setValue:1];
            dispatch_semaphore_signal(resumeSender);
            dispatch_semaphore_wait(drained, DISPATCH_TIME_FOREVER);
            [controllers retryPending];
            finish(controllers, "+B-");
            if (freeSlots) assert(type == LI_CTYPE_NINTENDO && !capabilities);
            else assert(type == LI_CTYPE_UNKNOWN && (capabilities & LI_CCAP_ANALOG_TRIGGERS));
            [pad.extendedGamepad.buttonB setValue:0];
        }
        // A failed join cancelled before the retry needs no removal.
        BMControllers *controllers = start(YES);
        fillQueue(0);
        [center postNotificationName:GCControllerDidConnectNotification object:pad];
        [center postNotificationName:GCControllerDidDisconnectNotification object:pad];
        dispatch_semaphore_signal(resumeSender);
        dispatch_semaphore_wait(drained, DISPATCH_TIME_FOREVER);
        [controllers retryPending];
        finish(controllers, "");
        puts("PASS: controller arrival, queue saturation and immediate reconnect");
    }
}
