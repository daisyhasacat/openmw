#include "sdlinputwrapper.hpp"

#include <algorithm>
#include <cstring>

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
// The window always covers the whole screen, and iOS reports no mouse focus until a pointer event
// arrives, so treat the pointer as always inside the window.
#define OPENMW_IOS_POINTER_ALWAYS_IN_WINDOW 1
#else
#define OPENMW_IOS_POINTER_ALWAYS_IN_WINDOW 0
#endif

#include "mousecontrol.hpp"

#include <components/debug/debuglog.hpp>
#include <components/sdlutil/drawablesize.hpp>
#include <components/settings/values.hpp>

#include <osgViewer/Viewer>

namespace SDLUtil
{

    InputWrapper::InputWrapper(SDL_Window* window, osg::ref_ptr<osgViewer::Viewer> viewer, bool grab)
        : mSDLWindow(window)
        , mViewer(std::move(viewer))
        , mMouseListener(nullptr)
        , mSensorListener(nullptr)
        , mKeyboardListener(nullptr)
        , mWindowListener(nullptr)
        , mConListener(nullptr)
        , mWarpX(0)
        , mWarpY(0)
        , mWarpCompensate(false)
        , mWrapPointer(false)
        , mAllowGrab(grab)
        , mWantMouseVisible(false)
        , mWantGrab(false)
        , mWantRelative(false)
        , mGrabPointer(false)
        , mMouseRelative(false)
        , mFirstMouseMove(true)
        , mMouseZ(0)
        , mPendingWheelY(0.0)
        , mWindowHasFocus(true)
        , mMouseInWindow(true)
    {
        Uint32 flags = SDL_GetWindowFlags(mSDLWindow);
        mWindowHasFocus = (flags & SDL_WINDOW_INPUT_FOCUS);
        mMouseInWindow = OPENMW_IOS_POINTER_ALWAYS_IN_WINDOW || (flags & SDL_WINDOW_MOUSE_FOCUS);
        int width, height;
        SDLUtil::getDrawableSize(mSDLWindow, &width, &height);
        updateWindowScale(width, height);
    }

    InputWrapper::~InputWrapper() = default;

    void InputWrapper::updateWindowScale(int drawableWidth, int drawableHeight)
    {
        int width, height;
        SDL_GetWindowSize(mSDLWindow, &width, &height);
        if (width > 0 && height > 0 && drawableWidth > 0 && drawableHeight > 0)
        {
            mScaleX = static_cast<Uint16>(drawableWidth / width);
            mScaleY = static_cast<Uint16>(drawableHeight / height);
        }
    }

    void InputWrapper::syncDrawableSize()
    {
        int width, height;
        SDLUtil::getDrawableSize(mSDLWindow, &width, &height);
        if (width <= 0 || height <= 0)
            return;

        updateWindowScale(width, height);

        auto* context = mViewer->getCamera()->getGraphicsContext();
#ifdef OPENMW_RENDERER_METAL
        const auto* traits = context->getTraits();
        if (traits->width == width && traits->height == height)
            return;
#endif

        int x, y;
        SDL_GetWindowPosition(mSDLWindow, &x, &y);
        context->resized(x, y, width, height);
        mViewer->getEventQueue()->windowResize(x, y, width, height);
        if (mWindowListener)
            mWindowListener->windowResized(width, height);
    }

