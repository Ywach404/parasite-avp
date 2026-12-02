#!/usr/bin/env bash
# Rebuild the app icon's three layers and media/icon.png.
#
#   tools/icon/make-icon.sh APPLE.png MARK.png
#
# APPLE is the apple silhouette the author's visionOS apps share (black on
# transparent, 1024 square, apple and leaf at their place). MARK is the
# "PE" mark on a transparent background. Both stay outside the repository;
# only the layers made from them are committed, so this only needs running
# when the art changes. Uses the system's Swift and CoreGraphics, nothing
# to install. What it writes is listed at the top of make-icon.swift.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ $# -eq 2 && -f "$1" && -f "$2" ]] || { echo "usage: tools/icon/make-icon.sh APPLE.png MARK.png" >&2; exit 2; }
mkdir -p .hostbuild/icon
xcrun swiftc -O tools/icon/make-icon.swift -o .hostbuild/icon/make-icon
.hostbuild/icon/make-icon "$1" "$2"
