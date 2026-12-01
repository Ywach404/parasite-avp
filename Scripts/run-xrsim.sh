#!/bin/zsh
# Install and launch the app in a visionOS Simulator, console attached.
#
#   PE1_DISC1=/path/Disc1.cue [PE1_DISC2=/path/Disc2.cue] [XRSIM=<udid>] Scripts/run-xrsim.sh [port flags...]
#
# The discs are copied into the app's Documents in the simulator, beside
# their BIN files, under these exact names, which the app looks for.
# Paths are given per run; nothing is searched for.
set -euo pipefail

root=${0:A:h:h}
app=$root/.hostbuild/xrsim/pe1/RelWithDebInfo-xrsimulator/parasite-eve-pc.app
[[ -d $app ]] || { print -u2 "not built; run Scripts/build-visionos.sh sim"; exit 1; }
bundle=$(plutil -extract CFBundleIdentifier raw $app/Info.plist)
[[ -n ${PE1_DISC1:-} ]] || { print -u2 "set PE1_DISC1 to your Disc 1 CUE"; exit 1; }

sim=${XRSIM:-$(xcrun simctl list devices available | awk -F '[()]' '/Apple Vision Pro/ {print $2; exit}')}
[[ -n $sim ]] || { print -u2 "no visionOS simulator; set XRSIM"; exit 1; }
xcrun simctl boot $sim 2>/dev/null || true
open "$(xcode-select -p)/Applications/Simulator.app" 2>/dev/null || true
xcrun simctl install $sim $app

docs=$(xcrun simctl get_app_container $sim $bundle data)/Documents
mkdir -p $docs
n=0
for cue in ${PE1_DISC1} ${PE1_DISC2:-}; do
  (( ++n ))
  [[ -f $cue ]] || { print -u2 "not found: $cue"; exit 1; }
  [[ ${cue:t} == "Parasite Eve (USA) (Disc $n).cue" ]] || {
    print -u2 "${cue:t}: the app looks for \"Parasite Eve (USA) (Disc $n).cue\" (exact name)"; exit 1; }
  bin=${cue:r}.bin
  [[ -f $bin ]] || { print -u2 "no BIN beside $cue"; exit 1; }
  for f in $cue $bin; do
    # Recopy unless the same size is already there (an interrupted copy is not).
    [[ -f $docs/${f:t} && $(stat -f %z $docs/${f:t}) == $(stat -f %z $f) ]] || cp $f $docs/
  done
done

# The app logs to a file unless told to keep the console.
SIMCTL_CHILD_DIORAMA_CONSOLE=1 xcrun simctl launch --console-pty --terminate-running-process $sim $bundle "$@"
