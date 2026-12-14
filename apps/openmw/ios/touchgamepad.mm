#include "touchgamepad.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <utility>

#include <GameController/GameController.h>
#include <UIKit/UIKit.h>

#include <SDL.h>
#include <SDL_syswm.h>

namespace
{
    struct TouchAction
    {
        NSString* title;
        SDL_Scancode key = SDL_SCANCODE_UNKNOWN;
        Uint8 mouseButton = 0;
    };

    // Match OpenMW's default keyboard and mouse bindings.
    const std::array sActions{
        TouchAction{ @"Menu", SDL_SCANCODE_ESCAPE },
        TouchAction{ @"Use", SDL_SCANCODE_UNKNOWN, SDL_BUTTON_LEFT },
        TouchAction{ @"Inventory", SDL_SCANCODE_UNKNOWN, SDL_BUTTON_RIGHT },
        TouchAction{ @"Activate", SDL_SCANCODE_SPACE },
        TouchAction{ @"Jump", SDL_SCANCODE_E },
        TouchAction{ @"Weapon", SDL_SCANCODE_F },
        TouchAction{ @"Magic", SDL_SCANCODE_R },
        TouchAction{ @"Journal", SDL_SCANCODE_J },
        TouchAction{ @"Rest", SDL_SCANCODE_T },
        TouchAction{ @"Run", SDL_SCANCODE_LSHIFT },
        TouchAction{ @"Sneak", SDL_SCANCODE_LCTRL },
        TouchAction{ @"View", SDL_SCANCODE_TAB },
        TouchAction{ @"Auto-move", SDL_SCANCODE_Q },
        TouchAction{ @"Enter", SDL_SCANCODE_RETURN },
        TouchAction{ @"Quick save", SDL_SCANCODE_F5 },
        TouchAction{ @"Quick load", SDL_SCANCODE_F9 },
    };
}

@interface OMWTouchControl : UIView
@property(nonatomic, copy) void (^changed)(CGPoint, BOOL);
@property(nonatomic) BOOL editing;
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
    self.layer.cornerRadius = [self.accessibilityLabel isEqualToString:@"Move"]
            || [self.accessibilityLabel isEqualToString:@"Look"] ? CGRectGetHeight(self.bounds) / 2 : 10;
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    if (self.editing || _touch)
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
- (instancetype)initWithWindow:(SDL_Window*)window toggleFrameRate:(std::function<void()>)toggleFrameRate;
- (void)resetControls;
- (void)updateLook:(float)seconds turning:(BOOL)turning;
@end

namespace
{
    /// How far the move stick must be pushed before it moves or turns the player.
    constexpr CGFloat moveDeadZone = 0.25;
}

@implementation OMWTouchGamepad
{
    SDL_Window* _window;
    std::function<void()> _toggleFrameRate;
    OMWTouchControl* _move;
    OMWTouchControl* _look;
    NSMutableDictionary<NSString*, OMWTouchControl*>* _buttons;
    NSMutableDictionary<NSString*, NSArray<NSNumber*>*>* _positions;
    UIView* _toolbar;
    UIView* _palette;
    UIButton* _add;
    UIButton* _lock;
    UIButton* _visibility;
    BOOL _editing;
    BOOL _hiddenControls;
    /// A menu is open (or no game is running): only the Menu button shows.
    BOOL _inMenus;
    // A hardware keyboard, such as a Magic Keyboard, is attached: it does the controls' work, so none show.
    BOOL _keyboardAttached;
    CGPoint _lookDirection;
    /// The move stick's position; its left/right turns the player during gameplay.
    CGPoint _moveDirection;
    CGPoint _mousePosition;
    CGPoint _physicalMousePosition;
    BOOL _hasMousePosition;
    CGPoint _mouseRemainder;
    std::array<bool, 2> _directionPressed;
}

