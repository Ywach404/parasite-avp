#!/bin/zsh
# Install the app on the headset, copy the user's discs into its Documents
# when they are missing or differ in size, and launch it detached.
#
#   XRDEVICE=<name or udid> PE1_DISC1=/path/Disc1.cue [PE1_DISC2=/path/Disc2.cue] Scripts/run-device.sh [port flags...]
#
# The device is named per run and never written into the repository. The
# files must carry these exact names ("Parasite Eve (USA) (Disc 1).cue"
# and its .bin), which the app looks for. The launch is detached:
# attaching a debugger breaks the visionOS compositor.
#
# The app's debugging log is off; DEVICECTL_CHILD_DIORAMA_LOG=1 in the
# environment turns it on for the run (read it with Scripts/device-log.sh).
set -euo pipefail

root=${0:A:h:h}
app=$root/.hostbuild/xros/pe1/RelWithDebInfo-xros/parasite-eve-pc.app
[[ -d $app ]] || { print -u2 "not built; run DIORAMA_TEAM=... Scripts/build-visionos.sh device"; exit 1; }
bundle=$(plutil -extract CFBundleIdentifier raw $app/Info.plist)
[[ -n ${XRDEVICE:-} ]] || { print -u2 "set XRDEVICE (xcrun devicectl list devices)"; exit 1; }
[[ -n ${PE1_DISC1:-} ]] || { print -u2 "set PE1_DISC1 to your Disc 1 CUE"; exit 1; }

xcrun devicectl device install app --device $XRDEVICE $app

# Exact names and sizes already in Documents, from devicectl's JSON.
listing=$(mktemp)
trap 'rm -f $listing' EXIT
xcrun devicectl device info files --device $XRDEVICE \
  --domain-type appDataContainer --domain-identifier $bundle \
  --subdirectory Documents --json-output $listing >/dev/null 2>&1 || true
remote_size() {
  python3 -I -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
for f in d.get("result",{}).get("files",[]):
    if f.get("name")==sys.argv[2]: print(f.get("metadata",{}).get("size",""))' $listing $1
}

n=0
for cue in ${PE1_DISC1} ${PE1_DISC2:-}; do
  (( ++n ))
  [[ -f $cue ]] || { print -u2 "not found: $cue"; exit 1; }
  [[ ${cue:t} == "Parasite Eve (USA) (Disc $n).cue" ]] || {
    print -u2 "${cue:t}: the app looks for \"Parasite Eve (USA) (Disc $n).cue\" (exact name)"; exit 1; }
  bin=${cue:r}.bin
  [[ -f $bin ]] || { print -u2 "no BIN beside $cue"; exit 1; }
  for f in $cue $bin; do
    if [[ $(remote_size ${f:t}) == $(stat -f %z $f) ]]; then
      print "on device: ${f:t}"
    else
      print "copying ${f:t} ($(( $(stat -f %z $f) / 1048576 )) MB)"
      xcrun devicectl device copy to --device $XRDEVICE --source $f \
        --destination Documents/${f:t} \
        --domain-type appDataContainer --domain-identifier $bundle >/dev/null
    fi
  done
done

xcrun devicectl device process launch --device $XRDEVICE --terminate-existing $bundle "$@"
