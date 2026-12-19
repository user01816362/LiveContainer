//
//  Notification.m
//  LiveContainer
//
//  Created by s s on 2025/7/21.
//

#import "UserNotifications/UserNotifications.h"
#import "../LiveContainer/utils.h"
@interface UNUserNotificationCenter(private)
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

__attribute__((constructor))
static void UNHooksInit(void) {
    if(!NSUserDefaults.lcGuestAppId) return;
    if([NSUserDefaults.guestAppInfo[@"fixLocalNotification"] boolValue] || NSUserDefaults.isSideStore) {
        NSBundle *hostBundle = NSUserDefaults.lcMainBundle;
        if (NSUserDefaults.isLiveProcess) {
            // Use the root application's bundle identifier rather than LiveProcess.appex's ID.
            NSString *hostBundlePath = hostBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            NSBundle *resolvedHostBundle = [NSBundle bundleWithPath:hostBundlePath];
            if (resolvedHostBundle.bundleIdentifier.length > 0) {
                hostBundle = resolvedHostBundle;
            }
        }
        NSString *hostBundleId = hostBundle.bundleIdentifier;
        if (hostBundleId.length > 0) {
            [UNUserNotificationCenter.currentNotificationCenter setBundleIdentifier:hostBundleId];
        }
    }
}