- (void)sendKey:(SDL_Scancode)key pressed:(BOOL)pressed
{
    SDL_Event event{};
    event.type = pressed ? SDL_KEYDOWN : SDL_KEYUP;
    event.key.windowID = SDL_GetWindowID(_window);
    event.key.state = pressed ? SDL_PRESSED : SDL_RELEASED;
    event.key.keysym.scancode = key;
    event.key.keysym.sym = SDL_GetKeyFromScancode(key);
    event.key.keysym.mod = SDL_GetModState();
    SDL_PushEvent(&event);
}

- (void)sendMouseButton:(Uint8)button pressed:(BOOL)pressed
{
    SDL_Event event{};
    event.type = pressed ? SDL_MOUSEBUTTONDOWN : SDL_MOUSEBUTTONUP;
    event.button.windowID = SDL_GetWindowID(_window);
    event.button.button = button;
    event.button.state = pressed ? SDL_PRESSED : SDL_RELEASED;
    event.button.clicks = 1;
    SDL_GetMouseState(&event.button.x, &event.button.y);
    SDL_PushEvent(&event);
}

- (void)updateMove:(CGPoint)direction
{
    // Forward and back use the movement keys; left and right turn instead of strafing (see updateLook).
    _moveDirection = direction;
    constexpr std::array<SDL_Scancode, 2> keys{ SDL_SCANCODE_W, SDL_SCANCODE_S };
    const std::array<bool, 2> pressed{ direction.y < -moveDeadZone, direction.y > moveDeadZone };
    for (std::size_t i = 0; i < keys.size(); ++i)
        if (pressed[i] != _directionPressed[i])
            [self sendKey:keys[i] pressed:pressed[i]];
    _directionPressed = pressed;
}

/// Shows what should show: nothing with a hardware keyboard attached, nothing but the toolbar's eye while the
/// player hid the controls, only the Menu button in menus, everything otherwise. Releases the controls it hides, so
/// no key or stick stays held.
- (void)applyVisibility
{
    OMWTouchControl* menu = _buttons[@"Menu"];
    for (OMWTouchControl* control in self.controls)
    {
        const BOOL hidden = _keyboardAttached || _hiddenControls || (_inMenus && control != menu);
        if (hidden && !control.hidden)
            [control reset];
        control.hidden = hidden;
    }
    _toolbar.hidden = _inMenus || _keyboardAttached;
    _add.hidden = _hiddenControls;
    _lock.hidden = _hiddenControls;
    if ((_inMenus || _keyboardAttached) && _palette)
    {
        [_palette removeFromSuperview];
        _palette = nil;
    }
}

- (void)updateLook:(float)seconds turning:(BOOL)turning
{
    if (_inMenus == turning)
    {
        _inMenus = !turning;
        [self applyVisibility];
    }

    // During gameplay the move stick's left/right turns the player like the look stick, scaled from its dead zone.
    CGPoint direction = _lookDirection;
    const CGFloat turn = std::abs(_moveDirection.x);
    if (turning && turn > moveDeadZone)
        direction.x = std::clamp<CGFloat>(direction.x + std::copysign((turn - moveDeadZone) / (1 - moveDeadZone),
                                              _moveDirection.x), -1, 1);

    if (std::hypot(direction.x, direction.y) < 0.09)
        return;

    const CGFloat speed = 640 * std::min(seconds, 0.05f);
    const CGFloat dx = direction.x * speed + _mouseRemainder.x;
    const CGFloat dy = direction.y * speed + _mouseRemainder.y;
    const int xrel = static_cast<int>(dx);
    const int yrel = static_cast<int>(dy);
    _mouseRemainder = CGPointMake(dx - xrel, dy - yrel);
    if (xrel == 0 && yrel == 0)
        return;

    int x, y, width, height;
    SDL_GetMouseState(&x, &y);
    SDL_GetWindowSize(_window, &width, &height);
    const CGPoint physical = CGPointMake(x, y);
    if (!_hasMousePosition || !CGPointEqualToPoint(physical, _physicalMousePosition))
        _mousePosition = physical;
    _hasMousePosition = YES;
    _physicalMousePosition = physical;
    _mousePosition.x = std::clamp<CGFloat>(_mousePosition.x + xrel, 0, std::max(0, width - 1));
    _mousePosition.y = std::clamp<CGFloat>(_mousePosition.y + yrel, 0, std::max(0, height - 1));

    SDL_Event event{};
    event.type = SDL_MOUSEMOTION;
    event.motion.windowID = SDL_GetWindowID(_window);
    event.motion.x = static_cast<int>(_mousePosition.x);
    event.motion.y = static_cast<int>(_mousePosition.y);
    event.motion.xrel = xrel;
    event.motion.yrel = yrel;
    SDL_PushEvent(&event);
}

