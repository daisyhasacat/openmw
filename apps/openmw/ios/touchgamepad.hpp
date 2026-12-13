#ifndef OPENMW_IOS_TOUCHGAMEPAD_H
#define OPENMW_IOS_TOUCHGAMEPAD_H

#include <functional>

#include <SDL_joystick.h>

struct SDL_Window;

namespace Ios
{
    void attachTouchGamepad(SDL_Window* window, std::function<void()> toggleFrameRate);
    void detachTouchGamepad();
    bool isTouchGamepad(SDL_JoystickID instance);
}

#endif
