#ifndef OPENMW_IOS_WINDOW_H
#define OPENMW_IOS_WINDOW_H

struct SDL_Window;

namespace Ios
{
    /// Corrects UIKit state SDL leaves stale. Call once a frame, before the input is read.
    /// - Keeps SDL's view the size of its window. SDL 2 sets the view's frame itself whenever a keyboard notification
    ///   arrives (iPadOS sends them to every app on screen), and can compute it from an outdated or swapped size. The
    ///   view then covers only part of the window and the rest stays black.
    /// - Updates the pointer's style and asks for pointer lock again whenever the cursor's visibility, relative mouse
    ///   mode, the scene's activation or the window's size changes. SDL only picks the pointer's style when UIKit asks
    ///   for it, so a pointer shown in a menu could stay visible in the game.
    void updateWindow(SDL_Window* window);
}

#endif
