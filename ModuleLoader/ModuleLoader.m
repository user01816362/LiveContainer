#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <objc/runtime.h>
#import "../LiveContainer/utils.h"
#import "../LiveContainer/LCSharedUtils.h"

static NSString *const kDisabledModulesKey = @"disabledItems";
static NSString *const kContainerInfoFileName = @"LCContainerInfo.plist";
static NSString *const kStrictSessionMarkerFileName = @".lc_strict_session_active";
static BOOL strictTestModeEnabled = NO;
static BOOL strictAutoWipeOnExitEnabled = NO;
static BOOL strictAutoWipePerformed = NO;
static NSString *strictContainerHomePath = nil;
static id strictWillTerminateObserver = nil;

static void LCStrictAutoWipeOnExit(void);

static NSString *LCStrictSessionMarkerPath(NSString *homePath) {
    if(homePath.length == 0) {
        return nil;
    }
    return [homePath stringByAppendingPathComponent:kStrictSessionMarkerFileName];
}

static void LCStrictWriteSessionMarker(NSString *homePath) {
    NSString *markerPath = LCStrictSessionMarkerPath(homePath);
    if(markerPath.length == 0) {
        return;
    }
    [NSFileManager.defaultManager createFileAtPath:markerPath contents:[NSData data] attributes:nil];
}

static void LCStrictRemoveSessionMarker(NSString *homePath) {
    NSString *markerPath = LCStrictSessionMarkerPath(homePath);
    if(markerPath.length == 0) {
        return;
    }
    [NSFileManager.defaultManager removeItemAtPath:markerPath error:nil];
}

static BOOL LCStrictSessionMarkerExists(NSString *homePath) {
    NSString *markerPath = LCStrictSessionMarkerPath(homePath);
    if(markerPath.length == 0) {
        return NO;
    }
    return [NSFileManager.defaultManager fileExistsAtPath:markerPath];
}

static void LCStrictWipeContainerContentsIfNeeded(void) {
    if(!strictTestModeEnabled || !strictAutoWipeOnExitEnabled) {
        return;
    }
    NSString *homePath = strictContainerHomePath;
    [NSClassFromString(@"LCSharedUtils") wipeStrictContainerIfNeededAtPath:homePath force:NO];
}

static void LCStrictRecoverStaleSessionIfNeeded(void) {
    if(!strictAutoWipeOnExitEnabled || strictContainerHomePath.length == 0) {
        return;
    }
    if(LCStrictSessionMarkerExists(strictContainerHomePath)) {
        NSLog(@"[LC][StrictMode] Detected stale strict session marker. Applying deferred auto-wipe.");
        LCStrictWipeContainerContentsIfNeeded();
        LCStrictRemoveSessionMarker(strictContainerHomePath);
    }
}

static void LCStrictRegisterLifecycleObservers(void) {
    if(!strictAutoWipeOnExitEnabled || strictWillTerminateObserver != nil) {
        return;
    }
    strictWillTerminateObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification * _Nonnull note) {
        LCStrictAutoWipeOnExit();
    }];
}

static void LCStrictAutoWipeOnExit(void) {
    @autoreleasepool {
        if(strictAutoWipePerformed) {
            return;
        }
        strictAutoWipePerformed = YES;
        LCStrictWipeContainerContentsIfNeeded();
        LCStrictRemoveSessionMarker(strictContainerHomePath);
    }
}

static NSSet<NSString *> *disabledItemsForFolder(NSURL *folderURL) {
    if (!folderURL || !folderURL.isFileURL) {
        return [NSSet set];
    }
    static NSMutableDictionary<NSString *, NSSet<NSString *> *> *disabledItemsCache = nil;
    if (!disabledItemsCache) {
        disabledItemsCache = [NSMutableDictionary dictionary];
    }
    NSString *folderPath = [folderURL.path stringByStandardizingPath];
    if (folderPath.length == 0) {
        return [NSSet set];
    }
    NSSet<NSString *> *cached = disabledItemsCache[folderPath];
    if (cached) {
        return cached;
    }
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[folderURL URLByAppendingPathComponent:@"ModuleInfo.plist"]];
    if (!info) {
        info = [NSDictionary dictionaryWithContentsOfURL:[folderURL URLByAppendingPathComponent:@"TweakInfo.plist"]];
    }
    NSArray<NSString *> *disabled = info[kDisabledModulesKey];
    NSSet<NSString *> *result = [disabled isKindOfClass:NSArray.class] ? [NSSet setWithArray:disabled] : [NSSet set];
    disabledItemsCache[folderPath] = result;
    return result;
}

