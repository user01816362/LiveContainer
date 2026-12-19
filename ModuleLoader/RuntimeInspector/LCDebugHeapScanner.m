//
//  LCDebugHeapScanner.m
//  ModuleLoader
//
//  Clean-room AGPL-3.0 100% JIT-less Darwin malloc-zone heap scanner.
//  CRITICAL INVARIANT: Never allocates ObjC/Swift objects or calls malloc/free
//  while holding any zone's force_lock.
//

@import Foundation;

#import "LCDebugHeapScanner.h"
#import "LCDebugObjectRegistry.h"

#include <mach/mach.h>
#include <malloc/malloc.h>
#include <objc/runtime.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern const uintptr_t objc_debug_isa_class_mask __attribute__((weak_import));

static uintptr_t LCHeapIsaClassMask(void) {
    if (&objc_debug_isa_class_mask != NULL && objc_debug_isa_class_mask != 0) {
        return objc_debug_isa_class_mask;
    }
    return (uintptr_t)0x0000000ffffffff8ULL;
}

static BOOL LCHeapIsDenylistedClassName(const char * _Nullable name) {
    if (!name || name[0] == '\0') return YES;
    if (strncmp(name, "_NSZombie_", 10) == 0 ||
        strncmp(name, "_CNZombie_", 10) == 0 ||
        strncmp(name, "__NSCFCalendar", 14) == 0 ||
        strcmp(name, "NSAutoreleasePool") == 0 ||
        strncmp(name, "OS_object", 9) == 0 ||
        strncmp(name, "OS_dispatch_", 12) == 0 ||
        strncmp(name, "OS_xpc_", 7) == 0 ||
        strncmp(name, "OS_os_", 6) == 0 ||
        strncmp(name, "__ARCLite__", 11) == 0 ||
        strncmp(name, "__NSGenericDeallocHandler", 25) == 0 ||
        strncmp(name, "NSPlaceholder", 13) == 0 ||
        strncmp(name, "__NSPlaceholder", 15) == 0 ||
        strncmp(name, "__NSMessageBuilder", 18) == 0 ||
        strncmp(name, "JSExport", 8) == 0 ||
        strncmp(name, "VMUArchitecture", 15) == 0 ||
        strncmp(name, "LCDebug", 7) == 0) {
        return YES;
    }
    return NO;
}

static BOOL LCHeapIsDenylistedClass(Class _Nullable cls) {
    if (!cls || class_isMetaClass(cls)) return YES;
    Class cursor = cls;
    int depth = 0;
    while (cursor && depth < 64) {
        if (LCHeapIsDenylistedClassName(class_getName(cursor))) {
            return YES;
        }
        cursor = class_getSuperclass(cursor);
        depth++;
    }
    return NO;
}

static BOOL LCHeapIsAppClass(Class _Nullable cls) {
    if (!cls) return NO;
    const char *img = class_getImageName(cls);
    if (!img || img[0] == '\0') return NO;
    if (strncmp(img, "/System/", 8) == 0 || strncmp(img, "/usr/lib/", 9) == 0) {
        return NO;
    }
    return YES;
}

static BOOL LCHeapClassMatchesTarget(Class cls, Class targetCls, BOOL includeSubclasses) {
    if (cls == targetCls) return YES;
    if (!includeSubclasses) return NO;
    Class cursor = class_getSuperclass(cls);
    int depth = 0;
    while (cursor && depth < 64) {
        if (cursor == targetCls) return YES;
        cursor = class_getSuperclass(cursor);
        depth++;
    }
    return NO;
}

// MARK: - Pre-Allocated Pure-C Class Hash Table (Zero Allocations Under Zone Lock)

typedef struct {
    uintptr_t clsPtr;
    size_t instanceSize;
    uint32_t instanceCount;
    uint64_t totalBytes;
    uint8_t isAppClass;
    uint8_t isTargetClass;
    uint8_t occupied;
} LCHeapClassSlot;

typedef struct {
    LCHeapClassSlot *slots;
    size_t capacity; // power of two
    size_t mask;
    uintptr_t isaMask;
} LCHeapClassTable;

static inline size_t LCHeapHashPtr(uintptr_t ptr) {
    // SplitMix64-inspired pointer hash
    uint64_t x = (uint64_t)ptr;
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    x ^= x >> 31;
    return (size_t)x;
}

