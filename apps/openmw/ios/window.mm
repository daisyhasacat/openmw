#include "window.hpp"

#import <UIKit/UIKit.h>

#include <SDL.h>
#include <SDL_syswm.h>

#include <components/debug/debuglog.hpp>

namespace Ios
{
    namespace
    {
        struct PointerState
        {
            bool mCursorShown = true;
            bool mRelative = false;
            UISceneActivationState mActivation = UISceneActivationStateUnattached;
            CGSize mSize = CGSizeZero;

            bool operator==(const PointerState& other) const
            {
                return mCursorShown == other.mCursorShown && mRelative == other.mRelative
                    && mActivation == other.mActivation && CGSizeEqualToSize(mSize, other.mSize);
            }
        };

        SDL_Window* sSdlWindow = nullptr;
        __weak UIWindow* sWindow = nil;
        PointerState sPointerState;
        bool sPointerStateKnown = false;
        bool sPointerLocked = false;

        UIWindow* getWindow(SDL_Window* window)
        {
            if (window == sSdlWindow && sWindow != nil)
                return sWindow;

            SDL_SysWMinfo info;
            SDL_VERSION(&info.version);
            if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT)
                return nil;
            sSdlWindow = window;
            sWindow = info.info.uikit.window;
            sPointerStateKnown = false;
            return sWindow;
        }

        void fitToWindow(UIWindow* window, UIView* view)
        {
            // UIKit keeps a scene's window the size of the scene, but SDL sets its view's frame itself.
            const CGRect bounds = window.bounds;
            if (!CGAffineTransformIsIdentity(view.transform) || CGRectEqualToRect(view.frame, bounds))
                return;
            Log(Debug::Info) << "Resizing the game view from " << view.frame.size.width << "x"
                             << view.frame.size.height << " to " << bounds.size.width << "x" << bounds.size.height
                             << " points to fill its window";
            view.frame = bounds;
            // Lay out now: SDL reports the new size from the view controller's layout, and the renderer reads the
            // drawable size from the view, both before this frame is drawn.
            [view layoutIfNeeded];
        }

        void updatePointer(UIWindow* window, UIViewController* controller, UIView* view)
        {
            UIWindowScene* scene = window.windowScene;
            PointerState state;
            state.mCursorShown = SDL_ShowCursor(SDL_QUERY) == SDL_ENABLE;
            state.mRelative = SDL_GetRelativeMouseMode() == SDL_TRUE;
            state.mActivation = scene != nil ? scene.activationState : UISceneActivationStateUnattached;
            state.mSize = view.bounds.size;

            if (!sPointerStateKnown || !(state == sPointerState))
            {
                sPointerState = state;
                sPointerStateKnown = true;
                // SDL's pointer interaction picks the pointer's style from SDL_ShowCursor, but UIKit only asks for
                // the style again after the interaction is invalidated.
                for (id<UIInteraction> interaction in view.interactions)
                    if ([interaction isKindOfClass:UIPointerInteraction.class])
                        [static_cast<UIPointerInteraction*>(interaction) invalidate];
                // Pointer lock depends on the scene being active and full screen, as well as on the relative mode
                // SDL's view controller asks for, so ask again whenever any of them changes.
                [controller setNeedsUpdateOfPrefersPointerLocked];
            }

            const bool locked = scene != nil && scene.pointerLockState.locked;
            if (locked != sPointerLocked)
            {
                sPointerLocked = locked;
                Log(Debug::Verbose) << "Pointer " << (locked ? "locked" : "unlocked");
            }
            // iPadOS only locks the pointer of a full-screen app. In a smaller window a mouse or trackpad still turns
            // the camera, but the pointer can leave the window.
            static bool warned = false;
            if (!warned && !locked && state.mRelative && state.mActivation == UISceneActivationStateForegroundActive
                && !CGSizeEqualToSize(window.bounds.size, window.screen.bounds.size))
            {
                warned = true;
                Log(Debug::Warning) << "The pointer cannot be locked while the game's window is not full screen";
            }
        }
    }

    void updateWindow(SDL_Window* sdlWindow)
    {
        @autoreleasepool
        {
            UIWindow* window = getWindow(sdlWindow);
            UIViewController* controller = window.rootViewController;
            UIView* view = controller.view;
            if (view == nil)
                return;

            fitToWindow(window, view);
            updatePointer(window, controller, view);
        }
    }
}