static BOOL isModuleURLDisabled(NSURL *url, NSURL *rootFolderURL) {
    if (!url || !rootFolderURL) {
        return NO;
    }
    NSURL *cursor = url;
    NSString *rootPath = [rootFolderURL.path stringByStandardizingPath];
    while (cursor && [[cursor.path stringByStandardizingPath] hasPrefix:rootPath]) {
        NSURL *parent = cursor.URLByDeletingLastPathComponent;
        NSSet<NSString *> *disabled = disabledItemsForFolder(parent);
        if ([disabled containsObject:cursor.lastPathComponent]) {
            return YES;
        }
        if ([[cursor.path stringByStandardizingPath] isEqualToString:rootPath]) {
            break;
        }
        cursor = parent;
    }
    return NO;
}

static BOOL isSubstrateCompatibleModuleName(NSString *name) {
    NSString *lower = name.lowercaseString;
    return [lower containsString:@"cydiasubstrate"] ||
           [lower containsString:@"ellekit"] ||
           [lower containsString:@"libhooker"] ||
           [lower containsString:@"substitute"];
}

static BOOL isModuleConflictingWithLoadedImage(NSURL *url, NSString *executableName) {
    NSString *moduleName = url.lastPathComponent;
    NSString *bundleFrameworksPath = NSBundle.mainBundle.privateFrameworksPath;
    if (bundleFrameworksPath.length > 0 && moduleName.length > 0) {
        NSString *candidate = [bundleFrameworksPath stringByAppendingPathComponent:moduleName];
        if ([NSFileManager.defaultManager fileExistsAtPath:candidate]) {
            return YES;
        }
    }

    if (executableName.length == 0) {
        return NO;
    }

    BOOL isFramework = [moduleName hasSuffix:@".framework"];
    NSString *frameworkSuffix = isFramework
        ? [NSString stringWithFormat:@".framework/%@", executableName]
        : nil;
    NSString *dylibSuffix = !isFramework
        ? [NSString stringWithFormat:@"/%@", moduleName]
        : nil;
    BOOL isGenericSingleWordDylib = NO;
    if (!isFramework) {
        NSString *stem = [moduleName stringByDeletingPathExtension];
        isGenericSingleWordDylib = (stem.length > 0 &&
            [stem rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"._- "]].location == NSNotFound);
    }

    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; ++i) {
        const char *imgC = _dyld_get_image_name(i);
        if (!imgC) continue;
        NSString *imgPath = [NSString stringWithUTF8String:imgC];
        if (isFramework) {
            if ([imgPath hasSuffix:frameworkSuffix]) {
                return YES;
            }
        } else {
            if (isGenericSingleWordDylib && [imgPath hasPrefix:@"/System/Library/"]) {
                continue;
            }
            if ([imgPath hasSuffix:dylibSuffix]) {
                return YES;
            }
        }
    }
    return NO;
}

