#!/bin/sh
# Build flathead inside a container so the toolchain is the same everywhere.
# usage: container-build.sh [make-target...]     (default: test all)
#   ENGINE=podman|docker   container engine (default: podman, else docker)
#   SOURCE_DATE_EPOCH=...  build timestamp (default: time of the last git commit, if any)
set -eu
cd "$(dirname "$0")"
ENGINE=${ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}
command -v "$ENGINE" >/dev/null 2>&1 || { echo "container-build: $ENGINE not found" >&2; exit 1; }
[ $# -gt 0 ] || set -- test all
if [ -z "${SOURCE_DATE_EPOCH:-}" ] && command -v git >/dev/null 2>&1; then
  SOURCE_DATE_EPOCH=$(git log -1 --format=%ct 2>/dev/null || true)
fi
IMAGE=flathead-build
"$ENGINE" build -q -t "$IMAGE" -f Containerfile.build . >/dev/null
# Files must end up owned by the invoking user: rootless podman maps the
# user with keep-id; docker runs as the numeric uid.
if [ "$ENGINE" = podman ]; then
  USERARGS="--userns=keep-id"
else
  USERARGS="--user $(id -u):$(id -g)"
fi
# shellcheck disable=SC2086
exec "$ENGINE" run --rm $USERARGS --security-opt label=disable \
  -e SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-}" \
  -v "$PWD:/src" -w /src "$IMAGE" \
  sh -c 'if [ -z "$SOURCE_DATE_EPOCH" ]; then unset SOURCE_DATE_EPOCH; fi; exec make "$@"' make "$@"
