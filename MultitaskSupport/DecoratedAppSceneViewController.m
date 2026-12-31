#import "DecoratedAppSceneViewController.h"
#import "ResizeHandleView.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "AppSceneViewController.h"
#import "UIKitPrivate+MultitaskSupport.h"
#import "PiPManager.h"
#import "VirtualWindowsHostView.h"
#import "../LiveContainer/Localization.h"
#import "../LiveContainer/LiveContainer/LCMultitaskRotation.h"
#import "utils.h"

@interface LCDecoratedWindowStackView : UIStackView
@property (nonatomic, weak) UIView *externalResizeHandle;
@property (nonatomic, weak) UINavigationBar *externalNavigationBar;
@end

@implementation LCDecoratedWindowStackView

- (UIView *)hitTestNavigationBarControlInView:(UIView *)view atPointInNavBar:(CGPoint)navPoint navBar:(UINavigationBar *)navBar {
    for (UIView *subview in view.subviews.reverseObjectEnumerator) {
        if (subview.hidden || !subview.userInteractionEnabled || subview.alpha <= 0.01) {
            continue;
        }
        if ([subview isKindOfClass:UIControl.class] && [(UIControl *)subview isEnabled]) {
            CGRect frameInNav = [subview convertRect:subview.bounds toView:navBar];
            if (CGRectContainsPoint(CGRectInset(frameInNav, -4.0, -4.0), navPoint)) {
                return subview;
            }
        }
        if (subview.subviews.count > 0) {
            UIView *nested = [self hitTestNavigationBarControlInView:subview atPointInNavBar:navPoint navBar:navBar];
            if (nested) {
                return nested;
            }
        }
    }
    return nil;
}

- (UIView *)hitTestNavigationBarAtPoint:(CGPoint)point withEvent:(UIEvent *)event {
    UINavigationBar *navBar = self.externalNavigationBar;
    if (!navBar || navBar.hidden || !navBar.userInteractionEnabled || navBar.alpha <= 0.01) {
        return nil;
    }
    CGPoint navPoint = [self convertPoint:point toView:navBar];
    if (CGRectContainsPoint(navBar.bounds, navPoint)) {
        return [navBar hitTest:navPoint withEvent:event] ?: navBar;
    }
    if (CGRectContainsPoint(CGRectInset(navBar.bounds, -10.0, -10.0), navPoint)) {
        return [self hitTestNavigationBarControlInView:navBar atPointInNavBar:navPoint navBar:navBar];
    }
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha <= 0.01) {
        return NO;
    }
    if ([super pointInside:point withEvent:event]) {
        return YES;
    }
    if ([self hitTestNavigationBarAtPoint:point withEvent:event] != nil) {
        return YES;
    }
    UIView *handle = self.externalResizeHandle;
    if (handle && !handle.hidden && handle.userInteractionEnabled && handle.alpha > 0.01) {
        CGPoint handlePoint = [self convertPoint:point toView:handle];
        if ([handle pointInside:handlePoint withEvent:event]) {
            return YES;
        }
    }
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha <= 0.01) {
        return nil;
    }
    UIView *navHit = [self hitTestNavigationBarAtPoint:point withEvent:event];
    if (navHit) {
        return navHit;
    }
    UIView *handle = self.externalResizeHandle;
    if (handle && !handle.hidden && handle.userInteractionEnabled && handle.alpha > 0.01) {
        CGPoint handlePoint = [self convertPoint:point toView:handle];
        if ([handle pointInside:handlePoint withEvent:event]) {
            return [handle hitTest:handlePoint withEvent:event] ?: handle;
        }
    }
    return [super hitTest:point withEvent:event];
}

@end

@interface DecoratedAppSceneViewController()
@property(nonatomic) NSArray* activatedVerticalConstraints;
@property(nonatomic) NSString* dataUUID;
@property(nonatomic) int pid;
@property(nonatomic) CGRect originalFrame;
@property(nonatomic) UIBarButtonItem *maximizeButton;
@property(nonatomic) bool isAppTerminationRequested;
@property(nonatomic) BOOL isObservingDefaults;
@property(nonatomic) BOOL isObservingKeyboard;
@property(nonatomic) BOOL didRemoveFromHierarchy;
@property(nonatomic) BOOL didShowTerminatedLabel;
@property(nonatomic) CGFloat keyboardShiftY;
@property(nonatomic) int rotationToken;
@property(nonatomic) UIInterfaceOrientationMask previousOrientation;
@property(nonatomic) BOOL maximizedForVideo;
@property(nonatomic) NSUInteger rotationGeneration;
@end

static UIInterfaceOrientation LCCurrentInterfaceOrientation(void) {
    UIWindowScene *windowScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        UIWindowScene *candidateScene = (UIWindowScene *)scene;
        if (candidateScene.activationState == UISceneActivationStateForegroundActive) {
            windowScene = candidateScene;
            break;
        }
        if (!windowScene) {
            windowScene = candidateScene;
        }
    }
    return windowScene ? windowScene.effectiveGeometry.interfaceOrientation : UIInterfaceOrientationPortrait;
}

@implementation DecoratedAppSceneViewController
@dynamic view;
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    BOOL defaultMaximized = [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"];
    return [self initWindowName:windowName bundleId:bundleId dataUUID:dataUUID debugMode:NO maximized:defaultMaximized rootVC:rootVC];
}

- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID debugMode:(BOOL)debugMode maximized:(BOOL)maximized rootVC:(UIViewController*)rootVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[LCDecoratedWindowStackView alloc] initWithFrame:self.view.frame];
    UIView *preferredRootView = rootVC.view ?: MultitaskDockManager.shared.keyWindow.rootViewController.view;
    [MultitaskDockManager.shared ensureWindowHostingViewAttachedTo:preferredRootView];
    if (!MultitaskDockManager.shared.windowHostingView.superview && preferredRootView) {
        UIView *fallbackHost = preferredRootView.subviews.firstObject ?: preferredRootView;
        MultitaskDockManager.shared.windowHostingView.frame = fallbackHost.bounds;
        MultitaskDockManager.shared.windowHostingView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [fallbackHost addSubview:MultitaskDockManager.shared.windowHostingView];
    }
    [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    [rootVC addChildViewController:self];
    
    _dataUUID = dataUUID;
    _rotationToken = -1;
    _scaleRatio = 1.0;
    _isMaximized = maximized;
    _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID debugMode:debugMode delegate:self];
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    __weak typeof(self) weakSelf = self;
    [self.navigationItem setTitleMenuProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions){
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.appSceneVC.isAppRunning) {
            return [UIMenu menuWithTitle:NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", nil) children:@[]];
        }
        NSMutableArray<UIMenuElement *> *items = [NSMutableArray arrayWithArray:@[
            [UIAction actionWithTitle:@"lc.multitask.videoLandscape".loc image:[UIImage systemImageNamed:@"rotate.left"] identifier:nil handler:^(UIAction * _Nonnull action) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (innerSelf) [innerSelf applyVideoOrientation:UIInterfaceOrientationMaskLandscape manual:YES];
            }],
            [UIAction actionWithTitle:@"lc.multitask.videoPortrait".loc image:[UIImage systemImageNamed:@"rotate.right"] identifier:nil handler:^(UIAction * _Nonnull action) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (innerSelf) [innerSelf applyVideoOrientation:UIInterfaceOrientationMaskPortrait manual:YES];
            }],
            [UIAction actionWithTitle:@"lc.multitask.copyPid".loc image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction * _Nonnull action) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf) return;
                UIPasteboard.generalPasteboard.string = @(innerSelf.appSceneVC.pid).stringValue;
            }],
            [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction * _Nonnull action) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf) return;
                if ([PiPManager.sharedIfCreated isPiPWithVC:innerSelf.appSceneVC]) {
                    [PiPManager.sharedIfCreated stopPiP];
                } else {
                    [PiPManager.shared startPiPWithVC:innerSelf.appSceneVC];
                }
            }]
        ]];
        if (strongSelf.appSceneVC.hasSpoofedViewport) {
            CGSize vp = strongSelf.appSceneVC.emulatedViewportSize;
            NSString *label = strongSelf.appSceneVC.emulatedViewportLabel;
            NSString *vpTitle = label.length > 0
                ? [NSString stringWithFormat:@"%@: %@ (%ld×%ld)", @"lc.multitask.emulateViewport".loc, label, (long)llround(vp.width), (long)llround(vp.height)]
                : [NSString stringWithFormat:@"%@ (%ld×%ld)", @"lc.multitask.emulateViewport".loc, (long)llround(vp.width), (long)llround(vp.height)];
            UIAction *viewportAction = [UIAction actionWithTitle:vpTitle
                                                           image:[UIImage systemImageNamed:@"aspectratio"]
                                                      identifier:nil
                                                         handler:^(UIAction * _Nonnull action) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf) return;
                [innerSelf setSpoofViewportEmulationEnabled:!innerSelf.appSceneVC.emulatedViewportEnabled];
            }];
            viewportAction.state = strongSelf.appSceneVC.emulatedViewportEnabled ? UIMenuElementStateOn : UIMenuElementStateOff;
            [items addObject:viewportAction];
        }
        [items addObject:[UICustomViewMenuElement elementWithViewProvider:^UIView *(UICustomViewMenuElement *element) {
            __strong typeof(weakSelf) innerSelf = weakSelf;
            if (!innerSelf) {
                return [[UIView alloc] initWithFrame:CGRectZero];
            }
            return [innerSelf scaleSliderViewWithTitle:@"lc.multitask.scale".loc min:0.5 max:2.0 value:innerSelf.scaleRatio stepInterval:0.01];
        }]];
        NSString *pidText = [NSString stringWithFormat:@"PID: %d", strongSelf.pid];
        return [UIMenu menuWithTitle:pidText children:items];
    }];
    
    UIImage *minimizeImage = [UIImage systemImageNamed:@"minus.circle"];
    UIImageConfiguration *minimizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    minimizeImage = [minimizeImage imageWithConfiguration:minimizeConfig];
    UIBarButtonItem *minimizeButton = [[UIBarButtonItem alloc] initWithImage:minimizeImage style:UIBarButtonItemStylePlain target:self action:@selector(minimizeWindow)];
    minimizeButton.tintColor = [UIColor systemYellowColor];
    
    NSString *maximizeImageName = _isMaximized ? @"arrow.down.right.and.arrow.up.left.circle" : @"arrow.up.left.and.arrow.down.right.circle";
    UIImage *maximizeImage = [UIImage systemImageNamed:maximizeImageName];
    UIImageConfiguration *maximizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    maximizeImage = [maximizeImage imageWithConfiguration:maximizeConfig];
    self.maximizeButton = [[UIBarButtonItem alloc] initWithImage:maximizeImage style:UIBarButtonItemStylePlain target:self action:@selector(maximizeWindow)];
    self.maximizeButton.tintColor = [UIColor systemGreenColor];
    
    UIImage *closeImage = [UIImage systemImageNamed:@"xmark.circle"];
    UIImageConfiguration *closeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    closeImage = [closeImage imageWithConfiguration:closeConfig];
    UIBarButtonItem *closeButton = [[UIBarButtonItem alloc] initWithImage:closeImage style:UIBarButtonItemStylePlain target:self action:@selector(closeWindow)];
    closeButton.tintColor = [UIColor systemRedColor];
    
    NSArray *barButtonItems = @[closeButton, self.maximizeButton, minimizeButton];
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        // resize handle overlaps the close button, so put the buttons on the left
        self.navigationItem.leftBarButtonItems = barButtonItems;
    } else {
        self.navigationItem.rightBarButtonItems = barButtonItems;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self adjustNavigationBarButtonSpacingWithNegativeSpacing:-8.0 rightMargin:-4.0];
    });

    return self;
}

