#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/TelegramPiP-tests.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 5 -target arm64-apple-macos14.0 -typecheck main.swift
for test in inputs lifecycle; do
    python3 "Tests/$test.py" > "$tmp/$test.swift"
    swiftc -swift-version 5 -target arm64-apple-macos14.0 "$tmp/$test.swift" -o "$tmp/$test"
    "$tmp/$test"
done
