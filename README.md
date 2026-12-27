# Alexandria for iPhone and iPad

Native SwiftUI Alexandria for iOS/iPadOS 17+, with the pinned Readium Swift 3.9 EPUB navigator. Android Alexandria is the product and wire-protocol reference. This repository keeps application behavior in Alexandria and uses existing NStack storage, membership and private app-row APIs.

Import DRM-free EPUBs, a folder tree, an Alexandria manifest, or an authorized old channel library. Read offline with extracted covers, validated ISBN metadata, contents, bookmarks, editable notes and highlights. Appearance includes font, text size, line height, margins, justification, theme, publisher styles and scrolling; progress navigation uses the publication's actual positions. EPUB bytes and locators remain keyed by SHA-256, even when a valid ISBN connects discussion of different editions.

Create your own identity, import an existing nsec/secret hex, or connect a NIP-46 signer with its bunker URL in Settings. Each family member needs a separate identity. Local keys and remote signer transport sessions use the device-only Keychain. Secure backup guidance is available in Settings; never send a secret key to another family member. Account switching preserves separate local libraries, reading replicas and transfer queues. The original installed library stays in its original location. Library files are protected and excluded from device backup; keep a secure identity backup.

Connect through a signed workspace v3 QR/paste connection or HTTPS discovery. QR preview checks the canonical signed envelope, displayed service/workspace authority, advertised HTTPS transport, a fresh nonce-bound backend proof and exact current membership. App-space consent is separate. Workspace invite controls use the current NStack API: an authorized inviter records membership immediately; there is no invented second acceptance step. Workspace membership does not share a private library or grant access to unrelated channel content.

Social is optional and private by default. Use shelves, coarse reading activity, follows, encrypted groups, reviews and replies. Set up a NIP-17 inbox before receiving encrypted items. Private shares resolve explicit recipients and use individual NIP-59 gift wraps sent only to each recipient's inbox relays. Public items and selected passage highlights require explicit publication. The outbox retains signed events before sending, records relay acknowledgements and retries the same events; relay acceptance does not mean that a person has read them. See [the wire contracts](docs/contracts.md).

EPUB sharing always requires confirmation of the right to redistribute. Recipient sharing uploads a separate AES-256-GCM ciphertext copy; its key is delivered only in encrypted file messages. Public sharing uploads a separate plaintext copy and announces NIP-94 metadata. **Share a link** uploads a separate plaintext copy without a relay announcement: anyone with the URL can download it. Existing private-library objects are never published. Revocation stops this publication's URL and requests event deletion where applicable; downloaded copies and identical bytes published by others cannot be recalled. Selected public passages use NIP-84 and never contain the private locator or reading position.

Open **Reading progress → Reading positions** to jump to a device, the furthest page or your previous location. Each reader restores its own location. Choose **Jump** to follow a newer device or **Stay** to keep reading here. The v1 sync record keeps the last active `position` for older clients, adds `positions` keyed by stamp device, and preserves the highest known total progression in `furthest`.

Choose **Reset furthest to current location** and confirm to set a new high point without moving any device or changing the last active location. This works offline. Android and iOS compare the optional `furthestReset` stamp before progress, so old copies cannot restore the previous high point. Reading on another device advances the new high point once that reader supports resets and has synced the change.

Private positions, bookmarks, notes and unpublished highlights use Android-compatible signed, gzip/chunked NIP-44-to-self state rows. Social configuration is also signed and encrypted to self, with Android per-item merge rules. The app registration continues to request `app_rows.private_only`. Catalog/file privacy uses Tower ACLs, so Tower operators and workspace owners may access stored library files; recipient-shared plaintext is encrypted before upload. Signed API requests bind the exact URL, method and body, redirects are refused, and object-storage requests receive no Nostr authorization. Downloads verify metadata, bounded size, SHA-256 and EPUB structure; recipient downloads also verify GCM authentication and plaintext hash.

Transfer queues persist their source, state and prepared-object checkpoints before sending bytes, deduplicate pending work and expose cancellation/retry. Downloads show real received-byte progress when the server provides a size. iOS can suspend or terminate the app: foreground refresh/retry is required after interruption. The verified APIs do not promise multipart/byte-range upload resumption; retry reuses the prepared object and may restart the object's PUT. Failed and revoked publications remain visible for cleanup. No sample books or fixture identities are installed on physical devices.

## Platform and acceptance limits

Amber NIP-55 Android intents and Android's shared FIPS ContentProvider do not exist on iOS. This app supports local Keychain and NIP-46 signers plus explicitly advertised HTTPS connections. FIPS metadata can be verified, but an unavailable FIPS route never silently falls back to HTTPS.

Tests distinguish protocol fixtures from live service acceptance. The local TLS/WebSocket fixture exercises two independent identities, EPUB receipt/Readium opening, replies, private state, outsider rejection, revocation and remote signing. It is **not a production NStack account/membership test or live Android device round trip**. Production family acceptance requires verified identities and an authorized isolated workspace; a shared workspace alone grants no private-library access.