    void InputWrapper::capture(bool windowEventsOnly)
    {
        mViewer->getEventQueue()->frame(0.f);

        SDL_PumpEvents();

#ifdef OPENMW_RENDERER_METAL
        // The drawable can change independently of the SDL window's logical size.
        // Keep the scene and GUI in sync even when no SIZE_CHANGED event arrives.
        syncDrawableSize();
#endif

        SDL_Event evt;

        if (windowEventsOnly)
        {
            releaseMenuTouch();
            // During loading, handle window events, discard button presses and mouse movement and keep others for later
            while (SDL_PeepEvents(&evt, 1, SDL_GETEVENT, SDL_WINDOWEVENT, SDL_WINDOWEVENT) > 0)
                handleWindowEvent(evt);

            SDL_FlushEvent(SDL_KEYDOWN);
            SDL_FlushEvent(SDL_CONTROLLERBUTTONDOWN);
            SDL_FlushEvent(SDL_MOUSEBUTTONDOWN);
            SDL_FlushEvent(SDL_MOUSEMOTION);
            SDL_FlushEvent(SDL_MOUSEWHEEL);
#if OPENMW_IOS_POINTER_ALWAYS_IN_WINDOW
            SDL_FlushEvents(SDL_FINGERDOWN, SDL_FINGERMOTION);
#endif

            return;
        }

        while (SDL_PollEvent(&evt))
        {
#if SDL_VERSION_ATLEAST(2, 30, 50)
            // SDL2-compat may pass us SDL3 display and window events alongside the SDL2 events for funsies
            // Until we are ready to move to SDL3, we'll want to prevent the noise

            // Silence 0x151 to 0x1FF range
            if (evt.type > SDL_DISPLAYEVENT && evt.type < SDL_WINDOWEVENT)
                continue;

            // Silence 0x202 to 0x2FF range
            if (evt.type > SDL_SYSWMEVENT && evt.type < SDL_KEYDOWN)
                continue;
#endif
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
            // iPad keyboards have no Escape key, and ` sits where it would be, so it stands in for Escape. Shift+`
            // still types ~ and opens the console; the menu's Console button opens it too.
            if ((evt.type == SDL_KEYDOWN || evt.type == SDL_KEYUP) && evt.key.keysym.scancode == SDL_SCANCODE_GRAVE
                && (evt.key.keysym.mod & KMOD_SHIFT) == 0)
            {
                evt.key.keysym.scancode = SDL_SCANCODE_ESCAPE;
                evt.key.keysym.sym = SDLK_ESCAPE;
            }
            if (evt.type == SDL_TEXTINPUT && std::strcmp(evt.text.text, "`") == 0)
                continue;
#endif
            switch (evt.type)
            {
                case SDL_MOUSEMOTION:
                    // Ignore this if it happened due to a warp
                    if (!_handleWarpMotion(evt.motion))
                    {
                        // If in relative mode, don't trigger events unless window has focus
                        if (!mWantRelative || mWindowHasFocus)
                            mMouseListener->mouseMoved(_packageMouseMotion(evt));

                        // Try to keep the mouse inside the window
                        if (mWindowHasFocus)
                            _wrapMousePointer(evt.motion);
                    }
                    break;
                case SDL_MOUSEWHEEL:
                    mMouseListener->mouseMoved(_packageMouseMotion(evt));
                    mMouseListener->mouseWheelMoved(evt.wheel);
                    break;
                case SDL_SENSORUPDATE:
                    mSensorListener->sensorUpdated(evt.sensor);
                    break;
                case SDL_MOUSEBUTTONDOWN:
                    mMouseListener->mousePressed(evt.button, evt.button.button);
                    break;
                case SDL_MOUSEBUTTONUP:
                    mMouseListener->mouseReleased(evt.button, evt.button.button);
                    break;
                case SDL_KEYDOWN:
                    mKeyboardListener->keyPressed(evt.key);

                    if (!isModifierHeld(KMOD_ALT) && evt.key.keysym.sym >= SDLK_F1 && evt.key.keysym.sym <= SDLK_F12)
                    {
                        mViewer->getEventQueue()->keyPress(
                            osgGA::GUIEventAdapter::KEY_F1 + (evt.key.keysym.sym - SDLK_F1));
                    }

                    break;
                case SDL_KEYUP:
                    if (!evt.key.repeat)
                    {
                        mKeyboardListener->keyReleased(evt.key);

                        if (!isModifierHeld(KMOD_ALT) && evt.key.keysym.sym >= SDLK_F1
                            && evt.key.keysym.sym <= SDLK_F12)
                            mViewer->getEventQueue()->keyRelease(
                                osgGA::GUIEventAdapter::KEY_F1 + (evt.key.keysym.sym - SDLK_F1));
                    }

                    break;
                case SDL_TEXTEDITING:
                    break;
                case SDL_TEXTINPUT:
                    mKeyboardListener->textInput(evt.text);
                    break;
                case SDL_KEYMAPCHANGED:
                    break;
                case SDL_JOYHATMOTION: // As we manage everything with GameController, don't even bother with these.
                case SDL_JOYAXISMOTION:
                case SDL_JOYBUTTONDOWN:
                case SDL_JOYBUTTONUP:
                case SDL_JOYDEVICEADDED:
                case SDL_JOYDEVICEREMOVED:
                    break;
                case SDL_CONTROLLERDEVICEADDED:
                    if (mConListener)
                        mConListener->controllerAdded(
                            1, evt.cdevice); // We only support one joystick, so give everything a generic deviceID
                    break;
                case SDL_CONTROLLERDEVICEREMOVED:
                    if (mConListener)
                        mConListener->controllerRemoved(evt.cdevice);
                    break;
                case SDL_CONTROLLERBUTTONDOWN:
                    if (mConListener)
                        mConListener->buttonPressed(1, evt.cbutton);
                    break;
                case SDL_CONTROLLERBUTTONUP:
                    if (mConListener)
                        mConListener->buttonReleased(1, evt.cbutton);
                    break;
                case SDL_CONTROLLERAXISMOTION:
                    if (mConListener)
                        mConListener->axisMoved(1, evt.caxis);
                    break;
                case SDL_CONTROLLERSENSORUPDATE:
                    // controller sensor data is received on demand
                    break;
                case SDL_CONTROLLERTOUCHPADDOWN:
                    mConListener->touchpadPressed(1, TouchEvent(evt.ctouchpad));
                    break;
                case SDL_CONTROLLERTOUCHPADMOTION:
                    mConListener->touchpadMoved(1, TouchEvent(evt.ctouchpad));
                    break;
                case SDL_CONTROLLERTOUCHPADUP:
                    mConListener->touchpadReleased(1, TouchEvent(evt.ctouchpad));
                    break;
                case SDL_WINDOWEVENT:
                    handleWindowEvent(evt);
                    break;
                case SDL_QUIT:
                    if (mWindowListener)
                        mWindowListener->windowClosed();
                    break;
                case SDL_DISPLAYEVENT:
                    switch (evt.display.event)
                    {
                        case SDL_DISPLAYEVENT_ORIENTATION:
                            if (mSensorListener
                                && evt.display.display == static_cast<Uint32>(Settings::video().mScreen))
                            {
                                mSensorListener->displayOrientationChanged();
                            }
                            break;
                        default:
                            break;
                    }
                    break;
                case SDL_CLIPBOARDUPDATE:
                    break; // We don't need this event, clipboard is retrieved on demand

                case SDL_FINGERDOWN:
                case SDL_FINGERUP:
                case SDL_FINGERMOTION:
#if OPENMW_IOS_POINTER_ALWAYS_IN_WINDOW
                    handleMenuTouch(evt.tfinger);
#endif
                    break;
                case SDL_DOLLARGESTURE:
                case SDL_DOLLARRECORD:
                case SDL_MULTIGESTURE:
                    // No use for touch & gesture events
                    break;

                case SDL_APP_WILLENTERBACKGROUND:
                    releaseMenuTouch();
                    break;
                case SDL_APP_WILLENTERFOREGROUND:
                case SDL_APP_DIDENTERBACKGROUND:
                case SDL_APP_DIDENTERFOREGROUND:
                    // We do not need background/foreground switch event for mobile devices so far
                    break;

                case SDL_APP_TERMINATING:
                    // There is nothing we can do here.
                    break;

                case SDL_APP_LOWMEMORY:
                    Log(Debug::Warning) << "System reports that free RAM on device is running low. You may encounter "
                                           "an unexpected behaviour.";
                    break;

                default:
                    Log(Debug::Info) << "Unhandled SDL event of type 0x" << std::hex << evt.type;
                    break;
            }
        }
    }

