# FairPlay decryption attribution

LiveContainer's local FairPlay file decryptor is derived from the Swift
implementation in Re13orn/IPA-Decrypt, `apps/ios/App/FairPlay.swift`, at source
revision `036c51bbcfa12eca2f9b394339ed57fdc860085b`. That implementation credits
EthanArbuckle/fairplay-decrypt for its underlying algorithm. The applicable
GPL-3.0-only license text is included as `IPA-Decrypt-GPL-3.0.txt`.

LiveContainer's Swift implementation has been reorganized into an isolated
Store/Decrypt module and adapted to use LiveContainer's archive writer,
credential store, progress reporting, cancellation and account-data redaction.
