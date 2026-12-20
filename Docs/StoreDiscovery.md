# Discover

The Apps toolbar opens Discover on primary instances. Its initial country follows the device locale with a US fallback. The flag changes the public catalog only. The list comes from Foundation region codes, so some entries lack an Apple catalog. An empty result means the public search returned no matches and does not prove account eligibility or availability. The App Store controls the actual purchase region and price.

Search queries both `software` and `iPadSoftware` and merges duplicate track IDs. Apple documents the two entity types separately and limits the Search API to about 20 calls per minute, subject to change. A combined search uses two requests, so keep explicit search and clear rate-limit messaging.

| User goal | Route | What confirms success |
|---|---|---|
| Find a public release | Discover → App Store → tap a result | Apple displays the product. Purchases and installation remain in the App Store. |
| Join a beta | Discover → TestFlight → paste a public join link | TestFlight checks eligibility and capacity. Accept there if offered. Use the original email for a private invitation. Builds are available for up to 90 days. |
| Run a compatible local IPA inside LiveContainer | Discover → Import into LiveContainer | The existing installer adds a guest to Apps. |
| Install a standalone authorized local IPA | Discover → Sign and Install on Device | Self-Signer handles account, provisioning and pairing. If signed out, complete setup and select the action again. |

## Boundaries

- [Apple Search API](https://performance-partners.apple.com/search-api) handles submitted searches and ID lookups. App links supply only the numeric ID. Prefix a short numeric ID with `id:` to distinguish it from an app title such as `2048`. The selected country controls browse results only. No Self-Signer session or Apple password is passed to search. The catalog session is ephemeral. Artwork loads separately from Apple CDN hosts.
- [Apple TestFlight](https://testflight.apple.com/) owns enrollment and build selection. The invitation field accepts HTTPS links on the exact `testflight.apple.com` host with a public `/join/{code}` path, including query parameters. No preflight request is made. A link opening does not prove acceptance. Paste private invitation details only into Apple's own UI, never into agent chat.
- The read-only `store_discover` agent tool returns up to ten results or validates public invitation syntax. Agent chat can be sent to the configured model provider. Use the Discover sheet directly for sensitive invitations. The agent's existing `install_ipa` defaults to a separate copy. Replacement requires both `replace_existing` and `confirm`. These are tool arguments, not a system confirmation dialog. Other installation tools have separate policies.
- Apple downloads stay in Apple's distribution flow. There is no conversion from an App Store result or beta to a local IPA.
- Self-Signer uses Apple Developer Portal credentials for signing tasks. That session does not prove App Store purchase authorization, TestFlight membership, or FairPlay decryption readiness. Third-party download and decrypt projects use separate Store and TestFlight protocols and credential state. They are not drop-in LiveContainer APIs.

## Research snapshot • 2026-12-20

Five local HEADs matched public default branches during review. The two remote-only repositories are marked below. Selected reports informed the design. Issue reports are not reproduced defects or proof of compatibility.

| Repository | HEAD | Relevant open and closed issue evidence |
|---|---|---|
| [ipadn](https://github.com/mengangs/ipadn) (remote only) | 40aa8dd | The public source snapshot is frozen at v2.3.5. Closed [2FA failure](https://github.com/mengangs/ipadn/issues/106) and [TestFlight handling](https://github.com/mengangs/ipadn/issues/112) reports are historical examples, not current compatibility proof. |
| [ipatool](https://github.com/majd/ipatool) | 7631460 | The [TestFlight request](https://github.com/majd/ipatool/issues/380) remains open. Closed [storefront 404](https://github.com/majd/ipatool/issues/705) and [terms](https://github.com/majd/ipatool/issues/689) reports show service and account-flow failure modes. |
| [ipadecrypt](https://github.com/londek/ipadecrypt) | 0623c6c | Open [TestFlight build mismatch](https://github.com/londek/ipadecrypt/issues/76), [large TestFlight transfer](https://github.com/londek/ipadecrypt/issues/75), and [platform auth](https://github.com/londek/ipadecrypt/issues/72). Closed [login failure](https://github.com/londek/ipadecrypt/issues/63) does not prove current reliability. |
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

Before release, build the iOS 27 target and test a compact phone with SideStore present, VoiceOver, Arabic, and accessibility text sizes. Cancel a slow query, change regions mid-request and ensure old results disappear. Verify the two file pickers present after dismissal, signed-out routing, clone and replacement behavior, and an actual public beta invitation on a test account. Check a full or closed beta and a device without TestFlight. Confirm no invitation is opened automatically. Issue reports above are not independently reproduced defects.
