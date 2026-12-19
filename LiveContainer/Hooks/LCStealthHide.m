//
//  LCStealthHide.m
//  LiveContainer
//
//  Multi-layer stealth cloaking for injected LiveContainer and ModuleLoader
//  images. Masks dyld enumeration, dladdr image resolution, ObjC runtime image
//  lists, Mach VM region path queries, NSBundle discovery, and sanitized
//  DYLD_* environment keys while keeping LiveContainer internal callers functional.
//

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#import "../../litehook/src/litehook.h"
#import "../LCSharedUtils.h"
#import "../utils.h"
#import "Hooks.h"
#include "./libproc.h"
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

extern int (*orig_dladdr)(const void *addr, Dl_info *info);

#ifndef PROC_PIDREGIONPATHINFO
#define PROC_PIDREGIONPATHINFO 8
#endif
#ifndef PROC_PIDPATHINFO
#define PROC_PIDPATHINFO 11
#endif
#ifndef PROC_PIDREGIONPATHINFO2
#define PROC_PIDREGIONPATHINFO2 21
#endif
#ifndef PROC_PIDREGIONPATHINFO3
#define PROC_PIDREGIONPATHINFO3 22
#endif

typedef struct {
    uint32_t pri_protection;
    uint32_t pri_max_protection;
    uint32_t pri_inheritance;
    uint32_t pri_flags;
    uint64_t pri_offset;
    uint32_t pri_behavior;
    uint32_t pri_user_wired_count;
    uint32_t pri_user_tag;
    uint32_t pri_pages_resident;
    uint32_t pri_pages_shared_now_private;
    uint32_t pri_pages_swapped_out;
    uint32_t pri_pages_dirtied;
    uint32_t pri_ref_count;
    uint32_t pri_shadow_depth;
    uint32_t pri_share_mode;
    uint32_t pri_private_pages_resident;
    uint32_t pri_shared_pages_resident;
    uint32_t pri_obj_id;
    uint32_t pri_depth;
    uint64_t pri_address;
    uint64_t pri_size;
} lc_proc_regioninfo;

_Static_assert(sizeof(lc_proc_regioninfo) == 96, "lc_proc_regioninfo ABI mismatch");

typedef struct {
    lc_proc_regioninfo prp_prinfo;
    struct vnode_info_path prp_vip;
} lc_proc_regionwithpathinfo;

#define LC_STEALTH_MAX_HOST_INFRA_RANGES 256
#define LC_STEALTH_MAX_HIDDEN_RANGES 512

typedef struct {
    uintptr_t start;
    uintptr_t end;
} LCStealthAddrRange;

static os_unfair_lock sRangeWriteLock = OS_UNFAIR_LOCK_INIT;
static LCStealthAddrRange sHostInfraRanges[LC_STEALTH_MAX_HOST_INFRA_RANGES];
static _Atomic size_t sHostInfraCount = 0;
static LCStealthAddrRange sHiddenRanges[LC_STEALTH_MAX_HIDDEN_RANGES];
static _Atomic size_t sHiddenCount = 0;

static char sLcMainBundlePath[PATH_MAX] = {0};
static char sHostExecutablePath[PATH_MAX] = {0};
static char sGlobalModulesPath[PATH_MAX] = {0};
static char sGlobalTweaksPath[PATH_MAX] = {0};
static char sGuestAppBundlePath[PATH_MAX] = {0};
static char sGuestParentFrameworksPath[PATH_MAX] = {0};

static const char * _Nonnull * (*orig_objc_copyImageNames)(unsigned int *outCount) = objc_copyImageNames;
static const char * (*orig_class_getImageName)(Class cls) = class_getImageName;
static const char * _Nonnull * (*orig_objc_copyClassNamesForImage)(const char *image, unsigned int *outCount) = objc_copyClassNamesForImage;
static int (*orig_proc_regionfilename)(int pid, uint64_t address, void *buffer, uint32_t buffersize) = proc_regionfilename;
static int (*orig_proc_pidinfo)(int pid, int flavor, uint64_t arg, void *buffer, int buffersize) = proc_pidinfo;
static int (*orig_proc_pidpath)(int pid, void *buffer, uint32_t buffersize) = proc_pidpath;
static int (*orig_proc_name)(int pid, void *buffer, uint32_t buffersize) = proc_name;

