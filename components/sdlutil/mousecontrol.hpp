#ifndef OPENMW_COMPONENTS_SDLUTIL_MOUSECONTROL_H
#define OPENMW_COMPONENTS_SDLUTIL_MOUSECONTROL_H

#include <SDL_video.h>

namespace SDLUtil
{
    constexpr bool canControlMouse(Uint32 windowFlags, bool hasKeyboardFocus)
    {
        return hasKeyboardFocus && (windowFlags & SDL_WINDOW_INPUT_FOCUS) && (windowFlags & SDL_WINDOW_SHOWN)
            && !(windowFlags & (SDL_WINDOW_HIDDEN | SDL_WINDOW_MINIMIZED));
    }
}

#endif
