#include <components/sdlutil/mousecontrol.hpp>

#include <gtest/gtest.h>

namespace
{
    constexpr Uint32 sFocused = SDL_WINDOW_SHOWN | SDL_WINDOW_INPUT_FOCUS | SDL_WINDOW_MOUSE_FOCUS;

    TEST(MouseControlTest, allows_visible_foreground_window)
    {
        EXPECT_TRUE(SDLUtil::canControlMouse(sFocused, true));
    }

    TEST(MouseControlTest, rejects_background_window_even_with_stale_focus_flags)
    {
        EXPECT_FALSE(SDLUtil::canControlMouse(sFocused, false));
        EXPECT_FALSE(SDLUtil::canControlMouse(SDL_WINDOW_SHOWN, true));
    }

    TEST(MouseControlTest, rejects_hidden_or_minimized_window_even_with_focus)
    {
        EXPECT_FALSE(SDLUtil::canControlMouse(sFocused | SDL_WINDOW_HIDDEN, true));
        EXPECT_FALSE(SDLUtil::canControlMouse(sFocused | SDL_WINDOW_MINIMIZED, true));
        EXPECT_FALSE(SDLUtil::canControlMouse(SDL_WINDOW_INPUT_FOCUS, true));
    }
}