- (void)configureDrag:(OMWTouchControl*)control
{
    control.editing = _editing;
    UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
    pan.enabled = _editing;
    [control addGestureRecognizer:pan];
}

- (OMWTouchControl*)stick:(NSString*)identifier
{
    OMWTouchControl* control = [[OMWTouchControl alloc] initWithTitle:@""];
    control.accessibilityLabel = identifier;
    [self configureDrag:control];
    UIView* thumb = [[UIView alloc] initWithFrame:CGRectMake(-22, -22, 44, 44)];
    thumb.backgroundColor = [UIColor colorWithWhite:1 alpha:0.55];
    thumb.layer.cornerRadius = 22;
    thumb.userInteractionEnabled = NO;
    thumb.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
        | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [control addSubview:thumb];

    __weak OMWTouchControl* weakControl = control;
    __weak OMWTouchGamepad* weakSelf = self;
    control.changed = ^(CGPoint point, BOOL pressed) {
        const CGRect bounds = weakControl.bounds;
        const CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        const CGFloat radius = std::max<CGFloat>(1, (bounds.size.width - 44) / 2);
        CGFloat x = pressed ? (point.x - center.x) / radius : 0;
        CGFloat y = pressed ? (point.y - center.y) / radius : 0;
        const CGFloat magnitude = std::max<CGFloat>(1, std::hypot(x, y));
        x /= magnitude;
        y /= magnitude;
        thumb.center = CGPointMake(center.x + x * radius, center.y + y * radius);
        OMWTouchGamepad* owner = weakSelf;
        if (!owner)
            return;
        if ([identifier isEqualToString:@"Move"])
            [owner updateMove:CGPointMake(x, y)];
        else
        {
            owner->_lookDirection = CGPointMake(x, y);
            if (!pressed)
                owner->_mouseRemainder = CGPointZero;
        }
    };
    [self addSubview:control];
    return control;
}

