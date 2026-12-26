# Native App Store download flow

Discover's App Store section keeps public search separate from authenticated
download. Search uses the selected **browse region**. Downloads use a separate
native Store session and derive the request country from the session storefront.
Unknown IDs fall back to the saved request country or, on new sign-in, the device
region (US if unavailable). The request country does not change an Apple
Account's region or purchase rights.

## Flow and boundaries

1. The user signs in from Discover → App Store account. The Store password is
   transient; six-digit verification codes are transient. A Configurator
   session is stored in a device-only Keychain item. Store identity data
   files live under `Application Support/LiveContainer/Store/Configurator`, are
   protected with complete file protection, and are excluded from backups.
   Self-Signer Developer Portal state is not read or changed.
   The pinned Store login API accepts a six-digit code callback, but does not
   expose trusted-phone selection or SMS-recovery callbacks. Accounts that
   require a challenge beyond that code flow may not sign in until the native
   backend exposes those callbacks. The exact 2FA behavior still needs device
   verification.
2. `store_discover` and the App Store search UI query Apple's public iPhone and
   iPad catalog. A selected app ID and bundle ID are checked again against the
   offer requested with the saved Store request country and the downloaded
   IPA's own metadata.
3. A download first uses the account's existing Store entitlement. If Apple
   reports that a free-app license is required, LiveContainer checks the
   current public price for the account's request country and sends one
   explicit `price: "0"` license request only when that price is exactly zero.
   The user's tap on Download authorizes this zero-price request. LiveContainer
   never calls the paid-purchase operation. Apple's response must confirm the
   license for the same account before the IPA download is retried. Paid apps
   still need an existing entitlement.
4. The native Store client downloads the current eligible iOS
   offer, inserts Apple's SINF record, and validates app ID, bundle, platform,
   metadata, digest, size and ZIP CRCs. The downloader uses URLSession with
   cookie storage disabled, permits only HTTPS Apple CDN redirects, and exposes
   transfer progress/cancellation. After bytes arrive, the Store client
   synchronously validates and prepares the package; cancellation during that stage is
   honored before LiveContainer publishes the IPA, but the user may wait for
   validation to finish. The download path uses native client code and does not
   require JIT, jailbreak entitlements or a companion Mac.
5. The encrypted original is retained in `Documents/StoreDownloads/`. After
   validation, LiveContainer attempts iOS system FairPlay processing and only
   publishes a separate redacted IPA if every encrypted page is verified as
   plaintext. This path requires the Apple Account that owns the app to be
   authorized in system Settings → Apple Account → Media & Purchases; the
   in-app Store session does not sign in to that system service. `fairplayd`
   resolves `<dir>/SC_Info/<name>.sinf` by path against the device's FairPlay
   keybag and refuses paths in app data containers (`Documents`/`Library`/`tmp`).
   `LCSystemFairPlayEnvironment` resolves App Groups from
   `Info.plist FairPlayAppGroup`, effective signed entitlements and
   `embedded.mobileprovision`, probes each group for writability, and retries
   staging in the next group on a system denial. App Groups are team-scoped;
   AltStore or free personal-team re-signing drops them.
   The C core uses `mremap_encrypted` (syscall 489, `cryptid=2`,
   `PROT_READ | MAP_PRIVATE`) with `O_RDONLY`, aligned mapping geometry,
   `F_ADDFILESIGS_RETURN` and guarded `PROT_EXEC`/`cryptid=1` fallbacks. It
   writes plaintext only to a separate scratch file, verifies `pages_ok ==
   pages_total && changed` with entropy and ARM64 code-word plausibility, and
   reports per-mode errno from the primary `cid2` attempt first. A physical
   device attempt reached the remap and was denied with `EPERM` (errno 1),
   `0/8` pages — `text_crypter_create` returning `kIOReturnNotPrivileged` or
   `vm_map_apple_protected` failing. EPERM/EACCES do not reveal the exact cause:
   documented possibilities are a mismatch between the download account and
   system Media & Purchases authorization, an app owned by another account or
   through Family Sharing, missing device-side license context, or FairPlay's
   path policy for the staged license. `ENOMEM` is neutral and is not evidence
   of an account problem. The structured failure UI marks uncertain causes as
   such, exposes a redacted environment/attempt diagnostic, and preserves the
   encrypted original for retry. Do not ask the user to share account
   identifiers.
   Local extraction is capped at 12 GiB expanded data and 200,000 archive
   entries, and rejects duplicate paths, to bound disk use and avoid ambiguous
   package contents from malformed or hostile IPA archives.
   The App Store login does not provide the OS Media & Purchases authorization.