static BOOL LCHeapBuildClassTable(LCHeapClassTable *outTable,
                                  Class _Nullable targetCls,
                                  BOOL includeSubclasses) {
    memset(outTable, 0, sizeof(*outTable));
    outTable->isaMask = LCHeapIsaClassMask();

    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes || classCount == 0) {
        if (classes) free(classes);
        return NO;
    }

    size_t cap = 1024;
    size_t needed = (size_t)classCount * 2 + 64;
    while (cap < needed) {
        cap <<= 1;
    }

    LCHeapClassSlot *slots = (LCHeapClassSlot *)calloc(cap, sizeof(LCHeapClassSlot));
    if (!slots) {
        free(classes);
        return NO;
    }

    size_t mask = cap - 1;
    for (unsigned int i = 0; i < classCount; i++) {
        Class cls = classes[i];
        if (!cls || LCHeapIsDenylistedClass(cls)) continue;
        uintptr_t key = (uintptr_t)(__bridge void *)cls;
        if (key == 0) continue;

        size_t idx = LCHeapHashPtr(key) & mask;
        while (slots[idx].occupied && slots[idx].clsPtr != key) {
            idx = (idx + 1) & mask;
        }
        if (!slots[idx].occupied) {
            slots[idx].clsPtr = key;
            slots[idx].instanceSize = class_getInstanceSize(cls);
            slots[idx].instanceCount = 0;
            slots[idx].totalBytes = 0;
            slots[idx].isAppClass = LCHeapIsAppClass(cls) ? 1 : 0;
            slots[idx].isTargetClass = (targetCls && LCHeapClassMatchesTarget(cls, targetCls, includeSubclasses)) ? 1 : 0;
            slots[idx].occupied = 1;
        }
    }

    free(classes);
    outTable->slots = slots;
    outTable->capacity = cap;
    outTable->mask = mask;
    return YES;
}

static void LCHeapDestroyClassTable(LCHeapClassTable *table) {
    if (table && table->slots) {
        free(table->slots);
        table->slots = NULL;
    }
}

static inline LCHeapClassSlot *LCHeapLookupClassSlot(const LCHeapClassTable *table, uintptr_t rawIsa) {
    uintptr_t clsPtr = rawIsa & table->isaMask;
    if (clsPtr == 0) return NULL;
    size_t idx = LCHeapHashPtr(clsPtr) & table->mask;
    while (table->slots[idx].occupied) {
        if (table->slots[idx].clsPtr == clsPtr) {
            return &table->slots[idx];
        }
        idx = (idx + 1) & table->mask;
    }
    return NULL;
}

// MARK: - Zone Enumerator Plumbing (Pure C, Zero Allocations Under Lock)

static kern_return_t LCHeapInProcessMemoryReader(task_t task,
                                                 vm_address_t remote_address,
                                                 vm_size_t size,
                                                 void **local_memory) {
    (void)task;
    (void)size;
    *local_memory = (void *)remote_address;
    return KERN_SUCCESS;
}

static void LCHeapEnumerateAllZones(void *context, vm_range_recorder_t recorder) {
    vm_address_t *zones = NULL;
    unsigned int zoneCount = 0;
    kern_return_t kr = malloc_get_all_zones(mach_task_self(), NULL, &zones, &zoneCount);
    if (kr != KERN_SUCCESS || !zones || zoneCount == 0) {
        return;
    }

    for (unsigned int i = 0; i < zoneCount; i++) {
        malloc_zone_t *zone = (malloc_zone_t *)zones[i];
        if (!zone || !zone->introspect || !zone->introspect->enumerator) {
            continue;
        }

        // Lock zone -> pure C enumeration into pre-allocated buffer -> unlock immediately.
        if (zone->introspect->force_lock) {
            zone->introspect->force_lock(zone);
        }
        zone->introspect->enumerator(mach_task_self(),
                                     context,
                                     MALLOC_PTR_IN_USE_RANGE_TYPE,
                                     (vm_address_t)zone,
                                     LCHeapInProcessMemoryReader,
                                     recorder);
        if (zone->introspect->force_unlock) {
            zone->introspect->force_unlock(zone);
        }
    }
}

// MARK: - Recorder Callbacks

