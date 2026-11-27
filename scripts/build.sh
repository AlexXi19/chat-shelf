#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ -n "${GOROOT:-}" ] && [ ! -d "$GOROOT" ]; then unset GOROOT; fi
case "${1:-}" in
    "") architectures=$(uname -m) ;;
    --universal) architectures="arm64 x86_64" ;;
    *) echo "Usage: $0 [--universal]" >&2; exit 2 ;;
esac
mkdir -p build
stage=$(mktemp -d "$PWD/build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Chat Shelf.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/Licenses"
cp Resources/Info.plist "$app/Contents/"
cp Collectors/codex_rollout.py Collectors/feed.py Collectors/remote.py Collectors/usage.py Collectors/tokens.py "$resources/"
cp Licenses/*.txt LICENSE "$resources/Licenses/"
plutil -lint "$app/Contents/Info.plist"
for architecture in $architectures; do
    case "$architecture" in
        arm64) go_arch=arm64 ;;
        x86_64) go_arch=amd64 ;;
        *) echo "Unsupported architecture: $architecture" >&2; exit 2 ;;
    esac
    swiftc -O -target "$architecture-apple-macosx14.0" Sources/*.swift -o "$stage/ChatShelf-$architecture"
    (cd receipts && GOOS=darwin GOARCH="$go_arch" CGO_ENABLED=0 go build -mod=readonly -trimpath -buildvcs=false -o "$stage/ClaudeReceipts-$architecture" .)
done
if [ "${1:-}" = --universal ]; then
    lipo -create "$stage"/ChatShelf-* -output "$app/Contents/MacOS/ChatShelf"
    lipo -create "$stage"/ClaudeReceipts-* -output "$resources/ClaudeReceipts"
else
    mv "$stage/ChatShelf-$architectures" "$app/Contents/MacOS/ChatShelf"
    mv "$stage/ClaudeReceipts-$architectures" "$resources/ClaudeReceipts"
fi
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
