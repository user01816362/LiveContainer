# Native Store build inputs

`build-native-appleauth.py` builds the native iOS Store client from the pinned
AppleAuth C++ source. The Swift wrappers come from IPA-Decrypt's MIT-licensed
`apps/ios/Vendor/AppleAuth` package; LiveContainer adds only the
`NativeDownloadTransfer.swift` bridge and the URLSession progress/cancel hook.

| Input | Source / purpose | SHA-256 |
| --- | --- | --- |
| `apple-auth-ios-login.patch` | IPA-Decrypt's AppleAuth Configurator login fixes | `6f268c5c5a6232ee67da3bcbf81928bedab0f1263915f88b7692bb7971a62315` |
| `sms_challenge.hpp` | AppleAuth's SMS challenge parser | `28791d3fa933e87f08d5b760d05fee6b4e1f7b48d56879827245180154e97a0f` |
| `download_apple.mm` | LiveContainer URLSession downloader with host-checked redirects, progress and cancellation | `d45f671ef286e0b0c39a07ba918cb159a9f7c805a9dbb69c21ae86d5f47aa7d9` |
| `lc_store_native_download.h` | LiveContainer transfer status/cancel C API | `9a1a54af3b5e79f38f5045bed4d6c48aa834fcaaaef585ba7e1ec7243dbaa520` |

The builder verifies these hashes and pins AppleAuth, libzip and LZFSE revisions.
It compiles native C++/Objective-C++ only; it does not build Go, Unicorn, TCI,
WASM or a JIT runtime.