static const char *lcStripPrivatePrefix(const char *path) {
    if (!path) return "";
    if (strncmp(path, "/private/", 9) == 0) {
        return path + 8;
    }
    return path;
}

static bool lcHasNormalizedPrefix(const char *path, const char *prefix) {
    if (!path || !prefix || prefix[0] == '\0') return false;
    const char *p = lcStripPrivatePrefix(path);
    const char *q = lcStripPrivatePrefix(prefix);
    size_t qLen = strlen(q);
    if (strncmp(p, q, qLen) != 0) return false;
    return p[qLen] == '\0' || p[qLen] == '/';
}

static bool lcPathEqualsNormalized(const char *a, const char *b) {
    if (!a || !b || a[0] == '\0' || b[0] == '\0') return false;
    return strcmp(lcStripPrivatePrefix(a), lcStripPrivatePrefix(b)) == 0;
}

static bool lcPathEndsWithComponent(const char *path, const char *component) {
    if (!path || !component) return false;
    size_t pathLen = strlen(path);
    size_t compLen = strlen(component);
    if (pathLen < compLen) return false;
    const char *tail = path + (pathLen - compLen);
    if (strcmp(tail, component) != 0) return false;
    return pathLen == compLen || *(tail - 1) == '/';
}

static bool lcPathEndsWith(const char *path, const char *suffix) {
    if (!path || !suffix) return false;
    size_t pathLen = strlen(path);
    size_t sufLen = strlen(suffix);
    if (pathLen < sufLen) return false;
    return strcmp(path + (pathLen - sufLen), suffix) == 0;
}

static void lcCapturePathCString(NSString *nsPath, char *dst, size_t dstSize) {
    if (nsPath.length == 0 || !dst || dstSize == 0) return;
    const char *rep = nsPath.fileSystemRepresentation;
    if (rep && rep[0] != '\0') {
        strlcpy(dst, rep, dstSize);
    }
}

static bool lcIsHostInfraPath(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }

    // Never treat the guest app binary/frameworks as host infra, except an explicit ModuleLoader/TweakLoader symlink.
    if (sGuestAppBundlePath[0] != '\0' && lcHasNormalizedPrefix(path, sGuestAppBundlePath)) {
        return lcPathEndsWithComponent(path, "ModuleLoader.dylib") ||
               lcPathEndsWithComponent(path, "TweakLoader.dylib");
    }
    if (sGuestParentFrameworksPath[0] != '\0' && lcHasNormalizedPrefix(path, sGuestParentFrameworksPath)) {
        return lcPathEndsWithComponent(path, "ModuleLoader.dylib") ||
               lcPathEndsWithComponent(path, "TweakLoader.dylib");
    }

    if (sHostExecutablePath[0] != '\0' && lcPathEqualsNormalized(path, sHostExecutablePath)) {
        return true;
    }

    if (lcPathEndsWith(path, "/LiveContainer.app/LiveContainer") ||
        lcPathEndsWith(path, "/LiveProcess.appex/LiveProcess") ||
        strstr(path, "/LiveContainerShared.framework/") != NULL ||
        lcPathEndsWithComponent(path, "LiveContainerShared") ||
        strstr(path, "/SideStoreSupport.framework/") != NULL ||
        lcPathEndsWithComponent(path, "SideStoreSupport") ||
        lcPathEndsWithComponent(path, "ModuleLoader.dylib") ||
        lcPathEndsWithComponent(path, "TweakLoader.dylib")) {
        return true;
    }

    return false;
}