## Build and test

Install Xcode, the iOS platform/simulator runtime and XcodeGen. Run `xcodegen generate`, then:

```sh
xcodebuild -project Alexandria.xcodeproj -scheme Alexandria \
  -destination 'generic/platform=iOS' -derivedDataPath tmp/build \
  -skipPackagePluginValidation -allowProvisioningUpdates build
xcodebuild -project Alexandria.xcodeproj -scheme Alexandria \
  -destination 'platform=iOS Simulator,id=<owned-simulator-id>' \
  -derivedDataPath tmp/simulator -skipPackagePluginValidation test
```

Use normal simulator signing: Keychain tests require the application identity entitlements. Dependencies are pinned in `Package.resolved`. For device builds pass DEVELOPMENT_TEAM="$TEAM_ID" to xcodebuild with your authorized team ID. The reviewed secp256k1 source-generation plugin requires Xcode trust or the explicit validation flag above. No signing material is committed.

The public-domain Gutenberg EPUB is used only by tests and a DEBUG simulator-only import hook. UI tests create disposable identities on owned simulators, exercise readable chapters and explicit sharing consent, and capture screenshots. See [test fixture setup](Tests/Support/README.md) for the isolated TLS/WebSocket acceptance server.

Official API references: [Readium opening guide](https://github.com/readium/swift-toolkit/blob/3.9.0/docs/Guides/Open%20Publication.md), [SwiftUI integration](https://github.com/readium/swift-toolkit/blob/3.9.0/docs/Guides/Navigator/SwiftUI.md), [highlight guide](https://github.com/readium/swift-toolkit/blob/3.9.0/docs/Guides/Navigator/Highlights.md), [NIP-46](https://github.com/nostr-protocol/nips/blob/master/46.md), [Apple Keychain](https://developer.apple.com/documentation/security/keychain-services) and [VisionKit QR scanning](https://developer.apple.com/documentation/visionkit/datascannerviewcontroller).

## Mac Catalyst

Build the Alexandria scheme in Release for My Mac (Mac Catalyst) with Xcode. The Mac client uses the same private library as the phone clients. In Settings, connect the same identity on both devices. In NStack, paste the signed workspace connection or use HTTPS discovery and choose the same workspace. A shared workspace alone does not grant access to another identity’s library.

In Library, choose **Add EPUB** or drag DRM-free EPUB files from Finder onto the Library. Control-click each book and choose **Upload to private NStack library**. Keep the app open until transfers finish. On iPhone, choose **NStack → Refresh library and sync → Download**. On Android, open NStack and install the book from the private library. Check that the book opens before removing any originals.

### Managing a private collection on Mac

1. Check the workspace shown in Library. **Add EPUB**, **… → Import folder** (including subfolders) and Finder drops save readable EPUBs locally and start private uploads for just that selection. For older imports, open **NStack** and choose **Upload missing books…** under your connected workspace. Alexandria checks the current private catalog and shows the workspace ID and server. Select each book you want to send and confirm the count. It skips books with transfer history in another workspace or server. Older offline files may have no destination history. To choose individual files, select them again instead. Matching content reuses its local copy. Without a connection, books stay local until you connect and reselect them or explicitly upload them. If the workspace changes during selection, check the destination and try again. Mixed drops containing other file types are rejected together. A damaged EPUB does not stop a folder batch. Check the summary for duplicates and failures.
2. Right-click a book and choose **Edit title and authors**. Separate authors with semicolons. Saving changes the local catalog and leaves the EPUB bytes and reading positions intact.
3. Connect your private workspace. Search by title or author, then use **Upload shown** to confirm the matching set. Clear search to include the entire library. You can also right-click a single book to upload it. Keep Alexandria open while transfers run.
4. Dismiss Library notices with the × button. Dismissing a summary leaves jobs running. Check **NStack → Transfers** for details. Upload again to retry a failed or interrupted job, or to publish corrected metadata after the previous upload completes. A completed job can be checked again. Alexandria looks for the private row before allocating storage and verifies the catalog after writing. If verification fails, retry to check again and reuse the saved storage checkpoint. If a transfer is already running, wait until it finishes before publishing further edits.
5. On the other device use the same identity and workspace and refresh the private catalog. The existing private book record carries title, authors, filename, checksum, size and storage object ID. Browsing the catalog does not require downloading every EPUB. Cover images, series and shelf assignments are outside this book record.


### Checking Mac imports

With a signed build, choose a fresh local EPUB and click Open. Confirm the book opens after relaunch. Reopen the picker and click Cancel, then verify the book count stays unchanged. Repeat with a different EPUB dragged from Finder, then drop it again to check duplicate handling.

In diagnostics, match events by attempt ID. A picker attempt should reach `selected` before `opening`. The `cancelled` event records a UIKit delegate callback and cannot establish which button the user pressed. A Finder import starts with `drop` and uses the same reader and local storage. Check the signed app with `codesign -d --entitlements - Alexandria.app` for App Sandbox and user-selected read-only access.
