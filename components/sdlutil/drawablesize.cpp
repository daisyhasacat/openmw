#include "drawablesize.hpp"

#include <SDL_video.h>

#ifdef OPENMW_RENDERER_METAL
#include <SDL_metal.h>
#endif

namespace SDLUtil
{
    void getDrawableSize(SDL_Window* window, int* width, int* height)
    {
#ifdef OPENMW_RENDERER_METAL
        SDL_Metal_GetDrawableSize(window, width, height);
#else
        SDL_GL_GetDrawableSize(window, width, height);
#endif
    }
}