- (void)setupDecoratedView {
    CGFloat navBarHeight = 44;
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(LCCurrentInterfaceOrientation());
    CGFloat contentW = isLandscape ? 480.0 : 320.0;
    CGFloat contentH = isLandscape ? 320.0 : 480.0;
    if (_appSceneVC.emulatedViewportEnabled && _appSceneVC.hasSpoofedViewport) {
        CGSize vp = _appSceneVC.emulatedViewportSize;
        CGFloat vpW = isLandscape ? MAX(vp.width, vp.height) : MIN(vp.width, vp.height);
        CGFloat vpH = isLandscape ? MIN(vp.width, vp.height) : MAX(vp.width, vp.height);
        CGFloat boxW = isLandscape ? 500.0 : 340.0;
        CGFloat boxH = isLandscape ? 320.0 : 500.0;
        if (vpW > 0.0 && vpH > 0.0) {
            CGFloat s = MIN(boxW / vpW, boxH / vpH);
            contentW = MAX(220.0, round(vpW * s));
            contentH = MAX(220.0, round(vpH * s));
        }
    }
    CGRect frame = CGRectMake(0, 0, contentW, contentH + navBarHeight);
    CGPoint rootViewCenter = self.view.superview.center;
    frame.origin = CGPointMake(rootViewCenter.x - frame.size.width / 2, rootViewCenter.y - frame.size.height / 2);
    
    if(_isMaximized) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        if (maxFrame.size.width > 0 && maxFrame.size.height > 0) {
            // save origin as normalized coordinates
            frame.origin.x /= maxFrame.size.width;
            frame.origin.y /= maxFrame.size.height;
        } else {
            frame.origin = CGPointZero;
        }
        self.originalFrame = frame;
    } else {
        self.view.frame = frame;
    }
    
    // Navigation bar
    UINavigationBar *navigationBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, navBarHeight)];
    navigationBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UINavigationItem *navigationItem = [[UINavigationItem alloc] initWithTitle:self.title];
    navigationBar.items = @[navigationItem];
    
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = _isMaximized ? 0.0 : 18.0;
    self.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.view.layer.masksToBounds = NO;

    self.navigationBar = navigationBar;
    self.navigationItem = navigationBar.items.firstObject;
    if (!self.navigationBar.superview) {
        [self.view addArrangedSubview:self.navigationBar];
    }
    
    CGRect contentFrame = CGRectMake(0, 0, self.view.frame.size.width, self.view.frame.size.height - navBarHeight);
    UIView *fixedPositionContentView = [[UIView alloc] initWithFrame:contentFrame];
    fixedPositionContentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        [self.view insertArrangedSubview:fixedPositionContentView atIndex:0];
    } else {
        [self.view addArrangedSubview:fixedPositionContentView];
    }
    [self.view sendSubviewToBack:fixedPositionContentView];
    
    self.contentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.layer.anchorPoint = self.contentView.layer.position = CGPointMake(0, 0);
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [fixedPositionContentView addSubview:self.contentView];
    
    UIPanGestureRecognizer *moveGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
    moveGesture.minimumNumberOfTouches = 1;
    moveGesture.maximumNumberOfTouches = 1;
    [self.navigationBar addGestureRecognizer:moveGesture];

    // Outer concentric Liquid Glass corner resize grabber (protrudes 14pt outside bottom-right corner)
    UIPanGestureRecognizer *resizeGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resizeWindow:)];
    resizeGesture.minimumNumberOfTouches = 1;
    resizeGesture.maximumNumberOfTouches = 1;
    CGFloat handleSize = 48.0;
    CGFloat handleOutset = 14.0;
    self.resizeHandle = [[ResizeHandleView alloc] initWithFrame:CGRectMake(
        self.view.frame.size.width - handleSize + handleOutset,
        self.view.frame.size.height - handleSize + handleOutset,
        handleSize,
        handleSize
    )];
    [self.resizeHandle setWindowCornerRadius:18.0];
    [self.resizeHandle addGestureRecognizer:resizeGesture];
    [self.view addSubview:self.resizeHandle];
    ((LCDecoratedWindowStackView *)self.view).externalResizeHandle = self.resizeHandle;
    ((LCDecoratedWindowStackView *)self.view).externalNavigationBar = self.navigationBar;
    
    self.view.layer.borderColor = UIColor.secondarySystemBackgroundColor.CGColor;
    self.view.layer.shadowColor = UIColor.blackColor.CGColor;
    
    [self addChildViewController:_appSceneVC];
    [self.view insertSubview:_appSceneVC.view atIndex:0];
    _appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    
    [self updateVerticalConstraints];
    [self updateWindowCornerStylingForMaximized:_isMaximized];
    [NSLayoutConstraint activateConstraints:@[
        [_appSceneVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_appSceneVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    if (!self.isObservingDefaults) {
        self.isObservingDefaults = YES;
        [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
        [defaults addObserver:self forKeyPath:@"LCMultitaskEmulateSpoofViewport" options:NSKeyValueObservingOptionNew context:NULL];
        [defaults addObserver:self forKeyPath:@"LCKeepMinimizedAppsActive" options:NSKeyValueObservingOptionNew context:NULL];
    }
    if (!self.isObservingKeyboard) {
        self.isObservingKeyboard = YES;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleKeyboardWillChangeFrame:) name:UIKeyboardWillChangeFrameNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleKeyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    }
    [self updateOriginalFrame];
}

- (void)handleKeyboardWillChangeFrame:(NSNotification *)notification {
    if (_isMaximized || self.view.hidden || !self.view.window || !self.view.superview) {
        return;
    }
    Class overlayClass = NSClassFromString(@"LCAgentOverlayWindow");
    UIWindowScene *windowScene = self.view.window.windowScene;
    if (overlayClass != Nil && windowScene) {
        UIWindow *activeKeyWindow = windowScene.keyWindow;
        if (!activeKeyWindow) {
            for (UIWindow *candidate in windowScene.windows) {
                if (candidate.isKeyWindow) {
                    activeKeyWindow = candidate;
                    break;
                }
            }
        }
        if (activeKeyWindow && [activeKeyWindow isKindOfClass:overlayClass]) {
            return;
        }
    }
    NSValue *endFrameValue = notification.userInfo[UIKeyboardFrameEndUserInfoKey];
    if (!endFrameValue) {
        return;
    }
    CGRect kbScreenFrame = endFrameValue.CGRectValue;
    UIWindow *window = self.view.window;
    CGRect kbInWindow = [window convertRect:kbScreenFrame fromWindow:nil];
    CGRect currentInWindow = [self.view.superview convertRect:self.view.frame toView:window];

    CGFloat unshiftedMaxY = CGRectGetMaxY(currentInWindow) + self.keyboardShiftY;
    CGFloat unshiftedMinY = CGRectGetMinY(currentInWindow) + self.keyboardShiftY;

    CGFloat targetShiftY = 0.0;
    if (!CGRectIsEmpty(kbInWindow) && CGRectGetMinY(kbInWindow) < CGRectGetMaxY(window.bounds) - 1.0) {
        CGFloat padding = 8.0;
        CGFloat neededShift = (unshiftedMaxY + padding) - CGRectGetMinY(kbInWindow);
        if (neededShift > 0.0) {
            CGFloat safeTop = window.safeAreaInsets.top + 8.0;
            CGFloat maxUpShift = MAX(0.0, unshiftedMinY - safeTop);
            targetShiftY = MIN(neededShift, maxUpShift);
        }
    }

    CGFloat delta = targetShiftY - self.keyboardShiftY;
    self.keyboardShiftY = targetShiftY;
    if (fabs(delta) < 0.5) {
        return;
    }

    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    NSInteger rawCurve = [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    UIViewAnimationOptions options = ((UIViewAnimationOptions)(rawCurve & 0x7) << 16) | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:duration delay:0.0 options:options animations:^{
        self.view.center = CGPointMake(self.view.center.x, self.view.center.y - delta);
    } completion:nil];
}

- (void)handleKeyboardWillHide:(NSNotification *)notification {
    CGFloat shift = self.keyboardShiftY;
    if (shift <= 0.0) {
        self.keyboardShiftY = 0.0;
        return;
    }
    self.keyboardShiftY = 0.0;
    if (_isMaximized) {
        return;
    }

    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    NSInteger rawCurve = [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    UIViewAnimationOptions options = ((UIViewAnimationOptions)(rawCurve & 0x7) << 16) | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:duration delay:0.0 options:options animations:^{
        self.view.center = CGPointMake(self.view.center.x, self.view.center.y + shift);
    } completion:nil];
}

- (void)observeVideoRequests {
    if (self.pid <= 0 || self.rotationToken >= 0) return;
    NSString *key = LCVideoRequestKey(self.pid);
    __weak typeof(self) weakSelf = self;
    int token = -1;
    uint32_t result = notify_register_dispatch(key.UTF8String, &token, dispatch_get_main_queue(), ^(int current) {
        typeof(self) owner = weakSelf;
        if (!owner || current != owner.rotationToken) return;
        NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
        if (![defaults boolForKey:LCFollowVideoRotation]) return;
        [defaults synchronize];
        NSDictionary *message = [defaults dictionaryForKey:key];
        NSNumber *time = message[@"time"], *raw = message[@"mask"];
        if (![time isKindOfClass:NSNumber.class] || ![raw isKindOfClass:NSNumber.class] ||
            fabs(CFAbsoluteTimeGetCurrent() - time.doubleValue) > 3) return;
        [defaults removeObjectForKey:key];
        [owner applyVideoOrientation:LCVideoOrientationMask(raw.unsignedIntegerValue) manual:NO];
    });
    if (result == NOTIFY_STATUS_OK) self.rotationToken = token;
}

- (void)stopObservingVideoRequests {
    if (_rotationToken < 0) return;
    notify_cancel(_rotationToken);
    _rotationToken = -1;
    [NSUserDefaults.lcSharedDefaults removeObjectForKey:LCVideoRequestKey(self.pid)];
}

- (BOOL)canRotateVideo {
    UIWindowScene *scene = self.view.window.windowScene;
    if (!scene || scene.activationState != UISceneActivationStateForegroundActive ||
        self.appSceneVC.shouldIgnoreSceneUpdates || !self.appSceneVC.isAppRunning) return NO;
    for (UIView *candidate in self.view.superview.subviews.reverseObjectEnumerator) {
        if (!candidate.hidden && candidate.alpha > 0.01) return candidate == self.view;
    }
    return NO;
}

- (void)relinquishVideoRotation {
    if (!self.previousOrientation && !self.maximizedForVideo) return;
    self.rotationGeneration++;
    UIInterfaceOrientationMask previous = self.previousOrientation;
    self.previousOrientation = 0;
    self.maximizedForVideo = NO;
    if (previous) {
        UIWindowSceneGeometryPreferencesIOS *geometry = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:previous];
        [self.view.window.windowScene requestGeometryUpdateWithPreferences:geometry errorHandler:nil];
    }
}

- (void)applyVideoOrientation:(UIInterfaceOrientationMask)mask manual:(BOOL)manual {
    if (![self canRotateVideo]) return;
    UIWindowScene *scene = self.view.window.windowScene;
    BOOL landscape = (mask & UIInterfaceOrientationMaskLandscape) != 0;
    if (!landscape && !manual && !self.previousOrientation &&
        (!mask || !self.isMaximized || !UIInterfaceOrientationIsLandscape(LCCurrentInterfaceOrientation()))) return;
    if (!mask) mask = self.previousOrientation;
    if (!mask) return;
    NSUInteger generation = ++self.rotationGeneration;
    if (landscape) {
        if (!self.previousOrientation) {
            UIInterfaceOrientation current = LCCurrentInterfaceOrientation();
            self.previousOrientation = current == UIInterfaceOrientationUnknown ? UIInterfaceOrientationMaskPortrait : (1UL << current);
        }
        if (!self.isMaximized) {
            self.maximizedForVideo = YES;
            [self maximizeWindow];
        }
    } else {
        self.previousOrientation = 0;
        if (self.maximizedForVideo && self.isMaximized) [self maximizeWindow];
        self.maximizedForVideo = NO;
        generation = self.rotationGeneration;
    }
    [self.view.window.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
    UIWindowSceneGeometryPreferencesIOS *geometry = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
    __weak typeof(self) weakSelf = self;
    [scene requestGeometryUpdateWithPreferences:geometry errorHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) owner = weakSelf;
            if (!owner || owner.rotationGeneration != generation) return;
            owner.previousOrientation = 0;
            if (owner.maximizedForVideo && owner.isMaximized) [owner maximizeWindow];
            owner.maximizedForVideo = NO;
            if (manual && [owner canRotateVideo]) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:nil]];
                [owner presentViewController:alert animated:YES completion:nil];
            }
        });
    }];
}

