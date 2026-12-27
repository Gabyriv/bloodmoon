#include "batch.h"
#include <Limelight-internal.h>
#undef NDEBUG
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <time.h>

// Inject input exactly when the sender would sleep, independent of how
// quickly a test machine can schedule a second thread within one ms.
static uint64_t now;
static unsigned waits, signals;
static int result;
static uint32_t delay;
static void (*duringWait)(void);
static bool immediate;
static NV_MOUSE_BUTTON_PACKET packet;
static NV_KEYBOARD_PACKET key;

int sendInputPacketOnControlStream(unsigned char *data, unsigned int length, uint8_t channel, uint32_t flags, bool more) {
    if (channel == CTRL_CHANNEL_MOUSE) {
        assert(data == (unsigned char *)&packet && length == sizeof(packet));
        assert(flags == 1 && more);
    } else {
        assert(channel == CTRL_CHANNEL_KEYBOARD && data == (unsigned char *)&key);
        assert(length == sizeof(key) && flags == 1 && !more);
    }
    return -11;
}
static void dispatch(uint32_t magic) {
    packet.header.magic = LE32(magic);
    assert(bm_send_input((unsigned char *)&packet, sizeof(packet), CTRL_CHANNEL_MOUSE, 1, true) == -11);
}
static void dispatchKey(uint32_t magic) {
    key.header.magic = LE32(magic);
    assert(bm_send_input((unsigned char *)&key, sizeof(key), CTRL_CHANNEL_KEYBOARD, 1, false) == -11);
}

int LiSendMouseMoveEvent(short dx, short dy) {
    assert(dx == 10 && dy == -2);
    return result;
}
int LiSendMousePositionEvent(short x, short y, short width, short height) {
    assert(x == 8 && y == 2 && width == 1920 && height == 1080);
    return result;
}
int LiSendMouseButtonEvent(char action, int button) {
    assert((action == BUTTON_ACTION_PRESS || action == BUTTON_ACTION_RELEASE) && button == BUTTON_LEFT);
    if (immediate) dispatch(MOUSE_BUTTON_DOWN_EVENT_MAGIC);
    return result;
}
int LiSendKeyboardEvent(short code, char action, char modifiers) {
    assert(code == 0x57 && modifiers == MODIFIER_SHIFT);
    assert(action == KEY_ACTION_DOWN || action == KEY_ACTION_UP);
    if (immediate) dispatchKey(action == KEY_ACTION_UP ? KEY_UP_EVENT_MAGIC : KEY_DOWN_EVENT_MAGIC);
    return result;
}
void PltSleepMs(uint32_t ms) { delay = ms; }
uint64_t test_clock(clockid_t id) {
    assert(id == CLOCK_UPTIME_RAW);
    return now;
}
int test_signal(pthread_cond_t *cond) {
    (void)cond;
    signals++;
    return 0;
}
int test_wait(pthread_cond_t *cond, pthread_mutex_t *lock, const struct timespec *left) {
    (void)cond;
    assert(left->tv_sec == 0 && left->tv_nsec == (waits ? 750000 : 1000000));
    waits++;
    if (!duringWait) return ETIMEDOUT;
    assert(!pthread_mutex_unlock(lock));
    duringWait();
    duringWait = NULL;
    now += 250000;
    assert(!pthread_mutex_lock(lock));
    return 0;
}

static void drag(void) {
    assert(!bm_mouse_button(BUTTON_ACTION_PRESS, BUTTON_LEFT));
    assert(!LiSendMouseMoveEvent(10, -2));
}
static void keyDown(void) {
    assert(!bm_send_key(0x57, KEY_ACTION_DOWN, MODIFIER_SHIFT));
    assert(!LiSendMouseMoveEvent(10, -2));
}
static void rejected(void) {
    result = -1;
    assert(bm_mouse_button(BUTTON_ACTION_RELEASE, BUTTON_LEFT) == -1);
    assert(bm_send_key(0x57, KEY_ACTION_UP, MODIFIER_SHIFT) == -1);
    result = 0;
}
static void checkWait(void (*event)(void), unsigned expected) {
    duringWait = event;
    waits = 0;
    bm_input_wait(1);
    assert(!duringWait && waits == expected && !delay);
}

int main(void) {
    assert(!LiSendMouseMoveEvent(10, -2));
    checkWait(NULL, 1);
    checkWait(rejected, 2); // A spurious wake can't restart the full timer.
    assert(!signals);
    checkWait(drag, 1); // The button ended the old batch despite new motion.
    assert(signals == 1);
    dispatch(MOUSE_BUTTON_DOWN_EVENT_MAGIC);
    checkWait(NULL, 1);
    assert(!bm_mouse_button(BUTTON_ACTION_RELEASE, BUTTON_LEFT));
    assert(signals == 2);
    result = -1;
    assert(LiSendMousePositionEvent(8, 2, 1920, 1080) == -1);
    result = 0;
    checkWait(NULL, 0); // A rejected move can't reopen the closed batch.
    drag(); // Two buttons queued, both followed by motion before the wait.
    assert(!LiSendMousePositionEvent(8, 2, 1920, 1080));
    checkWait(NULL, 0);
    dispatch(MOUSE_BUTTON_UP_EVENT_MAGIC);
    dispatch(KEY_DOWN_EVENT_MAGIC); // Wrong channel and packet size.
    checkWait(NULL, 0);
    dispatch(MOUSE_BUTTON_DOWN_EVENT_MAGIC);
    checkWait(NULL, 1);
    immediate = true; // Dispatch before the submission call returns.
    drag();
    keyDown();
    immediate = false;
    checkWait(NULL, 1);
    checkWait(keyDown, 1);
    checkWait(NULL, 0);
    dispatchKey(UTF8_TEXT_EVENT_MAGIC);
    checkWait(NULL, 0);
    drag();
    dispatchKey(KEY_DOWN_EVENT_MAGIC);
    checkWait(NULL, 0); // The button is still queued.
    assert(!bm_send_key(0x57, KEY_ACTION_UP, MODIFIER_SHIFT));
    dispatch(MOUSE_BUTTON_DOWN_EVENT_MAGIC);
    checkWait(NULL, 0); // The release must wake the sender too.
    dispatchKey(KEY_UP_EVENT_MAGIC);
    checkWait(NULL, 1);
    drag();
    keyDown();
    checkWait(NULL, 0);
    bm_input_reset(); // The session closed before the sender drained.
    checkWait(NULL, 1);
    bm_input_wait(10);
    assert(delay == 10);
    bm_input_wait(50);
    assert(delay == 50);
    puts("PASS: mouse batching across clicks, keys, drag, backpressure and text delays");
}
