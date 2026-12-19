//
//  Dyld.m
//  LiveContainer
//
//  Created by s s on 2025/2/7.
//
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <os/lock.h>
#include <pthread.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif
#import "../../litehook/src/litehook.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#include "mach_excServer.h"
#import "Hooks.h"
#import "../utils.h"
#import "../dyld_bypass_validation.h"
@import Darwin;
@import Foundation;
@import MachO;

typedef uint32_t dyld_platform_t;

typedef struct {
    dyld_platform_t platform;
    uint32_t        version;
} dyld_build_version_t;

uint32_t lcImageIndex = 0;
uint32_t appMainImageIndex = 0;
static _Atomic uint32_t sAppMainImageIndex = 0;
void* appExecutableHandle = 0;
bool hookedDlopen = false;
bool moduleLoaderLoaded = false;
static bool sHideLiveContainerEnabled = false;
const char* lcMainBundlePath = NULL;
const char* lcGuestExecutablePath = NULL;

typedef void (*LCDyldImageCallback)(const struct mach_header *mh, intptr_t vmaddr_slide);

void* (*orig_dlopen)(const char *path, int mode) = dlopen;
void* (*orig_dlsym)(void * __handle, const char * __symbol) = dlsym;
int (*orig_dladdr)(const void *addr, Dl_info *info) = dladdr;
uint32_t (*orig_dyld_image_count)(void) = _dyld_image_count;
const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index) = _dyld_get_image_header;
intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t image_index) = _dyld_get_image_vmaddr_slide;
const char* (*orig_dyld_get_image_name)(uint32_t image_index) = _dyld_get_image_name;
static const struct mach_header* (*orig_dyld_image_header_containing_address)(const void *addr) = NULL;
static void (*orig_dyld_register_func_for_add_image)(LCDyldImageCallback func) = _dyld_register_func_for_add_image;
static void (*orig_dyld_register_func_for_remove_image)(LCDyldImageCallback func) = _dyld_register_func_for_remove_image;
int (*orig_fcntl)(int fildes, int cmd, void *param) = 0;

uint32_t guestAppSdkVersion = 0;
uint32_t guestAppSdkVersionSet = 0;
bool (*orig_dyld_program_sdk_at_least)(void* dyldPtr, dyld_build_version_t version);
uint32_t (*orig_dyld_get_program_sdk_version)(void* dyldPtr);

mach_port_t excPort;
void *exception_handler(void *unused);

static inline void *lcStripPtr(void *ptr) {
#ifdef __PTRAUTH_INTRINSICS__
    return ptrauth_strip(ptr, ptrauth_key_asia);
#else
    return ptr;
#endif
}

#define LC_MAX_GLOBAL_REBINDS 128

typedef struct {
    void *replacee;
    void *replacement;
    void *strippedReplacee;
    void *strippedReplacement;
} LCTrackedRebind;

static LCTrackedRebind sTrackedRebinds[LC_MAX_GLOBAL_REBINDS];
static _Atomic size_t sTrackedRebindCount = 0;
static os_unfair_lock sTrackedRebindsWriteLock = OS_UNFAIR_LOCK_INIT;

void LCRegisterGlobalRebind(void *replacee, void *replacement) {
    if (!replacee || !replacement) return;
    void *sReplacee = lcStripPtr(replacee);
    void *sReplacement = lcStripPtr(replacement);
    os_unfair_lock_lock(&sTrackedRebindsWriteLock);
    size_t count = atomic_load_explicit(&sTrackedRebindCount, memory_order_relaxed);
    if (count > 0 &&
        sTrackedRebinds[count - 1].strippedReplacee == sReplacee &&
        sTrackedRebinds[count - 1].strippedReplacement == sReplacement) {
        os_unfair_lock_unlock(&sTrackedRebindsWriteLock);
        return;
    }
    if (count < LC_MAX_GLOBAL_REBINDS) {
        sTrackedRebinds[count] = (LCTrackedRebind){
            .replacee = replacee,
            .replacement = replacement,
            .strippedReplacee = sReplacee,
            .strippedReplacement = sReplacement
        };
        atomic_store_explicit(&sTrackedRebindCount, count + 1, memory_order_release);
    }
    os_unfair_lock_unlock(&sTrackedRebindsWriteLock);
}

static void ensureBreakpointExceptionHandler(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &excPort);
        mach_port_insert_right(mach_task_self(), excPort, excPort, MACH_MSG_TYPE_MAKE_SEND);
        pthread_t thread;
        if (pthread_create(&thread, NULL, exception_handler, NULL) == 0) {
            pthread_detach(thread);
        }
    });
}

static bool lcAppHeaderPageContainsExecutableCode(const struct mach_header_64 *header) {
    if (!header || header->magic != MH_MAGIC_64) {
        return true;
    }
    const uint8_t *cursor = (const uint8_t *)(header + 1);
    const uint8_t *end = cursor + header->sizeofcmds;
    uint32_t lowestExecOffset = UINT32_MAX;
    bool foundExecSection = false;

    for (uint32_t i = 0; i < header->ncmds; ++i) {
        if (cursor + sizeof(struct load_command) > end) break;
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmdsize == 0 || cursor + cmd->cmdsize > end) break;

        if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname)) == 0) {
                const struct section_64 *sections = (const struct section_64 *)(seg + 1);
                size_t maxSections = (cmd->cmdsize - sizeof(struct segment_command_64)) / sizeof(struct section_64);
                uint32_t nsects = seg->nsects < maxSections ? seg->nsects : (uint32_t)maxSections;
                for (uint32_t s = 0; s < nsects; ++s) {
                    uint32_t flags = sections[s].flags;
                    if ((flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) != 0) {
                        foundExecSection = true;
                        if (sections[s].offset < lowestExecOffset) {
                            lowestExecOffset = sections[s].offset;
                        }
                    }
                }
            }
        }
        cursor += cmd->cmdsize;
    }

    if (!foundExecSection) {
        return false;
    }
    return (uint64_t)lowestExecOffset < (uint64_t)vm_page_size;
}

static void overwriteAppExecutableFileType(void) {
    if (!sHideLiveContainerEnabled) {
        return;
    }
    uint32_t mainIdx = LCGetAppMainImageIndex();
    if (mainIdx <= lcImageIndex) {
        return;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct mach_header_64 *appImageMachOHeader = (struct mach_header_64 *)orig_dyld_get_image_header(LCGetAppMainImageIndex());
        if (!appImageMachOHeader) return;
        if (lcAppHeaderPageContainsExecutableCode(appImageMachOHeader)) {
            NSLog(@"[LC] skipping overwriteAppExecutableFileType: executable section overlaps Mach-O header page");
            return;
        }
        uintptr_t pageMask = vm_page_size - 1;
        mach_vm_address_t pageStart = (mach_vm_address_t)((uintptr_t)appImageMachOHeader & ~pageMask);
        mach_vm_size_t protectSize = (mach_vm_size_t)(((((uintptr_t)appImageMachOHeader + sizeof(struct mach_header_64) + pageMask) & ~pageMask)) - pageStart);
        kern_return_t kret = builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
        if (kret != KERN_SUCCESS) {
            NSLog(@"[LC] failed to change appImageMachOHeader to rw");
        } else {
            NSLog(@"[LC] changed appImageMachOHeader to rw");
            appImageMachOHeader->filetype = MH_EXECUTE;
            builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ);
        }
    });
}

#define LC_MAX_VISIBLE_IMAGES 4096
#define LC_VISIBLE_SNAPSHOT_SLOTS 4

typedef struct {
    uint32_t indices[LC_MAX_VISIBLE_IMAGES];
    uint32_t count;
    uint32_t rawCount;
    uint32_t mainIdx;
} LCVisibleImageSnapshot;