- (void)dealloc {
    if (_rotationToken >= 0) notify_cancel(_rotationToken);
    if (_isObservingDefaults) {
        _isObservingDefaults = NO;
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskBottomWindowBar"];
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskEmulateSpoofViewport"];
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCKeepMinimizedAppsActive"];
    }
    if (_isObservingKeyboard) {
        _isObservingKeyboard = NO;
        [NSNotificationCenter.defaultCenter removeObserver:self];
    }
    if (_pidAvailableHandler) {
        void (^pendingHandler)(NSNumber * _Nullable, NSError * _Nullable) = _pidAvailableHandler;
        _pidAvailableHandler = nil;
        NSError *deallocError = [NSError errorWithDomain:@"LiveProcess" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Window controller was deallocated before initialization completed."}];
        dispatch_async(dispatch_get_main_queue(), ^{
            pendingHandler(nil, deallocError);
        });
    }
}


// Stolen from UIKitester
- (UIView *)scaleSliderViewWithTitle:(NSString *)title min:(CGFloat)minValue max:(CGFloat)maxValue value:(CGFloat)initialValue stepInterval:(CGFloat)step {
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    containerView.exclusiveTouch = YES;

    UIStackView *stackView = [[UIStackView alloc] init];
    stackView.axis = UILayoutConstraintAxisVertical;
    stackView.spacing = 0.0;
    stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [containerView addSubview:stackView];
    
    [NSLayoutConstraint activateConstraints:@[
        [stackView.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:10.0],
        [stackView.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-8.0],
        [stackView.leadingAnchor constraintEqualToAnchor:containerView.leadingAnchor constant:16.0],
        [stackView.trailingAnchor constraintEqualToAnchor:containerView.trailingAnchor constant:-16.0]
    ]];
    
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont boldSystemFontOfSize:12.0];
    [stackView addArrangedSubview:label];
    
    _UIPrototypingMenuSlider *slider = [[_UIPrototypingMenuSlider alloc] init];
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = initialValue;
    slider.stepSize = step;
    
    NSLayoutConstraint *sliderHeight = [slider.heightAnchor constraintEqualToConstant:40.0];
    sliderHeight.active = YES;
    
    [stackView addArrangedSubview:slider];
    
    [slider addTarget:self action:@selector(scaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    
    return containerView;
}

- (void)setSpoofViewportEmulationEnabled:(BOOL)enabled {
    BOOL shouldEnable = enabled && self.appSceneVC.hasSpoofedViewport;
    if (self.appSceneVC.emulatedViewportEnabled == shouldEnable) {
        return;
    }
    self.appSceneVC.emulatedViewportEnabled = shouldEnable;
    self.appSceneVC.shouldSkipDebounceOnce = YES;
    if (!shouldEnable) {
        self.appSceneVC.view.backgroundColor = UIColor.clearColor;
        self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(self.scaleRatio, self.scaleRatio);
    }
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf.isMaximized) {
            [strongSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
}

- (void)scaleSliderChanged:(_UIPrototypingMenuSlider *)slider {
    if (self.appSceneVC.emulatedViewportEnabled) {
        self.appSceneVC.emulatedViewportEnabled = NO;
    }
    self.scaleRatio = slider.value;
    self.appSceneVC.scaleRatio = _scaleRatio;
    self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(_scaleRatio, _scaleRatio);
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if(weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            // it seems some apps don't honor these settings so we don't cover the top of the app
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
}

- (void)closeWindow {
    _isAppTerminationRequested = true;
    if([_appSceneVC isAppRunning]) {
        [_appSceneVC terminate];
    } else {
        [self appSceneVCAppDidExit:self.appSceneVC];
    }
}

- (BOOL)shouldPauseWhenMinimized {
    BOOL keepMinimizedActive = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCKeepMinimizedAppsActive"];
    BOOL isPiPActive = [PiPManager.sharedIfCreated isPiPWithVC:self.appSceneVC];
    return !keepMinimizedActive && !isPiPActive;
}

- (void)minimizeWindow {
    [self relinquishVideoRotation];
    if (self.view.hidden && self.isMinimized) {
        [[MultitaskDockManager shared] updateAutoHideForWindowVisibility];
        return;
    }
    self.isMinimized = YES;
    if ([self shouldPauseWhenMinimized]) {
        [self.appSceneVC setBackgroundNotificationEnabled:YES];
    }
    [[MultitaskDockManager shared] updateAutoHideForWindowVisibility];
    if (self.view.hidden) return;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformMakeScale(0.1, 0.1);
    } completion:^(BOOL finished) {
        if (!finished || !self.isMinimized) return;
        self.view.hidden = YES;
        self.view.transform = CGAffineTransformIdentity;
        [self.view.superview sendSubviewToBack:self.view];
        [[MultitaskDockManager shared] updateAutoHideForWindowVisibility];
    }];
}

- (void)restoreFromMinimize {
    BOOL wasMinimized = self.isMinimized;
    self.isMinimized = NO;
    if (wasMinimized) {
        [self.appSceneVC setBackgroundNotificationEnabled:NO];
    }
}

- (void)minimizeWindowPiP {
    [self relinquishVideoRotation];
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
    } completion:^(BOOL finished) {
        self.view.hidden = YES;
        [[MultitaskDockManager shared] updateAutoHideForWindowVisibility];
    }];
    [[MultitaskDockManager shared] updateAutoHideForWindowVisibility];
}

