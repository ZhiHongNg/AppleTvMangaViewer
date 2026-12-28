#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
work=$(mktemp -d)
trap 'rm -f "$work/checks"; rmdir "$work"' EXIT
xcrun swiftc -D CHECKS Reader/{Library,ReaderExtras,Companion,Studio,NetworkLibrary,Gallery,Pages,ReadingLayout,ReadingProgress,SyncManifest,EPUBImport}.swift Tests/main.swift -o "$work/checks"
"$work/checks"
