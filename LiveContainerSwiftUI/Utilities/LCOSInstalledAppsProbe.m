//
//  LCOSInstalledAppsProbe.m
//  LiveContainerSwiftUI
//
//  Reads the device's installed-app list via LSApplicationWorkspace. Bundle
//  paths and container paths are reported; reading another app's data
//  container remains restricted by the iOS sandbox.
//

#import "LCOSInstalledAppsProbe.h"

@implementation LCOSInstalledAppEntry
@end

@implementation LCOSInstalledAppsProbe

+ (NSArray<LCOSInstalledAppEntry *> *)installedApplications {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) return @[];
    id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
    if (!workspace || ![workspace respondsToSelector:@selector(allInstalledApplications)]) {
        return @[];
    }
    NSArray *applications = [workspace performSelector:@selector(allInstalledApplications)];
    if (![applications isKindOfClass:[NSArray class]]) return @[];

    NSMutableArray<LCOSInstalledAppEntry *> *entries = [NSMutableArray arrayWithCapacity:applications.count];
    for (id proxy in applications) {
        NSString *bundleID = [proxy respondsToSelector:@selector(bundleIdentifier)]
            ? [proxy performSelector:@selector(bundleIdentifier)] : nil;
        NSURL *bundleURL = [proxy respondsToSelector:@selector(bundleURL)]
            ? [proxy performSelector:@selector(bundleURL)] : nil;
        if (![bundleID isKindOfClass:[NSString class]] || bundleID.length == 0 ||
            ![bundleURL isKindOfClass:[NSURL class]]) {
            continue;
        }

        NSString *name = [proxy respondsToSelector:@selector(localizedName)]
            ? [proxy performSelector:@selector(localizedName)] : nil;
        NSString *version = nil;
        NSBundle *bundle = [NSBundle bundleWithURL:bundleURL];
        if (bundle) {
            NSString *display = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
            NSString *bundleName = [bundle objectForInfoDictionaryKey:@"CFBundleName"];
            if ([display isKindOfClass:[NSString class]] && display.length > 0) name = display;
            else if ([bundleName isKindOfClass:[NSString class]] && bundleName.length > 0) name = bundleName;
            NSString *shortVersion = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
            if ([shortVersion isKindOfClass:[NSString class]]) version = shortVersion;
        }
        if (![name isKindOfClass:[NSString class]] || name.length == 0) name = bundleID;
        if (![version isKindOfClass:[NSString class]]) version = @"";

        NSURL *containerURL = nil;
        if ([proxy respondsToSelector:@selector(containerURL)]) {
            id candidate = [proxy performSelector:@selector(containerURL)];
            if ([candidate isKindOfClass:[NSURL class]]) containerURL = candidate;
        }

        LCOSInstalledAppEntry *entry = [[LCOSInstalledAppEntry alloc] init];
        entry.bundleID = bundleID;
        entry.displayName = name;
        entry.version = version;
        entry.bundleURL = bundleURL;
        entry.containerURL = containerURL;
        entry.isSystemApp = [bundleURL.path hasPrefix:@"/System/"] ||
            [bundleID hasPrefix:@"com.apple."];
        [entries addObject:entry];
    }
    return entries;
}

@end
