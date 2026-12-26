//
//  LCOSInstalledAppsProbe.h
//  LiveContainerSwiftUI
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCOSInstalledAppEntry : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, strong, nullable) NSURL *bundleURL;
@property (nonatomic, strong, nullable) NSURL *containerURL;
@property (nonatomic, assign) BOOL isSystemApp;
@end

@interface LCOSInstalledAppsProbe : NSObject
+ (NSArray<LCOSInstalledAppEntry *> *)installedApplications;
@end

NS_ASSUME_NONNULL_END
