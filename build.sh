#!/bin/sh
# Build flathead-ARCH. usage: build.sh amd64|arm64
set -eu
cd "$(dirname "$0")"
GO=${GO:-go}
goarch=${1:?usage: build.sh amd64|arm64}
case $goarch in
  amd64) iarch=x86_64; machine='X86-64' ;;
  arm64) iarch=aarch64; machine='AArch64' ;;
  *) echo "bad ARCH $goarch" >&2; exit 2 ;;
esac
out=build/$goarch
mkdir -p "$out"
LDF='-s -w -buildid='

echo "== launcher ($goarch)"
CGO_ENABLED=0 GOOS=linux GOARCH=$goarch "$GO" build -trimpath -ldflags "$LDF" -o "$out/flathead" ./cmd/flathead

echo "== import"
import/fetch.sh

check_elf() {
  info=$(readelf -lh "$1" 2>&1) || { echo "$1: not an ELF" >&2; exit 1; }
  case $info in *INTERP*) echo "$1: not static (has INTERP)" >&2; exit 1;; esac
  case $info in *"Machine:"*"$machine"*) ;; *) echo "$1: wrong machine, want $machine" >&2; exit 1;; esac
}
echo "== check ELFs"
for f in "import/busybox-$iarch" "import/curl-$iarch" "$out/flathead"; do check_elf "$f"; done

# Embed with the host-arch launcher's own `embed` (same code users run); the
# target launcher supplies the bytes via -b. The trailer format is arch neutral.
case $(uname -m) in x86_64) hostgo=amd64;; aarch64) hostgo=arm64;; *) hostgo=$goarch;; esac
if [ "$hostgo" = "$goarch" ]; then
  emb=$out/flathead
else
  emb=build/$hostgo/flathead
  [ -x "$emb" ] || CGO_ENABLED=0 GOOS=linux GOARCH=$hostgo "$GO" build -trimpath -ldflags "$LDF" -o "$emb" ./cmd/flathead
fi
art=$out/flathead-$goarch
cp "$out/flathead" "$art"
# embed -b ART rewrites ART atomically (temp file + rename) when -o is absent.
add() { "$emb" embed -b "$art" "$@"; }

echo "== embed"
# License text of an entry = upstream license file(s) + our notice (payload/legal/)
# with versions filled in from import/SOURCES. This is the only place legal
# information is kept: `flathead license NAME` prints it.
(cd payload/legal && sha256sum -c --quiet SHA256SUMS)
ver() { awk -v n="$1" '$1==n{print $4}' import/SOURCES payload/legal/SOURCES; }
compose() { # OUTFILE LICENSE-FILE NOTICE-TEMPLATE
  { cat "$2"
    sed -e "s/@ARCH@/$iarch/g" \
        -e "s/@BB_PKG@/$(ver "busybox-$iarch")/g" -e "s/@BB_VER@/$(ver busybox-LICENSE)/g" \
        -e "s/@CURL_VER@/$(ver "curl-$iarch")/g" -e "s/@MUSL_VER@/$(ver musl-COPYRIGHT)/g" "$3" |
      awk -v f=payload/legal/musl-COPYRIGHT '/^@MUSL_COPYRIGHT@$/ { while ((getline l < f) > 0) print l; close(f); next } { print }'
  } > "$1"
}
compose "$out/busybox.license" payload/legal/busybox-LICENSE payload/legal/busybox-notice.txt
compose "$out/curl.license" import/curl-licenses payload/legal/curl-notice.txt
add -l "$out/busybox.license" busybox "import/busybox-$iarch"
add -l "$out/curl.license" curl "import/curl-$iarch"
add cacert.pem import/cacert.pem
for s in payload/scripts/*; do
  [ -f "$s" ] || continue
  n=$(basename "$s")
  add "${n%.sh}" "$s"
done
for d in payload/data/*; do
  [ -f "$d" ] || continue
  add "$(basename "$d")" "$d"
done

# meta.json: versions, hashes, CA date and the build timestamp (clock check).
ts=$(date -u -d "@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ)
cadate=$(awk '$1=="cacert.pem"{print $5}' import/SOURCES)
{
  printf '{"build_time":"%s","arch":"%s","cacert_date":"%s","items":[' "$ts" "$goarch" "$cadate"
  grep -v '^#' import/SOURCES | awk -v a="$iarch" 'NF && ($1 ~ a"$" || $1=="cacert.pem") {printf "%s{\"name\":\"%s\",\"version\":\"%s\",\"sha256\":\"%s\"}", (n++?",":""), $1, $4, $6}'
  printf ']}\n'
} > "$out/meta.json"
add meta.json "$out/meta.json"

echo "== gate"
# The trailer must be last: magic == last 8 bytes.
[ "$(tail -c 8 "$art")" = FLATHEAD ] || { echo "magic is not the last 8 bytes" >&2; exit 1; }
if [ "$hostgo" = "$goarch" ]; then
  "$art" verify >/dev/null
  echo "verify ok"
else
  echo "verify skipped (cross arch; run it on the target)"
fi
(cd "$out" && sha256sum "flathead-$goarch" > "flathead-$goarch.sha256")
echo "built $art ($(wc -c < "$art") bytes)"
