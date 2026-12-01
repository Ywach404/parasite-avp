#!/bin/zsh
# Build the native macOS port out of tree, into .hostbuild/pe1-macos.
# The base is built with no options beyond its README's. The headset
# patches (patches/, UPSTREAM.md) may be applied to the shared tree. Most
# are behind definitions only the headset build sets; two are not (the
# quick save request in the pe_quicksave mod, which nothing calls here,
# and SDL's offscreen Metal path), so this is the port with those two
# compiled in and unused.
#
# Configure downloads three source tarballs pinned by SHA-256 (cJSON,
# miniz, libwebp). It never touches game data, and the product carries
# none: the disc image is read at run time from a path the user gives.
set -euo pipefail

root=${0:A:h:h}
src=$root/third_party/parasite-eve-pc
out=$root/.hostbuild/pe1-macos

[[ -f $src/CMakeLists.txt ]] || { print -u2 "no base at $src; run Scripts/fetch-bases.sh"; exit 1; }

cmake -S $src -B $out -G Ninja -DBUILD_TESTING=OFF -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build $out
print "built $out/parasite-eve-pc"
