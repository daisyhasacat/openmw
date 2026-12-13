#include "touchgamepad.hpp"

#include <algorithm>
#include <cmath>
#include <optional>
#include <string>

#include <UIKit/UIKit.h>

#include <SDL.h>
#include <SDL_syswm.h>

#include <components/debug/debuglog.hpp>

namespace
{
    void flushTouchGamepad()
    {
        // UIKit delivers touches even when SDL has no keyboard focus (for example on the Duo's inner display).
        // Temporarily allow joystick events for this update so the virtual controller retains SDL state and bindings.
        const char* hintName = SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS;
        if (SDL_GetKeyboardFocus() || SDL_GetHintBoolean(hintName, SDL_FALSE))
        {
            SDL_JoystickUpdate();
            return;
        }

        const char* hint = SDL_GetHint(hintName);
        const auto previous = hint ? std::optional<std::string>(hint) : std::nullopt;
        if (!SDL_SetHint(hintName, "1"))
            return;
        SDL_JoystickUpdate();
        if (previous)
            SDL_SetHint(hintName, previous->c_str());
        else
            SDL_ResetHint(hintName);
    }
}

@interface OMWTouchControl : UIView
@property(nonatomic, copy) void (^changed)(CGPoint, BOOL);
- (instancetype)initWithTitle:(NSString*)title;
- (void)reset;
@end

@implementation OMWTouchControl
{
    __weak UITouch* _touch;
}

- (instancetype)initWithTitle:(NSString*)title
{
    self = [super initWithFrame:CGRectZero];
    if (self)
    {
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.5].CGColor;
        self.layer.borderWidth = 1;
        UILabel* label = [[UILabel alloc] initWithFrame:self.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = UIColor.whiteColor;
        label.text = title;
        [self addSubview:label];
    }
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    self.layer.cornerRadius = CGRectGetHeight(self.bounds) / 2;
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    if (_touch)
        return;
    _touch = touches.anyObject;
    self.backgroundColor = [UIColor colorWithWhite:0.25 alpha:0.72];
    self.changed([_touch locationInView:self], YES);
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    if (_touch && [touches containsObject:_touch])
        self.changed([_touch locationInView:self], YES);
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    if (_touch && [touches containsObject:_touch])
        [self reset];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    [self touchesEnded:touches withEvent:event];
}

- (void)reset
{
    _touch = nil;
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    self.changed(CGPointZero, NO);
}
@end

@interface OMWTouchGamepad : UIView
- (instancetype)initWithJoystick:(SDL_Joystick*)joystick;
- (void)resetControls;
@end

@implementation OMWTouchGamepad
{
    SDL_Joystick* _joystick;
    OMWTouchControl* _move;
    OMWTouchControl* _look;
    NSArray<OMWTouchControl*>* _leftButtons;
    NSArray<OMWTouchControl*>* _rightButtons;
    NSArray<OMWTouchControl*>* _faceButtons;
    NSArray<OMWTouchControl*>* _directionButtons;
    OMWTouchControl* _menu;
    UIButton* _visibility;
    BOOL _controlsHidden;
}

- (OMWTouchControl*)button:(NSString*)title input:(SDL_GameControllerButton)button
{
    OMWTouchControl* control = [[OMWTouchControl alloc] initWithTitle:title];
    SDL_Joystick* joystick = _joystick;
    control.changed = ^(CGPoint point, BOOL pressed) {
        SDL_JoystickSetVirtualButton(joystick, button, pressed ? SDL_PRESSED : SDL_RELEASED);
        flushTouchGamepad();
    };
    [self addSubview:control];
    return control;
}

- (OMWTouchControl*)trigger:(NSString*)title axis:(SDL_GameControllerAxis)axis
{
    OMWTouchControl* control = [[OMWTouchControl alloc] initWithTitle:title];
    SDL_Joystick* joystick = _joystick;
    control.changed = ^(CGPoint point, BOOL pressed) {
        SDL_JoystickSetVirtualAxis(joystick, axis, pressed ? SDL_JOYSTICK_AXIS_MAX : SDL_JOYSTICK_AXIS_MIN);
        flushTouchGamepad();
    };
    [self addSubview:control];
    return control;
}

