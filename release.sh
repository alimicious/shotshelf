#!/bin/bash
# Builds a universal ShotShelf.app, zips it, and publishes it as a GitHub release
# tagged with the version in ./VERSION. Bump VERSION and commit before running. When the update signing
# key changes, publish that one release with --handover (see KEY_NAME below).
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(cat VERSION)
TAG="v$VERSION"
ZIP="build/ShotShelf-$VERSION.zip"

if [[ -n "$(git status --porcelain)" ]]; then
    echo "Commit your changes before releasing." >&2
    exit 1
fi
if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release $TAG already exists; bump VERSION first." >&2
    exit 1
fi
# Installed copies only accept updates signed with this key, which lives in this Mac's Keychain.
if ! security find-certificate -c "ShotShelf Code Signing" >/dev/null 2>&1; then
    echo "No \"ShotShelf Code Signing\" certificate in your Keychain; releases must be signed with it" \
         "so permissions carry over between versions." >&2
    exit 1
fi
KEY_NAME="ShotShelf update signing key 2"          # signs every release from 1.6.2 on
# Changing keys: installed copies only trust the key built into them, so the one release that builds in a
# new key is signed with the previous key instead. Publish that release with `./release.sh --handover`:
# the previous release's own app then checks its signature, exactly as an installed copy will.
PREVIOUS_KEY_NAME="ShotShelf update signing key"   # retired in 1.6.2
HANDOVER=false
[[ "${1:-}" == "--handover" ]] && HANDOVER=true
SIGNING_KEY="$KEY_NAME"
$HANDOVER && SIGNING_KEY="$PREVIOUS_KEY_NAME"
for name in "$KEY_NAME" "$SIGNING_KEY"; do
    if ! security find-generic-password -s "$name" >/dev/null 2>&1; then
        echo "No \"$name\" in your Keychain, so the update can't be signed." >&2
        exit 1
    fi
done

./build.sh --universal
# Read codesign's whole output before matching: piped into `grep -q`, which stops at the first
# match, codesign fails writing the rest and pipefail turns that into a refusal every time.
if [[ $(codesign -dv build/ShotShelf.app 2>&1) != *"flags="*"(runtime)"* ]]; then
    echo "The app isn't signed with the hardened runtime; not publishing." >&2
    exit 1
fi
rm -f "$ZIP"
# Leave out macOS file metadata (extended attributes) so the zip carries nothing about this Mac.
ditto -c -k --norsrc --noextattr --keepParent build/ShotShelf.app "$ZIP"
# The key goes in through stdin, so it never shows up in a command line or the process list.
security find-generic-password -s "$SIGNING_KEY" -w | build/ShotShelf.app/Contents/MacOS/ShotShelf --sign-update "$ZIP" > "$ZIP.sig"
if $HANDOVER; then
    WORK=$(mktemp -d)
    trap 'rm -rf "$WORK"' EXIT
    PREVIOUS_TAG=$(gh release view --json tagName --jq .tagName)
    gh release download "$PREVIOUS_TAG" --pattern "ShotShelf-*.zip" --dir "$WORK"
    ditto -x -k "$WORK"/ShotShelf-*.zip "$WORK"
    printf '%s accepts the update: ' "$PREVIOUS_TAG"
    "$WORK/ShotShelf.app/Contents/MacOS/ShotShelf" --verify-update "$ZIP" "$ZIP.sig"
    # And the new build must trust the new key, or the release after this one couldn't install.
    printf probe > "$WORK/probe"
    security find-generic-password -s "$KEY_NAME" -w | build/ShotShelf.app/Contents/MacOS/ShotShelf --sign-update "$WORK/probe" > "$WORK/probe.sig"
    printf '%s trusts the new key: ' "$VERSION"
    build/ShotShelf.app/Contents/MacOS/ShotShelf --verify-update "$WORK/probe" "$WORK/probe.sig"
else
    build/ShotShelf.app/Contents/MacOS/ShotShelf --verify-update "$ZIP" "$ZIP.sig"
fi

git push
gh release create "$TAG" "$ZIP" "$ZIP.sig" --target "$(git rev-parse HEAD)" --title "ShotShelf $VERSION" --notes-file - <<NOTES
A Liquid Glass menu bar shelf for your screenshots. Your newest shot shows up big with the six before it underneath: drag one into any app to share it, onto another shot to rearrange, or onto a folder chip to file it away.

- **Copy the image or the text in it** (read on your Mac with Apple's Vision), Quick Look, pin, share, or send to the Trash, with Undo.
- **Mark up** with arrows, boxes, highlights and text, or black out private bits, and save a copy.
- **Float a shot on screen** above your other windows, to refer to while you work.
- **Links, email addresses and QR codes** in a shot get a button to open or copy them.
- **Select several** with ⌘-click to copy, share, file, combine, drag or trash them together.
- **A pop-up after each capture** with the shot and its quick actions, right under the menu bar.
- **Redact private info** in one click, frame shots on a gradient for sharing, lift a photo's subject, and translate a shot's text, all on your Mac.
- **Screen recordings** on the shelf too: trim them, or save them as GIFs.
- **Tidy** also catches near-duplicate shots, and the capture bar grabs a window, the same area again, or waits 3 seconds first.
- **⌥⌘S** opens the shelf from anywhere, and you can record your own shortcuts for it and for jumping straight to search. Inside, arrows move, Space previews, ⌘C copies, ⌫ trashes, ⌘Z puts back and Esc closes.
- **Smart names:** new screenshots are renamed from their text and the app you were in, like "Xcode – Build Failed 20.02.png". You can turn this off in settings (the gear).
- **Search** every screenshot by the words inside it, then drag results onto the shelf or click the eye to see them bigger.
- **Small, Medium or Large** panel: bigger panels show bigger tiles and more of them.
- **Capture sizes:** save up to 20 sizes in the Spotlight-style bar under the shelf, then click one to capture exactly that area.
- **Tidy** sends unpinned shots from before today to the Trash, by hand or on a schedule.
- **New shots** flash in your menu bar: a fresh polaroid slides up and develops, and a count shows how many arrived.

## Install

1. Download **ShotShelf-$VERSION.zip** below and double-click it to unzip.
2. Drag **ShotShelf** into your **Applications** folder and open it.
3. macOS will say it can't verify the app, because it isn't notarized by Apple. Click **Done**, then open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**. You only need to do this once.
4. When ShotShelf asks to access your Desktop (or wherever your screenshots are saved), click **Allow**.

Then click the polaroid in your menu bar, or press ⌥⌘S.

Requires macOS 26 or later. Runs on Apple Silicon and Intel Macs. Everything stays on your Mac: ShotShelf only reads your screenshot folder, and its one network request is a daily check of GitHub for a newer version (you can turn it off in settings). Updates install from inside the app and are signed, so only genuine releases are accepted. Anything ShotShelf removes goes to the Trash, so it can always be put back.
NOTES