bool LCStealthIsHiddenPath(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }

    // Never hide guest app binaries/frameworks unless an explicit ModuleLoader/TweakLoader symlink lives inside it.
    if (sGuestAppBundlePath[0] != '\0' && lcHasNormalizedPrefix(path, sGuestAppBundlePath)) {
        return strstr(path, "/ModuleLoader.dylib") != NULL || strstr(path, "/TweakLoader.dylib") != NULL;
    }
    // When running a guest app extension (.appex inside PlugIns/), allow frameworks from the parent .app/Frameworks/.
    if (sGuestParentFrameworksPath[0] != '\0' && lcHasNormalizedPrefix(path, sGuestParentFrameworksPath)) {
        return strstr(path, "/ModuleLoader.dylib") != NULL || strstr(path, "/TweakLoader.dylib") != NULL;
    }

    if (sLcMainBundlePath[0] != '\0' && lcHasNormalizedPrefix(path, sLcMainBundlePath)) {
        return true;
    }
    if (sGlobalModulesPath[0] != '\0' && lcHasNormalizedPrefix(path, sGlobalModulesPath)) {
        return true;
    }
    if (sGlobalTweaksPath[0] != '\0' && lcHasNormalizedPrefix(path, sGlobalTweaksPath)) {
        return true;
    }

    static const char *const kHiddenSubstrings[] = {
        "/LiveContainer.app",
        "/LiveProcess.appex",
        "/LiveContainerShared.framework",
        "/SideStoreSupport.framework",
        "/ModuleLoader.dylib",
        "/TweakLoader.dylib",
        "/LiveContainer/Modules/",
        "/LiveContainer/Tweaks/",
        "/procursus/",
        "/CydiaSubstrate",
        "CydiaSubstrate.framework",
        "libsubstitute",
        "libhooker",
        "ellekit"
    };
    size_t count = sizeof(kHiddenSubstrings) / sizeof(kHiddenSubstrings[0]);
    for (size_t i = 0; i < count; ++i) {
        if (strstr(path, kHiddenSubstrings[i]) != NULL) {
            return true;
        }
    }
    return false;
}

static void lcAppendRangeLocked(LCStealthAddrRange *ranges, _Atomic size_t *countAtomic, size_t maxCount, uintptr_t start, uintptr_t end) {
    start &= 0x0000FFFFFFFFFFFFULL;
    end &= 0x0000FFFFFFFFFFFFULL;
    if (end <= start) return;
    size_t count = atomic_load_explicit(countAtomic, memory_order_relaxed);
    for (size_t i = 0; i < count; ++i) {
        if (ranges[i].start == start && ranges[i].end == end) {
            return;
        }
    }
    if (count >= maxCount) {
        return;
    }
    ranges[count] = (LCStealthAddrRange){ start, end };
    atomic_store_explicit(countAtomic, count + 1, memory_order_release);
}

static void lcRegisterSegmentsForHeader(const struct mach_header *header, intptr_t slide, bool addHostInfra, bool addHidden) {
    if (!header || header->magic != MH_MAGIC_64 || (!addHostInfra && !addHidden)) {
        return;
    }
    const struct mach_header_64 *header64 = (const struct mach_header_64 *)header;
    const uint8_t *cursor = (const uint8_t *)(header64 + 1);

    os_unfair_lock_lock(&sRangeWriteLock);
    for (uint32_t i = 0; i < header64->ncmds; ++i) {
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmdsize == 0) break;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (seg->vmsize > 0 && strcmp(seg->segname, "__PAGEZERO") != 0) {
                uintptr_t start = (uintptr_t)((intptr_t)seg->vmaddr + slide);
                uintptr_t end = start + (uintptr_t)seg->vmsize;
                if (addHostInfra) {
                    lcAppendRangeLocked(sHostInfraRanges, &sHostInfraCount, LC_STEALTH_MAX_HOST_INFRA_RANGES, start, end);
                }
                if (addHidden) {
                    lcAppendRangeLocked(sHiddenRanges, &sHiddenCount, LC_STEALTH_MAX_HIDDEN_RANGES, start, end);
                }
            }
        }
        cursor += cmd->cmdsize;
    }
    os_unfair_lock_unlock(&sRangeWriteLock);
}

