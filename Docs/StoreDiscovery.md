# Discover

The Apps toolbar opens Discover on primary instances. Its initial country follows the device locale with a US fallback. The flag changes the public catalog only. The list comes from Foundation region codes, so some entries lack an Apple catalog. An empty result means the public search returned no matches and does not prove account eligibility or availability. App Store download requests use the session storefront mapping, falling back to a saved or device region; this request setting does not change the Apple Account region or purchase rights.

Search queries both `software` and `iPadSoftware` and merges duplicate track IDs. Apple documents the two entity types separately and limits the Search API to about 20 calls per minute, subject to change. A combined search uses two requests, so keep explicit search and clear rate-limit messaging.

| User goal | Route | What confirms success |
|---|---|---|
| Find a public release | Discover → App Store → tap a result | Apple displays the product. Purchases and installation remain in the App Store. |
| Download an eligible iOS App Store IPA | Discover → App Store → sign in to the separate Store account → download | The native client validates the current offer and IPA, retains the encrypted original, then automatically asks iOS FairPlay to decrypt it. |
| Join a beta | Discover → TestFlight → paste a public join link | TestFlight checks eligibility and capacity. Accept there if offered. Use the original email for a private invitation. Builds are available for up to 90 days. |
| Run a compatible local IPA inside LiveContainer | Discover → Import into LiveContainer | The existing installer adds a guest to Apps. |
| Install a standalone authorized local IPA | Discover → Sign and Install on Device | Self-Signer handles account, provisioning and pairing. If signed out, complete setup and select the IPA from `Documents/Decrypted/` in Self-Signer. |
| Decrypt a local encrypted IPA | Discover → Decrypt → choose IPA | LiveContainer asks iOS FairPlay to decrypt it using system Media & Purchases authorization. On success, the result appears in `Documents/Decrypted/`; install it as a guest, sign and install it, or share it. |

## Boundaries

