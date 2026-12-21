# Third-party notices

The bundled copy of this file and the license texts are available in Discover
→ App Store account → Open-source licenses.

The GrandSlam SRP implementation was adapted from a C++ port of blacktop/ipsw
and ipatool. Its upstream license is retained below.
GrandSlam/SMS, Mac Store and TestFlight compatibility changes were adapted from
Re13orn/IPA-Decrypt's MIT-licensed AppleAuth snapshot and `apple-auth-login.patch`
at `fef2e6c` (upstream AppleAuth baseline `98c862f7`). The snapshot retains this
project's MIT license. SMS recovery and the C ABI were adapted for this SDK.
The ADI implementation includes recovered protocol formulas and fixed algorithm
parameters. Upstream's optional host curl transport embeds Apple's public Root
CA and Root CA G3 as supplemental trust anchors. That host transport is not
compiled into this iOS build: iOS uses Foundation URLSession and system trust.
Their source URLs and SHA-256 fingerprints are recorded in
`CERTIFICATE_PROVENANCE.md` for upstream provenance.

The iOS static framework uses dependencies under their respective licenses;
license texts are provided in `Licenses/`:

- Mbed TLS: Apache-2.0 or GPL-2.0-or-later (used under Apache-2.0).
- nlohmann/json: MIT.
- App Store archive validation: libzip (BSD-3-Clause) and zlib (Zlib).
- LZFSE (BSD-3-Clause), pinned at
  `e634ca58b4821d9f3d560cdc6df5dec02ffc93fd`.

The iOS build uses Apple's CoreFoundation property-list support and does not
link libcurl or libplist. TestFlight networking is not exposed by LiveContainer.

LiveContainer's app-local FairPlay decryptor is derived from Re13orn/IPA-Decrypt
revision `036c51bbcfa12eca2f9b394339ed57fdc860085b`, which credits
EthanArbuckle/fairplay-decrypt. Its GPL-3.0-only license text and adaptation
notice are bundled under `Resources/OpenSourceLicenses/` and shown in Discover
→ App Store account → Open-source licenses.

## ipsw / ipatool

MIT License

Copyright (c) 2018-2026 blacktop

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
