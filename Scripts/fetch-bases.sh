#!/bin/zsh
# Clone the bases into third_party/ at the commits this repo was built
# against. Idempotent: a clone already at its pin is left alone, never
# re-cloned. Bumping a pin is a change to this file.
#
# Source only. Nothing here downloads game data; the user's disc images
# are passed to the game at run time and never live in the repository.
set -euo pipefail

root=${0:A:h:h}
tp=$root/third_party
mkdir -p $tp

# name  url  commit
bases=(
  parasite-eve-pc     https://github.com/khasinski/parasite-eve-pc.git     c9d0eb9c81c70d485a008b0d4d780d2e46e88c20
)

for name url sha in $bases; do
  dir=$tp/$name
  if [[ -e $dir && ! -d $dir/.git ]]; then
    print -u2 "$dir exists but is not a clone (interrupted?); remove it and rerun"
    exit 1
  fi
  [[ -d $dir/.git ]] || git clone --quiet $url $dir

  if [[ $(git -C $dir rev-parse HEAD) != $sha ]]; then
    # Moving the pin over local edits would carry or lose UPSTREAM.md
    # patches silently; refuse and let a person decide.
    if [[ -n $(git -C $dir status --porcelain --untracked-files=no) ]]; then
      print -u2 "$name has local changes; reconcile them with UPSTREAM.md before moving the pin"
      exit 1
    fi
    git -C $dir cat-file -e "$sha^{commit}" 2>/dev/null || git -C $dir fetch --quiet origin
    git -C $dir -c advice.detachedHead=false checkout --quiet $sha
  fi
  [[ $(git -C $dir rev-parse HEAD) == $sha ]] || { print -u2 "$name is not at its pin"; exit 1; }

  # Submodules are pinned by the base itself (the port pins psyz).
  git -C $dir submodule update --init --recursive --quiet
  print "$name  $(git -C $dir rev-parse --short HEAD)  $(git -C $dir log -1 --format=%cs)"
done
