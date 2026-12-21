//  LCSystemFairPlayCore.c
//  LiveContainerSwiftUI
//
//  Low-level adapter for the Darwin FairPlay encrypted-range remap.

#include "LCSystemFairPlayCore.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef int (*LCStoreMremapFunction)(void *, size_t, uint32_t, uint32_t, uint32_t);

static LCStoreMremapFunction LCStoreResolvedMremap;
static pthread_once_t LCStoreResolveMremapOnce = PTHREAD_ONCE_INIT;

static void LCStoreResolveMremap(void) {
    LCStoreResolvedMremap = (LCStoreMremapFunction)dlsym(RTLD_DEFAULT, "mremap_encrypted");
}

static int LCStoreRawMremap(void *address, size_t length, uint32_t cpuType, uint32_t cpuSubtype) {
#if defined(__arm64__)
    register uint64_t x0 __asm__("x0") = (uint64_t)address;
    register uint64_t x1 __asm__("x1") = (uint64_t)length;
    register uint64_t x2 __asm__("x2") = 2;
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
    (void)cpuType;
    (void)cpuSubtype;
    errno = ENOTSUP;
    return -1;
#endif
}

static int LCStoreMremap(void *address, size_t length, uint32_t cpuType, uint32_t cpuSubtype) {
    pthread_once(&LCStoreResolveMremapOnce, LCStoreResolveMremap);
    if (LCStoreResolvedMremap) {
        return LCStoreResolvedMremap(address, length, 2, cpuType, cpuSubtype);
    }
    return LCStoreRawMremap(address, length, cpuType, cpuSubtype);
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

int32_t LCStoreFairPlayDecryptRange(
    const char *path,
    uint64_t fileOffset,
    uint64_t rangeLength,
    uint32_t cpuType,
    uint32_t cpuSubtype,
    LCStoreFairPlayPoll poll,
    void *context,
    LCStoreFairPlayRangeStats *stats
) {
    if (stats) memset(stats, 0, sizeof(*stats));
    if (!path || rangeLength == 0 || rangeLength > SIZE_MAX || fileOffset > INT64_MAX) {
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }

    int fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (stats) stats->systemError = errno;
        return LC_STORE_FAIRPLAY_READ_FAILED;
    }

    struct stat fileInfo;
    if (fstat(fd, &fileInfo) != 0 || !S_ISREG(fileInfo.st_mode) || fileInfo.st_size < 0) {
        if (stats) stats->systemError = errno ? errno : EINVAL;
        close(fd);
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }

    long rawPageSize = sysconf(_SC_PAGESIZE);
    if (rawPageSize <= 0) rawPageSize = getpagesize();
    if (rawPageSize <= 0) {
        if (stats) stats->systemError = ENOTSUP;
        close(fd);
        return LC_STORE_FAIRPLAY_UNSUPPORTED;
    }
    uint64_t pageSize = (uint64_t)rawPageSize;
    uint64_t pagesTotal = rangeLength / pageSize + (rangeLength % pageSize != 0);
    if (stats) stats->pagesTotal = pagesTotal;
    if (fileOffset % pageSize != 0 ||
        fileOffset > (uint64_t)fileInfo.st_size ||
        rangeLength > (uint64_t)fileInfo.st_size - fileOffset ||
        rangeLength > SIZE_MAX) {
        if (stats) stats->systemError = EINVAL;
        close(fd);
        return LC_STORE_FAIRPLAY_INVALID_RANGE;
    }

    void *mapping = mmap(NULL, (size_t)rangeLength, PROT_READ, MAP_PRIVATE, fd, (off_t)fileOffset);
    if (mapping == MAP_FAILED) {
        if (stats) stats->systemError = errno;
        close(fd);
        return LC_STORE_FAIRPLAY_MAPPING_FAILED;
    }

    errno = 0;
    int remapResult = LCStoreMremap(mapping, (size_t)rangeLength, cpuType, cpuSubtype);
    if (remapResult != 0) {
        int savedError = errno ? errno : EIO;
        if (stats) stats->systemError = savedError;
        munmap(mapping, (size_t)rangeLength);
        close(fd);
        if (savedError == ENOTSUP || savedError == ENOSYS) return LC_STORE_FAIRPLAY_UNSUPPORTED;
        if (savedError == EINVAL) return LC_STORE_FAIRPLAY_INVALID_RANGE;
        if (savedError == EPERM || savedError == EACCES) return LC_STORE_FAIRPLAY_SYSTEM_REJECTED;
        return LC_STORE_FAIRPLAY_MAPPING_FAILED;
    }

    size_t windowSize = 2u * 1024u * 1024u;
    if ((uint64_t)windowSize < pageSize) windowSize = (size_t)pageSize;
    windowSize = (windowSize / (size_t)pageSize) * (size_t)pageSize;
    if (windowSize == 0) windowSize = (size_t)pageSize;
    uint8_t *before = malloc(windowSize);
    uint8_t *after = malloc(windowSize);
    if (!before || !after) {
        free(before);
        free(after);
        if (stats) stats->systemError = ENOMEM;
        munmap(mapping, (size_t)rangeLength);
        close(fd);
        return LC_STORE_FAIRPLAY_MAPPING_FAILED;
    }

    int32_t result = LC_STORE_FAIRPLAY_SUCCESS;
    uint64_t pagesRead = 0;
    uint64_t pagesChanged = 0;
    for (uint64_t windowOffset = 0; windowOffset < rangeLength; windowOffset += windowSize) {
        size_t bytesInWindow = (size_t)((rangeLength - windowOffset < windowSize)
            ? rangeLength - windowOffset : windowSize);
        if (!LCStoreReadFully(fd, before, bytesInWindow, (off_t)(fileOffset + windowOffset))) {
            if (stats) stats->systemError = errno ? errno : EIO;
            result = LC_STORE_FAIRPLAY_READ_FAILED;
            break;
        }

        size_t cursor = 0;
        while (cursor < bytesInWindow) {
            size_t pageBytes = bytesInWindow - cursor < pageSize
                ? bytesInWindow - cursor : (size_t)pageSize;
            vm_size_t received = 0;
            kern_return_t readResult = vm_read_overwrite(
                mach_task_self(),
                (vm_address_t)((uint8_t *)mapping + windowOffset + cursor),
                (vm_size_t)pageBytes,
                (vm_address_t)(after + cursor),
                &received
            );
            if (readResult != KERN_SUCCESS || received != pageBytes) {
                if (stats) stats->systemError = EIO;
                result = LC_STORE_FAIRPLAY_READ_FAILED;
                break;
            }
            if (memcmp(before + cursor, after + cursor, pageBytes) != 0) {
                pagesChanged++;
            }
            cursor += pageBytes;
            pagesRead++;
        }
        if (result != LC_STORE_FAIRPLAY_SUCCESS) break;

        if (!LCStoreWriteFully(fd, after, bytesInWindow, (off_t)(fileOffset + windowOffset))) {
            if (stats) stats->systemError = errno ? errno : EIO;
            result = LC_STORE_FAIRPLAY_WRITE_FAILED;
            break;
        }
        if (stats) stats->pagesRead = pagesRead;
        if (poll && poll(context, pagesRead, pagesTotal)) {
            result = LC_STORE_FAIRPLAY_CANCELLED;
            break;
        }
    }

    if (result == LC_STORE_FAIRPLAY_SUCCESS && pagesChanged != pagesTotal) {
        result = pagesChanged == 0
            ? LC_STORE_FAIRPLAY_UNCHANGED
            : LC_STORE_FAIRPLAY_INCOMPLETE;
    }
    if (result == LC_STORE_FAIRPLAY_SUCCESS && fsync(fd) != 0) {
        if (stats) stats->systemError = errno ? errno : EIO;
        result = LC_STORE_FAIRPLAY_WRITE_FAILED;
    }
    if (stats) {
        stats->pagesRead = pagesRead;
        stats->pagesChanged = pagesChanged;
        stats->changed = pagesChanged > 0;
    }

    free(before);
    free(after);
    munmap(mapping, (size_t)rangeLength);
    close(fd);
    return result;
}