static const char *lcFindImageNameForHeader(const struct mach_header *header) {
    if (!header || !orig_dyld_image_count || !orig_dyld_get_image_header || !orig_dyld_get_image_name) {
        return NULL;
    }
    uint32_t count = orig_dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        if (orig_dyld_get_image_header(i) == header) {
            return orig_dyld_get_image_name(i);
        }
    }
    return NULL;
}

static void lcStealthImageAdded(const struct mach_header *header, intptr_t slide) {
    if (!header) {
        return;
    }
    Dl_info dlInfo;
    const char *path = NULL;
    if ((orig_dladdr ? orig_dladdr(header, &dlInfo) : dladdr(header, &dlInfo)) && dlInfo.dli_fname) {
        path = dlInfo.dli_fname;
    } else {
        path = lcFindImageNameForHeader(header);
    }
    bool isHostInfra = lcIsHostInfraPath(path);
    bool isHidden = isHostInfra || LCStealthIsHiddenPath(path);
    if (isHostInfra || isHidden) {
        lcRegisterSegmentsForHeader(header, slide, isHostInfra, isHidden);
    }
}

static bool lcAddressInRanges(const void *addr, const LCStealthAddrRange *ranges, const _Atomic size_t *countAtomic) {
    if (!addr) return false;
#ifdef __PTRAUTH_INTRINSICS__
    uintptr_t p = (uintptr_t)ptrauth_strip((void *)addr, ptrauth_key_return_address);
#else
    uintptr_t p = (uintptr_t)addr;
#endif
    p &= 0x0000FFFFFFFFFFFFULL;
    size_t count = atomic_load_explicit(countAtomic, memory_order_acquire);
    for (size_t i = 0; i < count; ++i) {
        if (p >= ranges[i].start && p < ranges[i].end) {
            return true;
        }
    }
    return false;
}

bool LCStealthIsInternalAddress(const void *addr) {
    return lcAddressInRanges(addr, sHostInfraRanges, &sHostInfraCount);
}

BOOL LCStealthIsHiddenAddress(const void *addr) {
    return lcAddressInRanges(addr, sHiddenRanges, &sHiddenCount) ? YES : NO;
}

static const char * _Nonnull *hook_objc_copyImageNames(unsigned int *outCount) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_objc_copyImageNames(outCount);
    }
    unsigned int rawCount = 0;
    const char * _Nonnull *rawNames = orig_objc_copyImageNames(&rawCount);
    if (!rawNames) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    const char **filtered = (const char **)malloc(sizeof(char *) * ((size_t)rawCount + 1));
    if (!filtered) {
        if (outCount) *outCount = rawCount;
        return rawNames;
    }
    unsigned int kept = 0;
    for (unsigned int i = 0; i < rawCount; ++i) {
        const char *name = rawNames[i];
        if (!LCStealthIsHiddenPath(name)) {
            filtered[kept++] = name;
        }
    }
    filtered[kept] = NULL;
    free((void *)rawNames);
    if (outCount) *outCount = kept;
    return (const char * _Nonnull *)filtered;
}

static const char *hook_class_getImageName(Class cls) {
    const char *name = orig_class_getImageName(cls);
    if (!name) return NULL;
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return name;
    }
    if (LCStealthIsHiddenPath(name)) {
        return "";
    }
    return name;
}

static const char * _Nonnull *hook_objc_copyClassNamesForImage(const char *image, unsigned int *outCount) {
    if (image && !LCStealthIsInternalAddress(__builtin_return_address(0)) && LCStealthIsHiddenPath(image)) {
        if (outCount) *outCount = 0;
        const char **empty = (const char **)calloc(1, sizeof(char *));
        return (const char * _Nonnull *)empty;
    }
    return orig_objc_copyClassNamesForImage(image, outCount);
}

