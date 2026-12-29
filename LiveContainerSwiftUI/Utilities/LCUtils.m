@import Darwin;
@import MachO;
@import UIKit;
@import UniformTypeIdentifiers;
@import Security;
#import <IOKit/IOKitLib.h>

#import "LCUtils.h"
#import "unarchive.h"
#import "../../LiveContainer/LCSharedUtils.h"
#import "LCAppInfo.h"
#import "../../MultitaskSupport/DecoratedAppSceneViewController.h"
#import "../codesign/CodeSigner.h"
#import "LiveContainerSwiftUI-Swift.h"

void* SecTaskCreateFromSelf(CFAllocatorRef allocator);
CFTypeRef SecTaskCopyValueForEntitlement(void *task, CFStringRef key, CFErrorRef *error);

@interface SecuritySigner (LCPrivateForceSign)
+ (NSProgress *)signWithAppURL:(NSURL *)appURL key:(nullable NSData *)key pass:(nullable NSString *)pass forceSign:(BOOL)forceSign completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler;
@end

// make SFSafariView happy and open data: URLs
@implementation NSURL(hack)
- (BOOL)safari_isHTTPFamilyURL {
    // Screw it, Apple
    return YES;
}
@end

@implementation LCUtils
#pragma mark Certificate & password

+ (NSData *)certificateData {
    return [LCSharedUtils certificateData];
}

+ (void)setCertificatePassword:(NSString *)certPassword {
    NSData *certData = [LCSharedUtils certificateData];
    if (certData) {
        [LCSharedUtils saveCertificateData:certData password:(certPassword ?: @"")];
    }
}


#pragma mark Multitasking
+ (NSString *)liveProcessBundleIdentifier {
    // first check if we have LiveProcess extension in our own bundle
    NSBundle *liveProcessBundle = [NSBundle bundleWithPath:[NSBundle.mainBundle.builtInPlugInsPath stringByAppendingPathComponent:@"LiveProcess.appex"]];
    if(liveProcessBundle) {
        return liveProcessBundle.bundleIdentifier;
    }
    
    // in LC2, attempt to guess LC1's LiveProcess extension
    NSString *teamId = LCSharedUtils.teamIdentifier;
    if (teamId.length == 0) {
        return nil;
    }
    NSString *bundleID = [[@"com.kdt.livecontainer" stringByAppendingPathExtension:teamId]
                          stringByAppendingPathExtension:@"LiveProcess"];
    if([NSExtension extensionWithIdentifier:bundleID error:nil]) {
        return bundleID;
    }
    
    return nil;
}

static BOOL LCIsAgentOverlayWindow(UIWindow * _Nullable window) {
    if (!window) {
        return NO;
    }
    Class overlayClass = NSClassFromString(@"LCAgentOverlayWindow");
    return overlayClass != Nil && [window isKindOfClass:overlayClass];
}

static UIWindow * _Nullable LCPrimaryHostWindowInScene(UIWindowScene * _Nullable windowScene) {
    if (!windowScene) {
        return nil;
    }
    if (windowScene.keyWindow && !LCIsAgentOverlayWindow(windowScene.keyWindow) && windowScene.keyWindow.rootViewController) {
        return windowScene.keyWindow;
    }
    for (UIWindow *window in windowScene.windows) {
        if (LCIsAgentOverlayWindow(window)) {
            continue;
        }
        if (window.isKeyWindow && window.rootViewController) {
            return window;
        }
    }
    for (UIWindow *window in windowScene.windows) {
        if (LCIsAgentOverlayWindow(window)) {
            continue;
        }
        if (!window.isHidden && window.windowLevel == UIWindowLevelNormal && window.rootViewController) {
            return window;
        }
    }
    for (UIWindow *window in windowScene.windows) {
        if (LCIsAgentOverlayWindow(window)) {
            continue;
        }
        if (window.rootViewController) {
            return window;
        }
    }
    return nil;
}

