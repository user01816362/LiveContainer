//
//  UIKitHooks.m
//  LiveContainer
//
//  Created by Duy Tran on 25/6/26.
//
@import ObjectiveC;
#import "utils.h"
#import "UIKitPrivate+MultitaskSupport.h"

static BOOL LCHasRemoteSheetProviderSelector;

UIEdgeInsets LCUIEdgeInsetsRotateToOrientation(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    switch(orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return UIEdgeInsetsMake(insets.left, 0, insets.right, insets.bottom);
        case UIInterfaceOrientationLandscapeRight:
            return UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, 0);
        default:
            return insets;
    }
}

// Fix _UIPrototypingMenuSlider not continually updating its value
@implementation _UIFluidSliderInteraction(Hook)
- (NSInteger)_state {
    return 2;
}
@end

@interface FBScene(hooks)
- (void)hook__performUpdateWithoutActivation:(void (^)(UIMutableApplicationSceneSettings *settings, FBSSceneTransitionContext *context))updateBlock;
@end

/// Hook to fix safe area scaling and orientation. We use superview's safeAreaInsets because self one tends to bug out with certain scaling, and also allows us to customize safe area while in PiP mode later on.
void hook_FBScene_performUpdateWithoutActivation(FBScene* self, SEL _cmd, void (^updateBlock)(UIMutableApplicationSceneSettings *, FBSSceneTransitionContext *)) {
    // We don't wanna mess up system extensions on iOS 26+
    if(LCHasRemoteSheetProviderSelector && self.ui_viewServiceComponent) {
        [self hook__performUpdateWithoutActivation:updateBlock];
        return;
    }
    
    _UISceneHostingController *controller = self.delegate;
    _UISceneHostingView *view = controller.sceneView;
    id wrappedBlock = ^(UIMutableApplicationSceneSettings *settings, FBSSceneTransitionContext *context) {
        updateBlock(settings, context);
        CGAffineTransform transform = view.transform;
        UIView *superview = view.superview;
        UIWindow *window = view.window;
        UIEdgeInsets orig = superview.safeAreaInsets;
        if(LCHasRemoteSheetProviderSelector && UIInterfaceOrientationIsLandscape(settings.interfaceOrientation)) {
            // apps with glass has an extra top safe area space, so clear it (will it cause inconsistencies?)
            orig.top = 0;
        }
        if (superview && window) {
            CGFloat topOverlap = 0.0;
            CGFloat windowTopInset = window.safeAreaInsets.top;
            if (windowTopInset > 0.0) {
                CGRect windowTopBand = CGRectMake(window.bounds.origin.x, window.bounds.origin.y, window.bounds.size.width, windowTopInset);
                CGRect topBandInSuperview = [superview convertRect:windowTopBand fromView:window];
                CGRect intersection = CGRectIntersection(superview.bounds, topBandInSuperview);
                if (!CGRectIsNull(intersection) && !CGRectIsEmpty(intersection)) {
                    topOverlap = MAX(topOverlap, CGRectGetMaxY(intersection) - CGRectGetMinY(superview.bounds));
                }
            }
            CGRect statusBarFrame = window.windowScene.statusBarManager.statusBarFrame;
            if (!CGRectIsEmpty(statusBarFrame)) {
                CGRect statusBarInSuperview = [superview convertRect:statusBarFrame fromView:window];
                CGRect intersection = CGRectIntersection(superview.bounds, statusBarInSuperview);
                if (!CGRectIsNull(intersection) && !CGRectIsEmpty(intersection)) {
                    topOverlap = MAX(topOverlap, CGRectGetMaxY(intersection) - CGRectGetMinY(superview.bounds));
                }
            }
            orig.top = MAX(orig.top, topOverlap);
        }
        CGFloat scaleX = fabs(transform.a) > 1e-6 ? transform.a : 1.0;
        CGFloat scaleY = fabs(transform.d) > 1e-6 ? transform.d : 1.0;
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / scaleY, orig.left / scaleX, orig.bottom / scaleY, orig.right / scaleX);
        settings.safeAreaEdgeInsets = insets;
        // fix orientation
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(insets, settings.interfaceOrientation);
    };
    [self hook__performUpdateWithoutActivation:wrappedBlock];
}

void UIKitFixesInit(void) {
    Class FBSceneClass = PrivClass(FBScene);
    LCHasRemoteSheetProviderSelector = [FBSceneClass instancesRespondToSelector:@selector(ui_viewServiceComponent)];
    class_addMethod(FBSceneClass, @selector(hook__performUpdateWithoutActivation:), (IMP)hook_FBScene_performUpdateWithoutActivation, "v@:@");
    swizzle(FBSceneClass, @selector(_performUpdateWithoutActivation:), @selector(hook__performUpdateWithoutActivation:));
}
