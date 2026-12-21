# Native App Store download flow

Discover's App Store section keeps public search separate from authenticated
download. Search uses the selected **browse region**. Downloads use a separate
native Store session and derive the request country from the session storefront.
Unknown IDs fall back to the saved request country or, on new sign-in, the device
region (US if unavailable). Check the country shown before confirming a license.
The setting does not change an Apple Account's region or purchase rights.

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
3. A normal download uses the account's existing Store entitlement. The user
   can separately request a free-app license. The native Store client checks the public
   catalog price for the request country and sends an explicit
   `price: "0"` request only if the price is exactly zero; LiveContainer does
   not call the paid-purchase operation. The request country is not verified
   against the authenticated session storefront, so the UI displays the request country for confirmation. The Agent
   also requires `confirm_free: true` separately from download consent. Apple's response determines whether the license was
   granted. Paid apps need an existing entitlement. If a normal download
   reports that a license is required, the UI offers the same separately
   confirmed free-license request.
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
   validation, LiveContainer automatically asks iOS system FairPlay to decrypt
   the package and writes a separate redacted IPA to `Documents/Decrypted/`.
   This requires the Apple Account that owns the app to be authorized in system
   Settings → Apple Account → Media & Purchases. The in-app Store session does
   not sign in to that system service. The installed signing profile must also
   grant a usable App Group; the service reads the effective signed
   entitlements, stages in a unique temporary directory with complete file
   protection, then removes that work directory. Apps granted the same App
   Group can access temporary staging files while processing. If authorization, signing
   capability or the system method is unavailable, the encrypted original is
   retained and the result explains the failure. Discover → Decrypt can retry
   the same local file after the user addresses the reported prerequisite.
   Local extraction is capped at 12 GiB expanded data and 200,000 archive
   entries, and rejects duplicate paths, to bound disk use and avoid ambiguous
   package contents from malformed or hostile IPA archives.
   The App Store login does not provide the OS Media & Purchases authorization.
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

The App Store Configurator session, Self-Signer Developer Portal session and
iOS system Media & Purchases authorization are three separate states. Store
and Developer Portal sessions use separate APIs, Keychain service names and
state directories; neither sign-in flow reuses the other's session. System
FairPlay depends on the OS account and signing-profile App Group, not a key
retrieved by Store login. This separation is between LiveContainer flows, not a
security boundary against guest code: LiveContainer runs guests in its host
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

- Store sign-in, trusted-device 2FA, persistence after relaunch, sign-out and
  session expiry; confirm Self-Signer remains separate.
- Search, already-owned paid app, already-owned free app, free-license request,
  unowned paid app, selected request-country mismatch and region-limited listing.
- Progress, cancellation, retry, low storage, network failure and Store 2FA
  failure. Confirm failed downloads leave no `.appstore-*` metadata behind.
- Automatic system FairPlay after download; authorized and unauthorized
  Media & Purchases accounts; App Group available and missing from the
  installed profile; retry after fixing each prerequisite; encrypted-original
  retention, redaction, guest install, standalone signing and Share Sheet
  output.
- TestFlight invitation links with and without tester access continue to open
  Apple's own enrollment flow and never report a false download success.