    void InputWrapper::handleMenuTouch(const SDL_TouchFingerEvent& event)
    {
        const bool pressed = event.type == SDL_FINGERDOWN;
        const bool released = event.type == SDL_FINGERUP;
        if (!mMouseListener || event.windowID != SDL_GetWindowID(mSDLWindow))
            return;
        if (pressed)
        {
            if (mWantRelative || mMenuTouch || SDL_GetTouchDeviceType(event.touchId) != SDL_TOUCH_DEVICE_DIRECT)
                return;
        }
        else if (!mMenuTouch || event.touchId != mMenuTouch->touchId || event.fingerId != mMenuTouch->fingerId)
            return;

        int width, height;
        SDLUtil::getDrawableSize(mSDLWindow, &width, &height);
        if (width <= 0 || height <= 0)
        {
            if (released)
            {
                mMenuTouch.reset();
                SDL_MouseButtonEvent button{};
                button.type = SDL_MOUSEBUTTONUP;
                button.button = SDL_BUTTON_LEFT;
                mMouseListener->mouseReleased(button, button.button);
            }
            return;
        }

        // SDL reports normalized touch coordinates. Use the drawable size directly, including fractional backing
        // scales.
        MouseMotionEvent motion{};
        motion.type = SDL_MOUSEMOTION;
        motion.which = SDL_TOUCH_MOUSEID;
        motion.windowID = event.windowID;
        motion.x = static_cast<int>(std::clamp(event.x, 0.f, 1.f) * (width - 1));
        motion.y = static_cast<int>(std::clamp(event.y, 0.f, 1.f) * (height - 1));
        motion.z = mMouseZ;
        mMouseListener->mouseMoved(motion);

        mMenuTouch = event;
        if (pressed || released)
        {
            SDL_MouseButtonEvent button{};
            button.type = pressed ? SDL_MOUSEBUTTONDOWN : SDL_MOUSEBUTTONUP;
            button.windowID = event.windowID;
            button.which = SDL_TOUCH_MOUSEID;
            button.button = SDL_BUTTON_LEFT;
            button.state = pressed ? SDL_PRESSED : SDL_RELEASED;
            button.clicks = 1;
            button.x = motion.x;
            button.y = motion.y;
            if (pressed)
                mMouseListener->mousePressed(button, button.button);
            else
            {
                mMenuTouch.reset();
                mMouseListener->mouseReleased(button, button.button);
            }
        }
    }

