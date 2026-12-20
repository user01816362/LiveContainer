# Native App Store download flow

Discover's App Store section keeps public search separate from authenticated
download. Search uses the selected **browse region**. Downloads use a separate
AppleAuth Configurator Store session and an account-country request setting.
That setting does not change an Apple Account's region or purchase rights.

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
   authenticated account-country offer and the downloaded IPA's own metadata.
3. A normal download uses the account's existing Store entitlement. The user
   can separately choose to acquire a free-app license. AppleAuth rechecks the
   current price and stops unless it is exactly zero; LiveContainer never
   submits a paid purchase. Paid apps need an existing entitlement.
4. The native AppleAuth `AppStoreIosClient` downloads the current eligible iOS
   offer, inserts Apple's SINF record, and validates app ID, bundle, platform,
   metadata, digest, size and ZIP CRCs. The downloader uses URLSession with
   cookie storage disabled, permits only HTTPS Apple CDN redirects, and exposes
   progress/cancellation. It does not use Go, Unicorn, TCI, WASM, JIT, jailbreak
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
   sheet. Encrypted files are never presented as installable or shareable
   decrypted output.

The Store UI downloads the latest offer selected by Apple's current catalog; it
does not select historical versions. TestFlight remains a separate Apple
invitation and eligibility flow; this work does not bypass enrollment or claim
to download arbitrary beta builds.

## Native dependency and local build

The source package is `Vendor/LiveContainerStoreAuth`. Its generated
`Artifacts/apple_auth.xcframework` is ignored and built before `xcodebuild` in
`.github/workflows/build.yml`. A local Xcode build must first run:

```sh
python3 Scripts/StoreNative/build-native-appleauth.py \
  --work "$TMPDIR/LiveContainerNativeStoreSDK"
```

The builder pins AppleAuth `98c862f7bebc8283a9b87f1578e703f0765dc81d`, libzip
`6f8a0cdd24a0dc6cce9dac4a7679da784ab124ea`, and LZFSE
`e634ca58b4821d9f3d560cdc6df5dec02ffc93fd`; local patch/input hashes are in
`Scripts/StoreNative/Upstream/README.md`. It builds arm64 iOS device and
simulator slices for iOS 27. The package carries the AppleAuth MIT license,
source attributions, and licenses for the dependencies used by this iOS build.

## Acceptance status

Source and API review confirms a native no-JIT route exists. A source review is
not proof that Apple will continue accepting the private Store protocol or that
the exact LiveContainer signing setup works. Before describing the feature as
device-verified, check the GitHub Actions archive on the target iOS 27 device:

- Store sign-in, trusted-device 2FA, persistence after relaunch, sign-out and
  session expiry; confirm Self-Signer remains separate.
- Search, already-owned paid app, already-owned free app, free-license request,
  unowned paid app, account-country mismatch and region-limited listing.
- Progress, cancellation, retry, low storage, network failure and Store 2FA
  failure. Confirm failed downloads leave no `.appstore-*` metadata behind.
- Encrypted-original retention, missing credential, matching credential,
  mismatched credential and redaction; then guest install, standalone signing
  and Share Sheet output.
- TestFlight invitation links with and without tester access continue to open
  Apple's own enrollment flow and never report a false download success.