- (void)unminimizeWindowPiP {
    self.isMinimized = NO;
    [self.appSceneVC setBackgroundNotificationEnabled:NO];
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.hidden = NO;
        self.view.alpha = 1;
    } completion:^(__unused BOOL finished) {
        [[MultitaskDockManager shared] updateAutoHideForWindowVisibility];
    }];
}

- (void)maximizeWindow {
    void (^updateSettingsBlock)(UIMutableApplicationSceneSettings *settings);
    
    [MultitaskDockManager.shared noteHostTouchActivity];
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        [self relinquishVideoRotation];
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateWindowedFrameWithSettings:settings];
        };
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.view.frame = newFrame;
            [self updateWindowCornerStylingForMaximized:NO];
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            self.isMaximized = NO;
            UIImage *maximizeImage = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle"];
            UIImageConfiguration *maximizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
            self.maximizeButton.image = [maximizeImage imageWithConfiguration:maximizeConfig];
        }];
    } else {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        };
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = YES;
            [self updateVerticalConstraints];
            [self updateWindowCornerStylingForMaximized:YES];
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            UIImage *restoreImage = [UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left.circle"];
            UIImageConfiguration *restoreConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
            self.maximizeButton.image = [restoreImage imageWithConfiguration:restoreConfig];
        }];
    }
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    [self stopObservingVideoRequests];
    [self relinquishVideoRotation];
    [LCLiveRuntimeObjCBridge handleGuestExitedWithDataUUID:(self.dataUUID ?: @"") pid:self.pid];
    void (^pendingHandler)(NSNumber * _Nullable, NSError * _Nullable) = self.pidAvailableHandler;
    if (pendingHandler) {
        self.pidAvailableHandler = nil;
        NSError *exitError = [NSError errorWithDomain:@"LiveProcess" code:3 userInfo:@{NSLocalizedDescriptionKey: @"App terminated before initialization completed."}];
        pendingHandler(nil, exitError);
    }
    BOOL skipTerminationScreen = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCSkipTerminatedScreen"];
    BOOL isManual = _isAppTerminationRequested;
    if(isManual || skipTerminationScreen) {
        if (self.didRemoveFromHierarchy) {
            return;
        }
        self.didRemoveFromHierarchy = YES;
        
        MultitaskDockManager *dock = [MultitaskDockManager shared];
        [dock removeRunningApp:self.dataUUID];
        
        self.view.layer.masksToBounds = NO;
        [self willMoveToParentViewController:nil];
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
        } completion:^(BOOL b){
            [self.view removeFromSuperview];
            [self removeFromParentViewController];
        }];
        
        NSString *bundleId = vc.bundleId ?: self.appSceneVC.bundleId;
        if(skipTerminationScreen && bundleId.length > 0 && self.dataUUID.length > 0) {
            [MultitaskRelaunchManager scheduleRelaunchIfNeededWithBundleId:bundleId dataUUID:self.dataUUID isManualTermination:isManual];
        }
    } else if (!self.didShowTerminatedLabel) {
        self.didShowTerminatedLabel = YES;
        UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        label.numberOfLines = 0;
        label.text = NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", @"");
        label.textAlignment = NSTextAlignmentCenter;
        [self.view insertSubview:label atIndex:0];
    }
}

