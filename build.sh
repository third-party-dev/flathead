#!/bin/sh
# Assemble the flathead release files.
#
#   ./build.sh [x86_64 aarch64]
#
# Output (build/):
#   flathead.sh             shell form; any architecture; needs /bin/sh + base tools
#   flathead-mini-ARCH      ELF form with the mini busybox: no host dependencies,
#                           fewer applets
#   flathead-full-ARCH      ELF form with the full busybox, curl, dropbearmulti (ssh client/server),
#                           cacert.pem and the
#                           scripts in payload/scripts/
#   SHA256SUMS
#
# Every file that contains a busybox also contains its license (entry
# "busybox.license", see `flathead license busybox`); the build fails if one
# does not.
#
# The stub (stub/) and the busybox builds (busybox/) are built in containers on
# demand. Embedding is done by flathead.sh itself (`embed -b`).
# EXPECT_VERSION=x.y.z (env) fails the build if the version is not x.y.z.
set -eu
cd "$(dirname "$0")"
[ $# -gt 0 ] || set -- x86_64 aarch64
FH="sh posix/flathead.sh"

# ---- one version everywhere
ver_sh=$(sed -n 's/^FH_VERSION=//p' posix/flathead.sh)
ver_toml=$(sed -n 's/^version = "\(.*\)"$/\1/p' stub/Cargo.toml | head -n 1)
ver_lock=$(awk '/^name = "flathead-stub"/ { getline; gsub(/version = |"/, ""); print }' stub/Cargo.lock)
if [ "$ver_sh" != "$ver_toml" ] || [ "$ver_sh" != "$ver_lock" ]; then
  echo "version mismatch: posix/flathead.sh=$ver_sh stub/Cargo.toml=$ver_toml stub/Cargo.lock=$ver_lock" >&2
  exit 1
fi
if [ -n "${EXPECT_VERSION:-}" ] && [ "$EXPECT_VERSION" != "$ver_sh" ]; then
  echo "version is $ver_sh, expected $EXPECT_VERSION" >&2; exit 1
fi
echo "== flathead $ver_sh"

mkdir -p build
cp posix/flathead.sh build/flathead.sh

# ---- license text for the busybox we build ourselves
bb_ver=$(awk '!/^#/ && NF { print $1; exit }' busybox/SOURCE)
bb_sha=$(awk '!/^#/ && NF { print $2; exit }' busybox/SOURCE)
lic_ver=$(awk '$1=="busybox-LICENSE" { print $4 }' payload/legal/SOURCES)
if [ "$bb_ver" != "$lic_ver" ]; then
  echo "busybox/SOURCE is $bb_ver but payload/legal/busybox-LICENSE is from $lic_ver; update the license text" >&2
  exit 1
fi
musl_ver=$(awk '$1=="musl-COPYRIGHT" { print $4 }' payload/legal/SOURCES)
(cd payload/legal && sha256sum -c --quiet SHA256SUMS)

# bb_license OUTFILE VARIANT(mini|full) ARCH
bb_license() {
  case $2 in
    mini) cfg=mini.config; base=allnoconfig ;;
    full) cfg=full.config; base=defconfig ;;
  esac
  { cat payload/legal/busybox-LICENSE
    sed -e "s/@BB_VER@/$bb_ver/g" -e "s/@BB_SHA@/$bb_sha/g" -e "s/@ARCH@/$3/g" \
        -e "s/@VARIANT@/$2/g" -e "s/@CONFIG@/$cfg/g" -e "s/@BASECONFIG@/$base/g" \
        -e "s/@FH_VERSION@/$ver_sh/g" -e "s/@MUSL_VER@/$musl_ver/g" payload/legal/busybox-built-notice.txt |
      awk -v f=payload/legal/musl-COPYRIGHT '/^@MUSL_COPYRIGHT@$/ { while ((getline l < f) > 0) print l; close(f); next } { print }'
  } > "$1"
}

