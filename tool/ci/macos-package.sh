#!/usr/bin/env bash
set -euo pipefail

app=$(find build/macos/Build/Products/Release -maxdepth 1 -name '*.app' -type d -print -quit)
test -n "$app"
scratch=$(mktemp -d)
keychain="$scratch/distribution.keychain-db"
pid=
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  if [[ -f "$keychain" ]]; then security delete-keychain "$keychain" || true; fi
  rm -rf "$scratch"
}
trap cleanup EXIT

package=dist/Sableen-macos-universal.zip
mkdir -p dist
if [[ ${MACOS_NOTARIZE:-false} == true ]]; then
  : "${MACOS_CERTIFICATE:?Set MACOS_CERTIFICATE to the base64 Developer ID Application PKCS#12}"
  : "${MACOS_CERTIFICATE_PASSWORD:?Set MACOS_CERTIFICATE_PASSWORD}"
  : "${MACOS_NOTARY_KEY:?Set MACOS_NOTARY_KEY to the base64 App Store Connect private key}"
  : "${MACOS_NOTARY_KEY_ID:?Set MACOS_NOTARY_KEY_ID}"
  : "${MACOS_NOTARY_ISSUER_ID:?Set MACOS_NOTARY_ISSUER_ID}"
  printf '%s' "$MACOS_CERTIFICATE" | base64 -D > "$scratch/distribution.p12"
  printf '%s' "$MACOS_NOTARY_KEY" | base64 -D > "$scratch/notary.p8"
  keychain_password=$(uuidgen)
  security create-keychain -p "$keychain_password" "$keychain"
  security unlock-keychain -p "$keychain_password" "$keychain"
  security import "$scratch/distribution.p12" -k "$keychain" -P "$MACOS_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain"
  identity=$(security find-identity -v -p codesigning "$keychain" | awk '/Developer ID Application:/ {print $2; exit}')
  test -n "$identity"
  while IFS= read -r -d '' item; do
    codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$identity" "$item"
  done < <(find "$app/Contents/Frameworks" -depth \( -type d -name '*.framework' -o -type f -name '*.dylib' \) -print0)
  codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$identity" \
    --entitlements macos/Runner/Release.entitlements "$app"
  ditto -c -k --keepParent "$app" "$scratch/notarize.zip"
  if ! xcrun notarytool submit "$scratch/notarize.zip" --key "$scratch/notary.p8" \
    --key-id "$MACOS_NOTARY_KEY_ID" --issuer "$MACOS_NOTARY_ISSUER_ID" \
    --wait --timeout 20m --output-format json > "$scratch/notary.json" ||
    [[ $(/usr/bin/plutil -extract status raw "$scratch/notary.json") != Accepted ]]; then
    cat "$scratch/notary.json"
    exit 1
  fi
  xcrun stapler staple "$app"
fi

# Archive Finder metadata, executable permissions and framework symlinks.
ditto -c -k --sequesterRsrc --keepParent "$app" "$package"
ditto -x -k "$package" "$scratch/Applications"
installed="$scratch/Applications/$(basename "$app")"
binary=$(/usr/bin/plutil -extract CFBundleExecutable raw "$installed/Contents/Info.plist")
xcrun lipo "$installed/Contents/MacOS/$binary" -verify_arch arm64 x86_64
codesign --verify --deep --strict "$installed"
if [[ ${MACOS_NOTARIZE:-false} == true ]]; then
  xcrun stapler validate "$installed"
  spctl --assess --type execute --verbose "$installed"
fi
assets=$(find "$installed" -name flutter_assets -type d -print -quit)
test -n "$assets"
sableen-ci verify-assets "$assets"
(cd "$scratch" && exec "$installed/Contents/MacOS/$binary") > "$scratch/launch.log" 2>&1 &
pid=$!
sleep 5
if ! kill -0 "$pid"; then
  cat "$scratch/launch.log"
  exit 1
fi