- (void)appSceneVC:(AppSceneViewController*)vc didInitializeWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        void (^handler)(NSNumber * _Nullable, NSError * _Nullable) = self.pidAvailableHandler;
        self.pidAvailableHandler = nil;
        if(error) {
            if (handler) {
                handler(nil, error);
            }
            NSString *message = error.localizedDescription ?: @"Unknown error";
            UIWindow *activeWindow = self.view.window ?: MultitaskDockManager.shared.keyWindow;
            UIViewController *presenter = activeWindow.rootViewController;
            while (presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed) {
                presenter = presenter.presentedViewController;
            }
            BOOL presentingOnSelf = (presenter == nil || presenter == self || presenter.isBeingDismissed || presenter.viewIfLoaded.window == nil);
            void (^performCleanup)(void) = ^{
                if (vc && vc.delegate == self) {
                    [vc appTerminationCleanUp];
                } else {
                    [self appSceneVCAppDidExit:vc];
                }
            };
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:message preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * _Nonnull action) {
                if (presentingOnSelf) {
                    performCleanup();
                }
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                UIPasteboard.generalPasteboard.string = message;
                if (presentingOnSelf) {
                    performCleanup();
                }
            }]];
            if (!presentingOnSelf) {
                [presenter presentViewController:alert animated:YES completion:nil];
                performCleanup();
            } else if (self.viewIfLoaded.window != nil && !self.isBeingDismissed) {
                [self presentViewController:alert animated:YES completion:nil];
            } else {
                performCleanup();
            }
        } else {
            self.pid = vc.pid;
            [self observeVideoRequests];
            [self updateOriginalFrame];
            if (handler) {
                handler(@(self.pid), nil);
            }
        }
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    // Set up initial settings such as frame, safe area, etc
    [self appSceneVC:vc didUpdateFromSettings:vc.presenter.scene.settings.mutableCopy transitionContext:nil lifecycleActionType:0];
}

