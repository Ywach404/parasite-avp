#!/bin/zsh
# Print the last run's log from the headset (the app writes it beside its
# settings, since a detached launch has no console).
#   XRDEVICE=<name or udid> Scripts/device-log.sh
set -euo pipefail
root=${0:A:h:h}
[[ -n ${XRDEVICE:-} ]] || { print -u2 "set XRDEVICE"; exit 1; }
app=$root/.hostbuild/xros/pe1/RelWithDebInfo-xros/parasite-eve-pc.app
bundle=$(plutil -extract CFBundleIdentifier raw $app/Info.plist)
tmp=$(mktemp -d)
trap 'rm -rf $tmp' EXIT
xcrun devicectl device copy from --device $XRDEVICE \
  --domain-type appDataContainer --domain-identifier $bundle \
  --source "Library/Application Support/pe1/last-run.log" --destination $tmp/last-run.log >/dev/null
cat $tmp/last-run.log