+ (void)launchMultitaskGuestApp:(nonnull NSString *)displayName completionHandler:(void (^ _Nullable)(NSNumber * _Nullable pid, NSError * _Nullable error))completionHandler {
    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    NSString *bundleId = [lcUserDefaults stringForKey:@"selected"];
    NSString *dataUUID = [lcUserDefaults stringForKey:@"selectedContainer"];
    
    [lcUserDefaults removeObjectForKey:@"selected"];
    [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    
    BOOL defaultMaximized = [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"];
    [self launchMultitaskGuestApp:(bundleId ?: @"")
                      displayName:displayName
                         dataUUID:(dataUUID ?: @"")
                        debugMode:NO
                   startMaximized:defaultMaximized
                     collapseDock:NO
                completionHandler:completionHandler];
}

+ (void)launchMultitaskGuestApp:(nonnull NSString *)bundleId
                    displayName:(nonnull NSString *)displayName
                       dataUUID:(nonnull NSString *)dataUUID
                      debugMode:(BOOL)debugMode
                 startMaximized:(BOOL)startMaximized
                   collapseDock:(BOOL)collapseDock
              completionHandler:(void (^ _Nullable)(NSNumber * _Nullable pid, NSError * _Nullable error))completionHandler {
    if(!self.liveProcessBundleIdentifier) {
        NSError *error = [NSError errorWithDomain:displayName code:2 userInfo:@{NSLocalizedDescriptionKey: @"LiveProcess extension not found. Please reinstall LiveContainer and select Keep Extensions"}];
        if (completionHandler) completionHandler(nil, error);
        return;
    }

    if (bundleId.length == 0 || dataUUID.length == 0) {
        NSError *error = [NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Missing bundle identifier or container identifier."}];
        if (completionHandler) completionHandler(nil, error);
        return;
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        if(!debugMode && !collapseDock && UIApplication.sharedApplication.supportsMultipleScenes && [NSUserDefaults.lcSharedDefaults integerForKey:@"LCMultitaskMode"] == 1) {
            [MultitaskWindowManager openAppWindowWithDisplayName:displayName dataUUID:dataUUID bundleId:bundleId pidCallback:completionHandler];
            MultitaskDockManager *dock = [MultitaskDockManager shared];
            [dock addRunningApp:displayName appUUID:dataUUID view:nil];
            return;
        }
        
        UIWindowScene *windowScene = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *candidate = (UIWindowScene *)scene;
            if (candidate.activationState == UISceneActivationStateForegroundActive) {
                windowScene = candidate;
                break;
            }
            if (!windowScene) {
                windowScene = candidate;
            }
        }
        UIWindow *primaryHostWindow = LCPrimaryHostWindowInScene(windowScene);
        UIViewController *rootVC = primaryHostWindow.rootViewController;
        if (!rootVC) {
            NSError *error = [NSError errorWithDomain:@"LiveProcess"
                                                 code:3
                                             userInfo:@{NSLocalizedDescriptionKey: @"Unable to locate an active host root view controller for Multitask launch."}];
            if (completionHandler) completionHandler(nil, error);
            return;
        }

        MultitaskDockManager *dock = [MultitaskDockManager shared];
        BOOL shouldCollapseDock = collapseDock || [NSUserDefaults.lcSharedDefaults boolForKey:@"LCDockStartCollapsed"];
        BOOL dockWasAlreadyVisible = dock.isVisible;
        if (shouldCollapseDock && !dockWasAlreadyVisible) {
            [dock prepareInitialCollapsedState:YES];
        }

        DecoratedAppSceneViewController *launcherView = [[DecoratedAppSceneViewController alloc] initWindowName:displayName
                                                                                                       bundleId:bundleId
                                                                                                       dataUUID:dataUUID
                                                                                                      debugMode:debugMode
                                                                                                      maximized:startMaximized
                                                                                                         rootVC:rootVC];
        // Wire PID callback
        launcherView.pidAvailableHandler = completionHandler;
        if (startMaximized && rootVC.view) {
            launcherView.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            launcherView.view.frame = rootVC.view.bounds;
        } else {
            launcherView.view.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
            launcherView.view.center = rootVC.view.center;
        }

        if (shouldCollapseDock) {
            if (dockWasAlreadyVisible) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!dock.isCollapsed) {
                        [dock toggleDockCollapse];
                    } else {
                        [dock notifyDockCollapseChanged];
                    }
                });
            } else if (startMaximized) {
                [launcherView updateVerticalConstraints];
            }
        }
    });
}

