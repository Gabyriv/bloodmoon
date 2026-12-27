#pragma once
#include <stdbool.h>
#include <stdint.h>

void bm_input_reset(void);
int bm_mouse_button(char action, int button);
int bm_send_key(short key, char action, char modifiers);
int bm_send_input(unsigned char *data, unsigned int length, uint8_t channel, uint32_t flags, bool more);
void bm_input_wait(uint32_t ms);
