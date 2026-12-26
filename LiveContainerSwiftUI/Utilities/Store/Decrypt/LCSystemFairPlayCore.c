//  LCSystemFairPlayCore.c
//  LiveContainerSwiftUI
//
//  Low-level adapter for the Darwin FairPlay encrypted-range remap.
//  Geometry, attempt order, plausibility checks and scratch writeback follow
//  the stock-iOS mremap_encrypted route and its verification rules.

#include "LCSystemFairPlayCore.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <math.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define LC_STORE_WINDOW_BYTES (4u * 1024u * 1024u)
#define LC_STORE_COPY_BYTES (1u * 1024u * 1024u)
#define LC_STORE_MAX_LOAD_COMMANDS (16u * 1024u * 1024u)

typedef int (*LCStoreMremapFunction)(void *, size_t, uint32_t, uint32_t, uint32_t);

static LCStoreMremapFunction LCStoreResolvedMremap;
static pthread_once_t LCStoreResolveMremapOnce = PTHREAD_ONCE_INIT;

static void LCStoreResolveMremap(void) {
    LCStoreResolvedMremap = (LCStoreMremapFunction)dlsym(RTLD_DEFAULT, "mremap_encrypted");
}

static int LCStoreRawMremap(void *address, size_t length, uint32_t cryptid,
                            uint32_t cpuType, uint32_t cpuSubtype) {
#if defined(__arm64__)
    register uint64_t x0 __asm__("x0") = (uint64_t)address;
    register uint64_t x1 __asm__("x1") = (uint64_t)length;
    register uint64_t x2 __asm__("x2") = (uint64_t)cryptid;
    register uint64_t x3 __asm__("x3") = (uint64_t)cpuType;
    register uint64_t x4 __asm__("x4") = (uint64_t)cpuSubtype;
    register uint64_t x16 __asm__("x16") = 489;
    uint64_t carry;
    __asm__ volatile("svc #0x80\n\tcset %w[carry], cs"
                     : "+r"(x0), "+r"(x1), [carry] "=r"(carry)
                     : "r"(x2), "r"(x3), "r"(x4), "r"(x16)
                     : "memory", "cc");
    if (carry) {
        errno = (int)x0;
        return -1;
    }
    return (int)x0;
#else
    (void)address;
    (void)length;
    (void)cryptid;
    (void)cpuType;
    (void)cpuSubtype;
    errno = ENOTSUP;
    return -1;
#endif
}

static int LCStoreMremap(void *address, size_t length, uint32_t cryptid,
                         uint32_t cpuType, uint32_t cpuSubtype, bool *usedRaw) {
    pthread_once(&LCStoreResolveMremapOnce, LCStoreResolveMremap);
    if (LCStoreResolvedMremap) {
        if (usedRaw) *usedRaw = false;
        return LCStoreResolvedMremap(address, length, cryptid, cpuType, cpuSubtype);
    }
    if (usedRaw) *usedRaw = true;
    return LCStoreRawMremap(address, length, cryptid, cpuType, cpuSubtype);
}