#pragma mark Code signing

+ (nullable NSProgress *)signAppBundleWithURL:(nonnull NSURL *)url forceSign:(BOOL)forceSign completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler {
    return [SecuritySigner signWithAppURL:url key:self.certificateData pass:LCSharedUtils.certificatePassword forceSign:forceSign completionHandler:completionHandler];
}

+ (nullable NSProgress *)signAppBundleWithURL:(nonnull NSURL *)url completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler {
    return [self signAppBundleWithURL:url forceSign:YES completionHandler:completionHandler];
}

+ (nullable NSProgress *)signFilesWithURLs:(nonnull NSArray<NSURL*>*)urls completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler {
    return [SecuritySigner signWithFileURLs:urls key:self.certificateData pass:LCSharedUtils.certificatePassword completionHandler:completionHandler];
}

+ (nullable NSString*)getCertTeamIdWithKeyData:(nonnull NSData*)keyData password:(nullable NSString*)password {
    return [LCCertWrapper certificateWithPKCS12Data:keyData password:password error:nil].organizationalUnit;
}

+ (void)validateCertificateWithCompletionHandler:(void(^)(int status, NSDate * _Nullable expirationDate, NSString * _Nullable organizationalUnitName, NSString * _Nullable error))completionHandler {
    NSData *data = self.certificateData;
    NSString *password = LCSharedUtils.certificatePassword;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error;
        LCCertWrapper *certificate = [LCCertWrapper certificateWithPKCS12Data:data password:password error:&error];
        BOOL valid = certificate && [certificate checkValidityWithError:&error];
        int status = valid ? 0 : (error.code == errSecCertificateRevoked ? 1 : 2);
        NSDate *expirationDate = certificate.notValidAfter;
        NSString *teamId = certificate.organizationalUnit;
        dispatch_async(dispatch_get_main_queue(), ^{
            completionHandler(status, expirationDate, teamId, status == 2 ? error.localizedDescription : nil);
        });
    });
}

#pragma mark JIT

+ (BOOL)isTXMScriptRequired {
    // https://github.com/opa334/Dopamine/commit/e8438b4a64ead3997d2c70a575431cb1b4070fb9
    io_registry_entry_t memory_map = IORegistryEntryFromPath(0, "IODeviceTree:/chosen/memory-map");
    if (memory_map == IO_OBJECT_NULL)
        return NO;
    NSArray *keys = CFBridgingRelease(IORegistryEntryCreateCFProperty(memory_map, CFSTR(kIORegistryEntryPropertyKeysKey), 0, 0));
    IOObjectRelease(memory_map);
    return keys && [keys containsObject:@"TXM"];
}

+ (NSString *)base64EncodedUniversalJITScript {
    static dispatch_once_t onceToken;
    static NSString *script;
    dispatch_once(&onceToken, ^{
        NSData *data = [NSData dataWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"universal" ofType:@"js"]];
        script = [data base64EncodedStringWithOptions:0];
    });
    return script;
}

#pragma mark Setup