typedef struct {
    const LCHeapClassTable *table;
    uintptr_t *matches;
    size_t capacity;
    size_t count;
    size_t totalMatched;
} LCHeapFindInstancesCtx;

static void LCHeapFindInstancesRecorder(task_t task,
                                        void *context,
                                        unsigned type_mask,
                                        vm_range_t *ranges,
                                        unsigned rangeCount) {
    (void)task;
    (void)type_mask;
    LCHeapFindInstancesCtx *ctx = (LCHeapFindInstancesCtx *)context;
    const LCHeapClassTable *table = ctx->table;

    for (unsigned i = 0; i < rangeCount; i++) {
        vm_address_t addr = ranges[i].address;
        vm_size_t size = ranges[i].size;
        if (addr == 0 || (addr & 0x7ULL) != 0 || size < sizeof(uintptr_t)) {
            continue;
        }
        uintptr_t rawIsa = *(const uintptr_t *)addr;
        if (rawIsa == 0) continue;

        LCHeapClassSlot *slot = LCHeapLookupClassSlot(table, rawIsa);
        if (!slot || !slot->isTargetClass) continue;
        if (size < slot->instanceSize) continue;

        ctx->totalMatched++;
        if (ctx->count < ctx->capacity) {
            ctx->matches[ctx->count++] = (uintptr_t)addr;
        }
    }
}

typedef struct {
    LCHeapClassTable *table;
    uint8_t appOnly;
    uint64_t totalObjects;
    uint64_t totalBytes;
} LCHeapSnapshotCtx;

static void LCHeapSnapshotRecorder(task_t task,
                                   void *context,
                                   unsigned type_mask,
                                   vm_range_t *ranges,
                                   unsigned rangeCount) {
    (void)task;
    (void)type_mask;
    LCHeapSnapshotCtx *ctx = (LCHeapSnapshotCtx *)context;
    LCHeapClassTable *table = ctx->table;

    for (unsigned i = 0; i < rangeCount; i++) {
        vm_address_t addr = ranges[i].address;
        vm_size_t size = ranges[i].size;
        if (addr == 0 || (addr & 0x7ULL) != 0 || size < sizeof(uintptr_t)) {
            continue;
        }
        uintptr_t rawIsa = *(const uintptr_t *)addr;
        if (rawIsa == 0) continue;

        LCHeapClassSlot *slot = LCHeapLookupClassSlot(table, rawIsa);
        if (!slot) continue;
        if (size < slot->instanceSize) continue;
        if (ctx->appOnly && !slot->isAppClass) continue;

        slot->instanceCount++;
        slot->totalBytes += (uint64_t)size;
        ctx->totalObjects++;
        ctx->totalBytes += (uint64_t)size;
    }
}

typedef struct {
    uintptr_t holderAddr;
    size_t byteOffset;
} LCHeapRefHit;

typedef struct {
    const LCHeapClassTable *table;
    uintptr_t targetAddr;
    LCHeapRefHit *hits;
    size_t capacity;
    size_t count;
    size_t totalMatched;
} LCHeapFindRefsCtx;

static void LCHeapFindRefsRecorder(task_t task,
                                   void *context,
                                   unsigned type_mask,
                                   vm_range_t *ranges,
                                   unsigned rangeCount) {
    (void)task;
    (void)type_mask;
    LCHeapFindRefsCtx *ctx = (LCHeapFindRefsCtx *)context;
    const LCHeapClassTable *table = ctx->table;
    uintptr_t target = ctx->targetAddr;

    for (unsigned i = 0; i < rangeCount; i++) {
        vm_address_t addr = ranges[i].address;
        vm_size_t size = ranges[i].size;
        if (addr == 0 || (addr & 0x7ULL) != 0 || size < sizeof(uintptr_t) * 2) {
            continue;
        }
        if ((uintptr_t)addr == target) {
            continue;
        }
        uintptr_t rawIsa = *(const uintptr_t *)addr;
        if (rawIsa == 0) continue;

        LCHeapClassSlot *slot = LCHeapLookupClassSlot(table, rawIsa);
        if (!slot || size < slot->instanceSize) {
            continue;
        }

        // Scan pointer-aligned words inside the object body (bounded to 4096 bytes per object).
        size_t scanBytes = (size > 4096) ? 4096 : (size_t)size;
        size_t wordCount = scanBytes / sizeof(uintptr_t);
        const uintptr_t *words = (const uintptr_t *)addr;
        for (size_t w = 1; w < wordCount; w++) {
            if (words[w] == target) {
                ctx->totalMatched++;
                if (ctx->count < ctx->capacity) {
                    ctx->hits[ctx->count].holderAddr = (uintptr_t)addr;
                    ctx->hits[ctx->count].byteOffset = w * sizeof(uintptr_t);
                    ctx->count++;
                }
                break;
            }
        }
    }
}

