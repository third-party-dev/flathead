#!/bin/sh
# Build the no_std stub for x86_64 and aarch64 in a container -> stub/out/flathead-stub-ARCH
# usage: stub/build.sh [x86_64|aarch64 ...]    ENGINE=podman|docker
set -eu
cd "$(dirname "$0")"
ENGINE=${ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}
[ $# -gt 0 ] || set -- x86_64 aarch64
mkdir -p out
"$ENGINE" build -q -t flathead-stub-build -f Containerfile . >/dev/null
if [ "$ENGINE" = podman ]; then U="--userns=keep-id"; else U="--user $(id -u):$(id -g)"; fi
for a in "$@"; do
  # shellcheck disable=SC2086
  "$ENGINE" run --rm $U --security-opt label=disable -e HOME=/tmp -e CARGO_HOME=/tmp/cargo \
    -e CARGO_TARGET_DIR=/tmp/target -v "$PWD:/src" -w /src flathead-stub-build \
    sh -c "cargo build --release --locked --target $a-unknown-linux-musl 2>&1 && cp /tmp/target/$a-unknown-linux-musl/release/flathead-stub out/flathead-stub-$a"
  echo "built out/flathead-stub-$a: $(wc -c < "out/flathead-stub-$a") bytes"
done