6. Only a verified decrypted IPA can be installed as a LiveContainer guest,
   sent to Self-Signer for standalone device signing, or shared using the system
   share sheet. Guest installation keeps the decrypted IPA in `Documents/Decrypted`
   after success, cancellation or failure so it remains available to share or
   retry. If Self-Signer is not signed in or the paired device is not ready, the
   IPA appears as a queued item in the Self-Signer hub; the user resumes it
   after completing setup. The queued URL is transient and remains queued if
   the hub closes; the user can explicitly cancel it, while the decrypted IPA
   stays saved in Documents. Encrypted files are never presented as installable
   or shareable decrypted output.

The App Store Configurator session, Self-Signer Developer Portal session and
iOS system Media & Purchases authorization are three separate states. Store
and Developer Portal sessions use separate APIs, Keychain service names and
state directories; neither sign-in flow reuses the other's session. System
FairPlay depends on OS account authorization and device-side license context,
not a key retrieved by Store login. App Group access is a staging prerequisite,
not proof of system Store authorization. This
separation is between LiveContainer flows, not a security boundary against
guest code: LiveContainer runs guests in its host
process and does not sandbox them from host-held data.

The Store UI downloads the latest offer selected by Apple's current catalog; it
does not select historical versions.

## TestFlight

Discover keeps the TestFlight account independent of the Configurator and
Self-Signer sessions. The current native TestFlight flow requires a macOS Accounts Store session
for TestFlight. The ordinary Configurator session cannot create that session.
A catalog request lists joined apps. The native client selects an eligible
build by bundle ID. Availability and download authorization depend on Apple.
A public invitation opens in Apple's flow. Refresh after accepting it.
Opening a link does not prove enrollment.

## Native dependency and local build

The source package is `Vendor/LiveContainerStoreAuth`. Its generated
`Artifacts/apple_auth.xcframework` is ignored and built before `xcodebuild` in
`.github/workflows/build.yml`. A local Xcode build must first run:

```sh
python3 Scripts/StoreNative/build-native-appleauth.py \
  --work "$TMPDIR/LiveContainerNativeStoreSDK"
```

The repository builder creates arm64 iOS device and simulator slices for iOS
27 before `xcodebuild`. Build inputs and patch checksums are maintained beside
the builder under `Scripts/StoreNative/`.

## Acceptance status

Source and API review confirms a native no-JIT route exists. A source review is
not proof that Apple will continue accepting the private Store protocol or that
the exact LiveContainer signing setup works. Before describing the feature as
device-verified, check the GitHub Actions archive on the target iOS 27 device:

The first physical-device attempt confirmed the App Store download completed,
then system FairPlay remapping was denied with `EPERM` (errno 1), `0/8` pages.
The hardened flow probes writable App Groups, retries each group on denial,
tries the documented `cid2` and `cid1` modes with file-signature attachment,
replaces stale `.sinf` files, verifies plaintext plausibility, and surfaces a
redacted environment and per-mode diagnostic. EPERM/EACCES still do not
identify whether the cause is system account authorization, direct app
ownership, device-side license context, or iOS policy for the staged license
path. Creating the App Group staging directory only proves LiveContainer can
write there; it does not prove the FairPlay service can read the license from
that location. End-to-end decryption is not device-verified yet.

- Store sign-in, trusted-device 2FA, persistence after relaunch, sign-out and
  session expiry; confirm Self-Signer remains separate.
- Search, already-owned paid app, already-owned free app, automatic free-license
  retry, unowned paid app, selected request-country mismatch and region-limited listing.
- Progress, cancellation, retry, low storage, network failure and Store 2FA
  failure. Confirm failed downloads leave no `.appstore-*` metadata behind.
- Automatic system FairPlay after download; authorized and unauthorized
  Media & Purchases accounts; App Group available and missing from the
  installed profile; retry after fixing each prerequisite; encrypted-original
  retention, redaction, guest install, standalone signing and Share Sheet
  output.
- TestFlight invitation links with and without tester access continue to open
  Apple's own enrollment flow and never report a false download success.