// MARK: - Post-Unlock Formatting Helpers

static NSString *LCHeapSafeBriefSummary(id obj) {
    Class cls = object_getClass(obj);
    NSString *clsName = cls ? @(class_getName(cls)) : @"Object";
    @try {
        if ([obj isKindOfClass:NSString.class]) {
            NSString *s = (NSString *)obj;
            return s.length > 80 ? [[s substringToIndex:80] stringByAppendingString:@"…"] : s;
        }
        if ([obj isKindOfClass:NSNumber.class]) {
            return [(NSNumber *)obj stringValue] ?: @"0";
        }
        if ([obj isKindOfClass:NSURL.class]) {
            NSString *u = ((NSURL *)obj).absoluteString ?: @"";
            return u.length > 100 ? [[u substringToIndex:100] stringByAppendingString:@"…"] : u;
        }
        if ([obj isKindOfClass:NSArray.class]) {
            return [NSString stringWithFormat:@"<%@ count=%lu>", clsName, (unsigned long)((NSArray *)obj).count];
        }
        if ([obj isKindOfClass:NSDictionary.class]) {
            return [NSString stringWithFormat:@"<%@ count=%lu>", clsName, (unsigned long)((NSDictionary *)obj).count];
        }
        if ([obj isKindOfClass:NSData.class]) {
            return [NSString stringWithFormat:@"<NSData %lu bytes>", (unsigned long)((NSData *)obj).length];
        }
    } @catch (__unused NSException *ex) {
        // Fallback below.
    }
    return [NSString stringWithFormat:@"<%@: 0x%llx>", clsName, (unsigned long long)(uintptr_t)(__bridge void *)obj];
}

static NSString *LCHeapIvarNameAtOffset(Class cls, size_t byteOffset) {
    Class cursor = cls;
    int depth = 0;
    while (cursor && depth < 32) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cursor, &count);
        if (ivars) {
            NSString *found = nil;
            for (unsigned int i = 0; i < count; i++) {
                if (ivar_getOffset(ivars[i]) == (ptrdiff_t)byteOffset) {
                    const char *name = ivar_getName(ivars[i]);
                    if (name) {
                        found = @(name);
                        break;
                    }
                }
            }
            free(ivars);
            if (found) return found;
        }
        cursor = class_getSuperclass(cursor);
        depth++;
    }
    return @"";
}

// MARK: - LCDebugHeapScanner

@implementation LCDebugHeapScanner

