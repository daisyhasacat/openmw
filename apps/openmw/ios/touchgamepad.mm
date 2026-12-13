#include "touchgamepad.hpp"

#include <optional>
#include <string>

#include <GameController/GameController.h>
#include <UIKit/UIKit.h>

#include <SDL.h>
#include <SDL_syswm.h>

#include <components/debug/debuglog.hpp>

@interface OMWTouchGamepad : NSObject
- (instancetype)initWithHost:(UIView*)host;
- (void)stop;
@end

@implementation OMWTouchGamepad
{
    GCVirtualController* _controller;
    UIButton* _toggle;
    std::optional<std::string> _previousJoystickHint;
    bool _changedJoystickHint;
}

- (instancetype)initWithHost:(UIView*)host
{
    self = [super init];
    if (self)
    {
        _toggle = [UIButton buttonWithType:UIButtonTypeSystem];
        [_toggle setTitle:@"Hide controls" forState:UIControlStateNormal];
        [_toggle setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _toggle.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _toggle.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
        _toggle.layer.cornerRadius = 18;
        _toggle.translatesAutoresizingMaskIntoConstraints = NO;
        [_toggle addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventTouchUpInside];
        [host addSubview:_toggle];
        [NSLayoutConstraint activateConstraints:@[
            [_toggle.centerXAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.centerXAnchor],
            [_toggle.topAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.topAnchor constant:8],
            [_toggle.widthAnchor constraintEqualToConstant:108],
            [_toggle.heightAnchor constraintEqualToConstant:44],
        ]];

        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didBecomeActive:)
            name:UIApplicationDidBecomeActiveNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(willResignActive:)
            name:UIApplicationWillResignActiveNotification object:nil];
        [self connect];
    }
    return self;
}

- (void)allowForegroundJoystickEvents
{
    // SDL's UIKit backend can report no keyboard focus on the Duo's inner display.
    // UIApplication's active state gates this exception while the overlay is enabled.
    const char* name = SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS;
    if (_changedJoystickHint || SDL_GetHintBoolean(name, SDL_FALSE))
        return;

    if (const char* previous = SDL_GetHint(name))
        _previousJoystickHint = previous;
    _changedJoystickHint = SDL_SetHint(name, "1") == SDL_TRUE;
}

- (void)restoreJoystickHint
{
    if (!_changedJoystickHint)
        return;

    const char* name = SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS;
    if (_previousJoystickHint)
        SDL_SetHint(name, _previousJoystickHint->c_str());
    else
        SDL_ResetHint(name);
    _previousJoystickHint.reset();
    _changedJoystickHint = false;
}

- (void)connect
{
    GCVirtualControllerConfiguration* config = [GCVirtualControllerConfiguration new];
    config.elements = [NSSet setWithArray:@[
        GCInputLeftThumbstick, GCInputRightThumbstick,
        GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY,
        GCInputLeftShoulder, GCInputRightShoulder, GCInputLeftTrigger, GCInputRightTrigger,
    ]];

    GCVirtualController* controller = nil;
    @try
    {
        controller = [[GCVirtualController alloc] initWithConfiguration:config];
    }
    @catch (NSException* exception)
    {
        // A rejected overlay must not prevent the engine from starting.
        Log(Debug::Warning) << "Could not create the iOS virtual controller: " << exception.reason.UTF8String;
        [self disconnect];
        return;
    }
    _controller = controller;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
        [self allowForegroundJoystickEvents];

    __weak OMWTouchGamepad* weakSelf = self;
    __weak GCVirtualController* connectingController = controller;
    [controller connectWithReplyHandler:^(NSError* error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            OMWTouchGamepad* gamepad = weakSelf;
            if (!gamepad || gamepad->_controller != connectingController)
                return;
            if (error)
            {
                Log(Debug::Warning) << "Could not connect the iOS virtual controller: "
                                    << error.localizedDescription.UTF8String;
                [gamepad disconnect];
            }
            else
                Log(Debug::Info) << "Connected the iOS virtual controller";
        });
    }];
    [_toggle setTitle:@"Hide controls" forState:UIControlStateNormal];
}

- (void)disconnect
{
    GCVirtualController* controller = _controller;
    _controller = nil;
    [controller disconnect];
    [self restoreJoystickHint];
    [_toggle setTitle:@"Show controls" forState:UIControlStateNormal];
}

- (void)didBecomeActive:(NSNotification*)notification
{
    if (_controller)
        [self allowForegroundJoystickEvents];
}

- (void)willResignActive:(NSNotification*)notification
{
    [self restoreJoystickHint];
}

- (void)toggle:(UIButton*)sender
{
    if (_controller)
        [self disconnect];
    else
        [self connect];
}

- (void)stop
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self disconnect];
    [_toggle removeFromSuperview];
}
@end

namespace Ios
{
    namespace
    {
        OMWTouchGamepad* sGamepad;
    }

    void attachTouchGamepad(SDL_Window* window)
    {
        SDL_SysWMinfo info;
        SDL_VERSION(&info.version);
        if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT)
            return;

        UIView* host = info.info.uikit.window.rootViewController.view;
        if (host)
            sGamepad = [[OMWTouchGamepad alloc] initWithHost:host];
    }

    void detachTouchGamepad()
    {
        [sGamepad stop];
        sGamepad = nil;
    }
}