- [Apple Search API](https://performance-partners.apple.com/search-api) handles submitted searches and ID lookups. App links supply only the numeric ID. Prefix a short numeric ID with `id:` to distinguish it from an app title such as `2048`. The selected country controls browse results only. No Self-Signer session or Apple password is passed to search. The catalog session is ephemeral. Artwork loads separately from Apple CDN hosts.
- [Apple TestFlight](https://testflight.apple.com/) owns enrollment and build selection. The invitation field accepts HTTPS links on the exact `testflight.apple.com` host with a public `/join/{code}` path, including query parameters. No preflight request is made. A link opening does not prove acceptance. Paste private invitation details only into Apple's own UI, never into agent chat.
- The read-only `store_discover` agent tool returns up to ten results or validates public invitation syntax. Agent chat can be sent to the configured model provider. Use the Discover sheet directly for sensitive invitations. The agent's existing `install_ipa` defaults to a separate copy. Replacement requires both `replace_existing` and `confirm`. These are tool arguments, not a system confirmation dialog. Other installation tools have separate policies.
- App Store links are never treated as IPA URLs. An explicit native Store session is required for downloads. Public catalog visibility does not prove purchase rights; paid apps need an existing Store entitlement.
- Self-Signer uses Apple Developer Portal credentials for signing tasks. Its session is separate from both the native Store login and the iOS system Media & Purchases authorization used by FairPlay. Signing in to Discover does not sign the device into Media & Purchases. TestFlight enrollment remains Apple-controlled.

## System FairPlay decryption

After a native Store download, LiveContainer automatically attempts system FairPlay decryption. Discover → Decrypt can also process a **local encrypted IPA**. The feature does not need a jailbreak, Mac, JIT or a manually imported FairPlay key. It is isolated under `Utilities/Store/Decrypt/` and does not read or modify the Self-Signer Portal session.

- **System authorization:** iOS FairPlay uses the Apple Account signed into the device under Settings → Apple Account → Media & Purchases. For an App Store download, that must be the account that owns the app. The in-app Store session is separate and cannot create or replace this system authorization.
- **Signing capability:** FairPlay staging requires an App Group granted to the installed LiveContainer signature. The app reads its effective signed entitlements and verifies that the group container is accessible before extracting the IPA. It uses a uniquely named staging directory with complete file protection and removes it when processing ends. Other apps authorized for the same group may access temporary files while processing. If the signing profile does not grant a usable App Group, LiveContainer reports that reason and retains the encrypted original. A source `entitlements.xml` request by itself does not prove the installed profile grants the group.
- The native adapter uses the low-level Darwin `mremap_encrypted` route with an arm64 syscall fallback. This is not a public or stable Apple API. The adapter makes no JIT, jailbroken, VPN or companion-Mac requirement, but exact device and iOS compatibility must be confirmed on the installed build.
- Before exporting, the service scans `Payload/` Mach-O binaries and refuses to produce an IPA if encrypted ARM slices remain. It uses the existing libarchive extraction and rebuild wrappers, caps expanded data at 12 GiB and entries at 200,000, rejects duplicate paths and preserves the original download.
- Account-data removal is on by default: `SC_Info` entries are dropped after decryption, and purchaser identifiers are removed from `iTunesMetadata.plist` while unrelated metadata is preserved.
- The decrypted IPA is written to `Documents/Decrypted/` and handed to the existing installers: `LCAppInstaller.installIPA` for a guest, or `LCSelfSignerManager.sideloadIPA` for a standalone signed app. Decryption does not download an app, grant purchase rights, or bypass TestFlight enrollment.
- Agent `store_decrypt` requires `confirm: true`, accepts only a local sandboxed path and calls this same system FairPlay flow. It never accepts remote URLs, Apple Account data or decryption keys. `store_download` automatically attempts decryption after the native download; its result reports an installable path only after verification. On failure it preserves the encrypted IPA and reports the stage reached. A successful App Group staging write does not prove iOS FairPlay can read the staged license; EPERM/EACCES do not identify whether authorization, ownership, device license context or path policy caused a denial.
- Store sign-in, 2FA and Keychain state remain isolated from Self-Signer under `Utilities/Store/Account/`; the native backend and download staging remain under `Utilities/Store/Download/`; system FairPlay and archive staging are under `Utilities/Store/Decrypt/`. Tapping Download starts immediately. If Apple requires a free license, the native client checks that the account-country price is zero before requesting it; it never attempts a paid purchase.
- The pinned Store login surface accepts a six-digit verification-code callback, but its `StoreClient.login` API does not expose trusted-phone selection or SMS-recovery callbacks. Accounts that need those additional challenge actions may fail to sign in; do not promise universal Apple Account login support until the iOS device flow is verified.
- The result preserves the encrypted original. If system FairPlay succeeds, LiveContainer makes a redacted decrypted IPA and offers guest installation, standalone signing through Self-Signer, and sharing. If iOS denies the remap, it leaves the encrypted IPA intact and does not present it as runnable; the OS error is not enough to name the cause. TestFlight invitation links remain in Apple's TestFlight flow.
- App Store login, Media & Purchases authorization, signing-profile capability and decryption still require acceptance testing on the exact signed iOS 27 LiveContainer build. Until the device check passes, describe the system path as implemented but unverified, not a verified App Store replacement.

## Verification

Run from the repo root. Omit `--live` for offline tests.

```sh
checkdir=$(mktemp -d)
swiftc -swift-version 6 LiveContainerSwiftUI/Utilities/Store/LCStoreCatalog.swift Tests/Store/StoreChecks.swift -o "$checkdir/check"
"$checkdir/check" --live
swiftc -swift-version 6 \
  LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayError.swift \
  LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayMachO.swift \
  Tests/Store/LCFairPlayMachOChecks.swift \
  -o "$checkdir/macho-check"
"$checkdir/macho-check"
```

Before release, build the iOS 27 target and test on a physical device with the intended signing profile. Record the effective App Group identifier, confirm system Media & Purchases authorization, and verify the remap reads every encrypted page before clearing `cryptid`. Then check automatic download decryption, encrypted-original retention after failures, redacted output, retry after signing in, and both guest and standalone installation routes. Source review and simulator success do not establish App Group access by iOS FairPlay.