+ (Store) store {
    static Store staticStore = Unknown;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Self-Signer installs LiveContainer with its own app group
        // (group.com.kdt.livecontainer.<TeamID>) and records a certificate sync
        // timestamp. Check these before store UTIs and SideStore/AltStore group
        // heuristics: when SideStore is also installed, appGroupID() can resolve
        // to the SideStore group and mislabel a Self-Signer installation.
        NSString *teamId = [LCSharedUtils teamIdentifier];
        NSString *selfSignerGroup = teamId.length > 0
            ? [@"group.com.kdt.livecontainer." stringByAppendingString:teamId] : nil;
        NSString *cachedGroup = [NSUserDefaults.standardUserDefaults stringForKey:@"LCAppGroupID"];
        BOOL hasSelfSignerGroup = selfSignerGroup.length > 0 &&
            [cachedGroup isEqualToString:selfSignerGroup];
        if (!hasSelfSignerGroup && selfSignerGroup.length > 0) {
            CFErrorRef entitlementError = NULL;
            void *task = SecTaskCreateFromSelf(NULL);
            if (task) {
                CFTypeRef groups = SecTaskCopyValueForEntitlement(
                    task, CFSTR("com.apple.security.application-groups"), &entitlementError
                );
                if (entitlementError) {
                    CFRelease(entitlementError);
                }
                if (groups && CFGetTypeID(groups) == CFArrayGetTypeID()) {
                    hasSelfSignerGroup = [(__bridge NSArray *)groups containsObject:selfSignerGroup];
                }
                if (groups) {
                    CFRelease(groups);
                }
                CFRelease(task);
            }
        }
        if (hasSelfSignerGroup ||
            [NSUserDefaults.standardUserDefaults doubleForKey:@"LCSelfSignerLastCertSyncAt"] > 0) {
            staticStore = SelfSigner;
            return;
        }

        // use uttype to accurately detect store
        if ([UTType typeWithIdentifier:[NSString stringWithFormat:@"io.sidestore.Installed.%@", NSBundle.mainBundle.bundleIdentifier]]) {
            staticStore = SideStore;
        } else if ([UTType typeWithIdentifier:[NSString stringWithFormat:@"io.altstore.Installed.%@", NSBundle.mainBundle.bundleIdentifier]]) {
            staticStore = AltStore;
        } else {
            NSString *groupID = [LCSharedUtils appGroupID];
            if ([groupID containsString:@"AltStore"] && ![groupID isEqualToString:@"group.com.rileytestut.AltStore"]) {
                staticStore = AltStore;
            } else if ([groupID containsString:@"SideStore"] && ![groupID isEqualToString:@"group.com.SideStore.SideStore"]) {
                staticStore = SideStore;
            } else if ([groupID hasPrefix:@"group.com.kdt.livecontainer."]) {
                staticStore = SelfSigner;
            } else if (groupID.length > 0 && ![groupID containsString:@"Unknown"]) {
                staticStore = ADP;
            } else {
                staticStore = Unknown;
            }
        }
    });

    if (staticStore != Unknown) {
        return staticStore;
    }

    if ([NSUserDefaults.standardUserDefaults doubleForKey:@"LCSelfSignerLastCertSyncAt"] > 0) {
        return SelfSigner;
    }

    return Unknown;
}

+ (NSString *)appUrlScheme {
    return NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
}

+ (BOOL)isAppGroupAltStoreLike {
    return [LCSharedUtils.appGroupID containsString:@"SideStore"] || [LCSharedUtils.appGroupID containsString:@"AltStore"];
}

+ (void)validateJITLessSetupWithCompletionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler {
    // Verify that the certificate is usable
    // Create a test app bundle
    NSString *path = NSTemporaryDirectory();
    [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *tmpLibPath = [path stringByAppendingPathComponent:@"TestJITLess.dylib"];
    [NSFileManager.defaultManager removeItemAtPath:tmpLibPath error:nil];
    [NSFileManager.defaultManager copyItemAtPath:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TestJITLess.dylib"] toPath:tmpLibPath error:nil];

    // Sign the test dylib asynchronously without blocking the calling thread
    [LCUtils signFilesWithURLs:@[[NSURL fileURLWithPath:tmpLibPath]]
                  completionHandler:^(BOOL success, NSError * _Nullable error) {
        BOOL signatureValid = success && checkCodeSignature([tmpLibPath UTF8String]);
        [NSFileManager.defaultManager removeItemAtPath:tmpLibPath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!completionHandler) {
                return;
            }
            if (!success) {
                completionHandler(NO, error);
            } else if (signatureValid) {
                completionHandler(YES, error);
            } else {
                completionHandler(NO, [NSError errorWithDomain:NSBundle.mainBundle.bundleIdentifier code:2 userInfo:@{NSLocalizedDescriptionKey: @"lc.signer.latestCertificateInvalidErr"}]);
            }
        });
    }];
}

