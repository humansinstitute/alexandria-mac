# Isolated family protocol fixture

`family-server.ts` is a disposable test implementation of the selected HTTPS storage/private-row contracts and Nostr relay/signer protocols. It is not NStack, and passing it does not establish production membership, app registration, deployed storage capability or Android device acceptance.

Use Bun and an installed `nostr-tools` package. Generate a short-lived localhost TLS certificate under an ignored directory, trust it only on task-owned simulators using `simctl keychain <simulator> add-root-cert <certificate>`, then run:

```sh
bun Tests/Support/family-server.ts <certificate.pem> <key.pem> 18443 <nostr-tools-package-path>
```

`FamilyAcceptanceTests` uses the fixed isolated endpoint `https://localhost:18443`. It checks the fixture health marker before enrollment. No production endpoints or existing identities are used. Missing fixture service causes an explicit skip, which must not be reported as acceptance success.

The server generates disposable signer keys in memory, keeps objects/events only in memory, and enrolls only random test public keys. Its remote signer transport and actual user keys differ. It also implements deliberate signed-template tampering and independent nostr-tools gift-wrap decoding. Stop the exact fixture process and remove owned disposable build/runtime outputs after testing; preserve required evidence and release artifacts.
