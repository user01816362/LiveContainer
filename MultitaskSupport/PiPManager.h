//
//  PiPManager.h
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
@import Foundation;
@import AVKit;
@import UIKit;
#import "FoundationPrivate.h"
#import "AppSceneViewController.h"

NS_ASSUME_NONNULL_BEGIN

NS_SWIFT_UI_ACTOR
@interface PiPManager : NSObject<AVPictureInPictureControllerDelegate>
@property (class, nonatomic, readonly) PiPManager *shared;
@property (class, nonatomic, readonly, nullable) PiPManager *sharedIfCreated;
@property (class, nonatomic, readonly) BOOL isPiPActive;
@property (nonatomic, readonly) bool isPiP;
- (BOOL)isPiPWithVC:(AppSceneViewController *)vc;
- (BOOL)isPiPWithDecoratedVC:(UIViewController *)vc;
- (void)stopPiP;
- (void)startPiPWithVC:(AppSceneViewController *)vc;

@end

NS_ASSUME_NONNULL_END