static int hook_proc_regionfilename(int pid, uint64_t address, void *buffer, uint32_t buffersize) {
    int ret = orig_proc_regionfilename(pid, address, buffer, buffersize);
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return ret;
    }
    bool hiddenAddr = (address != 0 && LCStealthIsHiddenAddress((const void *)(uintptr_t)address));
    bool hiddenPath = (ret > 0 && buffer && buffersize > 0 &&
                       strnlen((const char *)buffer, buffersize) < buffersize &&
                       LCStealthIsHiddenPath((const char *)buffer));
    if (hiddenAddr || hiddenPath) {
        if (buffer && buffersize > 0) {
            ((char *)buffer)[0] = '\0';
        }
        return 0;
    }
    return ret;
}

static bool lcIsRegionWithPathHidden(const lc_proc_regionwithpathinfo *rwp) {
    if (!rwp) return false;
    const char *vipPath = rwp->prp_vip.vip_path;
    bool pathHidden = (vipPath[0] != '\0' &&
                       strnlen(vipPath, MAXPATHLEN) < MAXPATHLEN &&
                       LCStealthIsHiddenPath(vipPath));
    bool addrHidden = (rwp->prp_prinfo.pri_address != 0 &&
                       LCStealthIsHiddenAddress((const void *)(uintptr_t)rwp->prp_prinfo.pri_address));
    return pathHidden || addrHidden;
}

static int hook_proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_proc_pidinfo(pid, flavor, arg, buffer, buffersize);
    }

    if (flavor == PROC_PIDPATHINFO) {
        int ret = orig_proc_pidinfo(pid, flavor, arg, buffer, buffersize);
        if (pid == getpid() &&
            ret > 0 && buffer != NULL && buffersize > 0 &&
            lcGuestExecutablePath && lcGuestExecutablePath[0] != '\0') {
            size_t cap = (size_t)buffersize;
            char *buf = (char *)buffer;
            if (strnlen(buf, cap) < cap && LCStealthIsHiddenPath(buf)) {
                size_t copied = strlcpy(buf, lcGuestExecutablePath, cap);
                return (int)(copied < cap ? copied : cap - 1);
            }
        }
        return ret;
    }

    if (flavor == PROC_PIDREGIONPATHINFO2 &&
        buffer != NULL && buffersize >= (int)sizeof(lc_proc_regionwithpathinfo)) {
        uint64_t nextArg = arg;
        for (int attempt = 0; attempt < 64; ++attempt) {
            int ret = orig_proc_pidinfo(pid, flavor, nextArg, buffer, buffersize);
            if (ret < (int)sizeof(lc_proc_regionwithpathinfo)) {
                return ret;
            }
            lc_proc_regionwithpathinfo *rwp = (lc_proc_regionwithpathinfo *)buffer;
            if (!lcIsRegionWithPathHidden(rwp)) {
                return ret;
            }
            uint64_t regionAddr = rwp->prp_prinfo.pri_address;
            uint64_t regionSize = rwp->prp_prinfo.pri_size;
            if (regionSize == 0 || regionAddr > UINT64_MAX - regionSize) {
                memset(&rwp->prp_vip, 0, sizeof(rwp->prp_vip));
                return ret;
            }
            uint64_t advanced = regionAddr + regionSize;
            if (advanced <= nextArg) {
                memset(&rwp->prp_vip, 0, sizeof(rwp->prp_vip));
                return ret;
            }
            nextArg = advanced;
        }
        lc_proc_regionwithpathinfo *rwp = (lc_proc_regionwithpathinfo *)buffer;
        memset(&rwp->prp_vip, 0, sizeof(rwp->prp_vip));
        return (int)sizeof(lc_proc_regionwithpathinfo);
    }

    int ret = orig_proc_pidinfo(pid, flavor, arg, buffer, buffersize);
    if (flavor == PROC_PIDREGIONPATHINFO &&
        buffer != NULL && ret >= (int)sizeof(lc_proc_regionwithpathinfo)) {
        lc_proc_regionwithpathinfo *rwp = (lc_proc_regionwithpathinfo *)buffer;
        if (lcIsRegionWithPathHidden(rwp)) {
            // Zero only vnode/path info while preserving pri_address and pri_size so VM region walkers advance cleanly.
            memset(&rwp->prp_vip, 0, sizeof(rwp->prp_vip));
        }
        return ret;
    }

    if ((flavor == PROC_PIDREGIONPATHINFO || flavor == PROC_PIDREGIONPATHINFO2 || flavor == PROC_PIDREGIONPATHINFO3) &&
        ret >= MAXPATHLEN && buffer != NULL) {
        char *vipPath = (char *)buffer + (ret - MAXPATHLEN);
        if (vipPath[0] != '\0' &&
            strnlen(vipPath, MAXPATHLEN) < MAXPATHLEN &&
            LCStealthIsHiddenPath(vipPath)) {
            if (ret >= (int)sizeof(struct vnode_info_path)) {
                memset((char *)buffer + (ret - (int)sizeof(struct vnode_info_path)), 0, sizeof(struct vnode_info_path));
            } else {
                memset(vipPath, 0, MAXPATHLEN);
            }
        }
    }
    return ret;
}

