# Native Store build inputs

AppleAuth [v0.1.5](https://github.com/apple-auth/apple-auth/releases/tag/v0.1.5) supplies the C++ client and Swift wrappers. The builder pins the exact release commit and libzip 1.12.1. Local patches add a typed license error, a validation marker for the iOS download response, and safe diagnostics when Apple does not confirm a free-app license.

`apple-auth-ios-login.patch` SHA-256 is `5acd8a8cd0642d84ddc99ca0d90e94a6695182fd1f42892b334a76ecb055505b`.

`store-license-diagnostics.patch` SHA-256 is `822c5eab4304e428a2d9ec9f79cf926fd54d4b2b6ba4c4038b6891b8826d63db`.

Local Swift changes cover ephemeral HTTP storage, CDN restrictions, transfer progress, cancellation, error mapping and bundled notices. The build probes the framework headers for each SDK.