- (UIButton*)toolbarButton:(NSString*)title symbol:(NSString*)symbol action:(SEL)action
{
    UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
    if (symbol)
        [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    else
        [button setTitle:title forState:UIControlStateNormal];
    button.accessibilityLabel = title;
    button.tintColor = UIColor.whiteColor;
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [_toolbar addSubview:button];
    return button;
}

- (NSArray<OMWTouchControl*>*)controls
{
    return [@[_move, _look] arrayByAddingObjectsFromArray:_buttons.allValues];
}

- (void)addControl:(NSString*)identifier
{
    const auto spec = std::ranges::find_if(sActions, [&](const TouchAction& action) {
        return [identifier isEqualToString:action.title];
    });
    if (spec == sActions.end() || _buttons[identifier])
        return;

    OMWTouchControl* control = [[OMWTouchControl alloc] initWithTitle:identifier];
    control.accessibilityLabel = identifier;
    control.layer.cornerRadius = 10;
    [self configureDrag:control];
    UILongPressGestureRecognizer* remove = [[UILongPressGestureRecognizer alloc] initWithTarget:self
        action:@selector(removeControl:)];
    remove.enabled = _editing;
    [control addGestureRecognizer:remove];

    __weak OMWTouchGamepad* weakSelf = self;
    const TouchAction action = *spec;
    __block BOOL wasPressed = NO;
    control.changed = ^(CGPoint point, BOOL pressed) {
        if (wasPressed == pressed)
            return;
        wasPressed = pressed;
        if (action.mouseButton)
            [weakSelf sendMouseButton:action.mouseButton pressed:pressed];
        else
            [weakSelf sendKey:action.key pressed:pressed];
    };
    _buttons[identifier] = control;
    [self insertSubview:control belowSubview:_toolbar];
    [self setNeedsLayout];
}

- (instancetype)initWithWindow:(SDL_Window*)window toggleFrameRate:(std::function<void()>)toggleFrameRate
{
    self = [super initWithFrame:CGRectZero];
    if (self)
    {
        _window = window;
        _toggleFrameRate = std::move(toggleFrameRate);
        _buttons = [NSMutableDictionary new];
        NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
        NSDictionary* saved = [defaults dictionaryForKey:@"OpenMWTouchActionPositions"];
        _positions = saved ? [saved mutableCopy] : [NSMutableDictionary new];
        _move = [self stick:@"Move"];
        _look = [self stick:@"Look"];

        _toolbar = [UIView new];
        _toolbar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.77];
        _toolbar.layer.cornerRadius = 20;
        [self addSubview:_toolbar];
        _add = [self toolbarButton:@"Add action" symbol:@"plus.circle" action:@selector(togglePalette)];
        _lock = [self toolbarButton:@"Unlock layout" symbol:@"lock.fill" action:@selector(toggleEditing)];
        _visibility = [self toolbarButton:@"Hide controls" symbol:@"eye" action:@selector(toggleControls)];
        [self toolbarButton:@"FPS" symbol:nil action:@selector(toggleFrameRate)];
        [self toolbarButton:@"Cheats" symbol:nil action:@selector(openCheats)];

        NSArray<NSString*>* actionNames = [defaults stringArrayForKey:@"OpenMWTouchActions"];
        if (!actionNames)
            actionNames = @[@"Menu", @"Use", @"Inventory", @"Activate", @"Jump", @"Weapon"];
        for (NSString* name in actionNames)
            [self addControl:name];

        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillResignActive:)
            name:UIApplicationWillResignActiveNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardsChanged:)
            name:GCKeyboardDidConnectNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardsChanged:)
            name:GCKeyboardDidDisconnectNotification object:nil];
        _keyboardAttached = GCKeyboard.coalescedKeyboard != nil;
        if (_keyboardAttached)
            [self applyVisibility];
    }
    return self;
}

- (void)keyboardsChanged:(NSNotification*)notification
{
    // The notifications can arrive off the main thread, and the disconnecting keyboard may still be listed.
    dispatch_async(dispatch_get_main_queue(), ^{
        const BOOL attached = GCKeyboard.coalescedKeyboard != nil;
        if (attached == _keyboardAttached)
            return;
        _keyboardAttached = attached;
        if (attached && _editing)
            [self toggleEditing];
        [self applyVisibility];
    });
}

- (CGRect)safeArea
{
    return CGRectInset(UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets), 10, 8);
}

- (CGRect)travelAreaForControl:(UIView*)control
{
    CGRect area = [self safeArea];
    const CGFloat height = std::min(control.bounds.size.height, area.size.height);
    const CGFloat offset = std::clamp<CGFloat>(CGRectGetMaxY(_toolbar.frame) + 6 - CGRectGetMinY(area),
        0, std::max<CGFloat>(0, area.size.height - height));
    area.origin.y += offset;
    area.size.height -= offset;
    return CGRectInset(area, std::min(control.bounds.size.width, area.size.width) / 2, height / 2);
}

