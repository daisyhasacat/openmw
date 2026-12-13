#ifndef OPENMW_IOS_TOUCHGAMEPAD_H
#define OPENMW_IOS_TOUCHGAMEPAD_H

#include <functional>

struct SDL_Window;

namespace Ios
{
    // Complete GameController's asynchronous setup while the normal UIKit run loop is still running.
    void prepareTouchGamepad(std::function<void()> startGame);
    void attachTouchGamepad(SDL_Window* window);
    void detachTouchGamepad();
}

#endif
