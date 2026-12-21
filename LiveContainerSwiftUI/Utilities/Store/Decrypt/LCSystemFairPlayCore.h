//  LCSystemFairPlayCore.h
//  LiveContainerSwiftUI
//
//  Minimal bridge to the device FairPlay remapping path. The Store decrypt
//  service stages files in an authorized App Group and supplies validated
//  Mach-O ranges; this core only asks the kernel to remap and reads the result.

#ifndef LCSystemFairPlayCore_h
#define LCSystemFairPlayCore_h

#include <stdbool.h>
#include <stdint.h>

#define LC_STORE_FAIRPLAY_SUCCESS 0
#define LC_STORE_FAIRPLAY_UNSUPPORTED 1
#define LC_STORE_FAIRPLAY_INVALID_RANGE 2
#define LC_STORE_FAIRPLAY_MAPPING_FAILED 3
#define LC_STORE_FAIRPLAY_SYSTEM_REJECTED 4
#define LC_STORE_FAIRPLAY_READ_FAILED 5
#define LC_STORE_FAIRPLAY_WRITE_FAILED 6
#define LC_STORE_FAIRPLAY_UNCHANGED 7
#define LC_STORE_FAIRPLAY_CANCELLED 8
#define LC_STORE_FAIRPLAY_INCOMPLETE 9

typedef struct {
    uint64_t pagesTotal;
    uint64_t pagesRead;
    uint64_t pagesChanged;
    int32_t systemError;
    bool changed;
} LCStoreFairPlayRangeStats;

typedef bool (*LCStoreFairPlayPoll)(void *context, uint64_t pagesRead, uint64_t pagesTotal);

int32_t LCStoreFairPlayDecryptRange(
    const char *path,
    uint64_t fileOffset,
    uint64_t rangeLength,
    uint32_t cpuType,
    uint32_t cpuSubtype,
    LCStoreFairPlayPoll poll,
    void *context,
    LCStoreFairPlayRangeStats *stats
);

#endif