- (void)place:(OMWTouchControl*)control size:(CGSize)size fallback:(CGPoint)fallback
{
    control.bounds = CGRectMake(0, 0, size.width, size.height);
    const CGRect area = [self travelAreaForControl:control];
    NSArray<NSNumber*>* position = _positions[control.accessibilityLabel];
    control.center = position.count == 2
        ? CGPointMake(area.origin.x + position[0].doubleValue * area.size.width,
            area.origin.y + position[1].doubleValue * area.size.height)
        : CGPointMake(std::clamp(fallback.x, CGRectGetMinX(area), CGRectGetMaxX(area)),
            std::clamp(fallback.y, CGRectGetMinY(area), CGRectGetMaxY(area)));
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    const CGRect area = [self safeArea];
    const CGFloat left = CGRectGetMinX(area);
    const CGFloat right = CGRectGetMaxX(area);
    const CGFloat bottom = CGRectGetMaxY(area);
    CGFloat toolbarWidth = 0;
    for (UIButton* button in _toolbar.subviews)
    {
        const CGFloat width = std::max<CGFloat>(44, button.intrinsicContentSize.width + 12);
        button.frame = CGRectMake(toolbarWidth, 0, width, 44);
        toolbarWidth += width;
    }
    _toolbar.frame = CGRectMake(left, CGRectGetMinY(area), toolbarWidth, 44);

    const CGFloat stick = std::clamp<CGFloat>(area.size.height * 0.31, 80, 120);
    [self place:_move size:CGSizeMake(stick, stick) fallback:CGPointMake(left + stick / 2, bottom - stick / 2)];
    [self place:_look size:CGSizeMake(stick, stick) fallback:CGPointMake(right - stick / 2, bottom - stick / 2)];
    NSUInteger index = 0;
    for (const TouchAction& action : sActions)
        if (OMWTouchControl* control = _buttons[action.title])
        {
            const BOOL onLeft = (index % 2) == 0;
            const CGFloat x = onLeft ? left + 34 : right - 34;
            const CGFloat y = bottom - stick - 28 - (index / 2) * 50;
            [self place:control size:CGSizeMake(68, 44) fallback:CGPointMake(x, y)];
            ++index;
        }
    _palette.center = CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area));
}

- (void)saveLayout
{
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:_positions forKey:@"OpenMWTouchActionPositions"];
    [defaults setObject:_buttons.allKeys forKey:@"OpenMWTouchActions"];
}

- (void)drag:(UIPanGestureRecognizer*)gesture
{
    OMWTouchControl* control = (OMWTouchControl*)gesture.view;
    const CGRect area = [self travelAreaForControl:control];
    const CGPoint delta = [gesture translationInView:self];
    [gesture setTranslation:CGPointZero inView:self];
    const CGPoint center = CGPointMake(std::clamp(control.center.x + delta.x, CGRectGetMinX(area), CGRectGetMaxX(area)),
        std::clamp(control.center.y + delta.y, CGRectGetMinY(area), CGRectGetMaxY(area)));
    control.center = center;
    _positions[control.accessibilityLabel] = @[
        @((center.x - area.origin.x) / std::max<CGFloat>(area.size.width, 1)),
        @((center.y - area.origin.y) / std::max<CGFloat>(area.size.height, 1)),
    ];
    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled)
        [self saveLayout];
}

- (void)removeControl:(UILongPressGestureRecognizer*)gesture
{
    if (gesture.state != UIGestureRecognizerStateBegan)
        return;
    OMWTouchControl* control = (OMWTouchControl*)gesture.view;
    NSString* name = control.accessibilityLabel;
    [control reset];
    [control removeFromSuperview];
    [_buttons removeObjectForKey:name];
    [_positions removeObjectForKey:name];
    [self saveLayout];
    [self setNeedsLayout];
}

- (void)toggleEditing
{
    [self resetControls];
    _editing = !_editing;
    [_lock setImage:[UIImage systemImageNamed:_editing ? @"lock.open.fill" : @"lock.fill"] forState:UIControlStateNormal];
    _lock.accessibilityLabel = _editing ? @"Lock layout" : @"Unlock layout";
    _lock.tintColor = _editing ? UIColor.systemYellowColor : UIColor.whiteColor;
    for (OMWTouchControl* control in self.controls)
    {
        control.editing = _editing;
        control.layer.borderColor = (_editing ? UIColor.systemYellowColor : [UIColor colorWithWhite:1 alpha:0.5]).CGColor;
        for (UIGestureRecognizer* gesture in control.gestureRecognizers)
            gesture.enabled = _editing;
    }
    if (!_editing)
    {
        [_palette removeFromSuperview];
        _palette = nil;
    }
}

