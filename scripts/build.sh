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
local_signer="$HOME/Library/Application Support/Chat Shelf/signing"
if [ -z "${CODE_SIGN_IDENTITY:-}" ] && [ -d "$local_signer" ]; then
    fingerprint=$(/usr/bin/openssl x509 -in "$local_signer/cert.pem" -noout -sha1 -fingerprint | cut -d= -f2 | tr -d :)
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")
    requirement="identifier \"$bundle_id\" and certificate leaf = H\"$fingerprint\""
    csreq -r "=$requirement" -b "$stage/shelf.csreq"
    "$local_signer/rcodesign" sign --timestamp-url none --pem-file "$local_signer/key.pem" \
        --pem-file "$local_signer/cert.pem" --code-requirements-file "$stage/shelf.csreq" "$app"
    codesign --verify -R "=$requirement" "$app"
else
    identity=${CODE_SIGN_IDENTITY:--}
    codesign --force --sign "$identity" "$resources/ClaudeReceipts"
    codesign --force --sign "$identity" "$app"
fi
codesign --verify --deep --strict "$app"
# Replace the previous build only after the new bundle passes verification.
rm -rf "build/Chat Shelf.app"
mv "$app" "build/Chat Shelf.app"
echo "Built build/Chat Shelf.app"
