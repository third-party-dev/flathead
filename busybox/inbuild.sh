#!/bin/sh
# Runs inside the container (see build.sh).
set -eu
ver= sha= url=
while read -r a b c; do case $a in "#"*|"") ;; *) ver=$a sha=$b url=$c ;; esac; done < /src/SOURCE
tb=/src/cache/busybox-$ver.tar.bz2
[ -s "$tb" ] || curl -fsSL --retry 3 -o "$tb" "$url"
echo "$sha  $tb" | sha256sum -c - >/dev/null || { echo "SHA-256 mismatch for $tb" >&2; exit 1; }
# VARIANTS (env, default "mini full"): mini = allnoconfig + mini.config,
# full = defconfig + full.config. Output: out/flathead-busybox[-full]-ARCH
for variant in ${VARIANTS:-mini full}; do
for arch in "$@"; do
  case $variant in
    mini) base=allnoconfig; cfg=/src/mini.config; oname=flathead-busybox-$arch ;;
    full) base=defconfig;   cfg=/src/full.config; oname=flathead-busybox-full-$arch ;;
    *) echo "bad variant $variant" >&2; exit 2 ;;
  esac
  w=/tmp/bb-$variant-$arch; rm -rf "$w"; mkdir "$w"; tar -xjf "$tb" -C "$w" --strip-components=1
  cd "$w"
  case $arch in
    x86_64)  zt=x86_64-linux-musl ;;
    aarch64) zt=aarch64-linux-musl ;;
    *) echo "bad arch $arch" >&2; exit 2 ;;
  esac
  printf '#!/bin/sh\nexec zig cc -target %s -Os "$@"\n' "$zt" > /tmp/zcc-$arch; chmod +x /tmp/zcc-$arch
  printf '#!/bin/sh\nexec zig ar "$@"\n' > /tmp/zar; chmod +x /tmp/zar
  make HOSTCC=gcc $base >/dev/null
  # Set each symbol of the config fragment in place (a duplicate appended line is ignored).
  grep -E '^CONFIG_[A-Za-z0-9_]+=' "$cfg" | while IFS== read -r sym val; do
    grep -v -E "^(# )?$sym([= ]|$)" .config > .config.new || true
    if [ "$val" = n ]; then echo "# $sym is not set" >> .config.new; else echo "$sym=$val" >> .config.new; fi
    mv .config.new .config
  done
  yes "" | make HOSTCC=gcc oldconfig >/tmp/oldconfig-$variant-$arch.log 2>&1 || { tail -20 /tmp/oldconfig-$variant-$arch.log; exit 1; }
  # Fail loudly if kconfig dropped something we asked for.
  rm -f /tmp/missing
  grep -E '^CONFIG_[A-Za-z0-9_]+=' "$cfg" | grep -v '=n$' | while read -r l; do
    grep -qx "$l" .config || { echo "config: not applied: $l" >&2; echo MISSING >> /tmp/missing; }
  done
  [ ! -e /tmp/missing ] || exit 1
  make -j"$(nproc)" HOSTCC=gcc CC=/tmp/zcc-$arch AR=/tmp/zar \
       EXTRA_LDFLAGS="-Wl,--gc-sections" CONFIG_EXTRA_CFLAGS="-ffunction-sections -fdata-sections" \
       busybox_unstripped >/tmp/bb-$variant-$arch.log 2>&1 || { tail -40 /tmp/bb-$variant-$arch.log; exit 1; }
  zig objcopy --strip-all busybox_unstripped /src/out/$oname
  cp .config /src/out/$oname.config
  cd /
  echo "built out/$oname: $(wc -c < /src/out/$oname) bytes"
done
done
