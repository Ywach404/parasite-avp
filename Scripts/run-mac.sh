#!/bin/zsh
# Run the native macOS build from the user's own disc images.
#
#   PE1_DISC1=/path/to/Disc1.cue [PE1_DISC2=/path/to/Disc2.cue] Scripts/run-mac.sh [port flags...]
#
# The disc path is set by the person running it, every time. There is no
# default and no search: the images are not ours to assume. US discs only
# (SLUS-00662, SLUS-00668). Extra arguments go to the port unchanged, so
# --headless, --frame-limit N and --dump-frame PATH work as documented in
# its --help.
set -euo pipefail

root=${0:A:h:h}
bin=$root/.hostbuild/pe1-macos/parasite-eve-pc

[[ -x $bin ]] || { print -u2 "not built; run Scripts/build-mac.sh"; exit 1; }
[[ -n ${PE1_DISC1:-} ]] || { print -u2 "set PE1_DISC1 to your Disc 1 CUE, BIN or CHD"; exit 1; }
[[ -f $PE1_DISC1 ]] || { print -u2 "PE1_DISC1 not found: $PE1_DISC1"; exit 1; }

args=(--disc $PE1_DISC1)
if [[ -n ${PE1_DISC2:-} ]]; then
  [[ -f $PE1_DISC2 ]] || { print -u2 "PE1_DISC2 not found: $PE1_DISC2"; exit 1; }
  args+=(--disc2 $PE1_DISC2)
fi

exec $bin $args "$@"
