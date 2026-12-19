#!/bin/sh
# Set the flathead version everywhere it is kept:
#   posix/flathead.sh   FH_VERSION=...   (what --version prints; the source of truth)
#   stub/Cargo.toml     version = "..."
#   stub/Cargo.lock     version of the flathead-stub package
# usage: ./bump-version.sh X.Y.Z
set -eu
cd "$(dirname "$0")"
v=${1:-}
case $v in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "usage: $0 X.Y.Z" >&2; exit 2 ;;
esac
case $v in *[!0-9.]*) echo "version must be digits and dots: $v" >&2; exit 2 ;; esac

sed -i "s/^FH_VERSION=.*/FH_VERSION=$v/" posix/flathead.sh
# first `version = ` in Cargo.toml is the package's
sed -i "0,/^version = \".*\"/s//version = \"$v\"/" stub/Cargo.toml
# the line after `name = "flathead-stub"` in Cargo.lock
sed -i "/^name = \"flathead-stub\"/{n;s/^version = \".*\"/version = \"$v\"/}" stub/Cargo.lock

echo "posix/flathead.sh : $(sed -n 's/^FH_VERSION=//p' posix/flathead.sh)"
echo "stub/Cargo.toml   : $(sed -n 's/^version = "\(.*\)"$/\1/p' stub/Cargo.toml | head -n 1)"
echo "stub/Cargo.lock   : $(awk '/^name = "flathead-stub"/ { getline; gsub(/version = |"/, ""); print }' stub/Cargo.lock)"
echo "Next: review 'git diff', run ./build.sh (it fails if the three disagree), then commit and tag (see README)."
