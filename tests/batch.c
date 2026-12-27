#include "batch.h"
#include <Limelight.h>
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
    assert(!bm_move_mouse(10, -2));
}
static void rejected(void) {
    result = -1;
    assert(bm_mouse_button(BUTTON_ACTION_RELEASE, BUTTON_LEFT) == -1);
    result = 0;
}
static void checkWait(void (*event)(void), unsigned expected) {
    duringWait = event;
    waits = 0;
    bm_input_wait(1);
    assert(!duringWait && waits == expected && !delay);
}

int main(void) {
    assert(!bm_move_mouse(10, -2));
    checkWait(NULL, 1);
    checkWait(rejected, 2); // A spurious wake can't restart the full timer.
    assert(!signals);
    checkWait(drag, 1); // The button ended the old batch despite new motion.
    assert(signals == 1);
    checkWait(NULL, 1);
    assert(!bm_mouse_button(BUTTON_ACTION_RELEASE, BUTTON_LEFT));
    assert(signals == 2);
    checkWait(NULL, 0); // The button was queued before the sender could wait.
    assert(!bm_position_mouse(8, 2, 1920, 1080));
    checkWait(NULL, 1);
    bm_input_wait(10);
    assert(delay == 10);
    bm_input_wait(50);
    assert(delay == 50);
    puts("PASS: mouse batching across clicks, drag, backpressure and text delays");
}
