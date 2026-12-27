#include "batch.h"
#include <PlatformThreads.h>
#include <pthread.h>
#include <time.h>

// Moonlight has one input sender. It stops adding movement to a packet
// when a button is queued, so waiting for more motion then delays the
// click without saving a packet. Never hold this lock inside Moonlight.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static bool closed;
static uint64_t buttons;

static void beginMotion(void) {
    pthread_mutex_lock(&lock);
    closed = false;
    pthread_mutex_unlock(&lock);
}

int bm_move_mouse(short dx, short dy) {
    beginMotion();
    return LiSendMouseMoveEvent(dx, dy);
}

int bm_position_mouse(short x, short y, short width, short height) {
    beginMotion();
    return LiSendMousePositionEvent(x, y, width, height);
}

int bm_mouse_button(char action, int button) {
    int result = LiSendMouseButtonEvent(action, button);
    if (!result) {
        pthread_mutex_lock(&lock);
        closed = true;
        buttons++;
        pthread_cond_signal(&changed);
        pthread_mutex_unlock(&lock);
    }
    return result;
}

void bm_input_wait(uint32_t ms) {
    // Preserve the longer text input delays in InputStream.c.
    if (ms != 1) {
        PltSleepMs(ms);
        return;
    }

    pthread_mutex_lock(&lock);
    // A button can arrive just before the wait. If more motion follows
    // it while asleep, the counter still marks the original batch closed.
    uint64_t before = buttons;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t deadline = now + 1000000;
    while (!closed && buttons == before && now < deadline) {
        struct timespec left = {.tv_nsec = (long)(deadline - now)};
        if (pthread_cond_timedwait_relative_np(&changed, &lock, &left)) break;
        now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
    pthread_mutex_unlock(&lock);
}