static NSString *loadModuleAtURL(NSURL *url) {
    NSString *modulePath = url.path;
    NSString *moduleName = modulePath.lastPathComponent;
    if (![modulePath hasSuffix:@".dylib"] && ![modulePath hasSuffix:@".framework"]) {
        return nil;
    }
    NSString *binaryName = moduleName;
    if ([modulePath hasSuffix:@".framework"]) {
        NSURL* infoPlistURL = [url URLByAppendingPathComponent:@"Info.plist"];
        NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfURL:infoPlistURL];
        NSString* binary = infoDict[@"CFBundleExecutable"];
        if(!binary || ![binary isKindOfClass:NSString.class]) {
            return [NSString stringWithFormat:@"Unable to load %@: Unable to read Info.Plist", moduleName];
        }
        binaryName = binary;
        modulePath = [[url URLByAppendingPathComponent:binary] path];
    }

    if (isModuleConflictingWithLoadedImage(url, binaryName)) {
        NSLog(@"[ModuleLoader] Skipping duplicate/conflicting module %@", moduleName);
        return nil;
    }

    id exportSymbolsValue = NSUserDefaults.guestAppInfo[@"exportModuleSymbolsGlobally"];
    if (exportSymbolsValue == nil) {
        exportSymbolsValue = NSUserDefaults.guestAppInfo[@"exportTweakSymbolsGlobally"];
    }
    BOOL exportGlobally = [exportSymbolsValue boolValue] ||
        isSubstrateCompatibleModuleName(moduleName);
    int dlopenMode = RTLD_LAZY | (exportGlobally ? RTLD_GLOBAL : RTLD_LOCAL);
    void *handle = dlopen(modulePath.UTF8String, dlopenMode);
    const char *error = dlerror();
    if (handle) {
        NSLog(@"Loaded module %@ (%@)", moduleName, exportGlobally ? @"GLOBAL" : @"LOCAL");
        return nil;
    } else if (error) {
        NSLog(@"Error: %s", error);
        return @(error);
    } else {
        NSLog(@"Error: dlopen(%@): Unknown error because dlerror() returns NULL", moduleName);
        return [NSString stringWithFormat:@"dlopen(%@): unknown error, handle is NULL", modulePath];
    }
}

static BOOL isInternalModuleFileName(NSString *name) {
    return [name isEqualToString:@"ModuleLoader.dylib"] ||
           [name isEqualToString:@"TweakLoader.dylib"] ||
           [name isEqualToString:@"ModuleInfo.plist"] ||
           [name isEqualToString:@"TweakInfo.plist"];
}

static void collectLoadableModulesInFolder(NSURL *folderURL,
                                           NSURL *rootFolderURL,
                                           BOOL recursive,
                                           NSSet<NSString *> *disabledSet,
                                           NSMutableArray<NSURL *> *intoModules,
                                           NSMutableSet<NSString *> *seenPaths) {
    if (!folderURL || !intoModules) {
        return;
    }
    NSSet<NSString *> *effectiveDisabled = disabledSet ?: disabledItemsForFolder(folderURL);
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folderURL
                                                          includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                             options:0
                                                                               error:nil];
    for (NSURL *fileURL in items) {
        NSString *name = fileURL.lastPathComponent;
        if (name.length == 0 || [name hasPrefix:@"."]) {
            continue;
        }
        if (isInternalModuleFileName(name)) {
            continue;
        }
        if ([name hasSuffix:@".disabled"] ||
            [effectiveDisabled containsObject:name] ||
            isModuleURLDisabled(fileURL, rootFolderURL)) {
            NSLog(@"[ModuleLoader] Skipping disabled module %@", name);
            continue;
        }

        BOOL isDirectory = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:fileURL.path isDirectory:&isDirectory]) {
            continue;
        }

        // A .framework is a directory bundle that loads as a single module.
        if (isDirectory) {
            if ([name hasSuffix:@".framework"]) {
                NSString *standardizedPath = [fileURL.path stringByStandardizingPath];
                if (![seenPaths containsObject:standardizedPath]) {
                    [seenPaths addObject:standardizedPath];
                    [intoModules addObject:fileURL];
                }
            } else if (recursive) {
                collectLoadableModulesInFolder(fileURL,
                                               rootFolderURL,
                                               YES,
                                               disabledItemsForFolder(fileURL),
                                               intoModules,
                                               seenPaths);
            }
            // Non-.framework directories in the top-level global Modules/ folder are skipped.
        } else if ([name hasSuffix:@".dylib"]) {
            NSString *standardizedPath = [fileURL.path stringByStandardizingPath];
            if (![seenPaths containsObject:standardizedPath]) {
                [seenPaths addObject:standardizedPath];
                [intoModules addObject:fileURL];
            }
        }
    }
}

