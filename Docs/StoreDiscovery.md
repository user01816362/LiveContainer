# Discover

The Apps toolbar opens Discover on primary instances. Its initial country follows the device locale with a US fallback. The flag changes the public catalog only. The list comes from Foundation region codes, so some entries lack an Apple catalog. An empty result means the public search returned no matches and does not prove account eligibility or availability. The App Store controls the actual purchase region and price.

Search queries both `software` and `iPadSoftware` and merges duplicate track IDs. Apple documents the two entity types separately and limits the Search API to about 20 calls per minute, subject to change. A combined search uses two requests, so keep explicit search and clear rate-limit messaging.

| User goal | Route | What confirms success |
|---|---|---|
| Find a public release | Discover → App Store → tap a result | Apple displays the product. Purchases and installation remain in the App Store. |
| Join a beta | Discover → TestFlight → paste a public join link | TestFlight checks eligibility and capacity. Accept there if offered. Use the original email for a private invitation. Builds are available for up to 90 days. |
| Run a compatible local IPA inside LiveContainer | Discover → Import into LiveContainer | The existing installer adds a guest to Apps. |
| Install a standalone authorized local IPA | Discover → Sign and Install on Device | Self-Signer handles account, provisioning and pairing. If signed out, complete setup and select the IPA from `Documents/Decrypted/` in Self-Signer. |
| Decrypt a local encrypted IPA | Discover → Decrypt → import credential → choose IPA | The IPA's `cryptid` is cleared and the result appears in `Documents/Decrypted/`. Install it as a guest or sign and install it. This is a local file operation, not an App Store download. |

## Boundaries

