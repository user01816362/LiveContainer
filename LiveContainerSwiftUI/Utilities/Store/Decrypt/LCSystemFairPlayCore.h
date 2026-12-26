//  LCSystemFairPlayCore.h
//  LiveContainerSwiftUI
//
//  Bridge to the device FairPlay remapping path. The Store decrypt service
//  supplies staged Mach-O geometry; this core copies the encrypted binary to
//  a scratch file, asks the kernel to remap the range through fairplayd,
//  verifies the recovered bytes, and writes plaintext only to the scratch.
//
//  Attempt order follows the documented stock-iOS route:
//    READ/cryptid2 -> READ/cryptid2 + F_ADDFILESIGS_RETURN
//    -> READ|EXEC/cryptid1 -> READ|EXEC/cryptid1 + signatures
//  Diagnostic errno is taken from the primary READ/cryptid2 attempt only.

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
#define LC_STORE_FAIRPLAY_HEURISTIC_REJECTED 10

#define LC_STORE_FAIRPLAY_MAX_ATTEMPTS 4

typedef enum {
    LCStoreFairPlayModeReadCID2 = 0,
    LCStoreFairPlayModeReadCID2Signatures = 1,
    LCStoreFairPlayModeExecCID1 = 2,
    LCStoreFairPlayModeExecCID1Signatures = 3
} LCStoreFairPlayMode;

typedef struct {
    int32_t mode;
    int32_t result;
    int32_t mmapErrno;
    int32_t signatureErrno;
    int32_t systemError;
    int64_t mremapReturn;
    uint64_t pagesTotal;
    uint64_t pagesRead;
    uint64_t pagesChanged;
    double entropyBefore;
    double entropyAfter;
    uint32_t codeWordsBefore;
    uint32_t codeWordsAfter;
    bool hardOk;
    bool verdict;
} LCStoreFairPlayAttempt;

typedef struct {
    LCStoreFairPlayAttempt attempts[LC_STORE_FAIRPLAY_MAX_ATTEMPTS];
    uint32_t attemptCount;
    int32_t acceptedMode;
    bool heuristicRejected;
    // Primary READ/cryptid2 attempt diagnostics (not fallback errno).
    int32_t systemError;
    uint64_t pagesTotal;
    uint64_t pagesRead;
    uint64_t pagesChanged;
    bool changed;
    double entropyBefore;
    double entropyAfter;
    uint32_t codeWordsBefore;
    uint32_t codeWordsAfter;
    bool rawSyscall;
} LCStoreFairPlayRangeStats;

typedef bool (*LCStoreFairPlayPoll)(void *context, uint64_t pagesRead, uint64_t pagesTotal);

int32_t LCStoreFairPlayDecryptRange(
    const char *sourcePath,
    const char *scratchPath,
    uint64_t sliceOffset,
    uint64_t sliceLength,
    uint64_t cryptOffset,
    uint64_t cryptSize,
    int64_t cryptIDOffset,
    uint32_t cpuType,
    uint32_t cpuSubtype,
    LCStoreFairPlayPoll poll,
    void *context,
    LCStoreFairPlayRangeStats *stats
);

#endif