- (void)appSceneVC:(AppSceneViewController*)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)baseSettings transitionContext:(id)newContext lifecycleActionType:(uint32_t)actionType {
    BOOL keepMinimizedActive = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCKeepMinimizedAppsActive"];
    BOOL isPiPActive = [PiPManager.sharedIfCreated isPiPWithVC:self.appSceneVC];
    BOOL shouldForeground = !self.isMinimized || keepMinimizedActive || isPiPActive;
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = baseSettings.userInterfaceStyle;
        settings.interfaceOrientation = baseSettings.interfaceOrientation;
        settings.deviceOrientation = baseSettings.deviceOrientation;
        settings.foreground = shouldForeground;
        
        if(self.isMaximized) {
            [self updateMaximizedFrameWithSettings:settings];
        } else {
            [self updateWindowedFrameWithSettings:settings];
        }
        CGFloat navHeight = self.navigationBar.hidden ? 0.0 : (self.appSceneVC.emulatedViewportEnabled ? self.navigationBar.frame.size.height : (self.navigationBar.frame.size.height / self.scaleRatio));
        CGRect newFrame = CGRectMake(0, 0, self.view.bounds.size.width, self.view.bounds.size.height - navHeight);
        
        if(UIInterfaceOrientationIsLandscape(baseSettings.interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = CGRectMake(0, 0, newFrame.size.width, newFrame.size.height);
        }
    }];
    if (!shouldForeground) {
        [self.appSceneVC setBackgroundNotificationEnabled:YES];
    }
}

- (void)adjustNavigationBarButtonSpacingWithNegativeSpacing:(CGFloat)spacing rightMargin:(CGFloat)margin {
    if (!self.navigationBar) return;
    [self findAndAdjustButtonBarStackView:self.navigationBar withSpacing:spacing rightMargin:margin];
}

- (void)findAndAdjustButtonBarStackView:(UIView *)view withSpacing:(CGFloat)spacing rightMargin:(CGFloat)margin {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:NSClassFromString(@"_UIButtonBarStackView")]) {
            if ([subview respondsToSelector:@selector(setSpacing:)]) {
                [(_UIButtonBarStackView *)subview setSpacing:spacing];
            }
            
            if (subview.superview) {
                for (NSLayoutConstraint *constraint in subview.superview.constraints) {
                    if ((constraint.firstItem == subview && constraint.firstAttribute == NSLayoutAttributeTrailing) ||
                        (constraint.secondItem == subview && constraint.secondAttribute == NSLayoutAttributeTrailing)) {
                        constraint.constant = (constraint.firstItem == subview) ? -margin : margin;
                        break;
                    }
                }
                
                [subview setNeedsLayout];
                [subview.superview setNeedsLayout];
            }
            
            return;
        }
        
        [self findAndAdjustButtonBarStackView:subview withSpacing:spacing rightMargin:margin];
    }
}


- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    id newValue = change[NSKeyValueChangeNewKey];
    if ([keyPath isEqualToString:@"LCKeepMinimizedAppsActive"]) {
        BOOL keepActive = [newValue respondsToSelector:@selector(boolValue)] ? [newValue boolValue] : NO;
        __weak typeof(self) weakSelf = self;
        dispatch_block_t applyBlock = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isMinimized) return;
            BOOL isPiPActive = [PiPManager.sharedIfCreated isPiPWithVC:strongSelf.appSceneVC];
            BOOL shouldPause = !keepActive && !isPiPActive;
            [strongSelf.appSceneVC setBackgroundNotificationEnabled:shouldPause];
        };
        if (NSThread.isMainThread) {
            applyBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), applyBlock);
        }
        return;
    }
    if ([keyPath isEqualToString:@"LCMultitaskEmulateSpoofViewport"]) {
        BOOL enabled = [newValue respondsToSelector:@selector(boolValue)] ? [newValue boolValue] : NO;
        __weak typeof(self) weakSelf = self;
        dispatch_block_t applyBlock = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf setSpoofViewportEmulationEnabled:enabled];
        };
        if (NSThread.isMainThread) {
            applyBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), applyBlock);
        }
        return;
    }
    if ([keyPath isEqualToString:@"LCMultitaskBottomWindowBar"]) {
        BOOL bottomWindowBar = [newValue respondsToSelector:@selector(boolValue)] ? [newValue boolValue] : NO;
        __weak typeof(self) weakSelf = self;
        dispatch_block_t applyBlock = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.view layoutIfNeeded];
            [UIView animateWithDuration:0.3 animations:^{
                if (bottomWindowBar) {
                    if (strongSelf.navigationItem.rightBarButtonItems.count > 0) {
                        strongSelf.navigationItem.leftBarButtonItems = strongSelf.navigationItem.rightBarButtonItems;
                        strongSelf.navigationItem.rightBarButtonItems = nil;
                    }
                    [strongSelf.view addArrangedSubview:strongSelf.navigationBar];
                } else {
                    if (strongSelf.navigationItem.leftBarButtonItems.count > 0) {
                        strongSelf.navigationItem.rightBarButtonItems = strongSelf.navigationItem.leftBarButtonItems;
                        strongSelf.navigationItem.leftBarButtonItems = nil;
                    }
                    [strongSelf.view insertArrangedSubview:strongSelf.navigationBar atIndex:0];
                }
                
                [strongSelf updateVerticalConstraints];
                [strongSelf updateWindowCornerStylingForMaximized:strongSelf.isMaximized];
                [strongSelf adjustNavigationBarButtonSpacingWithNegativeSpacing:-8.0 rightMargin:-4.0];
                
                if (strongSelf.isMaximized) {
                    [strongSelf.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                        [strongSelf updateMaximizedFrameWithSettings:settings];
                    }];
                }
                [strongSelf.view layoutIfNeeded];
            }];
        };
        if (NSThread.isMainThread) {
            applyBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), applyBlock);
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)moveWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    self.keyboardShiftY = 0.0;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    self.view.center = CGPointMake(self.view.center.x + point.x, self.view.center.y + point.y);
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;

    if (sender.state == UIGestureRecognizerStateBegan) {
        [self.resizeHandle setResizing:YES];
        [self.view.superview bringSubviewToFront:self.view];
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    } else if (sender.state == UIGestureRecognizerStateEnded ||
               sender.state == UIGestureRecognizerStateCancelled ||
               sender.state == UIGestureRecognizerStateFailed) {
        [self.resizeHandle setResizing:NO];
    }
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    CGRect frame = self.view.frame;
    frame.size.width = MAX(50, frame.size.width + point.x);
    frame.size.height = MAX(50, frame.size.height + point.y);
    self.view.frame = frame;
    [self updateShadowPath];
    [self updateOriginalFrame];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateShadowPath];
}