- (OMWTouchControl*)stick:(NSString*)title x:(SDL_GameControllerAxis)xAxis y:(SDL_GameControllerAxis)yAxis
{
    OMWTouchControl* control = [[OMWTouchControl alloc] initWithTitle:title];
    UIView* thumb = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
    thumb.center = CGPointMake(CGRectGetMidX(control.bounds), CGRectGetMidY(control.bounds));
    thumb.backgroundColor = [UIColor colorWithWhite:1 alpha:0.27];
    thumb.layer.cornerRadius = 15;
    thumb.userInteractionEnabled = NO;
    [control insertSubview:thumb atIndex:0];
    thumb.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
        | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;

    SDL_Joystick* joystick = _joystick;
    __weak OMWTouchControl* weakControl = control;
    control.changed = ^(CGPoint point, BOOL pressed) {
        CGRect bounds = weakControl.bounds;
        CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        CGFloat radius = std::max<CGFloat>((CGRectGetWidth(bounds) - 30) / 2, 1);
        CGFloat dx = pressed ? (point.x - center.x) / radius : 0;
        CGFloat dy = pressed ? (point.y - center.y) / radius : 0;
        CGFloat magnitude = std::max<CGFloat>(1, std::hypot(dx, dy));
        dx /= magnitude;
        dy /= magnitude;
        thumb.center = CGPointMake(center.x + radius * dx, center.y + radius * dy);
        SDL_JoystickSetVirtualAxis(joystick, xAxis, std::lround(dx * SDL_JOYSTICK_AXIS_MAX));
        SDL_JoystickSetVirtualAxis(joystick, yAxis, std::lround(dy * SDL_JOYSTICK_AXIS_MAX));
        flushTouchGamepad();
    };
    [self addSubview:control];
    return control;
}

