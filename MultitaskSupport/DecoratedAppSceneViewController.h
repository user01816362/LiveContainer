#import "FoundationPrivate.h"
#import "AppSceneViewController.h"

@class ResizeHandleView;

@interface DecoratedAppSceneViewController : UIViewController<AppSceneViewControllerDelegate>
@property(nonatomic, null_unspecified) AppSceneViewController* appSceneVC;
@property(nonatomic, null_unspecified) UIStackView *view;
@property(nonatomic, null_unspecified) UINavigationBar *navigationBar;
@property(nonatomic, null_unspecified) UINavigationItem *navigationItem;
@property(nonatomic, null_unspecified) ResizeHandleView *resizeHandle;
@property(nonatomic, null_unspecified) UIView* contentView;

@property(nonatomic) BOOL isMaximized;
@property(nonatomic) BOOL isMinimized;
@property(nonatomic) CGFloat scaleRatio;
- (instancetype _Null_unspecified)initWindowName:(NSString * _Null_unspecified)windowName bundleId:(NSString * _Null_unspecified)bundleId dataUUID:(NSString * _Null_unspecified)dataUUID rootVC:(UIViewController * _Null_unspecified)rootVC;
- (instancetype _Null_unspecified)initWindowName:(NSString * _Null_unspecified)windowName bundleId:(NSString * _Null_unspecified)bundleId dataUUID:(NSString * _Null_unspecified)dataUUID debugMode:(BOOL)debugMode maximized:(BOOL)maximized rootVC:(UIViewController * _Null_unspecified)rootVC;
- (void)minimizeWindow;
- (void)restoreFromMinimize;
- (void)maximizeWindow;
- (void)minimizeWindowPiP;
- (void)unminimizeWindowPiP;
- (void)updateVerticalConstraints;
- (void)relinquishVideoRotation;
@property(nonatomic, copy, nullable) void (^ NS_SWIFT_SENDABLE pidAvailableHandler)(NSNumber * _Nullable pid, NSError * _Nullable error);
@end