static LCVisibleImageSnapshot sVisibleSnapshots[LC_VISIBLE_SNAPSHOT_SLOTS];
static _Atomic uint32_t sActiveSnapshotIdx = 0;
static os_unfair_lock sVisibleImagesWriteLock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool sVisibleImagesDirty = true;

static const LCVisibleImageSnapshot *rebuildVisibleImageTable(bool blockingLock) {
    uint32_t rawCount = orig_dyld_image_count();
    uint32_t mainIdx = LCGetAppMainImageIndex();
    uint32_t activeIdx = atomic_load_explicit(&sActiveSnapshotIdx, memory_order_acquire);
    const LCVisibleImageSnapshot *snap = &sVisibleSnapshots[activeIdx];
    bool dirty = atomic_load_explicit(&sVisibleImagesDirty, memory_order_acquire);
    if (!dirty && snap->rawCount == rawCount && snap->mainIdx == mainIdx) {
        return snap;
    }

    if (blockingLock) {
        os_unfair_lock_lock(&sVisibleImagesWriteLock);
    } else if (!os_unfair_lock_trylock(&sVisibleImagesWriteLock)) {
        // Async-signal-safe fallback: return the latest published immutable snapshot.
        return &sVisibleSnapshots[atomic_load_explicit(&sActiveSnapshotIdx, memory_order_acquire)];
    }

    activeIdx = atomic_load_explicit(&sActiveSnapshotIdx, memory_order_relaxed);
    snap = &sVisibleSnapshots[activeIdx];
    rawCount = orig_dyld_image_count();
    mainIdx = LCGetAppMainImageIndex();
    dirty = atomic_load_explicit(&sVisibleImagesDirty, memory_order_acquire);
    if (!dirty && snap->rawCount == rawCount && snap->mainIdx == mainIdx) {
        os_unfair_lock_unlock(&sVisibleImagesWriteLock);
        return snap;
    }

    uint32_t nextIdx = (activeIdx + 1) % LC_VISIBLE_SNAPSHOT_SLOTS;
    LCVisibleImageSnapshot *dst = &sVisibleSnapshots[nextIdx];

    uint32_t visibleCount = 0;
    bool guestLoaded = (mainIdx > lcImageIndex && mainIdx < rawCount);
    if (guestLoaded && visibleCount < LC_MAX_VISIBLE_IMAGES) {
        dst->indices[visibleCount++] = mainIdx;
    }
    for (uint32_t i = 0; i < rawCount && visibleCount < LC_MAX_VISIBLE_IMAGES; ++i) {
        if (guestLoaded && (i == lcImageIndex || i == mainIdx)) {
            continue;
        }
        if (i == lcImageIndex) {
            continue;
        }
        const char *imgName = orig_dyld_get_image_name(i);
        if (LCStealthIsHiddenPath(imgName)) {
            continue;
        }
        const struct mach_header *mh = orig_dyld_get_image_header(i);
        if (mh && LCStealthIsHiddenAddress(mh)) {
            continue;
        }
        dst->indices[visibleCount++] = i;
    }
    dst->count = visibleCount;
    dst->rawCount = rawCount;
    dst->mainIdx = mainIdx;
    atomic_store_explicit(&sVisibleImagesDirty, false, memory_order_release);
    atomic_store_explicit(&sActiveSnapshotIdx, nextIdx, memory_order_release);

    os_unfair_lock_unlock(&sVisibleImagesWriteLock);
    return dst;
}

void LCSetAppMainImageIndex(uint32_t index) {
    appMainImageIndex = index;
    atomic_store_explicit(&sAppMainImageIndex, index, memory_order_release);
    atomic_store_explicit(&sVisibleImagesDirty, true, memory_order_release);
    if (sHideLiveContainerEnabled) {
        rebuildVisibleImageTable(true);
    }
}

uint32_t LCGetAppMainImageIndex(void) {
    return atomic_load_explicit(&sAppMainImageIndex, memory_order_acquire);
}

static bool translateImageIndex(uint32_t origin, uint32_t *mappedOut) {
    const LCVisibleImageSnapshot *snap = rebuildVisibleImageTable(false);
    if (!snap || origin >= snap->count) {
        return false;
    }
    uint32_t mapped = snap->indices[origin];
    uint32_t mainIdx = LCGetAppMainImageIndex();
    if (origin == 0 && mapped == mainIdx && mainIdx > lcImageIndex) {
        overwriteAppExecutableFileType();
    }
    if (mappedOut) {
        *mappedOut = mapped;
    }
    return true;
}

int hook_dladdr(const void *addr, Dl_info *info) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_dladdr(addr, info);
    }
    const void *queryAddr = addr;
    void *strippedQuery = lcStripPtr((void *)queryAddr);
    size_t rebindCount = atomic_load_explicit(&sTrackedRebindCount, memory_order_acquire);
    for (size_t i = rebindCount; i-- > 0; ) {
        if (sTrackedRebinds[i].strippedReplacement == strippedQuery) {
            queryAddr = sTrackedRebinds[i].replacee;
            break;
        }
    }
    if (queryAddr == addr && LCStealthIsHiddenAddress(queryAddr)) {
        if (info) {
            memset(info, 0, sizeof(*info));
        }
        return 0;
    }
    int ret = orig_dladdr(queryAddr, info);
    if (ret != 0 && info && info->dli_fname && LCStealthIsHiddenPath(info->dli_fname)) {
        memset(info, 0, sizeof(*info));
        return 0;
    }
    return ret;
}

void* hook_dlsym(void * __handle, const char * __symbol) {
    if (__handle == (void *)RTLD_MAIN_ONLY) {
        uint32_t mainIdx = LCGetAppMainImageIndex();
        if (__symbol && strcmp(__symbol, MH_EXECUTE_SYM) == 0) {
            if (mainIdx > lcImageIndex) {
                overwriteAppExecutableFileType();
            }
            return (void *)orig_dyld_get_image_header(mainIdx);
        }
        __handle = appExecutableHandle;
    }

    if (__handle != (void *)RTLD_SELF && __handle != (void *)RTLD_NEXT) {
        void *ans = orig_dlsym(__handle, __symbol);
        if (!ans) {
            return NULL;
        }
        void *strippedAns = lcStripPtr(ans);
        size_t rebindCount = atomic_load_explicit(&sTrackedRebindCount, memory_order_acquire);
        for (size_t i = rebindCount; i-- > 0; ) {
            if (sTrackedRebinds[i].strippedReplacee == strippedAns) {
                return sTrackedRebinds[i].replacement;
            }
        }
        if (sHideLiveContainerEnabled &&
            !LCStealthIsInternalAddress(__builtin_return_address(0)) &&
            LCStealthIsHiddenAddress(ans)) {
            return NULL;
        }
        return ans;
    }

    // Preserve exact caller return address via musttail for arbitrary RTLD_NEXT / RTLD_SELF chaining.
    __attribute__((musttail)) return orig_dlsym(__handle, __symbol);
}

uint32_t hook_dyld_image_count(void) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_dyld_image_count();
    }
    const LCVisibleImageSnapshot *snap = rebuildVisibleImageTable(false);
    return snap ? snap->count : 0;
}

const struct mach_header* hook_dyld_get_image_header(uint32_t image_index) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_dyld_get_image_header(image_index);
    }
    uint32_t mapped = 0;
    if (!translateImageIndex(image_index, &mapped)) {
        return NULL;
    }
    return orig_dyld_get_image_header(mapped);
}

intptr_t hook_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_dyld_get_image_vmaddr_slide(image_index);
    }
    uint32_t mapped = 0;
    if (!translateImageIndex(image_index, &mapped)) {
        return 0;
    }
    return orig_dyld_get_image_vmaddr_slide(mapped);
}

const char* hook_dyld_get_image_name(uint32_t image_index) {
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_dyld_get_image_name(image_index);
    }
    uint32_t mapped = 0;
    if (!translateImageIndex(image_index, &mapped)) {
        return NULL;
    }
    return orig_dyld_get_image_name(mapped);
}

