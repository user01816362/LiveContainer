//
//  VirtualWindowsHostView.m
//  LiveContainer
//
//  Created by Duy Tran on 22/2/26.
//
#import "DecoratedAppSceneViewController.h"
#import "VirtualWindowsHostView.h"
#import "LiveContainerSwiftUI-Swift.h"

@implementation VirtualWindowsHostView
- (instancetype)init {
    CGRect frame = CGRectZero;
    UIWindowScene *fallbackScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.activationState == UISceneActivationStateForegroundActive) {
            UIWindow *window = windowScene.keyWindow ?: windowScene.windows.firstObject;
            if (window) {
                frame = window.bounds;
                break;
            }
        }
        if (!fallbackScene) {
            fallbackScene = windowScene;
        }
    }
    if (CGRectIsEmpty(frame) && fallbackScene) {
        UIWindow *window = fallbackScene.keyWindow ?: fallbackScene.windows.firstObject;
        if (window) {
            frame = window.bounds;
        }
    }
    self = [super initWithFrame:frame];
    if (!self) {
        return nil;
    }
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.shouldForwardTapAction = YES;
    return self;
}
- (BOOL)handleStatusBarTapAction:(UIAction *)action {
    if(!self.shouldForwardTapAction) return NO;
    // grab the frontmost app window, if it's visible pass this event to it
    UIView *frontmostView = self.subviews.lastObject;
    if(!frontmostView) {
        return NO;
    }
    if(!frontmostView.hidden) {
        DecoratedAppSceneViewController *decoratedVC = (id)frontmostView._viewDelegate;
        [decoratedVC.appSceneVC handleStatusBarTapAction:action];
    }
    return !frontmostView.hidden;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView* hitView = [super hitTest:point withEvent:event];
    if(hitView == self) {
        self.shouldForwardTapAction = NO;
        return nil;
    } else {
        self.shouldForwardTapAction = YES;
        if (event != nil && event.type == UIEventTypeTouches && hitView != nil) {
            [[MultitaskDockManager shared] noteHostTouchActivity];
        }
        return hitView;
    }
}
@end
