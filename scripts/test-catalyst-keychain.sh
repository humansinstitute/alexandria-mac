#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p tmp/docs/handoffs
work=$(mktemp -d tmp/docs/handoffs/keychain.XXXXXXXX)
app=$work/Fixture.app
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.wingmanbefree.alexandria</string>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
# Compile only the production store, with a fresh service and no app startup.
{
  echo 'import Security'
  echo 'import Foundation'
  sed -n '/^public enum AlexandriaError:/,/^}/p; /^public enum KeyStore {/,/^}/p' Sources/Core/Identity.swift |
    sed "s/com.wingmanbefree.alexandria/fixture.$(uuidgen)/g"
  cat <<'SWIFT'
let service = KeyStore.query("identity")[kSecAttrService as String] as? String
guard service?.hasPrefix("fixture.") == true else { exit(2) }
let key = String(repeating:"ab", count:32)
let account = "identity." + key
let value = Data(repeating:42, count:32)
do {
  if CommandLine.arguments.last == "save" {
    try KeyStore.write(value, account:account)
    try KeyStore.write(Data(repeating:43,count:32), account:"identity")
    try KeyStore.write(value, account:"identity")
    print("Saved and switched")
  } else {
    guard try KeyStore.read(account:"identity") == value,
          try KeyStore.read(account:account) == value,
          try KeyStore.knownPublicKeys() == [key] else { exit(3) }
    try KeyStore.delete(account:"identity")
    try KeyStore.delete(account:account)
    guard try KeyStore.read(account:account) == nil else { exit(4) }
    print("Relaunch, enumeration and deletion passed")
  }
} catch {
  print(error.localizedDescription)
  exit(1)
}
SWIFT
} > "$work/main.swift"
swiftc -target "$(uname -m)-apple-ios17.0-macabi" -F "$(xcrun --show-sdk-path)/System/iOSSupport/System/Library/Frameworks" "$work/main.swift" Sources/Core/Bech32.swift -o "$app/Contents/MacOS/Fixture"
bash scripts/sign-catalyst.sh "$app" "$1" "$2"
"$app/Contents/MacOS/Fixture" save
"$app/Contents/MacOS/Fixture" read
