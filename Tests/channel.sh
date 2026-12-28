#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
work=$(mktemp -d)
trap 'rm -f "$work/Channel.swift" "$work/checks"; rmdir "$work"' EXIT
cat Reader/Pages.swift Tests/ChannelChecks.swift > "$work/Channel.swift"
xcrun swiftc -D CHECKS -parse-as-library Reader/{Library,ReaderExtras,Companion,Studio,Gallery,NetworkLibrary,ReadingLayout,ReadingProgress,SyncManifest,EPUBImport}.swift "$work/Channel.swift" -o "$work/checks"
"$work/checks"
