#include "drawablesize.hpp"

#include <SDL_video.h>

#ifdef OPENMW_RENDERER_METAL
#include <SDL_metal.h>
#endif

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif

namespace SDLUtil
{
    void getDrawableSize(SDL_Window* window, int* width, int* height)
    {
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
        // On iOS SDL reads the Metal layer's drawable size, which the renderer lowers when it renders at a reduced
        // resolution. The window's own pixel size stays the same.
        SDL_GetWindowSizeInPixels(window, width, height);
#elif defined(OPENMW_RENDERER_METAL)
        SDL_Metal_GetDrawableSize(window, width, height);
#else
        SDL_GL_GetDrawableSize(window, width, height);
#endif
    }
}
