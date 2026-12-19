//
//  LCDebugNotificationRegistry.h
//  ModuleLoader
//
//  Clean-room AGPL-3.0 NSNotificationCenter observer tracker with weak-reference
//  leak detection and backtrace/dladdr caller attribution.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCDebugNotificationRegistry : NSObject
+ (void)installIfNeeded;
+ (NSDictionary *)captureObserversAppOnly:(BOOL)appOnly leakedOnly:(BOOL)leakedOnly limit:(NSUInteger)limit;
@end

NS_ASSUME_NONNULL_END
