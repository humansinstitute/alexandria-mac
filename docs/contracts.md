# Contract provenance

Android reference: `nstack-reader/README.md`, `docs/architecture.md`, `docs/manifest.md`, `docs/workspace-connection.md`, `docs/workspace-discovery.md`, `docs/social.md`, and live `sync/{ReadingState,StateEnvelope,SyncEngine}.kt`, `nstack/{AppSpace,TowerApi,Models}.kt`, `library/SpaceCatalog.kt`.

The registered public app identity is copied from Android `gradle.properties`; it is a namespace identifier and never a signing identity. Private rows use `<signer-pubkey-hex>.<sha256-or-device-id>` and are accepted only when private and signer-owned. The workspace's advertised `app_npub` is used for PG request context; Alexandria's own app npub selects its app rows. No channel namespace is substituted.

State schema is `org.wingman.alexandria.state`, version 1. Positions contain a stringified Readium locator plus progression and hybrid stamp. Bookmarks, notes and highlights are maps keyed by stable IDs. Local clock observes the maximum merged stamp. Delete stamps dominate older edits and clear note/highlight text. Merge handles each identity independently through a single locked-in account.

Envelope is kind 30078 with `d=org.wingman.alexandria.state.v1` and `encrypted=nip44`, authored and verified against the selected identity. Content is `{v:1,compression:"gzip",chunks:[...]}`. Gzip bytes are base64 encoded, split into at most 64 chunks of 60,000 ASCII characters, and individually NIP-44 encrypted to self. Signature/kind/tag/owner and schema are checked before accepting state. Decompression has a 32 MiB limit. No plaintext fallback exists.

Reviewed reusable crypto source comes from DeetsCore: Identity, KeyStore, Bech32, NIP44, NostrEvent. Keychain service and errors were renamed for Alexandria; no credentials or app data were copied. BIP-340 signing and ECDH use pinned swift-secp256k1 0.23.2. NIP-44 implementation uses CryptoKit HMAC and the existing reviewed ChaCha20 helper. Random secrets used in tests are public disposable fixtures, never user identities.

Equal-stamp conflict ties follow Android's declared-field serialization order, with deleted tombstones preferred first. Expanded cross-language canonical numeric/Unicode edge fixtures and live Android/Tower round trips remain required before asserting complete interoperability.

The NIP-44 test fixture is the first official `v2.valid.encrypt_decrypt` vector from https://github.com/paulmillr/nip44/blob/main/nip44.vectors.json (linked by the NIP-44 specification). Its keys are public test constants. The test checks published ciphertext and decryption, plus ECDH conversation-key derivation, rather than only a Swift round trip.

## Native family and social completion

The native social implementation follows current Android `social/{Models,Events,SocialStore,SocialEngine}.kt`, `nostr/Nip59.kt`, app-bound storage glue and the public `docs/social.md` contract. NIP-17/59 recipients are frozen per publication; no recipient list or private locator is published. NIP-22 review/reply roots, NIP-94 files, NIP-84 source-less highlights, NIP-02 follows and self-encrypted NIP-51 groups use the established application conventions. Private file bytes are AES-GCM ciphertext with the 16-byte tag appended (nonce separate), not CryptoKit's nonce-prefixed combined representation.

Social configuration retains Android field names and unknown fields. Envelope is signed kind 30078, `d=org.wingman.alexandria.social.v1`, `encrypted=nip44`, gzip/base64 and at most 32 encrypted chunks. Equal-stamp social merges follow the live Android Kotlin data-class string field order and UTF-16 comparison, rather than Swift Unicode comparison or sorted JSON. Reading state remains in its existing per-device collection; private social rows do not confer sharing access.

Workspace v3 fixtures are copied from Android's actual Tower/nostr-tools fixtures. Canonical JSON preserves insertion order, rejects duplicate keys/whitespace variants and validates exact field shape. Workspace authority is an opaque canonical 32-byte npub identifier; service/signer keys must be valid cryptographic keys. Native proof verification requires kind 30384 and the exact fresh nonce, signed request URL, service, workspace UUID, authority and expiry, then exact authorized list and `/me` membership checks. The current invite route is `POST /workspaces/:id/invites` with `invitee_npub`, `role=member`, `kind=human`; `membership_recorded` means access was recorded immediately. Authorization is NStack's `workspace.invite`, never native app-signing authority.

The application remains HTTPS-only for Tower. Android Amber intents and shared FIPS native consent are not portable iOS APIs. NIP-46 uses a separate temporary transport identity, kind-24133 NIP-44 RPC, explicit connect, `get_public_key`, exact returned event validation and device-only Keychain persistence. A signer refusing permission never causes a local key or plaintext fallback.

Library manifests use the Android schema and bounds. Drive `file_id` imports use current file metadata and the channel-ACL file-object route, rechecking the queued hash/object/size before download; raw object manifests use storage ACLs. Legacy browsing uses paginated scopes/channels and Drive tree endpoints with channel/parent filtering, bounded recursion and no raw S3 listing.

Current source contracts were also checked against local NStack typed routes and the latest local Wingman architecture v7 nested scene. No backend routes, SQL authority, namespace ACL expansion or service deployments are introduced by this client.

### One-time private collections

Social → Send a private collection freezes selected follows and the current local EPUBs. Each distinct SHA-256 is sent as a separate encrypted kind 15 with the same file transport as a single private EPUB. Inside each rumor, `["alexandria-batch", lowercaseUUID, "book" | "shelf" | "library", decimalCount]` identifies the snapshot. Each included membership adds `["alexandria-shelf", name]`. No reading state or source shelf identifiers travel with the file. Clients without collection support can still read individual EPUBs.

Shared with me groups by account, workspace, sender and batch, deduplicating by plaintext SHA-256. Legacy files appear individually. Save to device uses the ordinary verified importer. Copy to my NStack also registers independent private storage under the current identity and recreates the received memberships on private shelves. Retry after more files arrive. Shelf names are the only membership identifiers in this format, so identically named source shelves in one batch combine. Revocation cannot recall saved copies.

Mac sends at most 500 local EPUBs and 100 nonblank shelf names per EPUB. Names are limited to 80 UTF-16 units. Interrupted sends retain their original recipients, hashes and memberships. Resume unprepared files in the collection composer and retry individual prepared uploads in My shares. NStack copies use the durable library transfer queue. Reopen Shared with me and repeat Copy after an interrupted transfer to reconcile shelf membership.

Inbox refresh follows inclusive timestamp boundaries across up to 24 pages per relay, including responses cut short by the byte limit. A saturated timestamp, paging limit or feed eviction raises a warning in Shared with me. The shared feed retains at most 1,000 entries and 8 MiB. Profile photos are off until explicitly enabled in the composer.

## People and private sharing

Opening Social → People reads the signed follow list and public kind 0 metadata from configured relays. It does not sync private settings, retry deliveries, publish a follow or fetch profile pictures. Relays can see which keys are requested. Verified names are cached locally per identity, origin and workspace. Names are self-reported. Compare the full public key before sending.

Use Create a private group or open an existing group, search follows by name, npub or hex, and add or remove members before saving. Group edits grant no library access.

Connect NStack and refresh Social before sending. Choose Share library privately on a reader, check the single recipient and scope, then review and confirm redistribution rights. Whole library includes current local EPUBs and their shelf names. Empty shelves, remote-only files, notes, progress and future updates are excluded. The same private collection transport and limits apply on iPhone, iPad and Mac Catalyst.