- (void)togglePalette
{
    if (_palette)
    {
        [_palette removeFromSuperview];
        _palette = nil;
        return;
    }
    if (!_editing)
        [self toggleEditing];

    const CGRect area = [self safeArea];
    const CGFloat width = std::min<CGFloat>(420, area.size.width);
    const CGFloat height = std::min<CGFloat>(258, area.size.height);
    UIScrollView* panel = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    panel.layer.cornerRadius = 16;
    _palette = panel;
    [self insertSubview:panel belowSubview:_toolbar];

    UILabel* title = [[UILabel alloc] initWithFrame:CGRectMake(14, 6, width - 28, 34)];
    title.text = @"Add action";
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    title.textColor = UIColor.whiteColor;
    [panel addSubview:title];
    const CGFloat cell = (width - 20) / 4;
    for (std::size_t i = 0; i < sActions.size(); ++i)
    {
        UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(10 + (i % 4) * cell, 44 + (i / 4) * 42, cell - 4, 38);
        button.backgroundColor = [UIColor colorWithWhite:0.24 alpha:1];
        button.layer.cornerRadius = 7;
        button.tag = i;
        button.enabled = !_buttons[sActions[i].title];
        button.alpha = button.enabled ? 1 : 0.42;
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = 0.65;
        [button setTitle:sActions[i].title forState:UIControlStateNormal];
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button addTarget:self action:@selector(pickAction:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:button];
    }
    panel.contentSize = CGSizeMake(width, 52 + ((sActions.size() + 3) / 4) * 42);
    [self setNeedsLayout];
}

- (void)pickAction:(UIButton*)sender
{
    NSString* name = sActions[sender.tag].title;
    _positions[name] = @[@0.5, @0.5];
    [self addControl:name];
    [self saveLayout];
    [_palette removeFromSuperview];
    _palette = nil;
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event
{
    UIView* hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

- (void)resetControls
{
    for (OMWTouchControl* control in self.controls)
        [control reset];
}

- (void)applicationWillResignActive:(NSNotification*)notification
{
    [self resetControls];
    _hasMousePosition = NO;
}

- (void)toggleControls
{
    if (_editing)
        [self toggleEditing];
    _hiddenControls = !_hiddenControls;
    [self resetControls];
    [self applyVisibility];
    [_visibility setImage:[UIImage systemImageNamed:_hiddenControls ? @"eye.slash" : @"eye"]
        forState:UIControlStateNormal];
    _visibility.accessibilityLabel = _hiddenControls ? @"Show controls" : @"Hide controls";
}

- (void)openCheats
{
    // DaisyUtils DebugMode opens Quick Cheats on F7.
    [self sendKey:SDL_SCANCODE_F7 pressed:YES];
    [self sendKey:SDL_SCANCODE_F7 pressed:NO];
}

- (void)toggleFrameRate
{
    _toggleFrameRate();
}
@end

namespace Ios
{
    namespace
    {
        OMWTouchGamepad* sOverlay;
    }

    void attachTouchGamepad(SDL_Window* window, std::function<void()> toggleFrameRate)
    {
        SDL_SysWMinfo info;
        SDL_VERSION(&info.version);
        if (!SDL_GetWindowWMInfo(window, &info) || info.subsystem != SDL_SYSWM_UIKIT)
            return;

        UIWindow* gameWindow = info.info.uikit.window;
        UIView* host = gameWindow.rootViewController.view;
        if (!host)
            return;

        sOverlay = [[OMWTouchGamepad alloc] initWithWindow:window toggleFrameRate:std::move(toggleFrameRate)];
        // Leave empty overlay areas in the SDL window's normal UIKit hit-test path.
        sOverlay.frame = host.bounds;
        sOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:sOverlay];
    }

    void updateTouchGamepad(float seconds, bool gameplay)
    {
        [sOverlay updateLook:seconds turning:gameplay];
    }

    void detachTouchGamepad()
    {
        [sOverlay resetControls];
        [sOverlay removeFromSuperview];
        sOverlay = nil;
    }
}
