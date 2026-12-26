#pragma once

// Things are used by the hand that touches them (HandReach.cpp).
namespace hand_reach {
void hook();
void on_hands(const char* data); // From stalker2/hand_interact.lua, on the game thread.
void on_tick();
}