- (void)updateShadowPath {
    if (self.view.layer.shadowOpacity > 0.0f && !CGRectIsEmpty(self.view.bounds)) {
        CGFloat cornerRadius = self.view.layer.cornerRadius;
        self.view.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.view.bounds cornerRadius:cornerRadius].CGPath;
    } else {
        self.view.layer.shadowPath = NULL;
    }
}

- (void)updateWindowCornerStylingForMaximized:(BOOL)maximized {
    CGFloat radius = maximized ? 0.0 : 18.0;
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    CACornerMask topCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    CACornerMask bottomCorners = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;

    self.view.layer.masksToBounds = NO;
    self.view.layer.cornerRadius = radius;
    self.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.view.layer.borderWidth = maximized ? 0.0 : 1.0;
    self.view.layer.shadowOpacity = maximized ? 0.0f : 0.28f;
    self.view.layer.shadowRadius = 16.0;
    self.view.layer.shadowOffset = CGSizeMake(0, 8);
    [self updateShadowPath];

    self.navigationBar.layer.cornerRadius = 0.0;
    self.navigationBar.layer.masksToBounds = NO;

    self.appSceneVC.view.layer.cornerRadius = radius;
    self.appSceneVC.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.appSceneVC.view.layer.masksToBounds = !maximized;
    self.appSceneVC.view.layer.maskedCorners = bottomWindowBar ? topCorners : bottomCorners;

    self.resizeHandle.alpha = maximized ? 0.0 : 1.0;
    self.resizeHandle.userInteractionEnabled = !maximized;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    // FIXME: how to bring view to front when touching the passthrough view?
    for (UIView *other in self.view.superview.subviews) {
        if (other == self.view) continue;
        UIViewController *owner = other._viewDelegate;
        if ([owner isKindOfClass:DecoratedAppSceneViewController.class]) {
            [(DecoratedAppSceneViewController *)owner relinquishVideoRotation];
        }
    }
    [self.view.superview bringSubviewToFront:self.view];
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
        BOOL hideWindowBar = MultitaskDockManager.shared.isCollapsed && self.isMaximized;
        CGFloat navBarHeight = hideWindowBar ? 0 : 44;
        self.navigationBar.alpha = hideWindowBar ? 0 : 1;
        self.navigationBar.hidden = hideWindowBar;
        
        // Update safe area insets
        if(self.isMaximized) {
            self.appSceneVC.shouldSkipDebounceOnce = YES;
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
        
        [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
        if(bottomWindowBar) {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-navBarHeight],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        } else {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        }
        [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];

        [self.view layoutIfNeeded];
    }];
}

- (UIEdgeInsets)updateMaximizedSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    if(self.navigationBar.hidden) {
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets = UIEdgeInsetsZero;
    } else if(bottomWindowBar) {
        // allow the control bar to overlap the bottom safe area
        safeAreaInsets.bottom = 0;
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets.top = safeAreaInsets.left = safeAreaInsets.right = 0;
    } else {
        settings.peripheryInsets = UIEdgeInsetsMake(0, safeAreaInsets.left, safeAreaInsets.bottom, safeAreaInsets.right);
        safeAreaInsets.bottom = safeAreaInsets.left = safeAreaInsets.right = 0;
    }
    
    // scale peripheryInsets to match the scale ratio
    settings.peripheryInsets = UIEdgeInsetsMake(settings.peripheryInsets.top/_scaleRatio, settings.peripheryInsets.left/_scaleRatio, settings.peripheryInsets.bottom/_scaleRatio, settings.peripheryInsets.right/_scaleRatio);
    if(UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        UIInterfaceOrientation currentOrientation = LCCurrentInterfaceOrientation();
        if(UIInterfaceOrientationIsLandscape(currentOrientation)) {
            safeAreaInsets.top = 0;
        }
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(settings.peripheryInsets, currentOrientation);

    } else {
        settings.safeAreaInsetsPortrait = UIEdgeInsetsMake(settings.peripheryInsets.top, settings.peripheryInsets.left, settings.peripheryInsets.bottom, settings.peripheryInsets.right);
    }
    
    safeAreaInsets.bottom = 0;
    return safeAreaInsets;
}

- (void)updateMaximizedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, [self updateMaximizedSafeAreaWithSettings:settings]);
    self.view.frame = maxFrame;
}

- (void)updateWindowedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, safeAreaInsets);
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
    
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGRect frame = CGRectZero;
    frame.size.width = MIN(newFrame.size.width, maxFrame.size.width);
    frame.size.height = MIN(newFrame.size.height, maxFrame.size.height);
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset, MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset, center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(center.y - frame.size.height / 2, CGRectGetMaxY(maxFrame) - frame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = frame;
    }];
}

- (void)updateOriginalFrame {
    if(_isMaximized) return;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    if (maxFrame.size.width <= 0 || maxFrame.size.height <= 0) return;
    // save origin as normalized coordinates
    self.originalFrame = CGRectMake(self.view.frame.origin.x / maxFrame.size.width, self.view.frame.origin.y / maxFrame.size.height, self.view.frame.size.width, self.view.frame.size.height);
}

@end
