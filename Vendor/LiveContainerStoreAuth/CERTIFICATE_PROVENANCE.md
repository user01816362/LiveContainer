# Upstream certificate provenance

The pinned AppleAuth source contains two Apple root certificates in its optional
host `curl` transport. LiveContainer disables that transport and compiles the
native iOS URLSession transport, so these certificate bytes are not included in
the LiveContainer iOS binary.

| Certificate | Apple source | SHA-256 of DER |
| --- | --- | --- |
| Apple Root CA | https://www.apple.com/certificateauthority/AppleRootCA.cer | `b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024` |
| Apple Root CA G3 | https://www.apple.com/certificateauthority/AppleRootCA-G3.cer | `63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179` |

The fingerprints were computed from the DER constants in the pinned AppleAuth
`src/client/transport.cpp` at revision
`98c862f7bebc8283a9b87f1578e703f0765dc81d`.