static int hook_proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    int ret = orig_proc_pidpath(pid, buffer, buffersize);
    if (pid == getpid() &&
        !LCStealthIsInternalAddress(__builtin_return_address(0)) &&
        ret > 0 && buffer && buffersize > 0 &&
        lcGuestExecutablePath && lcGuestExecutablePath[0] != '\0' &&
        strnlen((const char *)buffer, buffersize) < buffersize &&
        LCStealthIsHiddenPath((const char *)buffer)) {
        size_t copied = strlcpy((char *)buffer, lcGuestExecutablePath, buffersize);
        return (int)(copied < buffersize ? copied : buffersize - 1);
    }
    return ret;
}

static int hook_proc_name(int pid, void *buffer, uint32_t buffersize) {
    int ret = orig_proc_name(pid, buffer, buffersize);
    if (pid == getpid() &&
        !LCStealthIsInternalAddress(__builtin_return_address(0)) &&
        buffer != NULL && buffersize > 0 &&
        lcGuestExecutablePath && lcGuestExecutablePath[0] != '\0') {
        const char *slash = strrchr(lcGuestExecutablePath, '/');
        const char *baseName = (slash && slash[1] != '\0') ? (slash + 1) : lcGuestExecutablePath;
        size_t copied = strlcpy((char *)buffer, baseName, buffersize);
        return (int)(copied < buffersize ? copied : buffersize - 1);
    }
    return ret;
}

@interface NSBundle (LCStealthHide)
+ (NSArray<NSBundle *> *)lc_stealth_allBundles;
+ (NSArray<NSBundle *> *)lc_stealth_allFrameworks;
@end

@implementation NSBundle (LCStealthHide)

+ (NSArray<NSBundle *> *)lc_filterVisibleBundles:(NSArray<NSBundle *> *)bundles {
    NSMutableArray<NSBundle *> *filtered = [NSMutableArray arrayWithCapacity:bundles.count];
    for (NSBundle *bundle in bundles) {
        const char *bundlePath = bundle.bundlePath.fileSystemRepresentation;
        const char *execPath = bundle.executablePath.fileSystemRepresentation;
        if (LCStealthIsHiddenPath(bundlePath) || LCStealthIsHiddenPath(execPath)) {
            continue;
        }
        [filtered addObject:bundle];
    }
    return filtered;
}

+ (NSArray<NSBundle *> *)lc_stealth_allBundles {
    NSArray<NSBundle *> *raw = [self lc_stealth_allBundles];
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return raw;
    }
    return [self lc_filterVisibleBundles:raw];
}

