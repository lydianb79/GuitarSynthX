#!/bin/bash
# Builds, signs, notarizes, zips and publishes a GuitarSynthX release in one go.
#
#   ./Packaging/make_release.sh            # build + notarize + zip + publish on GitHub
#   ./Packaging/make_release.sh --no-publish   # build + notarize + zip + notes only
#
# The version comes from CFBundleShortVersionString in Packaging/Info.plist and
# the release notes from the matching section of CHANGELOG.md. Publishing uses
# the GitHub CLI (`gh`) if it is installed and logged in; otherwise the notes
# are copied to the clipboard and the "new release" page opens in your browser.
#
# Needs a "Developer ID Application" certificate (override with SIGN_ID=...) and
# a notarytool keychain profile (default "notary", override with
# NOTARY_PROFILE=...), created once with:
#   xcrun notarytool store-credentials notary --apple-id <apple id> --team-id <team id>
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="lydianb79/GuitarSynthX"
PUBLISH=1
if [[ "${1:-}" == "--no-publish" ]]; then PUBLISH=0; fi

if [[ "$(uname)" != "Darwin" ]]; then
  echo "ERROR: releases have to be built on a Mac."; exit 1
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Packaging/Info.plist)
TAG="v${VERSION}"
echo "> Releasing GuitarSynthX ${TAG}"