+ (NSDictionary *)findInstancesOfClassNamed:(NSString *)className
                          includeSubclasses:(BOOL)includeSubclasses
                                      limit:(NSUInteger)limit {
    NSString *trimmed = [className stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        return @{ @"ok": @NO, @"error": @"Class name is required." };
    }
    Class targetCls = objc_lookUpClass(trimmed.UTF8String);
    if (!targetCls || LCHeapIsDenylistedClass(targetCls)) {
        return @{
            @"ok": @NO,
            @"error": [NSString stringWithFormat:@"Class '%@' was not found or is unsafe to scan.", trimmed]
        };
    }

    NSUInteger cappedLimit = (limit == 0) ? 100 : MIN(limit, (NSUInteger)500);
    size_t rawCapacity = MIN((size_t)cappedLimit * 4, (size_t)4096);

    LCHeapClassTable table;
    if (!LCHeapBuildClassTable(&table, targetCls, includeSubclasses)) {
        return @{ @"ok": @NO, @"error": @"Failed to build runtime class lookup table." };
    }

    uintptr_t *rawMatches = (uintptr_t *)malloc(rawCapacity * sizeof(uintptr_t));
    if (!rawMatches) {
        LCHeapDestroyClassTable(&table);
        return @{ @"ok": @NO, @"error": @"Failed to allocate scan buffer." };
    }

    LCHeapFindInstancesCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.table = &table;
    ctx.matches = rawMatches;
    ctx.capacity = rawCapacity;

    // Zone-locked pure C scan — zero ObjC allocations inside.
    LCHeapEnumerateAllZones(&ctx, LCHeapFindInstancesRecorder);

    // All zone locks released! Safe to validate and wrap into ObjC objects now.
    LCDebugObjectRegistry *registry = [LCDebugObjectRegistry shared];
    NSMutableArray<NSDictionary<NSString *, id> *> *instances = [NSMutableArray arrayWithCapacity:MIN(ctx.count, (size_t)cappedLimit)];
    for (size_t i = 0; i < ctx.count && instances.count < cappedLimit; i++) {
        uintptr_t addr = rawMatches[i];
        if (!LCDebugIsValidObjCObject((const void *)addr)) {
            continue;
        }
        id obj = (__bridge id)(void *)addr;
        Class liveCls = object_getClass(obj);
        if (!liveCls || !LCHeapClassMatchesTarget(liveCls, targetCls, includeSubclasses)) {
            continue;
        }
        NSString *handle = [registry registerObject:obj];
        [instances addObject:@{
            @"handle": handle,
            @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)addr],
            @"className": @(class_getName(liveCls)),
            @"size": @(malloc_size((const void *)addr)),
            @"summary": LCHeapSafeBriefSummary(obj)
        }];
    }

    size_t totalMatched = ctx.totalMatched;
    free(rawMatches);
    LCHeapDestroyClassTable(&table);

    return @{
        @"ok": @YES,
        @"className": trimmed,
        @"includeSubclasses": @(includeSubclasses),
        @"totalMatched": @(totalMatched),
        @"count": @(instances.count),
        @"truncated": @(totalMatched > instances.count),
        @"instances": instances
    };
}

+ (NSDictionary *)captureHeapSnapshotAppOnly:(BOOL)appOnly limit:(NSUInteger)limit {
    NSUInteger cappedLimit = (limit == 0) ? 100 : MIN(limit, (NSUInteger)500);

    LCHeapClassTable table;
    if (!LCHeapBuildClassTable(&table, Nil, NO)) {
        return @{ @"ok": @NO, @"error": @"Failed to build runtime class lookup table." };
    }

    LCHeapSnapshotCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.table = &table;
    ctx.appOnly = appOnly ? 1 : 0;

    // Zone-locked pure C aggregation — zero ObjC allocations inside.
    LCHeapEnumerateAllZones(&ctx, LCHeapSnapshotRecorder);

    // All zone locks released! Safe to materialize sorted summary array.
    NSMutableArray<NSDictionary<NSString *, id> *> *entries = [NSMutableArray array];
    for (size_t i = 0; i < table.capacity; i++) {
        const LCHeapClassSlot *slot = &table.slots[i];
        if (!slot->occupied || slot->instanceCount == 0) continue;
        Class cls = (__bridge Class)(void *)slot->clsPtr;
        const char *cname = class_getName(cls);
        const char *img = class_getImageName(cls);
        [entries addObject:@{
            @"className": cname ? @(cname) : @"unknown",
            @"instanceCount": @(slot->instanceCount),
            @"totalBytes": @(slot->totalBytes),
            @"instanceSize": @(slot->instanceSize),
            @"image": img ? @(img).lastPathComponent : @"",
            @"isAppClass": @(slot->isAppClass != 0)
        }];
    }

    uint64_t totalObjects = ctx.totalObjects;
    uint64_t totalBytes = ctx.totalBytes;
    LCHeapDestroyClassTable(&table);

    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        uint64_t ba = [a[@"totalBytes"] unsignedLongLongValue];
        uint64_t bb = [b[@"totalBytes"] unsignedLongLongValue];
        if (ba != bb) return (ba > bb) ? NSOrderedAscending : NSOrderedDescending;
        uint32_t ca = [a[@"instanceCount"] unsignedIntValue];
        uint32_t cb = [b[@"instanceCount"] unsignedIntValue];
        if (ca != cb) return (ca > cb) ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"className"] compare:b[@"className"]];
    }];

    NSUInteger activeClasses = entries.count;
    NSArray<NSDictionary<NSString *, id> *> *topClasses = (entries.count > cappedLimit)
        ? [entries subarrayWithRange:NSMakeRange(0, cappedLimit)]
        : entries;

    return @{
        @"ok": @YES,
        @"appOnly": @(appOnly),
        @"totalObjects": @(totalObjects),
        @"totalBytes": @(totalBytes),
        @"classCount": @(activeClasses),
        @"count": @(topClasses.count),
        @"truncated": @(activeClasses > topClasses.count),
        @"classes": topClasses
    };
}