static bool LCStoreReadFully(int fd, void *destination, size_t length, off_t offset) {
    uint8_t *cursor = (uint8_t *)destination;
    while (length > 0) {
        ssize_t count = pread(fd, cursor, length, offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return false;
        cursor += (size_t)count;
        length -= (size_t)count;
        offset += count;
    }
    return true;
}

static bool LCStoreWriteFully(int fd, const void *source, size_t length, off_t offset) {
    const uint8_t *cursor = (const uint8_t *)source;
    while (length > 0) {
        ssize_t count = pwrite(fd, cursor, length, offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return false;
        cursor += (size_t)count;
        length -= (size_t)count;
        offset += count;
    }
    return true;
}

static int32_t LCStoreClassifyRemapError(int32_t savedError) {
    if (savedError == ENOTSUP || savedError == ENOSYS) return LC_STORE_FAIRPLAY_UNSUPPORTED;
    if (savedError == EINVAL) return LC_STORE_FAIRPLAY_INVALID_RANGE;
    if (savedError == EPERM || savedError == EACCES) return LC_STORE_FAIRPLAY_SYSTEM_REJECTED;
    return LC_STORE_FAIRPLAY_MAPPING_FAILED;
}

static bool LCStoreCopyFile(const char *sourcePath, const char *scratchPath) {
    int inFd = open(sourcePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (inFd < 0) return false;
    struct stat info;
    if (fstat(inFd, &info) != 0 || !S_ISREG(info.st_mode)) {
        close(inFd);
        return false;
    }
    int outFd = open(scratchPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (outFd < 0) {
        close(inFd);
        return false;
    }
    uint8_t *buffer = (uint8_t *)malloc(LC_STORE_COPY_BYTES);
    if (!buffer) {
        close(inFd);
        close(outFd);
        return false;
    }
    bool ok = true;
    off_t written = 0;
    for (;;) {
        ssize_t count = read(inFd, buffer, LC_STORE_COPY_BYTES);
        if (count == 0) break;
        if (count < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (!LCStoreWriteFully(outFd, buffer, (size_t)count, written)) {
            ok = false;
            break;
        }
        written += count;
    }
    if (ok && fsync(outFd) != 0) ok = false;
    free(buffer);
    close(inFd);
    close(outFd);
    return ok;
}

static void LCStoreAccumulateHistogram(uint64_t histogram[256], const uint8_t *bytes, size_t length) {
    for (size_t i = 0; i < length; i++) histogram[bytes[i]]++;
}

static double LCStoreEntropy(const uint64_t histogram[256], uint64_t count) {
    if (!count) return 0;
    double entropy = 0;
    for (int i = 0; i < 256; i++) {
        if (!histogram[i]) continue;
        double probability = (double)histogram[i] / (double)count;
        entropy -= probability * log2(probability);
    }
    return entropy;
}

static uint32_t LCStoreCodeWords(const uint8_t *bytes, size_t length) {
    uint32_t count = 0;
    for (size_t i = 0; i + 4 <= length; i += 4) {
        uint32_t word;
        memcpy(&word, bytes + i, 4);
        if (word == 0xd65f03c0 || word == 0xd503237f || word == 0xd65f0fff) count++;
    }
    return count;
}

static bool LCStoreLooksDecrypted(uint64_t pagesOk, uint64_t pagesTotal, bool changed,
                                  double before, double after,
                                  uint32_t wordsBefore, uint32_t wordsAfter) {
    if (pagesOk != pagesTotal || !changed || !(before > 7.9)) return false;
    double drop = before - after;
    // Entropy collapse, code-landmark surge, and the white-box / binary-rearranged
    // tolerance for high-entropy lookup tables and binary-rearranged sections.
    if (after < 7.5 && drop >= 0.5) return true;
    if (after < 7.8 && drop >= 0.2 && wordsAfter >= wordsBefore + 8) return true;
    if (after < 7.99 && drop >= 0.01 && wordsAfter >= wordsBefore + 10) return true;
    return false;
}

// Returns the LC_CODE_SIGNATURE blob offset relative to sliceOffset.
static bool LCStoreCodeSignature(int fd, uint64_t sliceOffset, uint64_t sliceLength,
                                 uint32_t *relativeOffset, uint32_t *blobSize) {
    *relativeOffset = 0;
    *blobSize = 0;
    if (sliceLength < 32) return false;
    uint8_t header[32];
    if (!LCStoreReadFully(fd, header, sizeof header, (off_t)sliceOffset)) return false;
    uint32_t magic;
    memcpy(&magic, header, 4);
    if (magic != 0xfeedfacf && magic != 0xfeedface) return false;
    uint32_t commandCount, commandBytes;
    memcpy(&commandCount, header + 16, 4);
    memcpy(&commandBytes, header + 20, 4);
    if (commandCount > 1000 || commandBytes > LC_STORE_MAX_LOAD_COMMANDS ||
        (uint64_t)commandBytes > sliceLength - 32) return false;
    uint8_t *commands = (uint8_t *)malloc(commandBytes ? commandBytes : 1);
    if (!commands) return false;
    if (!LCStoreReadFully(fd, commands, commandBytes, (off_t)(sliceOffset + 32))) {
        free(commands);
        return false;
    }
    bool found = false;
    uint32_t cursor = 0;
    for (uint32_t i = 0; i < commandCount && cursor + 8 <= commandBytes; i++) {
        uint32_t command, commandSize;
        memcpy(&command, commands + cursor, 4);
        memcpy(&commandSize, commands + cursor + 4, 4);
        if (commandSize < 8 || (commandSize % 4) != 0 || commandSize > commandBytes - cursor) break;
        if (command == LC_CODE_SIGNATURE && commandSize >= sizeof(struct linkedit_data_command)) {
            struct linkedit_data_command link;
            memcpy(&link, commands + cursor, sizeof link);
            *relativeOffset = link.dataoff;
            *blobSize = link.datasize;
            found = true;
            break;
        }
        cursor += commandSize;
    }
    free(commands);
    return found;
}

static int32_t LCStoreAttempt(
    int inFd, int outFd,
    uint64_t sliceOffset, uint64_t sliceLength,
    uint64_t cryptAbs, uint64_t cryptSize,
    uint32_t cpuType, uint32_t cpuSubtype,
    int32_t mode, uint64_t pageSize,
    LCStoreFairPlayPoll poll, void *context,
    LCStoreFairPlayAttempt *result
) {
    memset(result, 0, sizeof(*result));
    result->mode = mode;
    result->result = LC_STORE_FAIRPLAY_READ_FAILED;

    uint64_t cryptEnd;
    if (__builtin_add_overflow(cryptAbs, cryptSize, &cryptEnd)) return result->result;
    uint64_t alignedEnd;
    if (__builtin_add_overflow(cryptEnd, pageSize - 1, &alignedEnd)) return result->result;
    alignedEnd &= ~(pageSize - 1);
    uint64_t mapLength = alignedEnd - sliceOffset;
    if (mapLength == 0 || mapLength > SIZE_MAX || cryptSize > SIZE_MAX) return result->result;

    int prot = PROT_READ | ((mode == LCStoreFairPlayModeExecCID1 ||
                             mode == LCStoreFairPlayModeExecCID1Signatures) ? PROT_EXEC : 0);
    uint8_t *base = (uint8_t *)mmap(NULL, (size_t)mapLength, prot, MAP_PRIVATE, inFd, (off_t)sliceOffset);
    if (base == MAP_FAILED) {
        result->mmapErrno = errno;
        result->result = LC_STORE_FAIRPLAY_MAPPING_FAILED;
        return result->result;
    }

    bool addSignatures = (mode == LCStoreFairPlayModeReadCID2Signatures ||
                          mode == LCStoreFairPlayModeExecCID1Signatures);
    if (addSignatures) {
        uint32_t relativeOffset, blobSize;
        if (LCStoreCodeSignature(inFd, sliceOffset, sliceLength, &relativeOffset, &blobSize) &&
            relativeOffset <= sliceLength && blobSize <= sliceLength - relativeOffset) {
            fsignatures_t signatures = {
                .fs_file_start = (off_t)sliceOffset,
                .fs_blob_start = (void *)(uintptr_t)relativeOffset,
                .fs_blob_size = blobSize
            };
            if (fcntl(inFd, F_ADDFILESIGS_RETURN, &signatures) == -1) {
                result->signatureErrno = errno;
            }
        }
    }

    uint32_t cryptid = (mode == LCStoreFairPlayModeExecCID1 ||
                        mode == LCStoreFairPlayModeExecCID1Signatures) ? 1 : 2;
    uint64_t relativeCrypt = cryptAbs - sliceOffset;
    uint64_t pagesTotal = cryptSize / pageSize + (cryptSize % pageSize != 0);
    result->pagesTotal = pagesTotal;

    errno = 0;
    bool usedRaw = false;
    int remap = LCStoreMremap(base + relativeCrypt, (size_t)cryptSize,
                              cryptid, cpuType, cpuSubtype, &usedRaw);
    result->mremapReturn = remap;
    result->systemError = remap == 0 ? 0 : (errno ? errno : EIO);

    if (remap != 0) {
        result->result = LCStoreClassifyRemapError(result->systemError);
        munmap(base, (size_t)mapLength);
        return result->result;
    }

    size_t window = LC_STORE_WINDOW_BYTES;
    if (window < pageSize) window = (size_t)pageSize;
    window = (window / (size_t)pageSize) * (size_t)pageSize;
    if (window == 0) window = (size_t)pageSize;
    size_t cap = (size_t)(cryptSize < window ? cryptSize : window);
    uint8_t *before = (uint8_t *)malloc(cap);
    uint8_t *after = (uint8_t *)malloc(cap);
    if (!before || !after) {
        free(before);
        free(after);
        munmap(base, (size_t)mapLength);
        result->systemError = ENOMEM;
        result->result = LC_STORE_FAIRPLAY_READ_FAILED;
        return result->result;
    }

    uint64_t histogramBefore[256] = {0};
    uint64_t histogramAfter[256] = {0};
    uint32_t wordsBefore = 0;
    uint32_t wordsAfter = 0;
    uint64_t pagesRead = 0;
    uint64_t pagesChanged = 0;
    bool ioOk = true;

    for (uint64_t off = 0; off < cryptSize; off += window) {
        size_t chunk = (size_t)((cryptSize - off < window) ? (cryptSize - off) : window);
        if (!LCStoreReadFully(inFd, before, chunk, (off_t)(cryptAbs + off))) {
            result->systemError = errno ? errno : EIO;
            ioOk = false;
            break;
        }
        LCStoreAccumulateHistogram(histogramBefore, before, chunk);
        wordsBefore += LCStoreCodeWords(before, chunk);
    }
    if (!ioOk) {
        free(before);
        free(after);
        munmap(base, (size_t)mapLength);
        result->result = LC_STORE_FAIRPLAY_READ_FAILED;
        return result->result;
    }

    bool cancelled = false;
    bool writeOk = true;
    for (uint64_t off = 0; off < cryptSize; off += window) {
        size_t chunk = (size_t)((cryptSize - off < window) ? (cryptSize - off) : window);
        if (!LCStoreReadFully(inFd, before, chunk, (off_t)(cryptAbs + off))) {
            result->systemError = errno ? errno : EIO;
            writeOk = false;
            break;
        }
        size_t cursor = 0;
        while (cursor < chunk) {
            size_t pageBytes = chunk - cursor < pageSize ? chunk - cursor : (size_t)pageSize;
            vm_size_t received = 0;
            kern_return_t kr = vm_read_overwrite(
                mach_task_self(),
                (vm_address_t)(base + relativeCrypt + off + cursor),
                (vm_size_t)pageBytes,
                (vm_address_t)(after + cursor),
                &received
            );
            if (kr != KERN_SUCCESS || received != pageBytes) {
                memset(after + cursor, 0, pageBytes);
            } else {
                if (memcmp(before + cursor, after + cursor, pageBytes) != 0) pagesChanged++;
                pagesRead++;
            }
            cursor += pageBytes;
        }
        LCStoreAccumulateHistogram(histogramAfter, after, chunk);
        wordsAfter += LCStoreCodeWords(after, chunk);
        if (!LCStoreWriteFully(outFd, after, chunk, (off_t)(cryptAbs + off))) {
            result->systemError = errno ? errno : EIO;
            writeOk = false;
            break;
        }
        if (poll && poll(context, pagesRead, pagesTotal)) {
            cancelled = true;
            break;
        }
    }

    double entropyBefore = LCStoreEntropy(histogramBefore, cryptSize);
    double entropyAfter = LCStoreEntropy(histogramAfter, cryptSize);
    result->pagesRead = pagesRead;
    result->pagesChanged = pagesChanged;
    result->entropyBefore = entropyBefore;
    result->entropyAfter = entropyAfter;
    result->codeWordsBefore = wordsBefore;
    result->codeWordsAfter = wordsAfter;
    result->hardOk = (pagesRead == pagesTotal && pagesChanged > 0);
    result->verdict = LCStoreLooksDecrypted(
        pagesRead, pagesTotal, pagesChanged > 0,
        entropyBefore, entropyAfter, wordsBefore, wordsAfter
    );

    free(before);
    free(after);
    munmap(base, (size_t)mapLength);

    if (cancelled) result->result = LC_STORE_FAIRPLAY_CANCELLED;
    else if (!writeOk) result->result = LC_STORE_FAIRPLAY_WRITE_FAILED;
    else if (result->verdict) result->result = LC_STORE_FAIRPLAY_SUCCESS;
    else if (result->hardOk) result->result = LC_STORE_FAIRPLAY_HEURISTIC_REJECTED;
    else if (pagesChanged == 0) result->result = LC_STORE_FAIRPLAY_UNCHANGED;
    else result->result = LC_STORE_FAIRPLAY_READ_FAILED;
    return result->result;
}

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
) {
    if (stats) memset(stats, 0, sizeof(*stats));
    pthread_once(&LCStoreResolveMremapOnce, LCStoreResolveMremap);
    if (stats) stats->rawSyscall = (LCStoreResolvedMremap == NULL);

    if (!sourcePath || !scratchPath || cryptSize == 0 || cryptSize > SIZE_MAX ||
        sliceOffset > INT64_MAX || cryptOffset > INT64_MAX) {
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }
    long rawPageSize = sysconf(_SC_PAGESIZE);
    if (rawPageSize <= 0) rawPageSize = getpagesize();
    if (rawPageSize <= 0) return LC_STORE_FAIRPLAY_UNSUPPORTED;
    uint64_t pageSize = (uint64_t)rawPageSize;
    if (sliceOffset % pageSize != 0 || cryptOffset % pageSize != 0 ||
        sliceLength > INT64_MAX || cryptOffset > sliceLength ||
        cryptSize > sliceLength - cryptOffset ||
        cryptIDOffset < 0 || (uint64_t)cryptIDOffset + 4 > sliceLength) {
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }
    uint64_t cryptAbs;
    if (__builtin_add_overflow(sliceOffset, cryptOffset, &cryptAbs)) {
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }
    uint64_t totalCryptIDOffset;
    if (__builtin_add_overflow(sliceOffset, (uint64_t)cryptIDOffset, &totalCryptIDOffset)) {
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }

    if (!LCStoreCopyFile(sourcePath, scratchPath)) {
        if (stats) stats->systemError = errno ? errno : EIO;
        return LC_STORE_FAIRPLAY_WRITE_FAILED;
    }

    int inFd = open(sourcePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    int outFd = open(scratchPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (inFd < 0 || outFd < 0) {
        if (stats) stats->systemError = errno ? errno : EIO;
        if (inFd >= 0) close(inFd);
        if (outFd >= 0) close(outFd);
        unlink(scratchPath);
        return LC_STORE_FAIRPLAY_READ_FAILED;
    }
    struct stat fileInfo;
    if (fstat(inFd, &fileInfo) != 0 || !S_ISREG(fileInfo.st_mode) || fileInfo.st_size < 0 ||
        sliceOffset > (uint64_t)fileInfo.st_size ||
        cryptAbs > (uint64_t)fileInfo.st_size ||
        cryptSize > (uint64_t)fileInfo.st_size - cryptAbs ||
        totalCryptIDOffset + 4 > (uint64_t)fileInfo.st_size) {
        if (stats) stats->systemError = EINVAL;
        close(inFd);
        close(outFd);
        unlink(scratchPath);
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }

    static const int32_t modes[LC_STORE_FAIRPLAY_MAX_ATTEMPTS] = {
        LCStoreFairPlayModeReadCID2,
        LCStoreFairPlayModeReadCID2Signatures,
        LCStoreFairPlayModeExecCID1,
        LCStoreFairPlayModeExecCID1Signatures
    };

    int32_t finalStatus = LC_STORE_FAIRPLAY_UNCHANGED;
    int32_t acceptedMode = -1;
    for (uint32_t i = 0; i < LC_STORE_FAIRPLAY_MAX_ATTEMPTS; i++) {
        LCStoreFairPlayAttempt attempt;
        int32_t status = LCStoreAttempt(
            inFd, outFd, sliceOffset, sliceLength, cryptAbs, cryptSize,
            cpuType, cpuSubtype, modes[i], pageSize, poll, context, &attempt
        );
        if (stats && stats->attemptCount < LC_STORE_FAIRPLAY_MAX_ATTEMPTS) {
            stats->attempts[stats->attemptCount++] = attempt;
        }
        if (status == LC_STORE_FAIRPLAY_SUCCESS) {
            acceptedMode = modes[i];
            finalStatus = LC_STORE_FAIRPLAY_SUCCESS;
            break;
        }
        if (status == LC_STORE_FAIRPLAY_CANCELLED) {
            finalStatus = LC_STORE_FAIRPLAY_CANCELLED;
            break;
        }
        // A hard OK that failed plausibility cannot be improved by other modes.
        if (attempt.hardOk && !attempt.verdict) {
            if (stats) stats->heuristicRejected = true;
            finalStatus = LC_STORE_FAIRPLAY_HEURISTIC_REJECTED;
            break;
        }
        finalStatus = status;
    }

    if (finalStatus == LC_STORE_FAIRPLAY_SUCCESS) {
        bool cleared = LCStoreWriteFully(outFd, (const uint8_t[4]){0, 0, 0, 0}, 4,
                                         (off_t)totalCryptIDOffset);
        if (!cleared || fsync(outFd) != 0) {
            finalStatus = LC_STORE_FAIRPLAY_WRITE_FAILED;
        }
    }

    close(inFd);
    close(outFd);
    if (finalStatus != LC_STORE_FAIRPLAY_SUCCESS) {
        unlink(scratchPath);
    }

    if (stats) {
        stats->acceptedMode = acceptedMode;
        // Primary READ/cryptid2 errno wins; fallback/mmap errno must never be
        // misread as a FairPlay account diagnosis.
        LCStoreFairPlayAttempt *primary = &stats->attempts[0];
        stats->systemError = primary->systemError;
        stats->pagesTotal = primary->pagesTotal;
        stats->pagesRead = primary->pagesRead;
        stats->pagesChanged = primary->pagesChanged;
        stats->changed = primary->pagesChanged > 0;
        stats->entropyBefore = primary->entropyBefore;
        stats->entropyAfter = primary->entropyAfter;
        stats->codeWordsBefore = primary->codeWordsBefore;
        stats->codeWordsAfter = primary->codeWordsAfter;
    }
    return finalStatus;
}