    void InputWrapper::releaseMenuTouch()
    {
        if (!mMenuTouch)
            return;
        SDL_TouchFingerEvent event = *mMenuTouch;
        event.type = SDL_FINGERUP;
        handleMenuTouch(event);
    }

    void InputWrapper::handleWindowEvent(const SDL_Event& evt)
    {
        switch (evt.window.event)
        {
            case SDL_WINDOWEVENT_ENTER:
                mMouseInWindow = true;
                updateMouseSettings();
                break;
            case SDL_WINDOWEVENT_LEAVE:
                mMouseInWindow = OPENMW_IOS_POINTER_ALWAYS_IN_WINDOW;
                updateMouseSettings();
                break;
            case SDL_WINDOWEVENT_MOVED:
                // I'm not sure what OSG is using the window position for, but I don't think it's needed,
                // so we ignore window moved events (improves window movement performance)
                break;
            case SDL_WINDOWEVENT_SIZE_CHANGED:
                syncDrawableSize();
                break;

            case SDL_WINDOWEVENT_RESIZED:
                // This should also fire SIZE_CHANGED, so no need to handle
                break;

            case SDL_WINDOWEVENT_FOCUS_GAINED:
                mWindowHasFocus = true;
                updateMouseSettings();
                break;
            case SDL_WINDOWEVENT_FOCUS_LOST:
                mWindowHasFocus = false;
                updateMouseSettings();
                break;
            case SDL_WINDOWEVENT_CLOSE:
                break;
            case SDL_WINDOWEVENT_SHOWN:
            case SDL_WINDOWEVENT_RESTORED:
                updateMouseSettings();
                if (mWindowListener)
                    mWindowListener->windowVisibilityChange(true);
                break;
            case SDL_WINDOWEVENT_HIDDEN:
            case SDL_WINDOWEVENT_MINIMIZED:
                updateMouseSettings();
                if (mWindowListener)
                    mWindowListener->windowVisibilityChange(false);
                break;
        }
    }

    bool InputWrapper::isModifierHeld(int mod)
    {
        return (SDL_GetModState() & mod) != 0;
    }

    bool InputWrapper::isKeyDown(SDL_Scancode key)
    {
        return (SDL_GetKeyboardState(nullptr)[key]) != 0;
    }

    /// \brief Moves the mouse to the specified point within the viewport
    void InputWrapper::warpMouse(int x, int y)
    {
        // Controller GUI navigation can request a warp even while another app owns the pointer.
        // Check SDL's live state as well as the cached focus event before touching the system cursor.
        if (!mWindowHasFocus || !canControlMouse(SDL_GetWindowFlags(mSDLWindow), SDL_GetKeyboardFocus() == mSDLWindow))
            return;
        SDL_WarpMouseInWindow(mSDLWindow, x, y);
        mWarpCompensate = true;
        mWarpX = static_cast<Uint16>(x);
        mWarpY = static_cast<Uint16>(y);
    }

    /// \brief Locks the pointer to the window
    void InputWrapper::setGrabPointer(bool grab)
    {
        mWantGrab = grab;
        updateMouseSettings();
    }

    /// \brief Set the mouse to relative positioning. Doesn't move the cursor
    ///        and disables mouse acceleration.
    void InputWrapper::setMouseRelative(bool relative)
    {
        mWantRelative = relative;
        updateMouseSettings();
    }

