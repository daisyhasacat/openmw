#ifndef OPENMW_IOS_TOUCHGAMEPAD_H
#define OPENMW_IOS_TOUCHGAMEPAD_H

struct SDL_Window;

namespace Ios
{
    void attachTouchGamepad(SDL_Window* window);
    void detachTouchGamepad();
}

#endif