static const struct mach_header *hook_dyld_image_header_containing_address(const void *addr) {
    if (!orig_dyld_image_header_containing_address) {
        return NULL;
    }
    if (!LCStealthIsInternalAddress(__builtin_return_address(0))) {
        if (LCStealthIsHiddenAddress(addr)) {
            return NULL;
        }
        const struct mach_header *mh = orig_dyld_image_header_containing_address(addr);
        if (mh && LCStealthIsHiddenAddress(mh)) {
            return NULL;
        }
        return mh;
    }
    return orig_dyld_image_header_containing_address(addr);
}

#define LC_MAX_GUEST_DYLD_CALLBACKS 32

static os_unfair_lock sGuestAddCallbacksWriteLock = OS_UNFAIR_LOCK_INIT;
static LCDyldImageCallback sGuestAddCallbacks[LC_MAX_GUEST_DYLD_CALLBACKS];
static _Atomic size_t sGuestAddCallbackCount = 0;

static os_unfair_lock sGuestRemoveCallbacksWriteLock = OS_UNFAIR_LOCK_INIT;
static LCDyldImageCallback sGuestRemoveCallbacks[LC_MAX_GUEST_DYLD_CALLBACKS];
static _Atomic size_t sGuestRemoveCallbackCount = 0;

static bool lcIsDyldImageHidden(const struct mach_header *mh) {
    if (!mh) return true;
    if (LCStealthIsHiddenAddress(mh)) {
        return true;
    }
    Dl_info info;
    if (orig_dladdr(mh, &info) && info.dli_fname && LCStealthIsHiddenPath(info.dli_fname)) {
        return true;
    }
    uint32_t rawCount = orig_dyld_image_count();
    for (uint32_t i = 0; i < rawCount; ++i) {
        if (orig_dyld_get_image_header(i) == mh) {
            if (i == lcImageIndex) {
                return true;
            }
            const char *name = orig_dyld_get_image_name(i);
            if (LCStealthIsHiddenPath(name)) {
                return true;
            }
            break;
        }
    }
    return false;
}

static void lcDyldAddImageDispatcher(const struct mach_header *mh, intptr_t vmaddr_slide) {
    atomic_store_explicit(&sVisibleImagesDirty, true, memory_order_release);
    if (!mh || lcIsDyldImageHidden(mh)) {
        return;
    }
    size_t count = atomic_load_explicit(&sGuestAddCallbackCount, memory_order_acquire);
    for (size_t i = 0; i < count; ++i) {
        LCDyldImageCallback cb = sGuestAddCallbacks[i];
        if (cb) {
            cb(mh, vmaddr_slide);
        }
    }
}

static void lcDyldRemoveImageDispatcher(const struct mach_header *mh, intptr_t vmaddr_slide) {
    atomic_store_explicit(&sVisibleImagesDirty, true, memory_order_release);
    if (!mh || lcIsDyldImageHidden(mh)) {
        return;
    }
    size_t count = atomic_load_explicit(&sGuestRemoveCallbackCount, memory_order_acquire);
    for (size_t i = 0; i < count; ++i) {
        LCDyldImageCallback cb = sGuestRemoveCallbacks[i];
        if (cb) {
            cb(mh, vmaddr_slide);
        }
    }
}

static void hook_dyld_register_func_for_add_image(LCDyldImageCallback func) {
    if (!func) {
        return;
    }
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        orig_dyld_register_func_for_add_image(func);
        return;
    }

    // Replay currently loaded visible images with appMainImageIndex first, matching _dyld_image_count/dladdr.
    const LCVisibleImageSnapshot *snap = rebuildVisibleImageTable(false);
    if (snap) {
        uint32_t count = snap->count;
        uint32_t mainIdx = LCGetAppMainImageIndex();
        for (uint32_t i = 0; i < count; ++i) {
            uint32_t rawIdx = snap->indices[i];
            if (i == 0 && rawIdx == mainIdx && mainIdx > lcImageIndex) {
                overwriteAppExecutableFileType();
            }
            const struct mach_header *mh = orig_dyld_get_image_header(rawIdx);
            if (!mh) continue;
            intptr_t slide = orig_dyld_get_image_vmaddr_slide(rawIdx);
            func(mh, slide);
        }
    }

    // Register for future dyld image loads in our bounded 32-entry callback registry.
    void *strippedFunc = lcStripPtr((void *)func);
    os_unfair_lock_lock(&sGuestAddCallbacksWriteLock);
    size_t count = atomic_load_explicit(&sGuestAddCallbackCount, memory_order_relaxed);
    bool exists = false;
    for (size_t i = 0; i < count; ++i) {
        if (lcStripPtr((void *)sGuestAddCallbacks[i]) == strippedFunc) {
            exists = true;
            break;
        }
    }
    if (!exists && count < LC_MAX_GUEST_DYLD_CALLBACKS) {
        sGuestAddCallbacks[count] = func;
        atomic_store_explicit(&sGuestAddCallbackCount, count + 1, memory_order_release);
    }
    os_unfair_lock_unlock(&sGuestAddCallbacksWriteLock);
}

static void hook_dyld_register_func_for_remove_image(LCDyldImageCallback func) {
    if (!func) {
        return;
    }
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        orig_dyld_register_func_for_remove_image(func);
        return;
    }

    void *strippedFunc = lcStripPtr((void *)func);
    os_unfair_lock_lock(&sGuestRemoveCallbacksWriteLock);
    size_t count = atomic_load_explicit(&sGuestRemoveCallbackCount, memory_order_relaxed);
    bool exists = false;
    for (size_t i = 0; i < count; ++i) {
        if (lcStripPtr((void *)sGuestRemoveCallbacks[i]) == strippedFunc) {
            exists = true;
            break;
        }
    }
    if (!exists && count < LC_MAX_GUEST_DYLD_CALLBACKS) {
        sGuestRemoveCallbacks[count] = func;
        atomic_store_explicit(&sGuestRemoveCallbackCount, count + 1, memory_order_release);
    }
    os_unfair_lock_unlock(&sGuestRemoveCallbacksWriteLock);
}

