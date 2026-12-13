#ifndef OPENMW_IOS_TOUCHGAMEPAD_H
#define OPENMW_IOS_TOUCHGAMEPAD_H

#include <functional>

struct SDL_Window;

namespace Ios
{
    void attachTouchGamepad(SDL_Window* window, std::function<void()> toggleFrameRate);
    void detachTouchGamepad();
    void updateTouchGamepad(float seconds);
}

#endif