+ (nullable NSURL *)archiveIPAWithBundleName:(nonnull NSString*)newBundleName includingExtraInfoDict:(nullable NSDictionary *)extraInfoDict error:(NSError * _Nullable * _Nullable)error {
    if (error && *error) return nil;

    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *bundlePath = NSBundle.mainBundle.bundleURL;

    NSURL *tmpPath = manager.temporaryDirectory;

    NSURL *tmpPayloadPath = [tmpPath URLByAppendingPathComponent:@"LiveContainer2/Payload"];
    [manager removeItemAtURL:tmpPayloadPath error:nil];
    [manager createDirectoryAtURL:tmpPayloadPath withIntermediateDirectories:YES attributes:nil error:error];
    if (*error) return nil;
    
    NSURL *tmpIPAPath = [tmpPath URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.ipa", newBundleName]];
    

    [manager copyItemAtURL:bundlePath toURL:[tmpPayloadPath URLByAppendingPathComponent:@"App.app"] error:error];
    if (*error) return nil;
    
    NSURL *infoPath = [tmpPayloadPath URLByAppendingPathComponent:@"App.app/Info.plist"];
    NSMutableDictionary *infoDict = [NSMutableDictionary dictionaryWithContentsOfURL:infoPath];
    if (!infoDict) return nil;

    infoDict[@"CFBundleDisplayName"] = newBundleName;
    infoDict[@"CFBundleName"] = newBundleName;
    infoDict[@"CFBundleIdentifier"] = [NSString stringWithFormat:@"com.kdt.%@", newBundleName];
    infoDict[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0] = [newBundleName lowercaseString];
    while([infoDict[@"CFBundleURLTypes"] count] > 1) {
        [infoDict[@"CFBundleURLTypes"] removeLastObject];
    }
    [infoDict removeObjectForKey:@"UTExportedTypeDeclarations"];
    infoDict[@"CFBundleIconName"] = @"AppIconGrey";
    if (infoDict[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconName"]) {
        infoDict[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconName"] = @"AppIconGrey";
    }
    infoDict[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"][0] = @"AppIconGrey60x60";
    
    if (infoDict[@"CFBundleIcons~ipad"][@"CFBundlePrimaryIcon"][@"CFBundleIconName"]) {
        infoDict[@"CFBundleIcons~ipad"][@"CFBundlePrimaryIcon"][@"CFBundleIconName"] = @"AppIconGrey";
    }
    infoDict[@"CFBundleIcons~ipad"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"][0] = @"AppIconGrey60x60";
    infoDict[@"CFBundleIcons~ipad"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"][1] = @"AppIconGrey76x76";
    [infoDict addEntriesFromDictionary:extraInfoDict];
    
    // reset a executable name so they don't look the same on the log
    NSURL* appBundlePath = [tmpPayloadPath URLByAppendingPathComponent:@"App.app"];
    
    NSURL* execFromPath = [appBundlePath URLByAppendingPathComponent:infoDict[@"CFBundleExecutable"]];
    infoDict[@"CFBundleExecutable"] = newBundleName;
    NSURL* execToPath = [appBundlePath URLByAppendingPathComponent:infoDict[@"CFBundleExecutable"]];
    
    // MARK: patch main executable
    // Remove the team ID after the app group ID so the exported executable can be signed by the target store.
    NSString* entitlementXML = getExecutableEntitlementXML(NSBundle.mainBundle.executablePath);
    NSData *plistData = [entitlementXML dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableDictionary *dict = [NSPropertyListSerialization propertyListWithData:plistData
                                                                          options:NSPropertyListMutableContainers
                                                                           format:nil
                                                                            error:error];
    if(*error) {
        return nil;
    }
    
    NSString* teamId = dict[@"com.apple.developer.team-identifier"];
    if(![teamId isKindOfClass:NSString.class]) {
        *error = [NSError errorWithDomain:@"archiveIPAWithBundleName" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"com.apple.developer.team-identifier is not a string!"}];
        return nil;
    }
    infoDict[@"PrimaryLiveContainerTeamId"] = teamId;
    NSArray* appGroupsToFind = @[
        @"group.com.SideStore.SideStore",
        @"group.com.rileytestut.AltStore",
        @"group.com.kdt.livecontainer",
    ];
    
    // remove the team id suffix in app group id added by SideStore/AltStore/Self-Signer
    for(NSString* appGroup in appGroupsToFind) {
        NSUInteger appGroupCount = [dict[@"com.apple.security.application-groups"] count];
        for(int i = 0; i < appGroupCount; ++i) {
            NSString* targetAppGroup = [NSString stringWithFormat:@"%@.%@", appGroup, teamId];
            if([dict[@"com.apple.security.application-groups"][i] isEqualToString:targetAppGroup]) {
                dict[@"com.apple.security.application-groups"][i] = appGroup;
            }
        }
    }
    
    // set correct application-identifier
    dict[@"application-identifier"] = [NSString stringWithFormat:@"%@.%@", teamId, infoDict[@"CFBundleIdentifier"]];
    
    // For TrollStore
    NSString* containerId = dict[@"com.apple.private.security.container-required"];
    if(containerId) {
        dict[@"com.apple.private.security.container-required"] = infoDict[@"CFBundleIdentifier"];
    }
    
    
    // We have to change executable's UUID so iOS won't consider 2 executables the same
    NSString* errorChangeUUID = LCParseMachO([execFromPath.path UTF8String], false, ^(const char *path, struct mach_header_64 *header, int fd, void* filePtr) {
        LCChangeMachOUUID(header);
    });
    if (errorChangeUUID) {
        NSMutableDictionary* details = [NSMutableDictionary dictionary];
        [details setValue:errorChangeUUID forKey:NSLocalizedDescriptionKey];
        // populate the error object with the details
        *error = [NSError errorWithDomain:@"world" code:200 userInfo:details];
        NSLog(@"[LC] %@", errorChangeUUID);
        return nil;
    }
    
    NSData* newEntitlementData = [NSPropertyListSerialization dataWithPropertyList:dict format:NSPropertyListXMLFormat_v1_0 options:0 error:error];
    if (!newEntitlementData) return nil;

    BOOL adhocSignSuccess = [SecuritySigner adhocSignMachOAtPath:execFromPath bundleId:infoDict[@"CFBundleIdentifier"] entitlementData:newEntitlementData];
    if (!adhocSignSuccess) {
        *error = [NSError errorWithDomain:@"archiveIPAWithBundleName" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"Failed to adhoc sign main executable!"}];
        return nil;
    }
    
    // MARK: archive bundle
    
    [manager moveItemAtURL:execFromPath toURL:execToPath error:error];
    if (*error) {
        NSLog(@"[LC] %@", *error);
        return nil;
    }
    
    // we don't care about errors when removing unnecessary files. errors occur probably because the file does not exist
    // we remove the extension, embedded store frameworks, and primary-only compiler toolchain
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"PlugIns"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/SideStore.framework"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/LCToolchain.framework"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Intents.intentdefinition"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"ViewApp.intentdefinition"] error:nil];
    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Metadata.appintents"] error:nil];
    [infoDict removeObjectForKey:@"INIntentsSupported"];
    [infoDict removeObjectForKey:@"NSUserActivityTypes"];
    
    if (![infoDict writeToURL:infoPath error:error]) {
        [manager removeItemAtURL:tmpPayloadPath.URLByDeletingLastPathComponent error:nil];
        return nil;
    }

    if ([manager fileExistsAtPath:tmpIPAPath.path]) {
        NSError *removeError = nil;
        if (![manager removeItemAtURL:tmpIPAPath error:&removeError]) {
            if (error) *error = removeError;
            [manager removeItemAtURL:tmpPayloadPath.URLByDeletingLastPathComponent error:nil];
            return nil;
        }
    }

    NSString *zipError = LCCreateZipArchive(tmpIPAPath.path, @[
        @{
            @"sourcePath": tmpPayloadPath.path,
            @"archivePrefix": @"Payload"
        }
    ]);
    [manager removeItemAtURL:tmpPayloadPath.URLByDeletingLastPathComponent error:nil];
    if (zipError) {
        if (error) {
            *error = [NSError errorWithDomain:@"archiveIPAWithBundleName"
                                         code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: zipError}];
        }
        return nil;
    }

    return tmpIPAPath;
}

+ (NSString *)getVersionInfo {
    return [NSString stringWithFormat:@"Version %@-%@",
            NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"],
            NSBundle.mainBundle.infoDictionary[@"LCVersionInfo"]];
}

+ (NSData*)bookmarkForURL:(NSURL*) url {
    return [url bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
}

+ (BOOL)isAppSchemeInstalled:(NSString *)scheme {
    if (scheme.length == 0) return NO;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@://", scheme]];
    if (!url) return NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [UIApplication.sharedApplication canOpenURL:url];
#pragma clang diagnostic pop
}

@end
