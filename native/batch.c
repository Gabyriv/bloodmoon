#include "batch.h"
#include <Limelight-internal.h>
#include <pthread.h>
#include <string.h>
#include <time.h>

// Moonlight has one input sender. A mouse batching wait also delays
// queued clicks and keystrokes. Never hold this lock inside Moonlight.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int pending;

// Called before LiStartConnection, after the previous sender has stopped.
void bm_input_reset(void) {
    pthread_mutex_lock(&lock);
    pending = 0;
    pthread_mutex_unlock(&lock);
}

static int wake_sender(int result) {
    if (!result) {
        pthread_mutex_lock(&lock);
        pending++;
        pthread_cond_signal(&changed);
        pthread_mutex_unlock(&lock);
    }
    return result;
}

int bm_mouse_button(char action, int button) {
    return wake_sender(LiSendMouseButtonEvent(action, button));
}

int bm_send_key(short key, char action, char modifiers) {
    return wake_sender(LiSendKeyboardEvent(key, action, modifiers));
}

// A subsequent move can join an earlier packet, even after a key was
// queued. Retire each event only when it reaches the control stream.
static bool is_transition(const unsigned char *data, unsigned int length, uint8_t channel) {
    bool mouse = channel == CTRL_CHANNEL_MOUSE && length == sizeof(NV_MOUSE_BUTTON_PACKET);
    bool key = channel == CTRL_CHANNEL_KEYBOARD && length == sizeof(NV_KEYBOARD_PACKET);
    if (!mouse && !key) return false;
    NV_INPUT_HEADER header;
    memcpy(&header, data, sizeof(header));
    if (mouse) {
        return header.magic == LE32(MOUSE_BUTTON_DOWN_EVENT_MAGIC) ||
               header.magic == LE32(MOUSE_BUTTON_UP_EVENT_MAGIC);
    }
    return header.magic == LE32(KEY_DOWN_EVENT_MAGIC) || header.magic == LE32(KEY_UP_EVENT_MAGIC);
}

int bm_send_input(unsigned char *data, unsigned int length, uint8_t channel, uint32_t flags, bool more) {
    if (is_transition(data, length, channel)) {
        pthread_mutex_lock(&lock);
        // If dispatch beats the producer back from Moonlight, the
        // balance can briefly be negative. The event is already out.
        pending--;
        pthread_mutex_unlock(&lock);
    }
    return sendInputPacketOnControlStream(data, length, channel, flags, more);
}

void bm_input_wait(uint32_t ms) {
    // Preserve the longer text input delays in InputStream.c.
    if (ms != 1) {
        PltSleepMs(ms);
        return;
    }

    pthread_mutex_lock(&lock);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t deadline = now + 1000000;
    while (pending <= 0 && now < deadline) {
        struct timespec left = {.tv_nsec = (long)(deadline - now)};
        if (pthread_cond_timedwait_relative_np(&changed, &lock, &left)) break;
        now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
    pthread_mutex_unlock(&lock);
}
