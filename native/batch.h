#pragma once
#include <stdint.h>

int bm_move_mouse(short dx, short dy);
int bm_position_mouse(short x, short y, short width, short height);
int bm_mouse_button(char action, int button);
void bm_input_wait(uint32_t ms);
