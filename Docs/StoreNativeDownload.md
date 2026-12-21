# Native App Store download flow

Discover's App Store section keeps public search separate from authenticated
download. Search uses the selected **browse region**. Downloads use a separate
AppleAuth Configurator Store session and a user-selected **Store request
country**. AppleAuth carries that country separately from the session's raw
storefront value; LiveContainer does not authoritatively verify they match.
The setting does not change an Apple Account's region or purchase rights.

## Flow and boundaries

1. The user signs in from Discover → App Store account. The Store password is
   transient; six-digit verification codes are transient. A Configurator
   session is stored in a device-only Keychain item. AppleAuth identity/ADI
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
3. A normal download uses the account's existing Store entitlement. The user
   can separately request a free-app license. AppleAuth checks the public
   catalog price for the selected request country and sends an explicit
   `price: "0"` request only if the price is exactly zero; LiveContainer does
   not call the paid-purchase operation. The request country is not verified
   against the authenticated session storefront, so the UI displays the selected country for confirmation. The Agent
   also requires `confirm_free: true` separately from download consent. Apple's response determines whether the license was
   granted. Paid apps need an existing entitlement. If a normal download
   reports that a license is required, the UI offers the same separately
   confirmed free-license request.
4. The native AppleAuth `AppStoreIosClient` downloads the current eligible iOS
   offer, inserts Apple's SINF record, and validates app ID, bundle, platform,
   metadata, digest, size and ZIP CRCs. The downloader uses URLSession with
   cookie storage disabled, permits only HTTPS Apple CDN redirects, and exposes
   transfer progress/cancellation. After bytes arrive, AppleAuth synchronously
   validates and prepares the package; cancellation during that stage is
   honored before LiveContainer publishes the IPA, but the user may wait for
   validation to finish. It does not use Go, Unicorn, TCI, WASM, JIT, jailbreak
   entitlements or a companion Mac.
5. The encrypted original is retained in `Documents/StoreDownloads/`. If a
   matching imported 16-byte FairPlay credential exists, LiveContainer tries
   the existing local decryptor and writes a separate redacted output to
   `Documents/Decrypted/`. The original remains available if decryption fails.
   Local extraction is capped at 12 GiB expanded data and 200,000 archive
   entries, and rejects duplicate paths, to bound disk use and avoid ambiguous
   package contents from malformed or hostile IPA archives.
   Store login does not mint this credential; the same Apple Account does not
   guarantee that a credential matches the IPA's SINF selectors.
6. A decrypted IPA can be installed as a LiveContainer guest, sent to
   Self-Signer for standalone device signing, or shared using the system share
   sheet. Guest installation keeps the decrypted IPA in `Documents/Decrypted`
   after success, cancellation or failure so it remains available to share or
   retry. If Self-Signer is not signed in or the paired device is not ready, the
   IPA appears as a queued item in the Self-Signer hub; the user resumes it
   after completing setup. The queued URL is transient and remains queued if
   the hub closes; the user can explicitly cancel it, while the decrypted IPA
   stays saved in Documents. Encrypted files are never presented as installable
   or shareable decrypted output.

Store and Developer Portal sessions use separate APIs, Keychain service names
and state directories, and neither sign-in flow reuses the other's session.
This is separation between LiveContainer flows, not a security boundary against
guest code: LiveContainer runs guests in its host process and does not sandbox
them from host-held data.

The Store UI downloads the latest offer selected by Apple's current catalog; it
does not select historical versions.

## TestFlight

Discover keeps the TestFlight account independent of the Configurator and
Self-Signer sessions. AppleAuth v0.1.5 requires a macOS Accounts Store session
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

The builder pins AppleAuth v0.1.5 `e262cd68a79be35258e85d859918bbdb5cdfe745`, libzip 1.12.1
`8e037534ccd62f444abbe4ce265443ee74bbfeb3`, and LZFSE
`e634ca58b4821d9f3d560cdc6df5dec02ffc93fd`; local patch/input hashes are in
`Scripts/StoreNative/Upstream/README.md`. It builds arm64 iOS device and
simulator slices for iOS 27. The package carries the AppleAuth MIT license,
source attributions, and licenses for the dependencies used by this iOS build.
The complete third-party notices and license texts, including the local
FairPlay decryptor's GPL-3.0 attribution, are bundled as a Swift-package
resource and are available from Discover → App Store account → Open-source
licenses.

## Acceptance status

Source and API review confirms a native no-JIT route exists. A source review is
not proof that Apple will continue accepting the private Store protocol or that
the exact LiveContainer signing setup works. Before describing the feature as
device-verified, check the GitHub Actions archive on the target iOS 27 device:

- Store sign-in, trusted-device 2FA, persistence after relaunch, sign-out and
  session expiry; confirm Self-Signer remains separate.
- Search, already-owned paid app, already-owned free app, free-license request,
  unowned paid app, selected request-country mismatch and region-limited listing.
- Progress, cancellation, retry, low storage, network failure and Store 2FA
  failure. Confirm failed downloads leave no `.appstore-*` metadata behind.
- Encrypted-original retention, missing credential, matching credential,
  mismatched credential and redaction; then guest install, standalone signing
  and Share Sheet output.
- TestFlight invitation links with and without tester access continue to open
  Apple's own enrollment flow and never report a false download success.
