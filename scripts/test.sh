#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ -n "${GOROOT:-}" ] && [ ! -d "$GOROOT" ]; then unset GOROOT; fi
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/home"
HOME="$scratch/home" /usr/bin/python3 -B -m unittest discover -s Tests -p 'test_*.py'
(cd receipts && go test -mod=readonly ./...)
swiftc -target "$(uname -m)-apple-macosx14.0" Sources/AntigravityNavigation.swift Sources/Activity.swift Sources/ChatShelf.swift Sources/OpenCode.swift Sources/PlanUsage.swift Sources/WorkspaceLayout.swift Sources/CodexRemoteComposer.swift Tests/main.swift -o "$scratch/model-tests"
"$scratch/model-tests"
