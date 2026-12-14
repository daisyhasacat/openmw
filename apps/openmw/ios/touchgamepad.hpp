#ifndef OPENMW_IOS_TOUCHGAMEPAD_H
#define OPENMW_IOS_TOUCHGAMEPAD_H

#include <functional>

struct SDL_Window;

namespace Ios
{
    void attachTouchGamepad(SDL_Window* window, std::function<void()> toggleFrameRate);
    void detachTouchGamepad();
    /// Sends the sticks' mouse motion for this frame. gameplay: a game is running with no menu open, so the move
    /// stick's left/right turns the player.
    void updateTouchGamepad(float seconds, bool gameplay);
}

#endif