void* getDSCAddr(void) {
    task_dyld_info_data_t dyldInfo;
    
    uint32_t count = TASK_DYLD_INFO_COUNT;
    task_info(mach_task_self_, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    struct dyld_all_image_infos *infos = (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
    return (void*)infos->sharedCacheBaseAddress;
}

void* getCachedSymbol(NSString* symbolName, struct mach_header_64* header) {
    NSDictionary* symbolOffsetDict = [NSUserDefaults.lcSharedDefaults objectForKey:@"symbolOffsetCache"][symbolName];
    if(!symbolOffsetDict) {
        return NULL;
    }
    NSData* cachedSymbolUUID = symbolOffsetDict[@"uuid"];
    if(!cachedSymbolUUID) {
        return NULL;
    }
    const uint8_t* uuid = LCGetMachOUUID(header);
    if(!uuid || memcmp(uuid, [cachedSymbolUUID bytes], 16)) {
        return NULL;
    }
    
    return (void*)header + [symbolOffsetDict[@"offset"] unsignedLongLongValue];
}

void saveCachedSymbol(NSString* symbolName, struct mach_header_64* header, uint64_t offset) {
    if (!symbolName.length || !header || offset == 0) {
        return;
    }
    const uint8_t *uuid = LCGetMachOUUID(header);
    if (!uuid) {
        return;
    }
    NSMutableDictionary* allSymbolOffsetDict = [[NSUserDefaults.lcSharedDefaults objectForKey:@"symbolOffsetCache"] mutableCopy];
    if(!allSymbolOffsetDict) {
        allSymbolOffsetDict = [[NSMutableDictionary alloc] init];
    }
    
    allSymbolOffsetDict[symbolName] = @{
        @"uuid": [NSData dataWithBytes:uuid length:16],
        @"offset": @(offset),
    };
    [NSUserDefaults.lcSharedDefaults setObject:allSymbolOffsetDict forKey:@"symbolOffsetCache"];
}

bool hook_dyld_program_sdk_at_least(void* dyldApiInstancePtr, dyld_build_version_t version) {
    // spoof only iOS platform checks (2 = PLATFORM_IOS, 7 = PLATFORM_IOSSIMULATOR, 0xffffffff = versionSet)
    if (version.platform == 0xffffffff) {
        return version.version <= guestAppSdkVersionSet;
    }
#if TARGET_OS_SIMULATOR
    if (version.platform == 2 || version.platform == 7) {
        return version.version <= guestAppSdkVersion;
    }
#else
    if (version.platform == 2) {
        return version.version <= guestAppSdkVersion;
    }
#endif
    return orig_dyld_program_sdk_at_least ? orig_dyld_program_sdk_at_least(dyldApiInstancePtr, version) : false;
}

uint32_t hook_dyld_get_program_sdk_version(void* dyldApiInstancePtr) {
    return guestAppSdkVersion;
}


bool performHookDyldApi(const char* functionName, uint32_t adrpOffset, void** origFunction, void* hookFunction) {
    if (!functionName || !origFunction || !hookFunction) {
        return false;
    }
    uint32_t* baseAddr = (uint32_t *)lcStripPtr(dlsym(RTLD_DEFAULT, functionName));
    if (!baseAddr) {
        return false;
    }
    uint32_t* adrpInstPtr = baseAddr + adrpOffset;

    // find the following instruction pattern: 1 adrp + 2 ldr
    // adrp    x8, 0x1e6cf0000
    // ldr     x0, [x8, #0x30]  {dyld4::gAPIs}
    // ldr     x16, [x0]
    long adrpExtraOffset = -1;
    uint32_t* end = baseAddr + 200;
    for (uint32_t* cur = adrpInstPtr; cur < end; ++cur) {
        if ((*cur & 0x9f000000) != 0x90000000) {
            continue;
        }
        if ((*(cur + 1) & 0xFFC00000) != 0xF9400000) {
            continue;
        }
        if ((*(cur + 2) & 0xFFC00000) != 0xF9400000) {
            continue;
        }
        adrpExtraOffset = cur - adrpInstPtr;
        break;
    }
    if (adrpExtraOffset == -1) {
        return false;
    }
    
    adrpInstPtr += adrpExtraOffset;

    void* gdyldPtr = (void*)aarch64_emulate_adrp_ldr(*adrpInstPtr, *(adrpInstPtr + 1), (uint64_t)adrpInstPtr);
    if (!gdyldPtr || !*(void**)gdyldPtr) {
        return false;
    }
    void* gApisInstance = lcStripPtr(*(void**)gdyldPtr);
    if (!gApisInstance || !*(void**)gApisInstance) {
        return false;
    }
    void* vtablePtr = lcStripPtr(*(void**)gApisInstance);
    
    void* vtableFunctionPtr = 0;
    uint32_t* movInstPtr = adrpInstPtr + 6;

    if((*movInstPtr & 0x7F800000) == 0x52800000) {
        // arm64e, mov imm + add + ldr
        uint32_t imm16 = (*movInstPtr & 0x1FFFE0) >> 5;
        vtableFunctionPtr = (uint8_t *)vtablePtr + imm16;
    } else if ((*movInstPtr & 0xFFE00C00) == 0xF8400C00) {
        // arm64e, ldr immediate Pre-index 64bit
        uint32_t imm9 = (*movInstPtr & 0x1FF000) >> 12;
        vtableFunctionPtr = (uint8_t *)vtablePtr + imm9;
    } else {
        // arm64
        uint32_t* ldrInstPtr2 = adrpInstPtr + 3;
        if ((*ldrInstPtr2 & 0xBFC00000) != 0xB9400000) {
            return false;
        }
        uint32_t size2 = (*ldrInstPtr2 & 0xC0000000) >> 30;
        uint32_t imm12_2 = (*ldrInstPtr2 & 0x3FFC00) >> 10;
        vtableFunctionPtr = (uint8_t *)vtablePtr + (imm12_2 << size2);
    }

    uintptr_t pageMask = vm_page_size - 1;
    mach_vm_address_t pageStart = (mach_vm_address_t)((uintptr_t)vtableFunctionPtr & ~pageMask);
    mach_vm_size_t protectSize = (mach_vm_size_t)(((((uintptr_t)vtableFunctionPtr + sizeof(uintptr_t) + pageMask) & ~pageMask)) - pageStart);
    kern_return_t ret = builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ | PROT_WRITE);
    if (ret != KERN_SUCCESS) {
        ret = builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    }
    bool usedTpro = false;
    if (ret != KERN_SUCCESS) {
        if (!os_tpro_is_supported()) {
            return false;
        }
        os_thread_self_restrict_tpro_to_rw();
        usedTpro = true;
    }
    *origFunction = lcStripPtr(*(void**)vtableFunctionPtr);
    *(uint64_t*)vtableFunctionPtr = (uint64_t)hookFunction;
    if (!usedTpro) {
        builtin_vm_protect(mach_task_self(), pageStart, protectSize, false, PROT_READ);
    } else {
        os_thread_self_restrict_tpro_to_ro();
    }
    return true;
}

bool initGuestSDKVersionInfo(void) {
    void* dyldBase = getDyldBase();
    if (!dyldBase) {
        return false;
    }
    // it seems Apple is constantly changing findVersionSetEquivalent's signature so we directly search sVersionMap instead
    uint32_t* versionMapPtr = getCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase);
    // check if the cached pointer is valid in case dyld is swapped by Dopamine. #1454
    if(!versionMapPtr || versionMapPtr[0] != 0x07db0901) {
#if !TARGET_OS_SIMULATOR
        const char* dyldPath = "/usr/lib/dyld";
#else
        const char* dyldPath = "/usr/lib/dyld_sim";
#endif
        uint64_t offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld311sVersionMapE");
        if (!offset) {
            return false;
        }
        versionMapPtr = (uint32_t *)((uint8_t *)dyldBase + offset);
        saveCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase, offset);
    }
    
    if (!versionMapPtr || versionMapPtr[0] != 0x07db0901 || versionMapPtr[2] != 0x00050000) {
        return false;
    }
    // however sVersionMap's struct size is also unknown, but we can figure it out
    // we assume the size is 10K so we won't need to change this line until maybe iOS 40
    uint32_t* versionMapEnd = versionMapPtr + 2560;
    // get struct size. we assume size is smaller then 128. appearently Apple won't have so many platforms
    uint32_t size = 0;
    for(int i = 1; i < 128; ++i) {
        // find the next versionSet (for 6.0.0)
        if(versionMapPtr[i] == 0x07dc0901) {
            size = i;
            break;
        }
    }
    if (!size) {
        return false;
    }
    
    NSOperatingSystemVersion currentVersion = [[NSProcessInfo processInfo] operatingSystemVersion];
    uint32_t maxVersion = ((uint32_t)currentVersion.majorVersion << 16) | ((uint32_t)currentVersion.minorVersion << 8);
    
    uint32_t candidateVersion = 0;
    uint32_t candidateVersionEquivalent = 0;
    uint32_t newVersionSetVersion = 0;
    for(uint32_t* nowVersionMapItem = versionMapPtr; nowVersionMapItem < versionMapEnd; nowVersionMapItem += size) {
        newVersionSetVersion = nowVersionMapItem[2];
        if (newVersionSetVersion > guestAppSdkVersion) { break; }
        candidateVersion = newVersionSetVersion;
        candidateVersionEquivalent = nowVersionMapItem[0];
        if(newVersionSetVersion >= maxVersion) { break; }
    }
    
    if (newVersionSetVersion == 0xffffffff && candidateVersion == 0) {
        candidateVersionEquivalent = newVersionSetVersion;
    }

    guestAppSdkVersionSet = candidateVersionEquivalent;
    
    return true;
}

