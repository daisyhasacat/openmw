#ifndef OPENMW_IOS_TOUCHGAMEPAD_H
#define OPENMW_IOS_TOUCHGAMEPAD_H

#include <SDL_joystick.h>

struct SDL_Window;

namespace Ios
{
    void attachTouchGamepad(SDL_Window* window);
    void detachTouchGamepad();
    bool isTouchGamepad(SDL_JoystickID instance);
}

#endif
