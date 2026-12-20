#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdlib.h>
#include "../litehook/src/litehook.h"
#import "Hooks/Hooks.h"
#include <mach-o/ldsyms.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

extern void LCRecoverOrphanedJitlessMmapFiles(void);

extern char **environ;
static int (*appMain)(int, char**, char**);
static NSURL *sActiveContainerBookmarkURL;
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcSharedDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static BOOL checkJITEnabled(void) {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    if([lcUserDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static bool lcIsAArch64Ret(uint32_t insn) {
    return insn == 0xd65f03c0 || insn == 0xd65f0bff || insn == 0xd65f0fff;
}

void overwriteMainCFBundle(void) {
    // Ensure __mainBundle is populated before inspecting or resolving it
    CFBundleRef currentCFMain = CFBundleGetMainBundle();
    void **mainBundleAddr = 0;

#if !TARGET_OS_SIMULATOR
    const char *cfPath = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    void **dscMainBundle = (void **)litehook_find_dsc_symbol(cfPath, "___mainBundle");
    if (!dscMainBundle) {
        dscMainBundle = (void **)litehook_find_dsc_symbol(cfPath, "__mainBundle");
    }
    if (dscMainBundle && (!currentCFMain || *dscMainBundle == (void *)currentCFMain)) {
        mainBundleAddr = dscMainBundle;
    }
#endif

    if (!mainBundleAddr) {
        void *fnPtr = (void *)CFBundleGetMainBundle;
#ifdef __PTRAUTH_INTRINSICS__
        fnPtr = ptrauth_strip(fnPtr, ptrauth_key_function_pointer);
#endif
        uint32_t *basePc = (uint32_t *)fnPtr;
        for (int i = 0; i < 160; ++i) {
            uint32_t *pc = basePc + i;
            if (lcIsAArch64Ret(*pc)) {
                break;
            }
            uint64_t branchAddr = aarch64_get_tbz_or_tbnz_jump_address(*pc, (uint64_t)pc);
            if (branchAddr && i > 0) {
                uint64_t candidate = 0;
                if (((*(pc + 1)) & 0xFFC00000) == 0xF9400000) {
                    candidate = aarch64_emulate_adrp_ldr(*(pc - 1), *(pc + 1), (uint64_t)(pc - 1));
                }
                if (!candidate && (((*(uint32_t *)branchAddr) & 0xFFC00000) == 0xF9400000)) {
                    candidate = aarch64_emulate_adrp_ldr(*(pc - 1), *(uint32_t *)branchAddr, (uint64_t)(pc - 1));
                }
                if (candidate && (!currentCFMain || *(void **)candidate == (void *)currentCFMain)) {
                    mainBundleAddr = (void **)candidate;
                    break;
                }
            }
        }
    }

    // Fallback scan for adrp + ldr loading currentCFMain (covers CoreFoundation lock-guarded fast/slow paths)
    if (!mainBundleAddr && currentCFMain) {
        void *fnPtr = (void *)CFBundleGetMainBundle;
#ifdef __PTRAUTH_INTRINSICS__
        fnPtr = ptrauth_strip(fnPtr, ptrauth_key_function_pointer);
#endif
        uint32_t *basePc = (uint32_t *)fnPtr;
        for (int i = 0; i < 160; ++i) {
            uint32_t insn = basePc[i];
            if (lcIsAArch64Ret(insn)) {
                break;
            }
            if ((insn & 0x9F000000) == 0x90000000) {
                for (int k = 1; k <= 6 && (i + k) < 160; ++k) {
                    uint32_t nextInsn = basePc[i + k];
                    uint64_t candidate = aarch64_emulate_adrp_ldr(insn, nextInsn, (uint64_t)(basePc + i));
                    if (candidate && *(void **)candidate == (void *)currentCFMain) {
                        mainBundleAddr = (void **)candidate;
                        break;
                    }
                    if ((nextInsn & 0x1F) == (insn & 0x1F) && (nextInsn & 0x9F000000) == 0x90000000) {
                        break;
                    }
                }
                if (mainBundleAddr) {
                    break;
                }
            }
        }
    }

    assert(mainBundleAddr != NULL);
    if (mainBundleAddr) {
        *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
    }
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle (Clang offsets _MergedGlobals+4 on ARM64, addressed via ldur)

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    void *rawImpl = (void *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    if (!rawImpl) {
        return;
    }
#if __has_feature(ptrauth_calls)
    rawImpl = ptrauth_strip(rawImpl, ptrauth_key_function_pointer);
#endif
    uint32_t *mainBundleImpl = (uint32_t *)rawImpl;
    for (int i = 0; i < 20; i++) {
        if (lcIsAArch64Ret(mainBundleImpl[i])) {
            break;
        }
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[4];                   // 0x00..0x18
    char *mainExecutablePath;           // 0x20
    size_t mainExecutablePathLen;       // 0x28
    char *mainExecutablePathUnreal;     // 0x30
    size_t mainExecutablePathUnrealLen; // 0x38
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    if (dyldConfig->mainExecutablePath == NULL || dyldConfig->mainExecutablePath[0] != '/') {
        assert(dyldConfig->mainExecutablePath != NULL);
        return -1;
    }

    size_t oldPathLen = strlen(dyldConfig->mainExecutablePath);
    size_t newPathLen = strlen(newPath);

    uintptr_t pageMask = vm_page_size - 1;
    mach_vm_address_t pageStart = (mach_vm_address_t)((uintptr_t)dyldConfig & ~pageMask);
    mach_vm_size_t protectSize = (mach_vm_size_t)(((((uintptr_t)dyldConfig + sizeof(DyldConfig) + pageMask) & ~pageMask)) - pageStart);

    kern_return_t ret = builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ | PROT_WRITE);
    if (ret != KERN_SUCCESS) {
        ret = builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    }
    bool usedTpro = false;
    if (ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        if (!os_tpro_is_supported()) {
            return -1;
        }
        os_thread_self_restrict_tpro_to_rw();
        usedTpro = true;
    }

    dyldConfig->mainExecutablePath = newPath;
    if (dyldConfig->mainExecutablePathLen == oldPathLen || dyldConfig->mainExecutablePathLen > 0) {
        dyldConfig->mainExecutablePathLen = newPathLen;
    }
    if (dyldConfig->mainExecutablePathUnreal != NULL &&
        dyldConfig->mainExecutablePathUnreal[0] == '/' &&
        dyldConfig->mainExecutablePathUnrealLen == strlen(dyldConfig->mainExecutablePathUnreal)) {
        dyldConfig->mainExecutablePathUnreal = newPath;
        dyldConfig->mainExecutablePathUnrealLen = newPathLen;
    }

    if (usedTpro) {
        os_thread_self_restrict_tpro_to_ro();
    } else {
        builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ);
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // Update dyld4 ProcessConfig mainExecutablePath in place
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize) = NULL;
    bool hooked = performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    if (!hooked || !orig__NSGetExecutablePath) {
        NSLog(@"[LCBootstrap] Warning: performHookDyldApi(\"_NSGetExecutablePath\") failed; skipping exec path overwrite.");
        return;
    }
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint64_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

static uint32_t LCResolveLoadedMainImageIndex(void *appHandle, const char *execPath, uint32_t fallbackIndex) {
    if (!orig_dyld_image_count || !orig_dyld_get_image_header || !orig_dyld_get_image_name) {
        return fallbackIndex;
    }
    const void *targetHeader = NULL;
    if (appHandle) {
        targetHeader = dlsym(appHandle, MH_EXECUTE_SYM);
        if (!targetHeader) {
            targetHeader = dlsym(appHandle, MH_DYLIB_SYM);
        }
    }
    uint32_t count = orig_dyld_image_count();
    if (targetHeader) {
        for (uint32_t i = 0; i < count; ++i) {
            if ((const void *)orig_dyld_get_image_header(i) == targetHeader) {
                return i;
            }
        }
    }
    if (execPath && execPath[0] != '\0') {
        const char *normTarget = (strncmp(execPath, "/private/", 9) == 0) ? (execPath + 8) : execPath;
        for (uint32_t i = count; i-- > 0; ) {
            const char *imgName = orig_dyld_get_image_name(i);
            if (!imgName) continue;
            const char *normImg = (strncmp(imgName, "/private/", 9) == 0) ? (imgName + 8) : imgName;
            if (strcmp(normImg, normTarget) == 0) {
                return i;
            }
        }
    }
    return fallbackIndex;
}

static void LCCleanupStealthEnvironment(BOOL debugModeActive) {
    [LCSharedUtils cacheProcessEnvironmentPaths];
    unsetenv("LC_HOME_PATH");
    unsetenv("LP_HOME_PATH");
    unsetenv("LC_GLOBAL_MODULES_FOLDER");
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");
    unsetenv("DYLD_INSERT_LIBRARIES");
    unsetenv("LC_DEBUG_STUDIO_HOSTED");
    if (!debugModeActive) {
        unsetenv("LC_DEBUG_MODE");
    }

    NSString *modulesPath = [LCSharedUtils cachedGlobalModulesFolderPath];
    const char *modulesPathCStr = (modulesPath.length > 0) ? modulesPath.fileSystemRepresentation : NULL;

    NSMutableArray<NSString *> *dyldKeysToUnset = [NSMutableArray array];
    if (environ != NULL) {
        for (char **env = environ; *env != NULL; ++env) {
            const char *entry = *env;
            if (strncmp(entry, "DYLD_", 5) != 0) {
                continue;
            }
            const char *eq = strchr(entry, '=');
            if (!eq) {
                continue;
            }
            const char *val = eq + 1;
            BOOL matches = (strstr(val, "LiveContainer") != NULL ||
                            strstr(val, "ModuleLoader") != NULL ||
                            strstr(val, "TweakLoader") != NULL ||
                            (modulesPathCStr && modulesPathCStr[0] != '\0' && strstr(val, modulesPathCStr) != NULL));
            if (matches) {
                NSString *key = [[NSString alloc] initWithBytes:entry length:(NSUInteger)(eq - entry) encoding:NSUTF8StringEncoding];
                if (key.length > 0) {
                    [dyldKeysToUnset addObject:key];
                }
            }
        }
    }
    for (NSString *key in dyldKeysToUnset) {
        unsetenv(key.UTF8String);
    }
}

NSString *LCRunGuestExtension(NSDictionary *request, int argc, char *argv[], char *envp[], char *apple[]) {
    (void)envp;
    (void)apple;
    lcMainBundle = NSBundle.mainBundle;
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    isLiveProcess = true;
    lcAppUrlScheme = @"liveprocess";
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    BOOL jitLessConfigured = [LCSharedUtils isJITLessConfigured];
    lcAppGroupPath = [request[@"appGroupPath"] length] ? request[@"appGroupPath"] : nil;
    guestAppInfo = request[@"guestAppInfo"];
    guestContainerInfo = request[@"guestContainerInfo"];

    static NSMutableArray<NSURL *> *accessedURLs;
    accessedURLs = [NSMutableArray array];
    for (NSData *bookmark in request[@"bookmarks"]) {
        NSError *error = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (!url || ![url startAccessingSecurityScopedResource]) {
            return error.localizedDescription ?: @"Unable to access the guest extension or its container";
        }
        [accessedURLs addObject:url];
    }
    NSString *bundlePath = request[@"bundlePath"];
    NSString *homePath = request[@"containerPath"];
    NSString *lcHomePath = request[@"lcHomePath"];
    if (bundlePath.length == 0 || homePath.length == 0) {
        return @"Missing guest extension bundle or container path.";
    }

    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    if (!bundle || bundle.executablePath.length == 0) {
        return @"Guest extension executable path not found.";
    }

    lcGuestAppId = bundle.bundleIdentifier;
    NSString *originalHome = NSHomeDirectory();
    if (originalHome.length > 0) {
        setenv("LP_HOME_PATH", originalHome.fileSystemRepresentation, 1);
    }
    if (lcHomePath.length > 0) {
        setenv("LC_HOME_PATH", lcHomePath.fileSystemRepresentation, 1);
    }
    setenv("HOME", homePath.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", homePath.fileSystemRepresentation, 1);
    setenv("TMPDIR", [[homePath stringByAppendingPathComponent:@"tmp"] stringByAppendingString:@"/"].fileSystemRepresentation, 1);
    [LCSharedUtils cacheProcessEnvironmentPaths];
    unsetenv("LC_HOME_PATH");
    unsetenv("LP_HOME_PATH");
    LCRecoverOrphanedJitlessMmapFiles();
    overwriteMainNSBundle(bundle);
    overwriteMainCFBundle();
    const char *rawExecutablePath = bundle.executablePath.fileSystemRepresentation;
    if (!rawExecutablePath || rawExecutablePath[0] == '\0') {
        return @"Guest extension executable path not found.";
    }
    const char *executablePath = strdup(rawExecutablePath);
    if (!executablePath) {
        return @"Out of memory duplicating guest extension executable path.";
    }
    *_CFGetProcessPath() = executablePath;
    overwriteExecPath(executablePath);

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy ?: [NSMutableArray array];
    if (objcArgv.count > 0) {
        objcArgv[0] = bundle.executablePath;
    } else {
        [objcArgv addObject:bundle.executablePath];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
#pragma clang diagnostic pop
    NSString *extProcessName = bundle.infoDictionary[@"CFBundleExecutable"] ?: bundle.executablePath.lastPathComponent;
    if (extProcessName.length > 0) {
        NSProcessInfo.processInfo.processName = extProcessName;
        const char *extProgNameCopy = strdup(NSProcessInfo.processInfo.processName.UTF8String ?: extProcessName.UTF8String);
        if (extProgNameCopy) {
            *_CFGetProgname() = extProgNameCopy;
            setprogname(extProgNameCopy);
        }
    }
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if (swiftNSProcessInfo) {
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }

    NUDGuestHooksInit();
    NSFMGuestExtensionHooksInit(request[@"parentContainerPath"]);
    NSURLSCGuestHooksInit();
    GuestExtensionHooksInit();
    if (!isSideStore) {
        SecItemGuestHooksInit();
        initDead10ccFix();
    }

    if (!jitLessConfigured && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
#else
        if (checkJITEnabled()) init_bypassDyldLibValidation();
#endif
    }
    BOOL hookDlopen = !isSideStore && !isSharedBundle && jitLessConfigured;
    BOOL hideLiveContainer = [guestAppInfo[@"hideLiveContainer"] boolValue];
    DyldHooksInit(hideLiveContainer, hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    uint32_t preDlopenImageCount = orig_dyld_image_count ? orig_dyld_image_count() : _dyld_image_count();
    LCSetAppMainImageIndex(preDlopenImageCount);
    __block void *handle = NULL;
    void (^load)(void) = ^{
        handle = dlopen_nolock(executablePath, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    NSDictionary *patchInfo = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"LCAppExtension.plist"]];
    if ([patchInfo[@"segCountMismatch"] boolValue]) bypass_linkedit_checks(load);
    else load();
    if (!handle) {
        const char *error = dlerror();
        return error ? @(error) : @"Unable to load the guest extension";
    }
    appExecutableHandle = handle;
    LCSetAppMainImageIndex(LCResolveLoadedMainImageIndex(handle, executablePath, preDlopenImageCount));
    
    appMain = getAppEntryPoint(handle);
    if (!appMain) {
        return @"Could not find the main entry point";
    }
    if (hideLiveContainer) {
        LCCleanupStealthEnvironment(NO);
    }
    if (argc > 0 && argv) {
        argv[0] = (char *)executablePath;
    }
    appMain(argc, argv, environ);
    
    return nil;
}

static BOOL LCBoolForKeyWithFallback(NSDictionary *dict, NSString *primaryKey, NSString *fallbackKey) {
    if (![dict isKindOfClass:NSDictionary.class]) {
        return NO;
    }
    id value = dict[primaryKey];
    if (value != nil) {
        return [value boolValue];
    }
    return [dict[fallbackKey] boolValue];
}

static void LCMigrateLegacyTweaksFolderAtBasePath(NSString *basePath) {
    if (basePath.length == 0) {
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *legacyTweaksPath = [basePath stringByAppendingPathComponent:@"Tweaks"];
    NSString *modulesPath = [basePath stringByAppendingPathComponent:@"Modules"];
    // Check lstat file type directly so symlinks are never followed during migration.
    NSDictionary<NSFileAttributeKey, id> *legacyAttrs = [fm attributesOfItemAtPath:legacyTweaksPath error:nil];
    if ([legacyAttrs[NSFileType] isEqualToString:NSFileTypeDirectory]) {
        NSDictionary<NSFileAttributeKey, id> *modulesAttrs = [fm attributesOfItemAtPath:modulesPath error:nil];
        if (modulesAttrs == nil) {
            NSString *legacyLoaderPath = [legacyTweaksPath stringByAppendingPathComponent:@"TweakLoader.dylib"];
            if ([fm attributesOfItemAtPath:legacyLoaderPath error:nil] != nil) {
                [fm removeItemAtPath:legacyLoaderPath error:nil];
            }
            NSError *moveError = nil;
            if (![fm moveItemAtPath:legacyTweaksPath toPath:modulesPath error:&moveError] && moveError) {
                NSLog(@"[LCBootstrap] Failed to migrate Tweaks -> Modules at %@: %@", basePath, moveError);
            }
        } else if ([modulesAttrs[NSFileType] isEqualToString:NSFileTypeDirectory]) {
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:legacyTweaksPath error:nil];
            for (NSString *item in items) {
                NSString *src = [legacyTweaksPath stringByAppendingPathComponent:item];
                if ([item isEqualToString:@"TweakLoader.dylib"]) {
                    NSString *target = [fm destinationOfSymbolicLinkAtPath:src error:nil];
                    if (![target isEqualToString:@"../Modules/ModuleLoader.dylib"]) {
                        [fm removeItemAtPath:src error:nil];
                    }
                    continue;
                }
                NSString *dst = [modulesPath stringByAppendingPathComponent:item];
                if (![fm fileExistsAtPath:dst] && [fm attributesOfItemAtPath:dst error:nil] == nil) {
                    [fm moveItemAtPath:src toPath:dst error:nil];
                }
            }
            NSArray<NSString *> *remaining = [fm contentsOfDirectoryAtPath:legacyTweaksPath error:nil];
            if (remaining.count == 0) {
                [fm removeItemAtPath:legacyTweaksPath error:nil];
            }
        }
    }
    NSString *staleLoaderInModules = [modulesPath stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if ([fm attributesOfItemAtPath:staleLoaderInModules error:nil] != nil) {
        [fm removeItemAtPath:staleLoaderInModules error:nil];
    }
}

static void LCEnsureLegacyTweakLoaderCompatSymlinkAtBasePath(NSString *basePath) {
    if (basePath.length == 0) {
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *modulesPath = [basePath stringByAppendingPathComponent:@"Modules"];
    NSDictionary<NSFileAttributeKey, id> *modulesAttrs = [fm attributesOfItemAtPath:modulesPath error:nil];
    if (![modulesAttrs[NSFileType] isEqualToString:NSFileTypeDirectory]) {
        return;
    }
    NSString *legacyTweaksPath = [basePath stringByAppendingPathComponent:@"Tweaks"];
    NSDictionary<NSFileAttributeKey, id> *tweaksAttrs = [fm attributesOfItemAtPath:legacyTweaksPath error:nil];
    if (tweaksAttrs == nil) {
        if (![fm createDirectoryAtPath:legacyTweaksPath withIntermediateDirectories:YES attributes:nil error:nil]) {
            return;
        }
    } else if (![tweaksAttrs[NSFileType] isEqualToString:NSFileTypeDirectory]) {
        return;
    } else {
        // Only install/maintain compatibility symlink when Tweaks has no user content remaining.
        NSArray<NSString *> *contents = [fm contentsOfDirectoryAtPath:legacyTweaksPath error:nil];
        for (NSString *item in contents) {
            if (![item isEqualToString:@"TweakLoader.dylib"]) {
                return;
            }
        }
    }
    NSString *compatLoaderPath = [legacyTweaksPath stringByAppendingPathComponent:@"TweakLoader.dylib"];
    NSString *expectedTarget = @"../Modules/ModuleLoader.dylib";
    NSString *currentTarget = [fm destinationOfSymbolicLinkAtPath:compatLoaderPath error:nil];
    if (![currentTarget isEqualToString:expectedTarget]) {
        if ([fm attributesOfItemAtPath:compatLoaderPath error:nil] != nil) {
            [fm removeItemAtPath:compatLoaderPath error:nil];
        }
        symlink(expectedTarget.UTF8String, compatLoaderPath.UTF8String);
    }
}

static BOOL LCShouldWaitForJIT(NSString *selectedApp, NSString *selectedContainer, NSDictionary *guestInfo) {
    if (isLiveProcess) {
        Class handlerClass = NSClassFromString(@"LiveProcessHandler");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
        SEL infoSelector = @selector(retrievedAppInfo);
#pragma clang diagnostic pop
        if (handlerClass && [handlerClass respondsToSelector:infoSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id rawInfo = [handlerClass performSelector:infoSelector];
#pragma clang diagnostic pop
            if ([rawInfo isKindOfClass:NSDictionary.class] && [((NSDictionary *)rawInfo)[@"waitForJIT"] boolValue]) {
                return YES;
            }
        }
    }

    if ([lcUserDefaults boolForKey:@"LCWaitForJIT"]) {
        [lcUserDefaults removeObjectForKey:@"LCWaitForJIT"];
        return YES;
    }

    NSDictionary *waitRequest = [lcSharedDefaults dictionaryForKey:@"LCBuiltInJITWaitRequest"];
    if ([waitRequest isKindOfClass:NSDictionary.class]) {
        double ts = [waitRequest[@"timestamp"] respondsToSelector:@selector(doubleValue)]
            ? [waitRequest[@"timestamp"] doubleValue]
            : 0.0;
        double age = NSDate.date.timeIntervalSince1970 - ts;
        if (age >= -5.0 && age <= 20.0) {
            NSString *reqBundle = [waitRequest[@"bundle"] isKindOfClass:NSString.class] ? waitRequest[@"bundle"] : nil;
            NSString *reqContainer = [waitRequest[@"container"] isKindOfClass:NSString.class] ? waitRequest[@"container"] : nil;
            BOOL bundleMatches = (reqBundle.length > 0 && selectedApp.length > 0 && [reqBundle isEqualToString:selectedApp]);
            BOOL containerMatches = (reqContainer.length > 0 && selectedContainer.length > 0 && [reqContainer isEqualToString:selectedContainer]);
            if (bundleMatches || containerMatches || (reqBundle.length == 0 && reqContainer.length == 0)) {
                [lcSharedDefaults removeObjectForKey:@"LCBuiltInJITWaitRequest"];
                return YES;
            }
        } else {
            [lcSharedDefaults removeObjectForKey:@"LCBuiltInJITWaitRequest"];
        }
    }

    if (isLiveProcess && [guestInfo isKindOfClass:NSDictionary.class]) {
        BOOL requiresJIT = [guestInfo[@"isJITNeeded"] boolValue]
            || [guestInfo[@"is32bit"] boolValue]
            || [guestInfo[@"dontSign"] boolValue];
        if (requiresJIT) {
            id rawEnabler = [lcSharedDefaults objectForKey:@"LCJITEnablerType"];
            BOOL isBuiltInEnabler = (rawEnabler == nil) || ([lcSharedDefaults integerForKey:@"LCJITEnablerType"] == 7);
            if (isBuiltInEnabler) {
                return YES;
            }
        }
    }

    return NO;
}

static BOOL LCWaitForJITIfNeeded(BOOL shouldWait) {
    if (checkJITEnabled()) {
        return YES;
    }
    if (!shouldWait) {
        return NO;
    }
    NSLog(@"[LCBootstrap] Waiting up to 15s for Built-In JIT attach on PID %d…", getpid());
    const int maxIterations = 300; // 300 * 50ms = 15 seconds
    for (int i = 0; i < maxIterations; i++) {
        if (checkJITEnabled()) {
            NSLog(@"[LCBootstrap] JIT enabled on PID %d after %d ms.", getpid(), i * 50);
            return YES;
        }
        usleep(50 * 1000);
    }
    BOOL enabled = checkJITEnabled();
    NSLog(@"[LCBootstrap] JIT wait finished on PID %d (enabled=%d).", getpid(), enabled ? 1 : 0);
    return enabled;
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    if([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    if (!LCSharedUtils.isJITLessConfigured && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        BOOL earlyWaitForJIT = isLiveProcess && LCShouldWaitForJIT(selectedApp, selectedContainer, nil);
        if (!LCWaitForJITIfNeeded(earlyWaitForJIT)) {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#else
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use LiveContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
#endif
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%@/Documents", [LCSharedUtils cachedLcHomePath] ?: NSHomeDirectory()];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        CFRelease(taskSelf);
        if (value) {
            NSString *entStr = (__bridge NSString *)value;
            CFRelease(value);
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Migrate legacy Tweaks folders to Modules (idempotent) before setting up ModuleLoader
    NSURL *migrationAppGroupBase = appGroupFolder ?: [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer"];
    if (migrationAppGroupBase.path.length > 0) {
        LCMigrateLegacyTweaksFolderAtBasePath(migrationAppGroupBase.path);
    }
    LCMigrateLegacyTweaksFolderAtBasePath(docPath);

    // Setup module loader
    NSString *moduleFolder = nil;
    if (isSharedBundle) {
        moduleFolder = [appGroupFolder.path stringByAppendingPathComponent:@"Modules"];
    } else {
        moduleFolder = [docPath stringByAppendingPathComponent:@"Modules"];
    }
    [fm createDirectoryAtPath:moduleFolder withIntermediateDirectories:YES attributes:nil error:nil];
    setenv("LC_GLOBAL_MODULES_FOLDER", moduleFolder.UTF8String, 1);
    [LCSharedUtils cacheProcessEnvironmentPaths];
    unsetenv("LC_HOME_PATH");
    unsetenv("LP_HOME_PATH");

    // Update ModuleLoader symlink
    NSString *moduleLoaderPath = [moduleFolder stringByAppendingPathComponent:@"ModuleLoader.dylib"];
    if (![fm fileExistsAtPath:moduleLoaderPath]) {
        remove(moduleLoaderPath.UTF8String);
        NSString *lcBundlePath = NSBundle.mainBundle.bundlePath;
        if([lcBundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            lcBundlePath = lcBundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [lcBundlePath stringByAppendingPathComponent:@"Frameworks/ModuleLoader.dylib"];
        symlink(target.UTF8String, moduleLoaderPath.UTF8String);
    }

    // Keep lightweight compatibility symlink Tweaks/TweakLoader.dylib -> ../Modules/ModuleLoader.dylib
    // so already-installed pre-rev8 apps launched directly from shortcuts/URL schemes still dlopen cleanly.
    LCEnsureLegacyTweakLoaderCompatSymlinkAtBasePath(moduleFolder.stringByDeletingLastPathComponent);

    // If JIT is requested (via waitForJIT userInfo or Built-In JIT handoff), poll for up to 15s
    // before evaluating library validation bypass and 32-bit requirements.
    BOOL shouldWaitForJIT = LCShouldWaitForJIT(selectedApp, dataUUID, guestAppInfo);
    bool isJitEnabled = LCWaitForJITIfNeeded(shouldWaitForJIT);
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    if (!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }
    const char *rawAppExecPath = appBundle.executablePath.fileSystemRepresentation;
    if (!rawAppExecPath || rawAppExecPath[0] == '\0') {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }
    const char *appExecPath = strdup(rawAppExecPath);
    if (!appExecPath) {
        return @"Out of memory duplicating executable path.";
    }
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [NSString stringWithFormat:@"Bookmark resolution failed or unable to access the container. You might need to readd the data storage. %@", err.localizedDescription ?: @"unknown error"];
                    }
                    sActiveContainerBookmarkURL = bookmarkURL;
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    BOOL validContainerFolder = (dataUUID.length > 0 &&
                                 [dataUUID rangeOfString:@"/"].location == NSNotFound &&
                                 ![dataUUID isEqualToString:@"."] &&
                                 ![dataUUID isEqualToString:@".."]);
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
            if (newHomePath.length == 0) {
                return @"SideStore container path not available. Please relaunch SideStore.";
            }
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if (!validContainerFolder) {
        return [NSString stringWithFormat:@"Invalid container folder name: %@", dataUUID ?: @"(nil)"];
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *kernelTmpDir = getenv("TMPDIR") ? @(getenv("TMPDIR")) : NSTemporaryDirectory();
    if (kernelTmpDir.length > 1 && [kernelTmpDir hasSuffix:@"/"]) {
        kernelTmpDir = [kernelTmpDir substringToIndex:kernelTmpDir.length - 1];
    }

    NSString *effectiveTmpDir = kernelTmpDir;
    if (!isSideStore && validContainerFolder && kernelTmpDir.length > 0) {
        NSString *containerTmp = [kernelTmpDir stringByAppendingPathComponent:dataUUID];
        if ([fm createDirectoryAtPath:containerTmp withIntermediateDirectories:YES attributes:nil error:nil]) {
            effectiveTmpDir = containerTmp;
        }
    }

    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    [fm removeItemAtPath:newTmpPath error:nil];
    symlink(effectiveTmpDir.UTF8String, newTmpPath.UTF8String);

    if ([guestAppInfo[@"doSymlinkInbox"] boolValue] && kernelTmpDir.length > 0) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%@/%@-Inbox", kernelTmpDir, [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];

        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if ([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if (fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for (NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else if (kernelTmpDir.length > 0) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%@/%@-Inbox", kernelTmpDir, [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if (targetAttribute && targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
            [fm removeItemAtPath:inboxSymlinkPath error:&error];
        }
    }

    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    if (!isSideStore && effectiveTmpDir.length > 0 && ![effectiveTmpDir isEqualToString:kernelTmpDir]) {
        setenv("TMPDIR", [[effectiveTmpDir stringByAppendingString:@"/"] UTF8String], 1);
    }

    // Setup directories
    [LCSharedUtils ensureContainerDirectoriesAtPath:newHomePath];
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy ?: [NSMutableArray array];
    if (objcArgv.count > 0) {
        objcArgv[0] = appBundle.executablePath;
    } else {
        [objcArgv addObject:appBundle.executablePath];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
#pragma clang diagnostic pop
    NSString *guestProcessName = appBundle.infoDictionary[@"CFBundleExecutable"] ?: appBundle.executablePath.lastPathComponent;
    if (guestProcessName.length > 0) {
        NSProcessInfo.processInfo.processName = guestProcessName;
        const char *progNameCopy = strdup(NSProcessInfo.processInfo.processName.UTF8String ?: guestProcessName.UTF8String);
        if (progNameCopy) {
            *_CFGetProgname() = progNameCopy;
            setprogname(progNameCopy);
        }
    }
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    if ([guestAppInfo[@"helperProcessesSupport"] boolValue]) {
        NSExtensionGuestHooksInit(appBundle.bundleURL, [NSURL fileURLWithPath:newHomePath isDirectory:YES]);
    }
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    LCRegisterGlobalRebind((void *)NSSetUncaughtExceptionHandler, (void *)hook_do_nothing);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    BOOL hookDlopen = isLiveProcess && !isSideStore && !isSharedBundle && LCSharedUtils.isJITLessConfigured;
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    
    // IDFV spoofing is handled by UIKit+GuestHooks.m via UIDevice.identifierForVendor swizzle,
    // which supports both blocking (blockDeviceInfoReads) and spoofing with a stable public API.
    // No need to also hook LSApplicationWorkspace.deviceIdentifierForVendor here.
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    const char *envDebugMode = getenv("LC_DEBUG_MODE");
    BOOL envDebugActive = (envDebugMode && envDebugMode[0] == '1');
    NSString *pendingDebugBundleId = [lcSharedDefaults stringForKey:@"LCDebugPendingBundleID"];
    NSString *pendingDebugRelPath = [lcSharedDefaults stringForKey:@"LCDebugPendingRelativePath"];
    BOOL hasPendingDebugKeys = ([lcSharedDefaults objectForKey:@"LCDebugPendingBundleID"] != nil ||
                                [lcSharedDefaults objectForKey:@"LCDebugPendingRelativePath"] != nil);
    BOOL pendingMatched = NO;
    if (pendingDebugBundleId.length > 0 || pendingDebugRelPath.length > 0) {
        BOOL bundleIdMatches = (pendingDebugBundleId.length > 0) &&
            ([pendingDebugBundleId isEqualToString:appBundle.bundleIdentifier] ||
             (lcGuestAppId.length > 0 && [pendingDebugBundleId isEqualToString:lcGuestAppId]));
        BOOL relPathMatches = (pendingDebugRelPath.length > 0) &&
            [pendingDebugRelPath isEqualToString:selectedApp];
        if (pendingDebugBundleId.length > 0 && pendingDebugRelPath.length > 0) {
            pendingMatched = bundleIdMatches && relPathMatches;
        } else {
            pendingMatched = bundleIdMatches || relPathMatches;
        }
    }
    if (hasPendingDebugKeys) {
        // Always consume/clear pending keys so stale or mismatched entries from an older/aborted
        // Debug Studio launch never leak into unrelated normal launches.
        [lcSharedDefaults removeObjectForKey:@"LCDebugPendingBundleID"];
        [lcSharedDefaults removeObjectForKey:@"LCDebugPendingRelativePath"];
    }
    BOOL debugModeActive = envDebugActive ||
        [guestAppInfo[@"LCDebugModeEnabled"] boolValue] ||
        pendingMatched;
    if (debugModeActive) {
        setenv("LC_DEBUG_MODE", "1", 1);
    }

    BOOL dontInjectModuleLoader = LCBoolForKeyWithFallback(guestAppInfo, @"dontInjectModuleLoader", @"dontInjectTweakLoader");
    BOOL dontLoadModuleLoader = LCBoolForKeyWithFallback(guestAppInfo, @"dontLoadModuleLoader", @"dontLoadTweakLoader");
    if(!dontInjectModuleLoader) {
        moduleLoaderLoaded = true;
    }
    
    // Preload executable to bypass RT_NOLOAD
    uint32_t preDlopenImageCount = orig_dyld_image_count ? orig_dyld_image_count() : _dyld_image_count();
    LCSetAppMainImageIndex(preDlopenImageCount);
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    if([guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    LCSetAppMainImageIndex(LCResolveLoadedMainImageIndex(appHandle, appExecPath, preDlopenImageCount));
    
    // Verify whether ModuleLoader actually loaded via guest Mach-O LC_LOAD_DYLIB;
    // unpatched binaries or dontInjectModuleLoader need explicit dlopen when debugging.
    BOOL moduleLoaderSymbolPresent = (dlsym(RTLD_DEFAULT, "LCDebugAgentInitIfNeeded") != NULL);
    if((dontInjectModuleLoader && !dontLoadModuleLoader) ||
       (debugModeActive && !moduleLoaderSymbolPresent)) {
        moduleLoaderLoaded = true;
        NSString *moduleLoaderRelative = isLiveProcess ? @"../../Frameworks/ModuleLoader.dylib" : @"Frameworks/ModuleLoader.dylib";
        NSString *moduleLoaderFullPath = [[lcMainBundle.bundlePath stringByAppendingPathComponent:moduleLoaderRelative] stringByStandardizingPath];
        void *mlHandle = dlopen(moduleLoaderFullPath.fileSystemRepresentation, RTLD_LAZY|RTLD_GLOBAL);
        if (!mlHandle && moduleLoaderPath.length > 0) {
            mlHandle = dlopen(moduleLoaderPath.fileSystemRepresentation, RTLD_LAZY|RTLD_GLOBAL);
        }
        if (debugModeActive) {
            void (*initDebugAgent)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "LCDebugAgentInitIfNeeded");
            if (initDebugAgent) {
                initDebugAgent();
            }
        }
    }
    
    if(isSideStore) {
        moduleLoaderLoaded = true;
        NSString *sideStoreModuleLoaderRelative = isLiveProcess ? @"../../Frameworks/ModuleLoader.dylib" : @"Frameworks/ModuleLoader.dylib";
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:sideStoreModuleLoaderRelative].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || !dontInjectModuleLoader)) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    [LCSharedUtils cacheProcessEnvironmentPaths];
    unsetenv("LC_HOME_PATH");
    unsetenv("LP_HOME_PATH");
    if ([guestAppInfo[@"hideLiveContainer"] boolValue]) {
        LCCleanupStealthEnvironment(debugModeActive);
    }

    // Go!
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

__attribute__((visibility("default")))
void LCRebindGlobalSymbol(void *replacee, void *replacement) {
    LCRegisterGlobalRebind(replacee, replacement);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, replacee, replacement, nil);
}

static void exceptionHandler(NSException *exception) {
    void (*recordDebugException)(NSException *) = (void (*)(NSException *))dlsym(RTLD_DEFAULT, "LCDebugAgentRecordUncaughtException");
    if (recordDebugException) {
        recordDebugException(exception);
    }
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    const char *homeEnv = getenv("HOME");
    if (homeEnv) {
        setenv("LC_HOME_PATH", homeEnv, 0);
    }
    [LCSharedUtils cacheProcessEnvironmentPaths];
    LCRecoverOrphanedJitlessMmapFiles();

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%@/Documents", [LCSharedUtils cachedLcHomePath] ?: NSHomeDirectory()];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    const char *tmpDirEnv = getenv("TMPDIR");
    if (tmpDirEnv) {
        [NSFileManager.defaultManager createDirectoryAtPath:@(tmpDirEnv) withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }
    
    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
            if([selectedApp isEqualToString:@"builtinSideStore"]) {
                selectedApp = nil;
                [lcUserDefaults removeObjectForKey:@"selected"];
                [lcUserDefaults removeObjectForKey:@"selectedContainer"];
            }
        }
    }
    
    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            BOOL canOpen = [[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url];
#pragma clang diagnostic pop
            if(canOpen){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // put back cookies
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *libraryURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;;
    NSURL *cookies2URL = [libraryURL URLByAppendingPathComponent:@"Cookies2"];
    
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:cookies2URL.path isDirectory:&isDir] && isDir) {
        NSError *error = nil;
        NSURL *cookiesURL  = [libraryURL URLByAppendingPathComponent:@"Cookies"];
        // Remove old Caches folder if exists
        if ([fm fileExistsAtPath:cookiesURL.path]) {
            if ([fm removeItemAtURL:cookiesURL error:&error]) {
                [fm moveItemAtURL:cookies2URL toURL:cookiesURL error:&error];
            } else{
                NSLog(@"Failed to remove old Cookies folder: %@", error);
            }
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());
    
    if(sideStoreExist) {
        (void)dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    BOOL loadModulesToSelf = ([lcUserDefaults objectForKey:@"LCLoadModulesToSelf"] != nil)
        ? [lcUserDefaults boolForKey:@"LCLoadModulesToSelf"]
        : [lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"];
    if (loadModulesToSelf) {
        NSString *moduleFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            NSString *basePath = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer"];
            LCMigrateLegacyTweaksFolderAtBasePath(basePath);
            moduleFolder = [basePath stringByAppendingPathComponent:@"Modules"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            LCMigrateLegacyTweaksFolderAtBasePath(docPath);
            moduleFolder = [docPath stringByAppendingPathComponent:@"Modules"];
        }
        setenv("LC_GLOBAL_MODULES_FOLDER", moduleFolder.UTF8String, 1);
        [LCSharedUtils cacheProcessEnvironmentPaths];
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/ModuleLoader.dylib", RTLD_LAZY);
    }

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}

#ifdef DEBUG
int callAppMain(int argc, char *argv[], char *envp[]) {
    assert(appMain != NULL);
    __attribute__((musttail)) return appMain(argc, argv, envp);
}
#endif