+ (NSArray<NSBundle *> *)lc_stealth_allFrameworks {
    NSArray<NSBundle *> *raw = [self lc_stealth_allFrameworks];
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return raw;
    }
    return [self lc_filterVisibleBundles:raw];
}

@end

@interface NSProcessInfo (LCStealthHide)
- (NSDictionary<NSString *, NSString *> *)lc_stealth_environment;
- (NSDictionary<NSString *, NSString *> *)lc_stealth_swift_environment;
@end

static NSDictionary<NSString *, NSString *> *lcFilterEnvironmentDict(NSDictionary<NSString *, NSString *> *raw) {
    if (raw.count == 0) {
        return raw;
    }
    NSMutableDictionary<NSString *, NSString *> *filtered = [raw mutableCopy];
    [filtered removeObjectsForKeys:@[
        @"DYLD_INSERT_LIBRARIES",
        @"LC_GLOBAL_MODULES_FOLDER",
        @"LC_GLOBAL_TWEAKS_FOLDER",
        @"LC_HOME_PATH",
        @"LP_HOME_PATH",
        @"LC_DEBUG_MODE",
        @"LC_DEBUG_STUDIO_HOSTED"
    ]];
    NSString *globalModulesNS = (sGlobalModulesPath[0] != '\0') ? @(sGlobalModulesPath) : nil;
    NSString *globalTweaksNS = (sGlobalTweaksPath[0] != '\0') ? @(sGlobalTweaksPath) : nil;
    for (NSString *key in [filtered allKeys]) {
        NSString *val = filtered[key];
        if ([key hasPrefix:@"DYLD_"] &&
            ([val containsString:@"LiveContainer"] ||
             [val containsString:@"ModuleLoader"] ||
             [val containsString:@"TweakLoader"] ||
             (globalModulesNS.length > 0 && [val containsString:globalModulesNS]) ||
             (globalTweaksNS.length > 0 && [val containsString:globalTweaksNS]) ||
             [val containsString:@"/LiveContainer/Modules/"] ||
             [val containsString:@"/LiveContainer/Tweaks/"])) {
            [filtered removeObjectForKey:key];
        }
    }
    return filtered;
}

@implementation NSProcessInfo (LCStealthHide)

- (NSDictionary<NSString *, NSString *> *)lc_stealth_environment {
    NSDictionary<NSString *, NSString *> *raw = [self lc_stealth_environment];
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return raw;
    }
    return lcFilterEnvironmentDict(raw);
}

- (NSDictionary<NSString *, NSString *> *)lc_stealth_swift_environment {
    NSDictionary<NSString *, NSString *> *raw = [self lc_stealth_swift_environment];
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return raw;
    }
    return lcFilterEnvironmentDict(raw);
}

@end

/**
 Initializes stealth image, Objective-C runtime, Mach VM region, NSBundle, and
 `NSProcessInfo.environment` cloaking hooks once per guest process.

 Loaded images under the LiveContainer bundle, Global Modules folder, and
 guest-specific ModuleLoader/Modules directories remain functional inside the
 process while appearing absent to external anti-tamper inspection.
 */
