#!/bin/sh
# Build a static dropbearmulti (dbclient, dropbear, dropbearkey, scp in one
# binary) for x86_64 and aarch64 in a container.
# usage: dropbear/build.sh [x86_64|aarch64 ...]  -> dropbear/out/flathead-dropbearmulti-ARCH
#   ENGINE=podman|docker   (default: podman, else docker)
set -eu
cd "$(dirname "$0")"
ENGINE=${ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}
[ $# -gt 0 ] || set -- x86_64 aarch64
mkdir -p out cache
"$ENGINE" build -q -t flathead-dropbear-build -f Containerfile . >/dev/null
if [ "$ENGINE" = podman ]; then U="--userns=keep-id"; else U="--user $(id -u):$(id -g)"; fi
# shellcheck disable=SC2086
exec "$ENGINE" run --rm $U --security-opt label=disable -e HOME=/tmp \
  -v "$PWD:/src" -w /src flathead-dropbear-build sh /src/inbuild.sh "$@"