    void InputWrapper::setMouseVisible(bool visible)
    {
        mWantMouseVisible = visible;
        updateMouseSettings();
    }

    void InputWrapper::updateMouseSettings()
    {
        const bool active
            = mWindowHasFocus && canControlMouse(SDL_GetWindowFlags(mSDLWindow), SDL_GetKeyboardFocus() == mSDLWindow);
        mGrabPointer = mWantGrab && mMouseInWindow && active;
        SDL_SetWindowGrab(mSDLWindow, mGrabPointer && mAllowGrab ? SDL_TRUE : SDL_FALSE);

        SDL_ShowCursor(mWantMouseVisible || !active);

        bool relative = mWantRelative && mMouseInWindow && active;
        if (mMouseRelative == relative)
            return;

        mMouseRelative = relative;

        mWrapPointer = false;

        // eep, wrap the pointer manually if the input driver doesn't support
        // relative positioning natively
        // also use wrapping if no-grab was specified in options (SDL_SetRelativeMouseMode
        // appears to eat the mouse cursor when pausing in a debugger)
        bool success = mAllowGrab && SDL_SetRelativeMouseMode(relative ? SDL_TRUE : SDL_FALSE) == 0;
        if (relative && !success)
            mWrapPointer = true;

        // now remove all mouse events using the old setting from the queue
        SDL_PumpEvents();
        SDL_FlushEvent(SDL_MOUSEMOTION);
    }

    /// \brief Internal method for ignoring relative motions as a side effect
    ///        of warpMouse()
    bool InputWrapper::_handleWarpMotion(const SDL_MouseMotionEvent& evt)
    {
        if (!mWarpCompensate)
            return false;

        // this was a warp event, signal the caller to eat it.
        if (evt.x == mWarpX && evt.y == mWarpY)
        {
            mWarpCompensate = false;
            return true;
        }

        return false;
    }

    /// \brief Wrap the mouse to the viewport
    void InputWrapper::_wrapMousePointer(const SDL_MouseMotionEvent& evt)
    {
        // don't wrap if we don't want relative movements, support relative
        // movements natively, or aren't grabbing anyways
        if (!mMouseRelative || !mWrapPointer || !mGrabPointer)
            return;

        int width = 0;
        int height = 0;

        SDL_GetWindowSize(mSDLWindow, &width, &height);

        const int fudgeFactorX = width / 4;
        const int fudgeFactorY = height / 4;

        // warp the mouse if it's about to go outside the window
        if (evt.x - fudgeFactorX < 0 || evt.x + fudgeFactorX > width || evt.y - fudgeFactorY < 0
            || evt.y + fudgeFactorY > height)
        {
            warpMouse(width / 2, height / 2);
        }
    }

    /// \brief Package mouse and mousewheel motions into a single event
    MouseMotionEvent InputWrapper::_packageMouseMotion(const SDL_Event& evt)
    {
        MouseMotionEvent packEvt = {};
        packEvt.z = mMouseZ;

        if (evt.type == SDL_MOUSEMOTION)
        {
            packEvt.x = evt.motion.x * mScaleX;
            packEvt.y = evt.motion.y * mScaleY;
            packEvt.xrel = evt.motion.xrel * mScaleX;
            packEvt.yrel = evt.motion.yrel * mScaleY;
            packEvt.type = SDL_MOUSEMOTION;
            if (mFirstMouseMove)
            {
                // first event should be treated as non-relative, since there's no point of reference
                // SDL then (incorrectly) uses (0,0) as point of reference, on Linux at least...
                packEvt.xrel = packEvt.yrel = 0;
                mFirstMouseMove = false;
            }
        }
        else if (evt.type == SDL_MOUSEWHEEL)
        {
            double preciseY = evt.wheel.preciseY;

            mPendingWheelY += preciseY * 120.0;
            const int zrel = static_cast<int>(mPendingWheelY);
            mPendingWheelY -= zrel;

            mMouseZ += zrel;
            packEvt.zrel = zrel;
            packEvt.z = mMouseZ;
            packEvt.type = SDL_MOUSEWHEEL;

            packEvt.x = evt.wheel.mouseX * mScaleX;
            packEvt.y = evt.wheel.mouseY * mScaleY;
        }
        else
        {
            throw std::runtime_error("Tried to package non-motion event!");
        }

        return packEvt;
    }
}