+ (NSDictionary *)findReferencesToHandleOrAddress:(NSString *)handleOrAddr limit:(NSUInteger)limit {
    LCDebugObjectRegistry *registry = [LCDebugObjectRegistry shared];
    id targetObj = [registry resolveHandleOrAddress:handleOrAddr];
    if (!targetObj) {
        return @{
            @"ok": @NO,
            @"error": @"Target handle or address could not be resolved or is no longer valid."
        };
    }

    uintptr_t targetAddr = (uintptr_t)(__bridge void *)targetObj;
    if ((targetAddr & 0x8000000000000001ULL) != 0) {
        return @{
            @"ok": @NO,
            @"error": @"Reference scanning is not supported for tagged pointer values."
        };
    }

    NSString *targetHandle = [registry registerObject:targetObj];
    Class targetCls = object_getClass(targetObj);
    NSString *targetClassName = targetCls ? @(class_getName(targetCls)) : @"Object";

    NSUInteger cappedLimit = (limit == 0) ? 50 : MIN(limit, (NSUInteger)200);
    size_t rawCapacity = MIN((size_t)cappedLimit * 4, (size_t)2048);

    LCHeapClassTable table;
    if (!LCHeapBuildClassTable(&table, Nil, NO)) {
        return @{ @"ok": @NO, @"error": @"Failed to build runtime class lookup table." };
    }

    LCHeapRefHit *rawHits = (LCHeapRefHit *)malloc(rawCapacity * sizeof(LCHeapRefHit));
    if (!rawHits) {
        LCHeapDestroyClassTable(&table);
        return @{ @"ok": @NO, @"error": @"Failed to allocate reference scan buffer." };
    }

    LCHeapFindRefsCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.table = &table;
    ctx.targetAddr = targetAddr;
    ctx.hits = rawHits;
    ctx.capacity = rawCapacity;

    // Zone-locked pure C scan — zero ObjC allocations inside.
    LCHeapEnumerateAllZones(&ctx, LCHeapFindRefsRecorder);

    // All zone locks released! Safe to validate holders, map ivars, and register handles.
    NSMutableArray<NSDictionary<NSString *, id> *> *refs = [NSMutableArray arrayWithCapacity:MIN(ctx.count, (size_t)cappedLimit)];
    for (size_t i = 0; i < ctx.count && refs.count < cappedLimit; i++) {
        uintptr_t holderAddr = rawHits[i].holderAddr;
        size_t offset = rawHits[i].byteOffset;
        if (!LCDebugIsValidObjCObject((const void *)holderAddr)) {
            continue;
        }
        id holder = (__bridge id)(void *)holderAddr;
        if (holder == registry) {
            continue;
        }
        Class holderCls = object_getClass(holder);
        if (!holderCls || LCHeapIsDenylistedClass(holderCls)) {
            continue;
        }
        NSString *ivarName = LCHeapIvarNameAtOffset(holderCls, offset);
        NSString *holderHandle = [registry registerObject:holder];
        [refs addObject:@{
            @"handle": holderHandle,
            @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)holderAddr],
            @"className": @(class_getName(holderCls)),
            @"offset": @(offset),
            @"offsetHex": [NSString stringWithFormat:@"0x%zx", offset],
            @"ivar": ivarName ?: @"",
            @"summary": LCHeapSafeBriefSummary(holder)
        }];
    }

    size_t totalMatched = ctx.totalMatched;
    free(rawHits);
    LCHeapDestroyClassTable(&table);

    return @{
        @"ok": @YES,
        @"targetHandle": targetHandle,
        @"targetPtr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)targetAddr],
        @"targetClass": targetClassName,
        @"totalMatched": @(totalMatched),
        @"count": @(refs.count),
        @"truncated": @(totalMatched > refs.count),
        @"references": refs
    };
}

@end