#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
void DyldHookLoadableIntoProcess(void) {
    uint32_t *patchAddr = (uint32_t *)litehook_find_symbol(getDyldBase(), "__ZNK6mach_o6Header19loadableIntoProcessENS_8PlatformE7CStringb");
    size_t patchSize = sizeof(uint32_t[2]);

    kern_return_t kret;
    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    assert(kret == KERN_SUCCESS);

    patchAddr[0] = 0xD2800020; // mov x0, #1
    patchAddr[1] = 0xD65F03C0; // ret

    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_EXEC);
    assert(kret == KERN_SUCCESS);
}
#endif

void DyldHooksInit(bool hideLiveContainer, bool hookDlopen, uint32_t spoofSDKVersion) {
    // iterate through loaded images and find LiveContainer it self
    int imageCount = _dyld_image_count();
    for(int i = 0; i < imageCount; ++i) {
        const struct mach_header* currentImageHeader = _dyld_get_image_header(i);
        if(currentImageHeader->filetype == MH_EXECUTE) {
            lcImageIndex = i;
            break;
        }
    }
    
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = strdup(NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation ?: "");
    } else {
        lcMainBundlePath = strdup(NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation ?: "");
    }
    NSString *guestExec = NSBundle.mainBundle.executablePath;
    if (guestExec.length > 0 && guestExec.fileSystemRepresentation) {
        lcGuestExecutablePath = strdup(guestExec.fileSystemRepresentation);
    }
    orig_dyld_get_image_header = _dyld_get_image_header;
    sHideLiveContainerEnabled = hideLiveContainer;
    LCStealthRegisterInternalRanges();

    // Snapshot any earlier litehook global rebinds (e.g. SecItem, NSSetUncaughtExceptionHandler)
    // into our lock-free append-only table so hot paths never touch realloc'd gRebinds.
    if (gRebinds && gRebindCount > 0) {
        uint32_t snapshotCount = gRebindCount;
        for (uint32_t i = 0; i < snapshotCount; ++i) {
            LCRegisterGlobalRebind(gRebinds[i].replacee, gRebinds[i].replacement);
        }
    }

    // hook dlsym to solve RTLD_MAIN_ONLY, hook other functions to hide LiveContainer itself
    LCRegisterGlobalRebind((void *)dlsym, (void *)hook_dlsym);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dlsym, hook_dlsym, nil);
    if (hideLiveContainer) {
        LCStealthHideInit();
        rebuildVisibleImageTable(true);

        LCRegisterGlobalRebind((void *)_dyld_image_count, (void *)hook_dyld_image_count);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_image_count, hook_dyld_image_count, nil);
        LCRegisterGlobalRebind((void *)_dyld_get_image_header, (void *)hook_dyld_get_image_header);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_header, hook_dyld_get_image_header, nil);
        LCRegisterGlobalRebind((void *)_dyld_get_image_vmaddr_slide, (void *)hook_dyld_get_image_vmaddr_slide);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_vmaddr_slide, hook_dyld_get_image_vmaddr_slide, nil);
        LCRegisterGlobalRebind((void *)_dyld_get_image_name, (void *)hook_dyld_get_image_name);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_name, hook_dyld_get_image_name, nil);
        LCRegisterGlobalRebind((void *)dladdr, (void *)hook_dladdr);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dladdr, hook_dladdr, nil);

        orig_dyld_image_header_containing_address = (const struct mach_header *(*)(const void *))orig_dlsym(RTLD_DEFAULT, "dyld_image_header_containing_address");
        if (orig_dyld_image_header_containing_address) {
            LCRegisterGlobalRebind((void *)orig_dyld_image_header_containing_address, (void *)hook_dyld_image_header_containing_address);
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_dyld_image_header_containing_address, (void *)hook_dyld_image_header_containing_address, nil);
        }

        orig_dyld_register_func_for_add_image(lcDyldAddImageDispatcher);
        orig_dyld_register_func_for_remove_image(lcDyldRemoveImageDispatcher);
        LCRegisterGlobalRebind((void *)_dyld_register_func_for_add_image, (void *)hook_dyld_register_func_for_add_image);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_register_func_for_add_image, hook_dyld_register_func_for_add_image, nil);
        LCRegisterGlobalRebind((void *)_dyld_register_func_for_remove_image, (void *)hook_dyld_register_func_for_remove_image);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_register_func_for_remove_image, hook_dyld_register_func_for_remove_image, nil);
    }
    
    if(spoofSDKVersion) {
        guestAppSdkVersion = spoofSDKVersion;
        if(!initGuestSDKVersionInfo() ||
           !performHookDyldApi("dyld_program_sdk_at_least", 1, (void**)&orig_dyld_program_sdk_at_least, hook_dyld_program_sdk_at_least) ||
           !performHookDyldApi("dyld_get_program_sdk_version", 0, (void**)&orig_dyld_get_program_sdk_version, hook_dyld_get_program_sdk_version)) {
            return;
        }
    }
    
    hookedDlopen = hookDlopen;
    if(hookDlopen) {
        LCRegisterGlobalRebind((void *)dlopen, (void *)jitless_hook_dlopen);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dlopen, jitless_hook_dlopen, nil);
    }
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    DyldHookLoadableIntoProcess();
#endif
}

void* getGuestAppHeader(void) {
    return (void*)orig_dyld_get_image_header(LCGetAppMainImageIndex());
}

#pragma mark - Fix black screen
#if !TARGET_OS_SIMULATOR
#define HOOK_LOCK_1ST_ARG void *ptr,
#else
#define HOOK_LOCK_1ST_ARG
#endif
static os_unfair_lock sDlopenNolockMutex = OS_UNFAIR_LOCK_INIT;
static _Atomic(void *) lockPtrToIgnore = NULL;
static _Atomic mach_port_t tidToIgnore = MACH_PORT_NULL;
void hook_libdyld_os_unfair_recursive_lock_lock_with_options(HOOK_LOCK_1ST_ARG void* lock, uint32_t options) {
    mach_port_t selfTid = pthread_mach_thread_np(pthread_self());
    mach_port_t ignoredTid = atomic_load_explicit(&tidToIgnore, memory_order_acquire);
    void *ignoredLock = atomic_load_explicit(&lockPtrToIgnore, memory_order_acquire);
    if (!ignoredLock && selfTid == ignoredTid) {
        void *expected = NULL;
        atomic_compare_exchange_strong_explicit(&lockPtrToIgnore, &expected, lock, memory_order_acq_rel, memory_order_acquire);
        ignoredLock = atomic_load_explicit(&lockPtrToIgnore, memory_order_acquire);
    }
    if (lock != ignoredLock || ignoredTid != selfTid) {
        os_unfair_recursive_lock_lock_with_options(lock, options);
    }
}
void hook_libdyld_os_unfair_recursive_lock_unlock(HOOK_LOCK_1ST_ARG void* lock) {
    mach_port_t selfTid = pthread_mach_thread_np(pthread_self());
    mach_port_t ignoredTid = atomic_load_explicit(&tidToIgnore, memory_order_acquire);
    void *ignoredLock = atomic_load_explicit(&lockPtrToIgnore, memory_order_acquire);
    if (lock != ignoredLock || ignoredTid != selfTid) {
        os_unfair_recursive_lock_unlock(lock);
    }
}

bool hook_libdyld_os_unfair_recursive_lock_trylock(HOOK_LOCK_1ST_ARG void* lock) {
    mach_port_t selfTid = pthread_mach_thread_np(pthread_self());
    mach_port_t ignoredTid = atomic_load_explicit(&tidToIgnore, memory_order_acquire);
    void *ignoredLock = atomic_load_explicit(&lockPtrToIgnore, memory_order_acquire);
    if (!ignoredLock && selfTid == ignoredTid) {
        void *expected = NULL;
        atomic_compare_exchange_strong_explicit(&lockPtrToIgnore, &expected, lock, memory_order_acq_rel, memory_order_acquire);
        ignoredLock = atomic_load_explicit(&lockPtrToIgnore, memory_order_acquire);
    }
    if (lock != ignoredLock || ignoredTid != selfTid) {
        return os_unfair_recursive_lock_trylock(lock);
    }
    return true;
}

