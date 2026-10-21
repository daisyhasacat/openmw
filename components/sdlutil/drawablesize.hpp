#ifndef OPENMW_COMPONENTS_SDLUTIL_DRAWABLESIZE_H
#define OPENMW_COMPONENTS_SDLUTIL_DRAWABLESIZE_H

struct SDL_Window;

namespace SDLUtil
{
    /// Size of the window's backbuffer in pixels, for whichever graphics API the game was built with.
    void getDrawableSize(SDL_Window* window, int* width, int* height);
}

#endif
