//
//  PiPManager.m
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
#include "PiPManager.h"
#include "AppSceneViewController.h"
#include "DecoratedAppSceneViewController.h"
#include "../LiveContainer/utils.h"

@interface PiPManager()
@property(nonatomic, strong) UIView *pipVideoCallContentView;
@property(nonatomic, strong) AVPictureInPictureVideoCallViewController *pipVideoCallViewController;
@property(nonatomic, strong) AVPictureInPictureController *pipController;
@property(nonatomic) AppSceneViewController* displayingVC;
@property(nonatomic, weak) CALayer *observedBoundsLayer;
@end


@implementation PiPManager
static PiPManager* sharedInstance = nil;

+ (instancetype)shared {
    if(!sharedInstance)
        sharedInstance = [[self alloc] init];
    return sharedInstance;
}

+ (nullable instancetype)sharedIfCreated {
    return sharedInstance;
}

+ (BOOL)isPiPActive {
    return sharedInstance != nil && sharedInstance.isPiP;
}

- (DecoratedAppSceneViewController *)displayingDecoratedVC {
    return (id)self.displayingVC.delegate;
}

- (BOOL)isPiP {
    return self.pipController.isPictureInPictureActive;
}

- (BOOL)isPiPWithVC:(AppSceneViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingVC == vc;
}

- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingDecoratedVC == vc;
}

- (instancetype)init {
    self = [super init];
    return self;
}

- (void)removeBoundsObserver {
    if (self.observedBoundsLayer) {
        [self.observedBoundsLayer removeObserver:self forKeyPath:@"bounds"];
        self.observedBoundsLayer = nil;
    }
}

- (void)deactivateAudioSession {
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

- (void)dealloc {
    [self removeBoundsObserver];
    if (_displayingVC) {
        _displayingVC = nil;
        [self deactivateAudioSession];
    }
}

- (void)startPiPWithVC:(AppSceneViewController*)vc {
    BOOL wasPiPActive = [self.pipController isPictureInPictureActive];
    [self.pipController stopPictureInPicture];
    if(self.displayingVC) {
        [self.displayingDecoratedVC unminimizeWindowPiP];
        [self pictureInPictureControllerDidStopPictureInPicture:self.pipController];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wasPiPActive * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSError* error = nil;
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
        [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&error];

        self.displayingVC = vc;
        self.pipVideoCallViewController = [AVPictureInPictureVideoCallViewController new];
        self.pipVideoCallViewController.preferredContentSize = vc.view.bounds.size;
        self.pipVideoCallContentView = [[UIView alloc] initWithFrame:self.pipVideoCallViewController.view.bounds];
        self.pipVideoCallContentView.layer.anchorPoint = CGPointMake(0, 0);
        self.pipVideoCallContentView.layer.position = CGPointMake(0, 0);
        [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
        AVPictureInPictureControllerContentSource* contentSource =  [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:vc.view contentViewController:self.pipVideoCallViewController];
        self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
        self.pipController.canStartPictureInPictureAutomaticallyFromInline = YES;
        self.pipController.delegate = self;
        [self.pipController setValue:@1 forKey:@"controlsStyle"];
        AVPictureInPictureController *targetController = self.pipController;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.pipController == targetController) {
                [targetController startPictureInPicture];
            }
        });
    });

}

- (void)stopPiP {
    [self.pipController stopPictureInPicture];
}

// PIP delegate
- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    [self.displayingDecoratedVC minimizeWindowPiP];
    self.pipVideoCallContentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
    self.pipVideoCallViewController.additionalSafeAreaInsets = self.displayingVC.view.safeAreaInsets;
    [self.pipVideoCallContentView addSubview:self.displayingVC.contentView];
    [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
    [self removeBoundsObserver];
    self.observedBoundsLayer = self.pipVideoCallViewController.view.layer;
    [self.observedBoundsLayer addObserver:self
                                forKeyPath:@"bounds"
                                   options:NSKeyValueObservingOptionNew
                                   context:NULL];
    self.pipVideoCallViewController.preferredContentSize = self.displayingVC.view.bounds.size;
    [self.displayingVC setBackgroundNotificationEnabled:false];
    self.displayingVC.shouldIgnoreSceneUpdates = YES;
}



- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    self.displayingVC.shouldIgnoreSceneUpdates = NO;
    [self.displayingDecoratedVC unminimizeWindowPiP];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != nil && self.pipController != nil && pictureInPictureController != self.pipController) {
        return;
    }
    [self removeBoundsObserver];
    AppSceneViewController *vc = self.displayingVC;
    DecoratedAppSceneViewController *decoratedVC = self.displayingDecoratedVC;
    if (vc) {
        vc.shouldIgnoreSceneUpdates = NO;
        if (vc.contentView && vc.view) {
            [vc.view insertSubview:vc.contentView atIndex:0];
        }
        BOOL shouldBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) || (decoratedVC && decoratedVC.view.hidden);
        [vc setBackgroundNotificationEnabled:shouldBackground];
        // resize if needed (eg orientation differs)
        [decoratedVC updateVerticalConstraints];
    }
    
    self.pipVideoCallContentView.transform = CGAffineTransformIdentity;
    self.displayingVC = nil;
    [self deactivateAudioSession];
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCAutoEndPiP"]) {
        self.pipController = nil;
        self.pipVideoCallViewController = nil;
    }
    // FIXME: HostingController path causes a tiny flicker during transition to and from PiP.
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    if (pictureInPictureController != nil && self.pipController != nil && pictureInPictureController != self.pipController) {
        return;
    }
    [self removeBoundsObserver];
    AppSceneViewController *vc = self.displayingVC;
    DecoratedAppSceneViewController *decoratedVC = self.displayingDecoratedVC;
    if (vc) {
        vc.shouldIgnoreSceneUpdates = NO;
        if (vc.contentView && vc.view && vc.contentView.superview != vc.view) {
            [vc.view insertSubview:vc.contentView atIndex:0];
        }
        [decoratedVC unminimizeWindowPiP];
    }
    self.pipVideoCallContentView.transform = CGAffineTransformIdentity;
    self.displayingVC = nil;
    [self deactivateAudioSession];
    NSLog(@"%@", error.description);
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(NSObject*)object change:(NSDictionary<NSString *,id> *) change context:(void *) context {
    CGRect rect = [change[@"new"] CGRectValue];
    CGFloat scale = self.displayingVC.scaleRatio;
    CGSize contentSize = self.displayingVC.contentView.bounds.size;
    if (contentSize.width <= 0 || contentSize.height <= 0 || scale <= 0) {
        return;
    }
    CGAffineTransform transform1 = CGAffineTransformScale(CGAffineTransformIdentity, rect.size.width / contentSize.width / scale, rect.size.height / contentSize.height / scale);
    self.pipVideoCallContentView.transform = transform1;
}

@end
