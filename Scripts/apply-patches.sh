#!/bin/zsh
# Apply this repo's patches to the bases, after Scripts/fetch-bases.sh.
# patches/<base>/NNNN-*.patch, in order; patches/psyz/ goes into the port's
# PsyZ submodule and patches/sdl/ into PsyZ's SDL submodule, each its own
# git repository. Each patch is listed in
# UPSTREAM.md with its reason. Idempotent: an applied patch is skipped.
#
#   Scripts/apply-patches.sh           apply what is not applied yet
#   Scripts/apply-patches.sh --reset   discard tracked edits in the bases
#                                      first (after a patch is revised, or
#                                      before moving a pin), then apply
#   Scripts/apply-patches.sh --unapply discard tracked edits and stop
#
# The bases carry nothing but these patches, so a reset loses nothing
# that is not in patches/.
set -euo pipefail

root=${0:A:h:h}
typeset -A dirs
dirs=(
  parasite-eve-pc $root/third_party/parasite-eve-pc
  psyz            $root/third_party/parasite-eve-pc/third_party/psyz
  sdl             $root/third_party/parasite-eve-pc/third_party/psyz/external/SDL
)

mode=${1:-}
if [[ $mode == --reset || $mode == --unapply ]]; then
  for base in sdl psyz parasite-eve-pc; do
    git -C $dirs[$base] checkout --quiet -- .
    print "reset    $base"
  done
  [[ $mode == --unapply ]] && exit 0
fi

for base in parasite-eve-pc psyz sdl; do
  dir=$dirs[$base]
  # A later patch may edit lines an earlier one added, and then the earlier
  # one no longer reverses alone. So first ask whether the whole stack
  # reverses as one stream (git undoes it last hunk first): then every
  # patch is in.
  stack=($root/patches/$base/*.patch(N))
  if (( ${#stack} )); then
    whole=$(mktemp)
    cat $stack > $whole
    if git -C $dir apply --reverse --check $whole 2>/dev/null; then
      rm -f $whole
      for patch in $stack; do print "applied  $base/${patch:t}"; done
      continue
    fi
    rm -f $whole
  fi
  for patch in $stack; do
    if git -C $dir apply --reverse --check $patch 2>/dev/null; then
      print "applied  $base/${patch:t}"
    elif git -C $dir apply --check $patch 2>/dev/null; then
      git -C $dir apply $patch
      print "applying $base/${patch:t}"
    else
      print -u2 "$base/${patch:t} neither applies nor is applied (revised?); run $0 --reset"
      exit 1
    fi
  done
done
