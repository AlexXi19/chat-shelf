#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Keep machine-specific development certificates out of release artifacts.
CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}" ./scripts/build.sh --universal
app="build/Chat Shelf.app"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
archive="Chat-Shelf-$version-macOS-universal.zip"
stage=$(mktemp -d "$PWD/build/package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$stage/$archive"
ditto -x -k "$stage/$archive" "$stage/verify"
copy="$stage/verify/Chat Shelf.app"
codesign --verify --deep --strict "$copy"
for executable in "$copy/Contents/MacOS/ChatShelf" "$copy/Contents/Resources/ClaudeReceipts"; do
    lipo -verify_arch arm64 x86_64 "$executable"
done
(cd "$stage" && shasum -a 256 "$archive" > "$archive.sha256")
mv "$stage/$archive" "$stage/$archive.sha256" build/
echo "Packaged build/$archive"
