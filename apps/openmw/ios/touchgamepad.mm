#include "touchgamepad.hpp"

#include <optional>
#include <string>

#include <GameController/GameController.h>
#include <UIKit/UIKit.h>

#include <SDL.h>
#include <SDL_syswm.h>

namespace
{
    NSSet<NSString*>* gamepadElements()
    {
        return [NSSet setWithArray:@[
            GCInputLeftThumbstick, GCInputRightThumbstick,
            GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY,
            GCInputLeftShoulder, GCInputRightShoulder, GCInputLeftTrigger, GCInputRightTrigger,
        ]];
    }

    GCVirtualController* sController;
}

@interface OMWTouchGamepad : NSObject
- (instancetype)initWithHost:(UIView*)host;
- (void)stop;
@end

@implementation OMWTouchGamepad
{
    UIButton* _toggle;
    BOOL _controlsHidden;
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
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
            [self allowForegroundJoystickEvents];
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

- (void)didBecomeActive:(NSNotification*)notification
{
    if (!_controlsHidden)
        [self allowForegroundJoystickEvents];
}

- (void)willResignActive:(NSNotification*)notification
{
    [self restoreJoystickHint];
}

- (void)toggle:(UIButton*)sender
{
    _controlsHidden = !_controlsHidden;
    BOOL hidden = _controlsHidden;
    for (NSString* element in gamepadElements())
        [sController updateConfigurationForElement:element configuration:^GCVirtualControllerElementConfiguration*(
            GCVirtualControllerElementConfiguration* configuration) {
            configuration.hidden = hidden;
            return configuration;
        }];

    if (hidden)
        [self restoreJoystickHint];
    else if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
        [self allowForegroundJoystickEvents];
    [_toggle setTitle:(hidden ? @"Show controls" : @"Hide controls") forState:UIControlStateNormal];
}

- (void)stop
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self restoreJoystickHint];
    [_toggle removeFromSuperview];
}
@end

namespace Ios
{
    namespace
    {
        OMWTouchGamepad* sGamepad;
    }

    void prepareTouchGamepad(std::function<void()> startGame)
    {
        GCVirtualControllerConfiguration* config = [GCVirtualControllerConfiguration new];
        config.elements = gamepadElements();
        @try
        {
            sController = [[GCVirtualController alloc] initWithConfiguration:config];
        }
        @catch (NSException* exception)
        {
            NSLog(@"Could not create the iOS virtual controller: %@", exception.reason);
            startGame();
            return;
        }

        __block BOOL completed = NO;
        void (^finish)(NSError*) = ^(NSError* error) {
            if (completed)
                return;
            completed = YES;
            if (error || !sController.controller)
            {
                NSLog(@"Could not connect the iOS virtual controller: %@",
                    error.localizedDescription ?: @"connection did not complete");
                [sController disconnect];
                sController = nil;
            }
            startGame();
        };
        [sController connectWithReplyHandler:^(NSError* error) {
            dispatch_async(dispatch_get_main_queue(), ^{ finish(error); });
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ finish(nil); });
    }

    void attachTouchGamepad(SDL_Window* window)
    {
        SDL_SysWMinfo info;
        SDL_VERSION(&info.version);
        if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT)
            return;

        UIView* host = info.info.uikit.window.rootViewController.view;
        if (host && sController.controller)
            sGamepad = [[OMWTouchGamepad alloc] initWithHost:host];
    }

    void detachTouchGamepad()
    {
        [sGamepad stop];
        sGamepad = nil;
        [sController disconnect];
        sController = nil;
    }
}
