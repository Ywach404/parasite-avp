#!/bin/zsh
# Build the visionOS app from visionos/ (the port as a subproject).
#
#   Scripts/build-visionos.sh sim       visionOS Simulator, unsigned
#   Scripts/build-visionos.sh device    headset; needs DIORAMA_TEAM (signing team ID)
#                                       and DIORAMA_BUNDLE_ID (a bundle identifier of yours)
#
# Applies this repo's patches to the bases first. The app carries no game
# data: the user's discs are copied into its Documents on the device.
set -euo pipefail

root=${0:A:h:h}
kind=${1:-sim}
case $kind in
  sim)    sysroot=xrsimulator; out=$root/.hostbuild/xrsim; extra=(-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO) ;;
  device) sysroot=xros;        out=$root/.hostbuild/xros;  extra=()
          [[ -n ${DIORAMA_TEAM:-} ]] || { print -u2 "set DIORAMA_TEAM to the signing team ID"; exit 1; }
          [[ -n ${DIORAMA_BUNDLE_ID:-} ]] || { print -u2 "set DIORAMA_BUNDLE_ID to a bundle identifier of your own, such as com.yourname.parasite-avp"; exit 1; }
          extra=(-DDIORAMA_BUNDLE_IDENTIFIER=$DIORAMA_BUNDLE_ID) ;;
  *) print -u2 "usage: $0 sim|device"; exit 1 ;;
esac

$root/Scripts/apply-patches.sh
cmake -S $root/visionos -B $out -G Xcode -DCMAKE_SYSTEM_NAME=visionOS \
  -DCMAKE_OSX_SYSROOT=$sysroot -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 $extra
cmake --build $out --config RelWithDebInfo --target parasite-eve-pc -- -quiet -allowProvisioningUpdates

app=$out/pe1/RelWithDebInfo-$sysroot/parasite-eve-pc.app
# Fail closed: the app may hold only code, metadata and the compiled icon
# (Assets.car, made from visionos/Assets.xcassets). Anything else
# (disc images, saves, extracted or upscaled art, a stray file) refuses the
# build and deletes the app, so no older copy can be handed out instead.
stray=$(cd $app && find . ! -type d ! -path './_CodeSignature/*' \
  ! -name parasite-eve-pc ! -name Info.plist ! -name PkgInfo ! -name Assets.car \
  ! -name embedded.mobileprovision)
if [[ -n $stray ]]; then
  print -u2 "unexpected files inside the app, refusing:"; print -u2 $stray
  rm -rf $app
  exit 1
fi
print "built $app"
