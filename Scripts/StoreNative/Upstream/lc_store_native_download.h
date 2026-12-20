#ifndef LC_STORE_NATIVE_DOWNLOAD_H
#define LC_STORE_NATIVE_DOWNLOAD_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void LCStoreNativeResetDownloadProgress(void);
int32_t LCStoreNativeDownloadProgress(int64_t *received, int64_t *total);
void LCStoreNativeCancelDownload(void);

#ifdef __cplusplus
}
#endif

#endif