# ---- release notes section from CHANGELOG.md
CHANGES=$(awk -v v="${VERSION}" '
  $0 ~ "^## \\[" v "\\]" { found = 1; next }
  found && /^## \[/       { exit }
  found                   { print }
' CHANGELOG.md)
if [[ -z "${CHANGES//[[:space:]]/}" ]]; then
  echo "ERROR: CHANGELOG.md has no section for [${VERSION}]. Add one first."; exit 1
fi

if [[ $PUBLISH -eq 1 ]] && command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  if gh release view "${TAG}" --repo "${REPO}" >/dev/null 2>&1; then
    echo "ERROR: release ${TAG} already exists on GitHub. Bump the version first."; exit 1
  fi
fi

# ---- signing certificate and notary credentials
SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ && !id { id = $2 } END { print id }')}"
if [[ -z "${SIGN_ID}" ]]; then
  echo "ERROR: no Developer ID Application certificate in your keychain."; exit 1
fi
export SIGN_ID
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
if ! xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>&1; then
  echo "ERROR: notarytool profile '${NOTARY_PROFILE}' doesn't work. See the top of this script."; exit 1
fi

# ---- build both architectures
./Packaging/build_app.sh

# ---- verify what we are about to ship
check_app() {
  local app="build/GuitarSynthX-$1.app" arch="$2"
  lipo "${app}/Contents/MacOS/GuitarSynthX" -verify_arch "${arch}" \
    || { echo "ERROR: ${app} is not ${arch}"; exit 1; }
  codesign --verify --strict "${app}" \
    || { echo "ERROR: ${app} has an invalid signature"; exit 1; }
  local v
  v=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${app}/Contents/Info.plist")
  [[ "${v}" == "${VERSION}" ]] || { echo "ERROR: ${app} reports version ${v}"; exit 1; }
  echo "OK: ${app} (${arch}, signed, version ${v})"
}
check_app AppleSilicon arm64
check_app Intel x86_64

# ---- notarize, then staple the ticket so the first launch also works offline
notarize_app() {
  local app="build/GuitarSynthX-$1.app" zip="build/notarize-$1.zip" result id
  echo "> ${app}"
  rm -f "${zip}"
  ditto -c -k --keepParent "${app}" "${zip}"
  result=$(xcrun notarytool submit "${zip}" --keychain-profile "${NOTARY_PROFILE}" --wait 2>&1) || true
  rm -f "${zip}"
  echo "${result}"
  if ! grep -q "status: Accepted" <<<"${result}"; then
    id=$(awk '/^ *id:/ && !id { id = $2 } END { print id }' <<<"${result}")
    if [[ -n "${id}" ]]; then
      xcrun notarytool log "${id}" --keychain-profile "${NOTARY_PROFILE}" || true
    fi
    echo "ERROR: ${app} was not notarized"; exit 1
  fi
  xcrun stapler staple "${app}"
  xcrun stapler validate "${app}"
  spctl --assess --type execute --verbose=2 "${app}"
}
# Both at once, each with its own log so the output doesn't get mixed up.
echo "> Notarizing both apps (usually takes a few minutes)..."
notarize_app AppleSilicon > build/notarize-AppleSilicon.log 2>&1 & PID_ARM=$!
notarize_app Intel > build/notarize-Intel.log 2>&1 & PID_INTEL=$!
NOTARIZED=1
wait "${PID_ARM}" || NOTARIZED=0
wait "${PID_INTEL}" || NOTARIZED=0
cat build/notarize-AppleSilicon.log build/notarize-Intel.log
if [[ $NOTARIZED -eq 0 ]]; then echo "ERROR: notarization failed, see above."; exit 1; fi

# ---- zip (ditto keeps the signature, ticket and permissions intact)
mkdir -p dist
ZIPS=()
for n in AppleSilicon Intel; do
  out="dist/GuitarSynthX-${TAG}-macOS-${n}.zip"
  rm -f "${out}"
  ditto -c -k --keepParent "build/GuitarSynthX-${n}.app" "${out}"
  ZIPS+=("${out}")
done

# ---- release notes
NOTES="dist/RELEASE_NOTES-${TAG}.md"
{
  echo "![GuitarSynthX](https://raw.githubusercontent.com/${REPO}/main/docs/screenshot.png)"
  echo
  echo "## What's new in ${VERSION}"
  echo "${CHANGES}"
  echo
  echo "## Downloads"
  echo
  echo "| File | For |"
  echo "|---|---|"
  echo "| \`GuitarSynthX-${TAG}-macOS-AppleSilicon.zip\` | Apple Silicon Macs (M1 and later), arm64 |"
  echo "| \`GuitarSynthX-${TAG}-macOS-Intel.zip\` | Intel Macs, x86_64 |"
  echo
  echo "Not sure which you have? Apple menu > About This Mac: \"Chip: Apple M...\" means Apple Silicon; \"Processor: Intel...\" means Intel."
  echo
  echo "**Requires macOS 13 Ventura or later.**"
  echo
  echo "## Installing"
  echo
  echo "1. Unzip and drag the app to your Applications folder."
  echo "2. Open the app. It is signed and notarized by Apple. If macOS asks whether to open an app downloaded from the internet, click **Open**."
  echo "3. Allow **microphone access** when asked. Without it the app can't hear your guitar."
  echo "4. Choose your audio interface in Audio Settings (Cmd-,). Using the same device for input and output gives the lowest latency."
  echo
  echo "Updating from an earlier version: replace the old app. Your settings and your own presets are kept."
  echo
  echo "## Checksums (SHA-256)"
  echo
  echo '```'
  (cd dist && shasum -a 256 "GuitarSynthX-${TAG}-macOS-AppleSilicon.zip" "GuitarSynthX-${TAG}-macOS-Intel.zip")
  echo '```'
} > "${NOTES}"
echo "OK: ${NOTES}"
ls -l "${ZIPS[@]}"

if [[ $PUBLISH -eq 0 ]]; then
  echo "Done (not published). Zips and notes are in dist/."; exit 0
fi

# ---- publish
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  gh release create "${TAG}" "${ZIPS[@]}" --repo "${REPO}" --target main \
    --title "GuitarSynthX ${TAG}" --notes-file "${NOTES}"
  echo "Published: https://github.com/${REPO}/releases/tag/${TAG}"
else
  pbcopy < "${NOTES}"
  echo
  echo "The GitHub CLI isn't installed or logged in, so publish in the browser:"
  echo "  1. The release page is opening now (tag ${TAG} and title are filled in)."
  echo "  2. Paste the release notes into the description: they are on your clipboard."
  echo "  3. Drag in the two zips from: $(pwd)/dist"
  echo "  4. Click Publish release."
  open "https://github.com/${REPO}/releases/new?tag=${TAG}&target=main&title=GuitarSynthX%20${TAG}"
  open dist
fi
