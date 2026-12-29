#!/bin/bash
# Builds a signed, notarized disk image that runs on Apple Silicon and Intel:
#
#   ./Packaging/make_dmg.sh     # dist/GuitarSynthX-v<version>-macOS-Universal.dmg
#
# It needs the same certificate and notarytool profile as make_release.sh
# (override with SIGN_ID=... and NOTARY_PROFILE=...). It doesn't publish.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Packaging/Info.plist)
APP="build/GuitarSynthX-Universal.app"
DMG="dist/GuitarSynthX-v${VERSION}-macOS-Universal.dmg"

SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ && !id { id = $2 } END { print id }')}"
if [[ -z "${SIGN_ID}" ]]; then
  echo "ERROR: no Developer ID Application certificate in your keychain."; exit 1
fi
export SIGN_ID
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
if ! xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>&1; then
  echo "ERROR: notarytool profile '${NOTARY_PROFILE}' doesn't work. See the top of make_release.sh."; exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

notarize() {
  local result id
  echo "> Notarizing $(basename "$1")..."
  result=$(xcrun notarytool submit "$1" --keychain-profile "${NOTARY_PROFILE}" --wait 2>&1) || true
  echo "${result}"
  if ! grep -q "status: Accepted" <<<"${result}"; then
    id=$(awk '/^ *id:/ && !id { id = $2 } END { print id }' <<<"${result}")
    if [[ -n "${id}" ]]; then
      xcrun notarytool log "${id}" --keychain-profile "${NOTARY_PROFILE}" || true
    fi
    echo "ERROR: $1 was not notarized"; exit 1
  fi
}

./Packaging/build_app.sh all
for ARCH in arm64 x86_64; do
  lipo "${APP}/Contents/MacOS/GuitarSynthX" -verify_arch "${ARCH}" \
    || { echo "ERROR: ${APP} has no ${ARCH} code"; exit 1; }
done
codesign --verify --strict "${APP}"

# The app gets its own ticket, so it still opens offline once it has been
# copied out of the disk image.
ditto -c -k --keepParent "${APP}" "${WORK}/app.zip"
notarize "${WORK}/app.zip"
xcrun stapler staple "${APP}"

mkdir -p dist "${WORK}/dmg"
ditto "${APP}" "${WORK}/dmg/GuitarSynthX.app"
ln -s /Applications "${WORK}/dmg/Applications"
rm -f "${DMG}"
hdiutil create -quiet -volname "GuitarSynthX" -srcfolder "${WORK}/dmg" -fs HFS+ -format UDZO "${DMG}"
codesign --force --timestamp --sign "${SIGN_ID}" "${DMG}"
notarize "${DMG}"
xcrun stapler staple "${DMG}"
spctl --assess --type open --context context:primary-signature --verbose=2 "${DMG}"

echo "OK: ${DMG}"
(cd dist && shasum -a 256 "$(basename "${DMG}")")