static void* findDyldSymbolWithCache(NSString* symbolName, void** ptrStorage) {
    if (!ptrStorage || !symbolName.length) {
        return NULL;
    }
    if (*ptrStorage) {
        return *ptrStorage;
    }
    void *dyldBase = getDyldBase();
    if (!dyldBase) {
        return NULL;
    }
    *ptrStorage = getCachedSymbol(symbolName, dyldBase);
    if (!*ptrStorage) {
        uint64_t offset = LCFindSymbolOffset("/usr/lib/dyld", symbolName.UTF8String);
        if (offset) {
            *ptrStorage = (uint8_t *)dyldBase + offset;
            saveCachedSymbol(symbolName, dyldBase, offset);
        }
    }
    return *ptrStorage;
}

// return index of that function in vtable
int searchVtable(void** vtable, void *func) {
    if (!vtable || !func) {
        return -1;
    }
    void *target = lcStripPtr(func);
    for (int i = 0; i < 100; ++i) {
        if (lcStripPtr(vtable[i]) == target) {
            return i;
        }
    }
    return -1;
}

void *dlopen_nolock(const char *path, int mode) {
    os_unfair_lock_lock(&sDlopenNolockMutex);
    mach_port_t prevTidToIgnore = atomic_load_explicit(&tidToIgnore, memory_order_relaxed);
    atomic_store_explicit(&tidToIgnore, pthread_mach_thread_np(pthread_self()), memory_order_release);
    const char *libdyldPath = "/usr/lib/system/libdyld.dylib";
    struct mach_header_64 *libdyldHeader = LCGetLoadedImageHeader(0, libdyldPath);
    if (!libdyldHeader) {
        atomic_store_explicit(&tidToIgnore, prevTidToIgnore, memory_order_release);
        os_unfair_lock_unlock(&sDlopenNolockMutex);
        return hookedDlopen ? jitless_hook_dlopen(path, mode) : dlopen(path, mode);
    }
#if !TARGET_OS_SIMULATOR
    NSString *lockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_lock_with_options";
    NSString *unlockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_unlock_with_options";
    NSString *tryLockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_trylock";
    void **lockPtr = getCachedSymbol(lockPtrName, libdyldHeader);
    void **unlockPtr = getCachedSymbol(unlockPtrName, libdyldHeader);
    void **trylockPtr = getCachedSymbol(tryLockPtrName, libdyldHeader);
    bool shouldPatchTrylock = true;
    
    if(!unlockPtr || !lockPtr || (shouldPatchTrylock && !trylockPtr)) {
        void **vtableLibSystemHelpers = litehook_find_dsc_symbol(libdyldPath, "__ZTVN5dyld416LibSystemHelpersE");
        
        if(!lockPtr && vtableLibSystemHelpers) {
            void *lockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers42os_unfair_recursive_lock_lock_with_optionsEP26os_unfair_recursive_lock_s24os_unfair_lock_options_t");
            int lockOffset = searchVtable(vtableLibSystemHelpers, lockFunc);
            if (lockOffset != -1) {
                lockPtr = vtableLibSystemHelpers + lockOffset;
                saveCachedSymbol(lockPtrName, libdyldHeader, (uintptr_t)lockPtr - (uintptr_t)libdyldHeader);
            }
        }
        
        if(!unlockPtr && vtableLibSystemHelpers) {
            void *unlockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers31os_unfair_recursive_lock_unlockEP26os_unfair_recursive_lock_s");
            int unlockOffset = searchVtable(vtableLibSystemHelpers, unlockFunc);
            if (unlockOffset != -1) {
                unlockPtr = vtableLibSystemHelpers + unlockOffset;
                saveCachedSymbol(unlockPtrName, libdyldHeader, (uintptr_t)unlockPtr - (uintptr_t)libdyldHeader);
            }
        }
        
        if(shouldPatchTrylock && !trylockPtr && vtableLibSystemHelpers) {
            // after 26.5b2 dyld4::RuntimeLocks::couldDlopenLock is added and called when dlopen is called with RTLD_NO_LOAD,
            // which calls os_unfair_recursive_lock_trylock, so we should also hook that
            void *tryLockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers32os_unfair_recursive_lock_trylockEP26os_unfair_recursive_lock_s");
            int trylockOffset = searchVtable(vtableLibSystemHelpers, tryLockFunc);
            if(trylockOffset != -1) {
                trylockPtr = vtableLibSystemHelpers + trylockOffset;
                saveCachedSymbol(tryLockPtrName, libdyldHeader, (uintptr_t)trylockPtr - (uintptr_t)libdyldHeader);
            } else {
                NSLog(@"dyld has changed: trylockOffset not found in vtable");
                shouldPatchTrylock = false;
            }
        }
    }

    if (!lockPtr || !unlockPtr) {
        atomic_store_explicit(&tidToIgnore, prevTidToIgnore, memory_order_release);
        os_unfair_lock_unlock(&sDlopenNolockMutex);
        return hookedDlopen ? jitless_hook_dlopen(path, mode) : dlopen(path, mode);
    }
    if (!trylockPtr) {
        shouldPatchTrylock = false;
    }

    uintptr_t minPtr = (uintptr_t)lockPtr < (uintptr_t)unlockPtr ? (uintptr_t)lockPtr : (uintptr_t)unlockPtr;
    uintptr_t maxPtr = (uintptr_t)lockPtr > (uintptr_t)unlockPtr ? (uintptr_t)lockPtr : (uintptr_t)unlockPtr;
    if (shouldPatchTrylock) {
        if ((uintptr_t)trylockPtr < minPtr) minPtr = (uintptr_t)trylockPtr;
        if ((uintptr_t)trylockPtr > maxPtr) maxPtr = (uintptr_t)trylockPtr;
    }
    uintptr_t pageMask = vm_page_size - 1;
    mach_vm_address_t vtablePageStart = (mach_vm_address_t)(minPtr & ~pageMask);
    mach_vm_size_t vtableProtectSize = (mach_vm_size_t)((((maxPtr + sizeof(void *) + pageMask) & ~pageMask)) - vtablePageStart);

    kern_return_t ret = builtin_vm_protect(mach_task_self(), vtablePageStart, vtableProtectSize, false, PROT_READ | PROT_WRITE);
    if (ret != KERN_SUCCESS) {
        ret = builtin_vm_protect(mach_task_self(), vtablePageStart, vtableProtectSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    }
    bool usedTpro = false;
    if (ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
        usedTpro = true;
    }
    void *origLockPtr = *lockPtr, *origUnlockPtr = *unlockPtr, *origTryLockPtr = 0;
    *lockPtr = hook_libdyld_os_unfair_recursive_lock_lock_with_options;
    *unlockPtr = hook_libdyld_os_unfair_recursive_lock_unlock;
    if(shouldPatchTrylock) {
        origTryLockPtr = *trylockPtr;
        *trylockPtr = hook_libdyld_os_unfair_recursive_lock_trylock;
    }
    
    if (!usedTpro) {
        builtin_vm_protect(mach_task_self(), vtablePageStart, vtableProtectSize, false, PROT_READ);
    } else {
        os_thread_self_restrict_tpro_to_ro();
    }
    
    void *result;
    if(hookedDlopen) {
        result = jitless_hook_dlopen(path, mode);
    } else {
        result = dlopen(path, mode);
    }
    
    if (!usedTpro) {
        kern_return_t ret2 = builtin_vm_protect(mach_task_self(), vtablePageStart, vtableProtectSize, false, PROT_READ | PROT_WRITE);
        if (ret2 != KERN_SUCCESS) {
            builtin_vm_protect(mach_task_self(), vtablePageStart, vtableProtectSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
        }
    } else {
        os_thread_self_restrict_tpro_to_rw();
    }
    *lockPtr = origLockPtr;
    *unlockPtr = origUnlockPtr;
    if(shouldPatchTrylock) {
        *trylockPtr = origTryLockPtr;
    }
    
    if (!usedTpro) {
        builtin_vm_protect(mach_task_self(), vtablePageStart, vtableProtectSize, false, PROT_READ);
    } else {
        os_thread_self_restrict_tpro_to_ro();
    }
#else
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_lock_with_options, hook_libdyld_os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_unlock, hook_libdyld_os_unfair_recursive_lock_unlock, nil);
    void *result = dlopen(path, mode);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_lock_with_options, os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_unlock, os_unfair_recursive_lock_unlock, nil);
#endif
    atomic_store_explicit(&tidToIgnore, prevTidToIgnore, memory_order_release);
    os_unfair_lock_unlock(&sDlopenNolockMutex);
    return result;
}

