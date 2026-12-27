# Mac Catalyst distribution

Catalyst uses the data protection Keychain. A Developer ID signature with only sandbox permissions causes Keychain writes to fail with errSecMissingEntitlement (-34018). Preserve the bundle ID, team, default application access group and existing service and account names. No data migration is needed.

Build Release for generic Mac Catalyst with both arm64 and x86_64. Stage a copy of the app. Obtain a matching Developer ID provisioning profile and Developer ID Application signing identity for the team. Keep both outside source control. The signing script fills the entitlement template from the profile. Verify the profile belongs to the original team before distributing an update.

Set TEAM_ID, PROFILE and SIGNING_IDENTITY in your local shell. Use a clean checkout and an empty private build directory. From the repository root on an unlocked Mac, build with a local team override.

```sh
xcodebuild -project Alexandria.xcodeproj -scheme Alexandria -configuration Release \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath "$PWD/tmp/catalyst" DEVELOPMENT_TEAM="$TEAM_ID" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build
```

Inspect the complete staged bundle, including embedded frameworks, for absolute home paths before distribution. Rebuild any affected dependency with path mapping or in a neutral build environment. Sign embedded code inside out before signing the staged app. Set STAGE to the directory containing the staged copy.

```sh
scripts/test-catalyst-keychain.sh "$PROFILE" "$SIGNING_IDENTITY"
scripts/sign-catalyst.sh "$STAGE/Alexandria.app" "$PROFILE" "$SIGNING_IDENTITY"
```

The regression fixture compiles the KeyStore implementation with a unique synthetic service, signs with the release entitlements and runs two processes. It checks add, update, relaunch, read, enumeration and deletion. It never launches the library. A locked screen can return errSecInteractionNotAllowed (-25308) because identities require WhenUnlockedThisDeviceOnly. Unlock and repeat the test.

Check the staged app's version and architectures, create and sign the DMG, submit it for notarization, then staple and validate the accepted ticket. Verify Gatekeeper for both the disk image and app. Hash the stapled image and compare the private download byte for byte.

## EPUB import smoke test

Use an unlocked Mac with a disposable account and library. Record the build, panel action, final banner, book count and transfer count for each step. Wait for the panel to close and verify that the final banner remains visible.

1. Choose Add EPUB, then Cancel. Expect “EPUB selection cancelled.” with no changes.
2. Choose Add EPUB, select a DRM-free fixture outside the sandbox and click Open. Expect “Added”, one saved book and no upload.
3. Open a renamed copy in a separate selection. Expect “Already in library”, one saved book and no upload. Cancel a fresh panel and check the count again.
4. Quit, move both source files and relaunch. Open the saved book and check its contents.
5. In a disposable connected workspace, explicitly upload the book and verify completion and private catalog registration. Select the same EPUB again and then a different fixture. Expect duplicate and added reports respectively, with no new automatic upload.

The Catalyst tests testPickerCallbackOrdering and testPickerSeparateSelections invoke the delegate directly. testPickerBatchAndReopen covers mixed selections and testFolderToFailedUploadAndCatalogRetry uses a simulated transport. Record native panel and live workspace results separately.

## Mac diagnostics from build 11

Open Settings → Diagnostics and refresh after reproducing an issue. The view shows the latest 60 events and the resolved log directory. For an already authorized local reader, the sandbox location under the signed app's current bundle ID is

    ~/Library/Containers/com.wingmanbefree.alexandria/Data/Library/Logs/Alexandria/

Read previous.jsonl then events.jsonl (64 KiB each). Either may be absent. Use the location shown in Settings if the system maps the container differently. If access is denied, use Copy report or Export report in the app. No permissions need changing. Clear logs removes both generations, leaving existing exports and clipboard copies alone.

Each line carries UTC time, version components, build, random attempt UUID and an event, with an optional HTTP status. Group by attempt. A tap can reach presenting without a presentation completion. Callback events describe what the delegate received. A stale event indicates a callback or deferred dismissal that lost ownership. Unscoped means no security scope was acquired. Check readability and subsequent import events before concluding access failed. Each separately queued transfer or retry starts its own attempt. Local imports do not automatically upload.

For release checks, select a sample EPUB, select a renamed copy, cancel a third panel, and verify saved, duplicate and cancelled under distinct attempts. Check that the exported text matches the copied snapshot, clear, refresh and reopen. Never add paths, titles, stable identifiers, credentials, payloads or error descriptions to the event schema.