for a in "$@"; do
  case $a in x86_64|aarch64) ;; *) echo "bad ARCH $a (x86_64|aarch64)" >&2; exit 2 ;;
  esac
  [ -s "stub/out/flathead-stub-$a" ] || stub/build.sh "$a"
  [ -s "busybox/out/flathead-busybox-$a" ] && [ -s "busybox/out/flathead-busybox-full-$a" ] || busybox/build.sh "$a"
  [ -s "dropbear/out/flathead-dropbearmulti-$a" ] || dropbear/build.sh "$a"

  # -- mini
  mini=build/flathead-mini-$a
  cp "stub/out/flathead-stub-$a" "$mini"; chmod 755 "$mini"
  bb_license "build/busybox-mini-$a.license" mini "$a"
  $FH embed -b "$mini" flathead.sh posix/flathead.sh
  $FH embed -b "$mini" -l "build/busybox-mini-$a.license" busybox "busybox/out/flathead-busybox-$a"
  echo "built $mini ($(wc -c < "$mini") bytes)"

  # -- full
  import/fetch.sh "curl-$a" cacert.pem curl-licenses
  full=build/flathead-full-$a
  cp "stub/out/flathead-stub-$a" "$full"; chmod 755 "$full"
  bb_license "build/busybox-full-$a.license" full "$a"
  # curl's license = its upstream license files + our notice
  ver() { awk -v n="$1" '$1==n { print $4 }' import/SOURCES payload/legal/SOURCES; }
  { cat import/curl-licenses
    sed -e "s/@ARCH@/$a/g" -e "s/@CURL_VER@/$(ver "curl-$a")/g" -e "s/@MUSL_VER@/$musl_ver/g" payload/legal/curl-notice.txt |
      awk -v f=payload/legal/musl-COPYRIGHT '/^@MUSL_COPYRIGHT@$/ { while ((getline l < f) > 0) print l; close(f); next } { print }'
  } > "build/curl-$a.license"
  # dropbear's license = its upstream license texts + our notice
  db_ver=$(awk '!/^#/ && NF { print $1; exit }' dropbear/SOURCE)
  { cat payload/legal/dropbear-LICENSE
    sed -e "s/@ARCH@/$a/g" -e "s/@DB_VER@/$db_ver/g" -e "s/@MUSL_VER@/$musl_ver/g" payload/legal/dropbear-notice.txt |
      awk -v f=payload/legal/musl-COPYRIGHT '/^@MUSL_COPYRIGHT@$/ { while ((getline l < f) > 0) print l; close(f); next } { print }'
  } > "build/dropbear-$a.license"
  $FH embed -b "$full" flathead.sh posix/flathead.sh
  $FH embed -b "$full" -l "build/busybox-full-$a.license" busybox "busybox/out/flathead-busybox-full-$a"
  $FH embed -b "$full" -l "build/curl-$a.license" curl "import/curl-$a"
  $FH embed -b "$full" -l "build/dropbear-$a.license" dropbearmulti "dropbear/out/flathead-dropbearmulti-$a"
  $FH embed -b "$full" cacert.pem import/cacert.pem
  for s in payload/scripts/*; do
    [ -f "$s" ] || continue
    n=${s##*/}
    $FH embed -b "$full" "${n%.sh}" "$s"
  done
  echo "built $full ($(wc -c < "$full") bytes)"

  # -- the license must be in every file that has a busybox (the index is
  #    plain text near the end of the file, so this works for any architecture)
  for f in "$mini" "$full"; do
    tail -c 16384 "$f" | LC_ALL=C awk '$1=="busybox.license" { f=1 } END { exit !f }' ||
      { echo "$f: busybox is embedded without its license (busybox.license)" >&2; exit 1; }
  done
done

(cd build && sha256sum flathead.sh flathead-mini-* flathead-full-* > SHA256SUMS)

# ---- dist/release: flathead.sh as is, and one tar.gz per ELF file, each holding
# that single file (executable bit kept). SHA256SUMS covers all of it. Archives
# are deterministic: sorted, fixed owner and mtime (SOURCE_DATE_EPOCH, else the
# last commit, else now).
epoch=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || date +%s)}
mkdir -p dist/release
rm -f dist/release/flathead.sh dist/release/*.tar.gz dist/release/SHA256SUMS
cp build/flathead.sh dist/release/flathead.sh
for f in $(for a in "$@"; do echo "flathead-mini-$a flathead-full-$a"; done); do
  tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$epoch" -C build -cf - "$f" |
    gzip -n -9 > "dist/release/$f-$ver_sh.tar.gz"
done
(cd dist/release && sha256sum flathead.sh ./*.tar.gz | sed 's| \./| |' > SHA256SUMS)
echo "== dist/release ($ver_sh)"; ls -l dist/release | awk 'NR>1 { print "  " $5, $9 }'
echo "== done"
