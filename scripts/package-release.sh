#!/bin/bash
# Builds a universal DirectStat.app and packs it into a drag-to-install disk
# image for a GitHub release.
# Usage: scripts/package-release.sh [1.2.0]   (default: the VERSION file)
# Output: dist/DirectStat-1.2.0.dmg, its .sha256, and build/release-notes.md
#
# Without these the result is ad-hoc signed, for testing only:
#   SIGN_ID=...          see build-app.sh
#   NOTARY_PROFILE=...   notarytool keychain profile, or all three of
#   NOTARY_KEY=...       path of the App Store Connect API key (.p8)
#   NOTARY_KEY_ID=...    its ID
#   NOTARY_ISSUER=...    its issuer
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(tr -d '[:space:]' < VERSION)}"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Version must look like 1.2.0, got: $VERSION" >&2
    exit 1
fi

SIGN_ID="${SIGN_ID:-}"
NOTARY=()
if [ -n "${NOTARY_PROFILE:-}" ]; then
    NOTARY=(--keychain-profile "$NOTARY_PROFILE")
elif [ -n "${NOTARY_KEY:-}" ]; then
    NOTARY=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
fi
if [ -n "$SIGN_ID" ] && [ ${#NOTARY[@]} -eq 0 ]; then
    echo "SIGN_ID is set, but nothing to notarize with. See the top of this script." >&2
    exit 1
fi

# Sends a file to Apple and waits for the answer: usually minutes, but the first
# time for an app it can take much longer. Shows Apple's log if refused.
notarize() {
    local answer id status
    answer="$(xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --timeout 90m --output-format json)"
    id="$(plutil -extract id raw - <<< "$answer")"
    status="$(plutil -extract status raw - <<< "$answer")"
    echo "Notarization of $(basename "$1"): $status"
    if [ "$status" != "Accepted" ]; then
        xcrun notarytool log "$id" "${NOTARY[@]}" >&2 || true
        return 1
    fi
}

VERSION="$VERSION" UNIVERSAL=1 SIGN_ID="${SIGN_ID:--}" ./scripts/build-app.sh

if [ -n "$SIGN_ID" ]; then
    # The app gets its own ticket, so it opens offline after it was copied out
    # of the disk image.
    ditto -c -k --keepParent build/DirectStat.app build/notarize.zip
    notarize build/notarize.zip
    rm build/notarize.zip
    xcrun stapler staple -q build/DirectStat.app
fi

rm -rf dist
mkdir -p dist
DMG="DirectStat-$VERSION.dmg"
STAGE="build/dmg"
RW="build/DirectStat-rw.dmg"

# The disk shows the app next to a shortcut to Applications: drag one onto the other.
rm -rf "$STAGE" "$RW"
mkdir -p "$STAGE"
ditto build/DirectStat.app "$STAGE/DirectStat.app"
ln -s /Applications "$STAGE/Applications"
cp Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"

# Build writable first to flag the disk as having a custom icon, then compress.
hdiutil create -quiet -volname "DirectStat" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$RW"
MOUNT="$(hdiutil attach -nobrowse -noautoopen "$RW" | awk -F'\t' '/\/Volumes\//{print $NF}')"
if command -v SetFile >/dev/null; then SetFile -a C "$MOUNT"; fi
hdiutil detach -quiet "$MOUNT"
hdiutil convert -quiet "$RW" -format UDZO -imagekey zlib-level=9 -o "dist/$DMG"
rm -rf "$STAGE" "$RW"
if [ -n "$SIGN_ID" ]; then
    codesign --force --timestamp --sign "$SIGN_ID" "dist/$DMG"
    notarize "dist/$DMG"
    xcrun stapler staple -q "dist/$DMG"
    # What a user's Mac will say about them.
    spctl --assess --type execute --verbose build/DirectStat.app
    spctl --assess --type open --context context:primary-signature --verbose "dist/$DMG"
    OPEN_STEP="Open DirectStat from Applications. It is signed and notarized by Apple."
else
    OPEN_STEP="Open DirectStat from Applications. This build isn't notarized, so macOS blocks the first launch:
   open **System Settings › Privacy & Security**, scroll down, and click **Open Anyway**."
fi
(cd dist && shasum -a 256 "$DMG" > "$DMG.sha256")

cat > build/release-notes.md <<EOF
## Install

1. Download **$DMG** below and open it.
2. Drag **DirectStat** onto the **Applications** folder next to it.
3. $OPEN_STEP
4. To scan every folder, turn on DirectStat in
   **System Settings › Privacy & Security › Full Disk Access**.

Requires macOS 15 or later. Runs natively on Apple Silicon and Intel.
EOF

echo "Packaged dist/$DMG"
cat "dist/$DMG.sha256"