#pragma mark - Workaround `file system sandbox blocked mmap()`
// when using multitask app in private container, we need to temporarily hook dyld's mmap
void *exception_handler(void *unused) {
    mach_msg_server(mach_exc_server, sizeof(union __RequestUnion__catch_mach_exc_subsystem), excPort, MACH_MSG_OPTION_NONE);
    abort();
}

void *jitless_hook_dlopen(const char *path, int mode) {
    searchDyldFunctions();
    ensureBreakpointExceptionHandler();
    
    // save old thread states
    exception_mask_t mask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t masksCnt = 1;
    exception_handler_t handler = excPort;
    exception_behavior_t behavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t flavor = ARM_THREAD_STATE64;
    arm_debug_state64_t origDebugState;
    mach_port_t thread = pthread_mach_thread_np(pthread_self());
    thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);
    assert(masksCnt == 1);
    
    // hook dyld's mmap
    arm_debug_state64_t hookDebugState = origDebugState;
    hookDebugState.__bvr[0] = (uint64_t)orig_dyld_mmap;
    hookDebugState.__bcr[0] = 0x1e5;
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);
    
    // fixup @loader_path since we cannot use musttail here
    void *result;
    void *callerAddr = __builtin_return_address(0);
    struct dl_info info;
    if (path && !strncmp(path, "@loader_path/", 13) && orig_dladdr(callerAddr, &info) && info.dli_fname) {
        char dirBuf[PATH_MAX];
        char resolvedPath[PATH_MAX];
        if (dirname_r(info.dli_fname, dirBuf) != NULL) {
            snprintf(resolvedPath, sizeof(resolvedPath), "%s/%s", dirBuf, path + 13);
            result = orig_dlopen(resolvedPath, mode);
        } else {
            result = orig_dlopen(path, mode);
        }
    } else {
        result = orig_dlopen(path, mode);
    }
    
    // restore old thread states
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, ARM_DEBUG_STATE64_COUNT);
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);
    
    return result;
}

static os_unfair_lock sJitlessMmapLock = OS_UNFAIR_LOCK_INIT;

static int lcAcquireJitlessMmapFlock(const char *lpHomeCStr) {
    if (!lpHomeCStr || lpHomeCStr[0] == '\0') return -1;
    char lockPath[PATH_MAX];
    int n = snprintf(lockPath, sizeof(lockPath), "%s/Documents/.jitless_mmap.lock", lpHomeCStr);
    if (n <= 0 || (size_t)n >= sizeof(lockPath)) return -1;
    int lockFd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (lockFd < 0) return -1;
    while (flock(lockFd, LOCK_EX) != 0) {
        if (errno != EINTR) {
            close(lockFd);
            return -1;
        }
    }
    return lockFd;
}

static void lcReleaseJitlessMmapFlock(int lockFd) {
    if (lockFd >= 0) {
        flock(lockFd, LOCK_UN);
        close(lockFd);
    }
}

void LCRecoverOrphanedJitlessMmapFiles(void) {
    NSString *lpHome = [LCSharedUtils cachedLpHomePath];
    if (lpHome.length == 0) return;
    const char *lpHomeCStr = lpHome.fileSystemRepresentation;
    if (!lpHomeCStr || lpHomeCStr[0] == '\0') return;

    char docsDirPath[PATH_MAX];
    int docsLen = snprintf(docsDirPath, sizeof(docsDirPath), "%s/Documents", lpHomeCStr);
    if (docsLen <= 0 || (size_t)docsLen >= sizeof(docsDirPath)) return;

    // Acquire inter-process flock first so we never race with an active jitless_hook_mmap rename window.
    int flockFd = lcAcquireJitlessMmapFlock(lpHomeCStr);
    os_unfair_lock_lock(&sJitlessMmapLock);

    DIR *dir = opendir(docsDirPath);
    if (dir) {
        static const char *kOriginSuffix = ".dylib.origin";
        const size_t suffixLen = strlen(kOriginSuffix);
        const size_t originExtLen = strlen(".origin");
        struct dirent *entry = NULL;
        while ((entry = readdir(dir)) != NULL) {
            const char *name = entry->d_name;
            size_t nameLen = strlen(name);
            if (nameLen <= 3 + suffixLen || strncmp(name, ".fd", 3) != 0) {
                continue;
            }
            if (strcmp(name + (nameLen - suffixLen), kOriginSuffix) != 0) {
                continue;
            }

            char originFilePath[PATH_MAX];
            int origFileLen = snprintf(originFilePath, sizeof(originFilePath), "%s/%s", docsDirPath, name);
            if (origFileLen <= 0 || (size_t)origFileLen >= sizeof(originFilePath)) {
                continue;
            }

            char dylibPath[PATH_MAX];
            size_t dylibNameLen = nameLen - originExtLen;
            int dylibLen = snprintf(dylibPath, sizeof(dylibPath), "%s/%.*s", docsDirPath, (int)dylibNameLen, name);
            if (dylibLen <= 0 || (size_t)dylibLen >= sizeof(dylibPath)) {
                continue;
            }

            char origDestPath[PATH_MAX];
            int originFd = open(originFilePath, O_RDONLY | O_CLOEXEC);
            if (originFd < 0) {
                continue;
            }
            ssize_t nRead = read(originFd, origDestPath, sizeof(origDestPath) - 1);
            close(originFd);
            if (nRead <= 0) {
                unlink(originFilePath);
                continue;
            }
            origDestPath[nRead] = '\0';
            while (nRead > 0 && (origDestPath[nRead - 1] == '\n' || origDestPath[nRead - 1] == '\r')) {
                origDestPath[--nRead] = '\0';
            }
            if (origDestPath[0] != '/') {
                unlink(originFilePath);
                continue;
            }

            struct stat dylibSt;
            if (lstat(dylibPath, &dylibSt) != 0) {
                if (errno == ENOENT) {
                    unlink(originFilePath);
                }
                continue;
            }

            struct stat destSt;
            if (lstat(origDestPath, &destSt) == 0) {
                // Destination already exists (e.g. app was reinstalled); do not clobber it.
                NSLog(@"[DyldLVBypass] Destination %s already exists; removing stale orphan %s", origDestPath, dylibPath);
                unlink(dylibPath);
                unlink(originFilePath);
                continue;
            }

            if (rename(dylibPath, origDestPath) == 0) {
                NSLog(@"[DyldLVBypass] Recovered orphaned mmap dylib %s -> %s", dylibPath, origDestPath);
                unlink(originFilePath);
            } else {
                int err = errno;
                NSLog(@"[DyldLVBypass] Failed to recover orphaned dylib %s -> %s: %s", dylibPath, origDestPath, strerror(err));
                if (err == ENOENT) {
                    // Original parent directory no longer exists; clean up orphaned record.
                    unlink(dylibPath);
                    unlink(originFilePath);
                }
            }
        }
        closedir(dir);
    }

    os_unfair_lock_unlock(&sJitlessMmapLock);
    lcReleaseJitlessMmapFlock(flockFd);
}