- (instancetype)initWithJoystick:(SDL_Joystick*)joystick
{
    self = [super initWithFrame:CGRectZero];
    if (self)
    {
        _joystick = joystick;
        _move = [self stick:@"Move" x:SDL_CONTROLLER_AXIS_LEFTX y:SDL_CONTROLLER_AXIS_LEFTY];
        _look = [self stick:@"Look" x:SDL_CONTROLLER_AXIS_RIGHTX y:SDL_CONTROLLER_AXIS_RIGHTY];
        _leftButtons = @[
            [self trigger:@"LT" axis:SDL_CONTROLLER_AXIS_TRIGGERLEFT],
            [self button:@"LB" input:SDL_CONTROLLER_BUTTON_LEFTSHOULDER],
            [self button:@"L3" input:SDL_CONTROLLER_BUTTON_LEFTSTICK],
        ];
        _rightButtons = @[
            [self button:@"R3" input:SDL_CONTROLLER_BUTTON_RIGHTSTICK],
            [self button:@"RB" input:SDL_CONTROLLER_BUTTON_RIGHTSHOULDER],
            [self trigger:@"RT" axis:SDL_CONTROLLER_AXIS_TRIGGERRIGHT],
        ];
        _faceButtons = @[
            [self button:@"Y" input:SDL_CONTROLLER_BUTTON_Y],
            [self button:@"B" input:SDL_CONTROLLER_BUTTON_B],
            [self button:@"X" input:SDL_CONTROLLER_BUTTON_X],
            [self button:@"A" input:SDL_CONTROLLER_BUTTON_A],
        ];
        _menu = [self button:@"Menu" input:SDL_CONTROLLER_BUTTON_START];
        _directionButtons = @[
            [self button:@"↑" input:SDL_CONTROLLER_BUTTON_DPAD_UP],
            [self button:@"←" input:SDL_CONTROLLER_BUTTON_DPAD_LEFT],
            [self button:@"↓" input:SDL_CONTROLLER_BUTTON_DPAD_DOWN],
            [self button:@"→" input:SDL_CONTROLLER_BUTTON_DPAD_RIGHT],
        ];
        _visibility = [UIButton buttonWithType:UIButtonTypeSystem];
        [_visibility setTitle:@"Hide controls" forState:UIControlStateNormal];
        [_visibility setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _visibility.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _visibility.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
        _visibility.layer.cornerRadius = 20;
        [_visibility addTarget:self action:@selector(toggleControls) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_visibility];
        [self resetControls];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillResignActive:)
            name:UIApplicationWillResignActiveNotification object:nil];
    }
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    const CGRect area = CGRectInset(UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets), 8, 6);
    const CGFloat left = CGRectGetMinX(area);
    const CGFloat right = CGRectGetMaxX(area);
    const CGFloat top = CGRectGetMinY(area);
    const CGFloat bottom = CGRectGetMaxY(area);
    constexpr CGFloat button = 44;
    constexpr CGFloat gap = 4;
    constexpr CGFloat step = button + gap;
    // Leave space for the shoulder buttons and both three-row button clusters, even on short displays.
    const CGFloat availableHeight = CGRectGetHeight(area) - 4 * step;
    const CGFloat stick = std::clamp(availableHeight, 64.0, 120.0);
    const CGFloat leftStick = left + (3 * step - gap - stick) / 2;
    const CGFloat rightStick = right - (3 * step - gap + stick) / 2;
    _move.frame = CGRectMake(leftStick, bottom - stick, stick, stick);
    _look.frame = CGRectMake(rightStick, bottom - stick, stick, stick);

    for (NSUInteger index = 0; index < _leftButtons.count; ++index)
    {
        _leftButtons[index].frame = CGRectMake(left + index * step, top, button, button);
        _rightButtons[index].frame = CGRectMake(right - (3 - index) * step + gap, top, button, button);
    }

    const CGFloat padRight = right - button;
    const CGFloat padTop = bottom - stick - 3 * step;
    _faceButtons[0].frame = CGRectMake(padRight - step, padTop, button, button);
    _faceButtons[1].frame = CGRectMake(padRight, padTop + step, button, button);
    _faceButtons[2].frame = CGRectMake(padRight - 2 * step, padTop + step, button, button);
    _faceButtons[3].frame = CGRectMake(padRight - step, padTop + 2 * step, button, button);
    _directionButtons[0].frame = CGRectMake(left + step, padTop, button, button);
    _directionButtons[1].frame = CGRectMake(left, padTop + step, button, button);
    _directionButtons[2].frame = CGRectMake(left + step, padTop + 2 * step, button, button);
    _directionButtons[3].frame = CGRectMake(left + 2 * step, padTop + step, button, button);

    const CGFloat center = CGRectGetMidX(area);
    const CGFloat visibilityY = CGRectGetWidth(area) >= 6 * step + 96 ? top : top + step;
    _visibility.frame = CGRectMake(center - 48, visibilityY, 96, button);
    _menu.frame = CGRectMake(center - 27, visibilityY + step, 54, button);
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event
{
    UIView* hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

- (void)resetControls
{
    for (UIView* view in self.subviews)
        if ([view isKindOfClass:OMWTouchControl.class])
            [(OMWTouchControl*)view reset];
}

- (void)applicationWillResignActive:(NSNotification*)notification
{
    [self resetControls];
}

- (void)toggleControls
{
    _controlsHidden = !_controlsHidden;
    [self resetControls];
    for (UIView* view in self.subviews)
        if (view != _visibility)
            view.hidden = _controlsHidden;
    [_visibility setTitle:(_controlsHidden ? @"Show controls" : @"Hide controls") forState:UIControlStateNormal];
}
@end

namespace Ios
{
    namespace
    {
        OMWTouchGamepad* sOverlay;
        SDL_Joystick* sJoystick;
    }

    void attachTouchGamepad(SDL_Window* window)
    {
        SDL_SysWMinfo info;
        SDL_VERSION(&info.version);
        if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT)
            return;

        UIView* host = info.info.uikit.window.rootViewController.view;
        if (!host)
            return;

        SDL_VirtualJoystickDesc descriptor{};
        descriptor.version = SDL_VIRTUAL_JOYSTICK_DESC_VERSION;
        descriptor.type = SDL_JOYSTICK_TYPE_GAMECONTROLLER;
        descriptor.naxes = SDL_CONTROLLER_AXIS_MAX;
        descriptor.nbuttons = SDL_CONTROLLER_BUTTON_MAX;
        descriptor.name = "OpenMW Touch Gamepad";
        const int device = SDL_JoystickAttachVirtualEx(&descriptor);
        if (device >= 0)
            sJoystick = SDL_JoystickOpen(device);
        if (!sJoystick)
        {
            Log(Debug::Warning) << "Could not open touch gamepad: " << SDL_GetError();
            if (device >= 0)
                SDL_JoystickDetachVirtual(device);
            return;
        }

        sOverlay = [[OMWTouchGamepad alloc] initWithJoystick:sJoystick];
        sOverlay.frame = host.bounds;
        sOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:sOverlay];
    }

    bool isTouchGamepad(SDL_JoystickID instance)
    {
        return sJoystick && SDL_JoystickInstanceID(sJoystick) == instance;
    }

    void detachTouchGamepad()
    {
        if (!sJoystick)
            return;

        [sOverlay removeFromSuperview];
        sOverlay = nil;

        // SDL device indices can shift when a physical controller disconnects.
        const SDL_JoystickID instance = SDL_JoystickInstanceID(sJoystick);
        SDL_JoystickClose(sJoystick);
        sJoystick = nullptr;
        for (int index = 0; index < SDL_NumJoysticks(); ++index)
        {
            if (SDL_JoystickGetDeviceInstanceID(index) == instance)
            {
                SDL_JoystickDetachVirtual(index);
                break;
            }
        }
    }
}