- [Apple Search API](https://performance-partners.apple.com/search-api) handles submitted searches and ID lookups. App links supply only the numeric ID. Prefix a short numeric ID with `id:` to distinguish it from an app title such as `2048`. The selected country controls browse results only. No Self-Signer session or Apple password is passed to search. The catalog session is ephemeral. Artwork loads separately from Apple CDN hosts.
- [Apple TestFlight](https://testflight.apple.com/) owns enrollment and build selection. The invitation field accepts HTTPS links on the exact `testflight.apple.com` host with a public `/join/{code}` path, including query parameters. No preflight request is made. A link opening does not prove acceptance. Paste private invitation details only into Apple's own UI, never into agent chat.
- The read-only `store_discover` agent tool returns up to ten results or validates public invitation syntax. Agent chat can be sent to the configured model provider. Use the Discover sheet directly for sensitive invitations. The agent's existing `install_ipa` defaults to a separate copy. Replacement requires both `replace_existing` and `confirm`. These are tool arguments, not a system confirmation dialog. Other installation tools have separate policies.
- Apple downloads stay in Apple's distribution flow. There is no conversion from an App Store result or beta to a local IPA.
- Self-Signer uses Apple Developer Portal credentials for signing tasks. That session does not prove App Store purchase authorization, TestFlight membership, or FairPlay decryption readiness. Third-party download and decrypt projects use separate Store and TestFlight protocols and credential state. They are not drop-in LiveContainer APIs.

## Local decryption (new)

Discover → Decrypt performs file-based FairPlay decryption of a **local encrypted IPA** on the device. It needs no jailbreak, no Mac, no JIT, no private entitlement and no Apple Account login. It is isolated in `Utilities/Store/Decrypt/` and never touches the Self-Signer Portal session.

- **Mandatory prerequisite:** a 16-byte per-account credential (import `credential.bin` or 32 hex characters). It is stored in the Keychain with `WhenUnlockedThisDeviceOnly` and is never logged, echoed into Agent chat, or sent anywhere. LiveContainer **cannot mint it on stock iOS** — the reviewed projects only obtain it from a jailbroken device over SSH (`ipadecrypt/internal/credmint/mint.go`) or from an enrolled Mac in a different format (`IPA-Decrypt/docs/en/CREDENTIALS.md`). The UI states this before asking for a file.
- The algorithm is a Swift port of `EthanArbuckle/fairplay-decrypt` as shipped in `Re13orn/IPA-Decrypt/apps/ios/App/FairPlay.swift` (GPL-3.0-only; LiveContainer is AGPL-3.0, compatible under GPLv3 §13). It maps `SC_Info` SINF to SUPF (`.supf`/`.v5.supf`) and SUPP (`.supp`/`.v4.supp`) records, derives per-page keys from the imported credential, AES-CBC-decrypts 4 KB pages and zeroes `cryptid`. SUPP indexes records by absolute 4 KB page; SUPF uses CPU/subtype records. ZIP read/write uses the existing libarchive wrappers, not a new package.
- Before exporting, the service scans included `Payload/` Mach-O binaries and refuses to produce a result if encrypted ARM slices remain. The current synthetic checks cover one SUPF page plus synthetic SUPP v1/v4 tables; this is format coverage, not a claim that every App Store IPA or license generation is supported. Open [ipadecrypt issue #34](https://github.com/londek/ipadecrypt/issues/34) reports newer `.v4.supp`/`.v5.supf` combinations with missing or truncated legacy records; it demonstrates a real compatibility variation, not a general failure of offline decryption.
- Account-data removal is on by default: `SC_Info` entries are dropped and purchaser identifiers are scrubbed from `iTunesMetadata.plist` while unrelated metadata is preserved. This follows the privacy report in `IPA-Decrypt` issue #11.
- The decrypted IPA is written to `Documents/Decrypted/` and handed to the existing installers: `LCAppInstaller.installIPA` for a guest, or `LCSelfSignerManager.sideloadIPA` for a standalone signed app. Decryption is not a download and does not prove purchase rights.
- Agent tools: `store_credential_status` is read-only and reports only whether a credential exists; it never reveals credential bytes. `store_decrypt` is mutating, requires `confirm: true`, takes only a local sandboxed path, and refuses App Store/TestFlight/remote URLs. A missing credential is reported as a UI step, never as a chat request for secrets.
- **Deferred, not ruled out: native App Store login and download.** IPA-Decrypt's iOS flow uses a separate Store identity and login/runtime in `NativeStoreLogin.swift`, then Store sessions and download operations through its Go `ipatool` bridge. The TCI Unicorn ARM64 proof engine avoids executable-memory JIT for that path. The old executable-memory crash in [issue #3](https://github.com/Re13orn/IPA-Decrypt/issues/3) led to a TCI change and successful sign-in in maintained iAppVM, but the reporter's LCSign + UDID + no-JIT device is still awaiting retest. [Issue #8](https://github.com/Re13orn/IPA-Decrypt/issues/8) separately reports Apple login hanging when installed through LiveContainer; the maintainer says upstream LiveContainer is outside its verified iAppVM environment. These reports make the approach plausible, not verified for this fork.
- A future download flow must have its own explicit Store sign-in, 2FA, account/session Keychain namespace, cookie and device-proof state, and user-triggered downloads. It must not reuse Self-Signer's Developer Portal session or silently fall back to it. An Apple ID may be prefilled for convenience only; Store authorization still has to be established separately. Keep Store account/auth and download code in separate `Utilities/Store/Account/` and `Utilities/Store/Download/` modules beside `Utilities/Store/Decrypt/`. Share only protocol-neutral helpers after a source audit. IPA-Decrypt's own dependency audit flags its statically linked Unicorn licensing for review (including GPLv2 material alongside GPL-3.0-only app code) and separate redistribution questions for bundled Apple proof resources. Review those before selecting a port or reproducing the engine.
- A download is not a completed install flow: downloaded IPAs may remain FairPlay-encrypted and still need a matching imported credential. Validate the whole chain on our exact signed iOS 27 device build—Store login and 2FA, owned-app download, credential match, decrypt, and guest install—before presenting Store download as supported. Keep catalog search public and separate from the authenticated download action. TestFlight remains its own Apple-owned enrollment/build flow.
- **Rejected paths, with evidence:** jailbreak runtime dumping (`task_for_pid`/`mach_vm_read` with private entitlements in `ipadecrypt/helper/entitlements.plist`); `3uFPSync` re-personalization (needs `packet-tunnel-provider`/`allow-vpn` absent from `entitlements.xml` plus a third-party service that had outages in issue #6); "resign the encrypted IPA" (impossible per ipatool issue #344).

## Research snapshot • 2026-12-20

Five local HEADs matched public default branches during review. The two remote-only repositories are marked below. Selected reports informed the design. Issue reports are not reproduced defects or proof of compatibility.

| Repository | HEAD | Relevant open and closed issue evidence |
|---|---|---|
| [ipadn](https://github.com/mengangs/ipadn) (remote only) | 40aa8dd | The public source snapshot is frozen at v2.3.5. Closed [2FA failure](https://github.com/mengangs/ipadn/issues/106) and [TestFlight handling](https://github.com/mengangs/ipadn/issues/112) reports are historical examples, not current compatibility proof. |
| [ipatool](https://github.com/majd/ipatool) | 7631460 | The [TestFlight request](https://github.com/majd/ipatool/issues/380) remains open. Closed [storefront 404](https://github.com/majd/ipatool/issues/705) and [terms](https://github.com/majd/ipatool/issues/689) reports show service and account-flow failure modes. |
| [ipadecrypt](https://github.com/londek/ipadecrypt) | 0623c6c | Open [SUPP/SUPF format coverage](https://github.com/londek/ipadecrypt/issues/34), [TestFlight build mismatch](https://github.com/londek/ipadecrypt/issues/76), [large TestFlight transfer](https://github.com/londek/ipadecrypt/issues/75), and [platform auth](https://github.com/londek/ipadecrypt/issues/72). Closed [login failure](https://github.com/londek/ipadecrypt/issues/63) does not prove current reliability. |
| [IPA-Decrypt](https://github.com/Re13orn/IPA-Decrypt) | 036c51b | Open [stalled login](https://github.com/Re13orn/IPA-Decrypt/issues/8) and [import failure](https://github.com/Re13orn/IPA-Decrypt/issues/2). Closed [account metadata leak](https://github.com/Re13orn/IPA-Decrypt/issues/11) required an explicit redacted export path. |
| [3uFPSync-iOS](https://github.com/soci-art/3uFPSync-iOS) | aba27d0 | Open [iOS 27 connection failure](https://github.com/soci-art/3uFPSync-iOS/issues/3), [504](https://github.com/soci-art/3uFPSync-iOS/issues/6), and [Arabic/RTL request](https://github.com/soci-art/3uFPSync-iOS/issues/1). Closed [iPad pairing UI](https://github.com/soci-art/3uFPSync-iOS/issues/5). Keep pairing, connection, and install states distinct. |
| [AppStorePlusPlus](https://github.com/bdnus2010/AppStorePlusPlus/issues) | 61fc5cb | No open or closed issues. Its macOS wrapper around ipatool and UnfairPlay is not a drop-in iOS integration. |
| [unfairplay](https://github.com/DrWhax/unfairplay/issues) (remote only) | ff1743a | No open issues were returned. Closed [platform support](https://github.com/DrWhax/unfairplay/issues/30) is not evidence of native iOS 27 support. |

## Verification

Run from the repo root. Omit `--live` for offline tests.

```sh
checkdir=$(mktemp -d)
swiftc -swift-version 6 LiveContainerSwiftUI/Utilities/Store/LCStoreCatalog.swift Tests/Store/StoreChecks.swift -o "$checkdir/check"
"$checkdir/check" --live
```

Run the file-based decrypt checks against the synthetic, non-account fixture from IPA-Decrypt:

```sh
checkdir=$(mktemp -d)
swiftc -swift-version 6 \
  LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayError.swift \
  LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayCrypto.swift \
  LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayMachO.swift \
  LiveContainerSwiftUI/Utilities/Store/Decrypt/LCStoreCredentialStore.swift \
  Tests/Store/FairPlayChecks.swift -o "$checkdir/fairplay"
"$checkdir/fairplay" /path/to/IPA-Decrypt/apps/ios/Tools/Tests/Fixtures
```

Before release, build the iOS 27 target and test a compact phone with SideStore present, VoiceOver, Arabic, and accessibility text sizes. Cancel a slow query, change regions mid-request and ensure old results disappear. Verify the two file pickers present after dismissal, signed-out routing, clone and replacement behavior, and an actual public beta invitation on a test account. Check a full or closed beta and a device without TestFlight. Confirm no invitation is opened automatically. Issue reports above are not independently reproduced defects.