void* jitless_hook_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset) {
    void *map = __mmap(addr, len, prot, flags, fd, offset);
    // only handle mapping __TEXT segment from fd outside of permitted path
    if (map != MAP_FAILED || !(prot & PROT_EXEC) || fd < 0) return map;
    
    // to get around `file system sandbox blocked mmap()` we temporarily move it to permitted path
    char filePath[PATH_MAX];
    if (fcntl(fd, F_GETPATH, filePath) != 0) return map;
    NSString *lpHome = [LCSharedUtils cachedLpHomePath];
    if (lpHome.length == 0) return map;
    const char *lpHomeCStr = lpHome.fileSystemRepresentation;
    if (!lpHomeCStr || lpHomeCStr[0] == '\0') return map;

    char newTmpPath[PATH_MAX];
    int tmpLen = snprintf(newTmpPath, sizeof(newTmpPath), "%s/Documents/.fd%d.%d.dylib", lpHomeCStr, getpid(), fd);
    if (tmpLen <= 0 || (size_t)tmpLen >= sizeof(newTmpPath)) return map;

    char originPath[PATH_MAX];
    int originLen = snprintf(originPath, sizeof(originPath), "%s.origin", newTmpPath);

    int flockFd = lcAcquireJitlessMmapFlock(lpHomeCStr);
    os_unfair_lock_lock(&sJitlessMmapLock);

    BOOL wroteOrigin = NO;
    if (originLen > 0 && (size_t)originLen < sizeof(originPath)) {
        int originFd = open(originPath, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC, 0600);
        if (originFd >= 0) {
            size_t filePathLen = strlen(filePath);
            ssize_t written = write(originFd, filePath, filePathLen);
            close(originFd);
            if (written == (ssize_t)filePathLen) {
                wroteOrigin = YES;
            } else {
                unlink(originPath);
            }
        }
    }

    if (rename(filePath, newTmpPath) == 0) {
        int savedErrno = 0;
        map = __mmap(addr, len, prot, flags, fd, offset);
        if (map == MAP_FAILED) {
            savedErrno = errno;
        }
        if (rename(newTmpPath, filePath) != 0) {
            NSLog(@"[DyldLVBypass] Failed to restore %s from %s: %s", filePath, newTmpPath, strerror(errno));
        } else if (wroteOrigin) {
            unlink(originPath);
        }
        if (map == MAP_FAILED && savedErrno != 0) {
            errno = savedErrno;
        }
    } else if (wroteOrigin) {
        unlink(originPath);
    }

    os_unfair_lock_unlock(&sJitlessMmapLock);
    lcReleaseJitlessMmapFlock(flockFd);
    
    return map;
}

static void *machOChainedFixupsValidLinkedit;
static void *machOHeaderValidLinkeditStructure;
static void *machoErrorCtor;

void bypass_linkedit_checks(void (^block)(void)) {
    void *validLinkedit = findDyldSymbolWithCache(@"__ZNK6mach_o13ChainedFixups13validLinkeditEybNSt3__14spanIKNS_13MappedSegmentELm18446744073709551615EEEb", &machOChainedFixupsValidLinkedit);
    void *validLinkeditStructure = findDyldSymbolWithCache(@"__ZNK6mach_o6Header22validStructureLinkeditERKNS_6PolicyEy", &machOHeaderValidLinkeditStructure);
    arm_debug_state64_t origValidLinkeditDebugState = {0};
    exception_mask_t validLinkeditMask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t validLinkeditMasksCnt = 1;
    exception_handler_t validLinkeditHandler = excPort;
    exception_behavior_t validLinkeditBehavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t validLinkeditFlavor = ARM_THREAD_STATE64;
    mach_port_t thread = pthread_mach_thread_np(pthread_self());
    BOOL installedBreakpoints = (validLinkedit != NULL || validLinkeditStructure != NULL);
    if (installedBreakpoints) {
        ensureBreakpointExceptionHandler();
        validLinkeditHandler = excPort;
        thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
        assert(validLinkeditMasksCnt == 1);

        arm_debug_state64_t hookDebugState = origValidLinkeditDebugState;
        if (validLinkedit) {
            hookDebugState.__bvr[1] = (uint64_t)validLinkedit;
            hookDebugState.__bcr[1] = 0x1e5;
        }
        if (validLinkeditStructure) {
            hookDebugState.__bvr[2] = (uint64_t)validLinkeditStructure;
            hookDebugState.__bcr[2] = 0x1e5;
        }
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);
    }

    block();
    
    if (installedBreakpoints) {
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, ARM_DEBUG_STATE64_COUNT);
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
    }
}

void bypass_os_variant_has_internal_content(void (^block)(void)) {
#if !TARGET_OS_SIMULATOR
    const char *libsystem_darwinPath = "/usr/lib/system/libsystem_darwin.dylib";
    struct mach_header_64 *libsystem_darwinHeader = LCGetLoadedImageHeader(0, libsystem_darwinPath);
    uint32_t *internalRelTypePtr = NULL;
    uint32_t orig = 0;
    if (libsystem_darwinHeader) {
        NSString *internalRelTypeName = @"_internal_release_type";
        internalRelTypePtr = getCachedSymbol(internalRelTypeName, libsystem_darwinHeader);
        if (!internalRelTypePtr) {
            internalRelTypePtr = litehook_find_dsc_symbol(libsystem_darwinPath, internalRelTypeName.UTF8String);
            if (internalRelTypePtr) {
                uint64_t offset = (uint64_t)((uintptr_t)internalRelTypePtr - (uintptr_t)libsystem_darwinHeader);
                saveCachedSymbol(internalRelTypeName, libsystem_darwinHeader, offset);
            }
        }
        if (internalRelTypePtr) {
            orig = *internalRelTypePtr;
            *internalRelTypePtr = 3;
        }
    }
#endif
    
    block();
#if !TARGET_OS_SIMULATOR
    if (internalRelTypePtr) {
        *internalRelTypePtr = orig;
    }
#endif
}

kern_return_t catch_mach_exception_raise_state( mach_port_t exception_port, exception_type_t exception, const mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, const thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    arm_thread_state64_t *old = (arm_thread_state64_t *)old_state;
    arm_thread_state64_t *new = (arm_thread_state64_t *)new_state;
    uint64_t pc = arm_thread_state64_get_pc(*old);
    // TODO: merge with dyld bypass?
    if(pc == (uint64_t)orig_dyld_mmap) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        arm_thread_state64_set_pc_fptr(*new, jitless_hook_mmap);
        return KERN_SUCCESS;
    } else if ((machOChainedFixupsValidLinkedit && pc == (uint64_t)machOChainedFixupsValidLinkedit) ||
               (machOHeaderValidLinkeditStructure && pc == (uint64_t)machOHeaderValidLinkeditStructure)) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        static char emptyValidLinkeditBuffer[100] = "Create an issue on LiveContainer GitHub if you see this.";
        void (*ctor)(void* self, char* msg) = (void (*)(void*, char*))findDyldSymbolWithCache(@"__ZN6mach_o5ErrorC1EPKcz", &machoErrorCtor);
        if (ctor) {
            ctor((void *)old->__x[8], emptyValidLinkeditBuffer);
        }
        // not sure if this offset will change again
        *(uint8_t *)(((void *)old->__x[8]) + 0xa0) = 0;
        arm_thread_state64_set_pc_presigned_fptr(*new, arm_thread_state64_get_lr_fptr(*old) ?: (void *)arm_thread_state64_get_lr(*old));
        return KERN_SUCCESS;
    }
    NSLog(@"[DyldLVBypass] Unknown breakpoint at pc: %p", (void*)pc);
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt) {
    abort();
}

kern_return_t catch_mach_exception_raise_state_identity(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    abort();
}
