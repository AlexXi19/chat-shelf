#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ -n "${GOROOT:-}" ] && [ ! -d "$GOROOT" ]; then unset GOROOT; fi
mkdir -p build
stage=$(mktemp -d "$PWD/build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Chat Shelf.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/Licenses"
cp Resources/Info.plist "$app/Contents/"
cp Collectors/feed.py Collectors/remote.py "$resources/"
cp Licenses/*.txt LICENSE "$resources/Licenses/"
plutil -lint "$app/Contents/Info.plist"
swiftc -O -target "$(uname -m)-apple-macosx14.0" Sources/*.swift -o "$app/Contents/MacOS/ChatShelf"
(cd receipts && CGO_ENABLED=0 go build -mod=readonly -trimpath -buildvcs=false -o "$resources/ClaudeReceipts" .)
identity=${CODE_SIGN_IDENTITY:--}
codesign --force --sign "$identity" "$resources/ClaudeReceipts"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
# Replace the previous build only after the new bundle passes verification.
rm -rf "build/Chat Shelf.app"
mv "$app" "build/Chat Shelf.app"
echo "Built build/Chat Shelf.app"