static void sortLoadableModules(NSMutableArray<NSURL *> *modules) {
    [modules sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSString *nameA = a.lastPathComponent ?: @"";
        NSString *nameB = b.lastPathComponent ?: @"";
        BOOL isFrameworkA = [nameA hasSuffix:@".framework"];
        BOOL isFrameworkB = [nameB hasSuffix:@".framework"];
        if (isFrameworkA != isFrameworkB) {
            return isFrameworkA ? NSOrderedAscending : NSOrderedDescending;
        }
        NSComparisonResult nameOrder = [nameA localizedStandardCompare:nameB];
        if (nameOrder != NSOrderedSame) {
            return nameOrder;
        }
        NSUInteger depthA = a.pathComponents.count;
        NSUInteger depthB = b.pathComponents.count;
        if (depthA != depthB) {
            return depthA < depthB ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.path localizedStandardCompare:b.path];
    }];
}

static NSString *pendingDlerrMessage = nil;
static id pendingDlerrSceneObserver = nil;

static UIWindowScene *findReadyForegroundWindowScene(void) {
    for (UIScene *connectedScene in UIApplication.sharedApplication.connectedScenes) {
        if (![connectedScene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *candidate = (UIWindowScene *)connectedScene;
        if (candidate.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in candidate.windows) {
            if (window.rootViewController != nil) {
                return candidate;
            }
        }
    }
    return nil;
}

static void presentDlerrAlertOnScene(UIWindowScene *scene, NSString *error) {
    if (!scene || error.length == 0) {
        return;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Failed to load modules" message:error preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *okAction = [UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        window.hidden = YES;
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    UIAlertAction *copyAction = [UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleCancel handler:^(UIAlertAction * _Nonnull action) {
        UIPasteboard.generalPasteboard.string = error;
        window.hidden = YES;
        window.windowScene = nil;
    }];
    [alert addAction:copyAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = 1000;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void showDlerrAlert(NSString *error) {
    if (error.length == 0) {
        return;
    }
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            showDlerrAlert(error);
        });
        return;
    }

    UIWindowScene *scene = findReadyForegroundWindowScene();
    if (scene) {
        presentDlerrAlertOnScene(scene, error);
        return;
    }

    if (pendingDlerrMessage.length > 0) {
        pendingDlerrMessage = [NSString stringWithFormat:@"%@\n%@", pendingDlerrMessage, error];
    } else {
        pendingDlerrMessage = [error copy];
    }

    if (pendingDlerrSceneObserver == nil) {
        pendingDlerrSceneObserver = [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
                                                                                    object:nil
                                                                                     queue:NSOperationQueue.mainQueue
                                                                                usingBlock:^(NSNotification * _Nonnull note) {
            UIWindowScene *noteScene = [note.object isKindOfClass:UIWindowScene.class] ? (UIWindowScene *)note.object : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (pendingDlerrMessage.length == 0) {
                    if (pendingDlerrSceneObserver) {
                        [NSNotificationCenter.defaultCenter removeObserver:pendingDlerrSceneObserver];
                        pendingDlerrSceneObserver = nil;
                    }
                    return;
                }
                UIWindowScene *targetScene = findReadyForegroundWindowScene();
                if (!targetScene && noteScene && noteScene.activationState == UISceneActivationStateForegroundActive) {
                    targetScene = noteScene;
                }
                if (!targetScene) {
                    return;
                }
                NSString *messageToShow = pendingDlerrMessage;
                pendingDlerrMessage = nil;
                if (pendingDlerrSceneObserver) {
                    [NSNotificationCenter.defaultCenter removeObserver:pendingDlerrSceneObserver];
                    pendingDlerrSceneObserver = nil;
                }
                presentDlerrAlertOnScene(targetScene, messageToShow);
            });
        }];
    }
}

extern void LCDebugAgentInitIfNeeded(void);

 __attribute__((constructor))