void LCStealthRegisterInternalRanges(void) {
    static dispatch_once_t regOnceToken;
    dispatch_once(&regOnceToken, ^{
        if (lcMainBundlePath && lcMainBundlePath[0] != '\0') {
            strlcpy(sLcMainBundlePath, lcMainBundlePath, sizeof(sLcMainBundlePath));
        } else {
            NSString *bundlePath = NSUserDefaults.lcMainBundle.bundlePath;
            if (NSUserDefaults.isLiveProcess && [bundlePath.lastPathComponent isEqualToString:@"LiveProcess.appex"]) {
                bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            }
            lcCapturePathCString(bundlePath, sLcMainBundlePath, sizeof(sLcMainBundlePath));
        }
        lcCapturePathCString(NSUserDefaults.lcMainBundle.executablePath, sHostExecutablePath, sizeof(sHostExecutablePath));
        NSString *globalModules = [LCSharedUtils cachedGlobalModulesFolderPath];
        lcCapturePathCString(globalModules, sGlobalModulesPath, sizeof(sGlobalModulesPath));
        if (globalModules.length > 0) {
            NSString *globalTweaks = [[globalModules stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Tweaks"];
            lcCapturePathCString(globalTweaks, sGlobalTweaksPath, sizeof(sGlobalTweaksPath));
        }
        NSString *guestBundlePath = NSBundle.mainBundle.bundlePath;
        lcCapturePathCString(guestBundlePath, sGuestAppBundlePath, sizeof(sGuestAppBundlePath));
        if ([guestBundlePath hasSuffix:@".appex"]) {
            NSString *parentDir = guestBundlePath.stringByDeletingLastPathComponent;
            if ([parentDir.lastPathComponent isEqualToString:@"PlugIns"]) {
                NSString *parentAppPath = parentDir.stringByDeletingLastPathComponent;
                if ([parentAppPath hasSuffix:@".app"]) {
                    NSString *parentFrameworks = [parentAppPath stringByAppendingPathComponent:@"Frameworks"];
                    lcCapturePathCString(parentFrameworks, sGuestParentFrameworksPath, sizeof(sGuestParentFrameworksPath));
                }
            }
        }

        _dyld_register_func_for_add_image(lcStealthImageAdded);
    });
}

void LCStealthHideInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LCStealthRegisterInternalRanges();

        LCRegisterGlobalRebind((void *)objc_copyImageNames, (void *)hook_objc_copyImageNames);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, objc_copyImageNames, hook_objc_copyImageNames, nil);
        LCRegisterGlobalRebind((void *)class_getImageName, (void *)hook_class_getImageName);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, class_getImageName, hook_class_getImageName, nil);
        LCRegisterGlobalRebind((void *)objc_copyClassNamesForImage, (void *)hook_objc_copyClassNamesForImage);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, objc_copyClassNamesForImage, hook_objc_copyClassNamesForImage, nil);
        LCRegisterGlobalRebind((void *)proc_regionfilename, (void *)hook_proc_regionfilename);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, proc_regionfilename, hook_proc_regionfilename, nil);
        LCRegisterGlobalRebind((void *)proc_pidinfo, (void *)hook_proc_pidinfo);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, proc_pidinfo, hook_proc_pidinfo, nil);
        LCRegisterGlobalRebind((void *)proc_pidpath, (void *)hook_proc_pidpath);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, proc_pidpath, hook_proc_pidpath, nil);
        LCRegisterGlobalRebind((void *)proc_name, (void *)hook_proc_name);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, proc_name, hook_proc_name, nil);

        Class bundleMeta = object_getClass(NSBundle.class);
        swizzle(bundleMeta, @selector(allBundles), @selector(lc_stealth_allBundles));
        swizzle(bundleMeta, @selector(allFrameworks), @selector(lc_stealth_allFrameworks));

        swizzle(NSProcessInfo.class, @selector(environment), @selector(lc_stealth_environment));
        Class swiftProcInfo = NSClassFromString(@"_NSSwiftProcessInfo");
        if (swiftProcInfo) {
            SEL envSel = @selector(environment);
            Method baseMethod = class_getInstanceMethod(NSProcessInfo.class, envSel);
            Method swiftMethod = class_getInstanceMethod(swiftProcInfo, envSel);
            if (baseMethod && swiftMethod && swiftMethod != baseMethod) {
                Method hookM = class_getInstanceMethod(NSProcessInfo.class, @selector(lc_stealth_swift_environment));
                if (hookM) {
                    class_addMethod(swiftProcInfo, @selector(lc_stealth_swift_environment), method_getImplementation(hookM), method_getTypeEncoding(hookM));
                    method_exchangeImplementations(swiftMethod, class_getInstanceMethod(swiftProcInfo, @selector(lc_stealth_swift_environment)));
                }
            }
        }
    });
}
