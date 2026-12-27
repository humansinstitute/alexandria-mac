#!/bin/bash
set -euo pipefail
app=${1:?Expected a staged Alexandria.app}
profile=${2:?Expected a Developer ID provisioning profile}
identity=${3:?Expected a Developer ID Application signing identity}
template="$(dirname "$0")/catalyst.plist"
bundle=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
[[ "$bundle" == com.wingmanbefree.alexandria ]] || exit 1
authorized=$(security cms -D -i "$profile" | python3 -c 'import plistlib,sys; print(plistlib.loads(sys.stdin.buffer.read())["Entitlements"]["com.apple.application-identifier"])')
team=${authorized%%.*}
[[ "$team" =~ ^[A-Z0-9]{10}$ && "$authorized" == "$team.$bundle" ]] || exit 1
entitlements=$(mktemp)
trap 'rm -f "$entitlements"' EXIT
sed "s/__TEAM_ID__/$team/g" "$template" > "$entitlements"
cp "$profile" "$app/Contents/embedded.provisionprofile"
codesign --force --options runtime --timestamp --entitlements "$entitlements" -s "$identity" "$app"
codesign --verify --deep --strict "$app"