static void ModuleLoaderConstructor(void) {
    NSDictionary *guestContainerInfo = [NSUserDefaults guestContainerInfo];
    strictTestModeEnabled = [guestContainerInfo[@"strictTestMode"] boolValue];
    strictAutoWipeOnExitEnabled = strictTestModeEnabled && [guestContainerInfo[@"strictAutoWipeOnExit"] boolValue];
    if(strictAutoWipeOnExitEnabled) {
        const char *homeEnv = getenv("HOME");
        if(homeEnv) {
            strictContainerHomePath = [NSString stringWithUTF8String:homeEnv];
            LCStrictRecoverStaleSessionIfNeeded();
            LCStrictWriteSessionMarker(strictContainerHomePath);
            LCStrictRegisterLifecycleObservers();
            atexit(LCStrictAutoWipeOnExit);
        }
    }

    NSString *globalModuleFolder = [NSClassFromString(@"LCSharedUtils") cachedGlobalModulesFolderPath];
    unsetenv("LC_GLOBAL_MODULES_FOLDER");
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");

    LCDebugAgentInitIfNeeded();

    id dontInjectValue = NSUserDefaults.guestAppInfo[@"dontInjectModuleLoader"];
    if (dontInjectValue == nil) {
        dontInjectValue = NSUserDefaults.guestAppInfo[@"dontInjectTweakLoader"];
    }
    if([dontInjectValue boolValue]) {
        // don't load any module since ModuleLoader is loaded after all initializers
        NSLog(@"Skip loading modules");
        return;
    }

    if (globalModuleFolder.length == 0) {
        return;
    }
    NSURL *globalModuleFolderURL = [NSURL fileURLWithPath:globalModuleFolder];
    NSSet<NSString *> *globalDisabledSet = disabledItemsForFolder(globalModuleFolderURL);

    NSMutableArray<NSURL *> *loadableModules = [NSMutableArray new];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet new];

    // Collect enabled global modules (non-recursive; ignores subfolders, plists, dotfiles, disabled items)
    collectLoadableModulesInFolder(globalModuleFolderURL,
                                   globalModuleFolderURL,
                                   NO,
                                   globalDisabledSet,
                                   loadableModules,
                                   seenPaths);

    // Collect enabled modules from the assigned per-app module folder (recursive)
    NSString *moduleFolderName = NSUserDefaults.guestAppInfo[@"LCModuleFolder"];
    if (moduleFolderName.length == 0) {
        moduleFolderName = NSUserDefaults.guestAppInfo[@"LCTweakFolder"];
    }
    if (moduleFolderName.length > 0 &&
        ![moduleFolderName hasPrefix:@"."] &&
        ![moduleFolderName hasSuffix:@".disabled"]) {
        NSURL *moduleFolderURL = [globalModuleFolderURL URLByAppendingPathComponent:moduleFolderName];
        BOOL isFolderDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:moduleFolderURL.path isDirectory:&isFolderDir] &&
            isFolderDir &&
            ![globalDisabledSet containsObject:moduleFolderName] &&
            !isModuleURLDisabled(moduleFolderURL, globalModuleFolderURL)) {
            collectLoadableModulesInFolder(moduleFolderURL,
                                           globalModuleFolderURL,
                                           YES,
                                           disabledItemsForFolder(moduleFolderURL),
                                           loadableModules,
                                           seenPaths);
        } else {
            NSLog(@"[ModuleLoader] Skipping disabled or missing module folder %@", moduleFolderName);
        }
    }

    if (loadableModules.count == 0) {
        // Strictly lazy: skip dlopen(CydiaSubstrate.framework) when no active modules exist.
        return;
    }

    sortLoadableModules(loadableModules);

    NSMutableArray *errors = [NSMutableArray new];

    // Load CydiaSubstrate only once we know at least one active module will be loaded
    const char *lcMainBundlePath;
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation;
    } else {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation;
    }
    char substratePath[PATH_MAX];
    snprintf(substratePath, sizeof(substratePath), "%s/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", lcMainBundlePath);
    dlopen(substratePath, RTLD_LAZY | RTLD_GLOBAL);
    const char *substrateError = dlerror();
    if (substrateError) {
        [errors addObject:@(substrateError)];
    }

    NSLog(@"[ModuleLoader] Loading %lu active module(s) in deterministic .framework-first order", (unsigned long)loadableModules.count);
    for (NSURL *fileURL in loadableModules) {
        NSString *error = loadModuleAtURL(fileURL);
        if (error) {
            [errors addObject:error];
        }
    }

    if (errors.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *error = [errors componentsJoinedByString:@"\n"];
            showDlerrAlert(error);
        });
    }
}
