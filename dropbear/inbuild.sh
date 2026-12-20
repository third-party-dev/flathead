#!/bin/sh
# Runs inside the container (see build.sh).
set -eu
ver= sha= url=
while read -r a b c; do case $a in "#"*|"") ;; *) ver=$a sha=$b url=$c ;; esac; done < /src/SOURCE
tb=/src/cache/dropbear-$ver.tar.bz2
[ -s "$tb" ] || curl -fsSL --retry 3 -o "$tb" "$url"
echo "$sha  $tb" | sha256sum -c - >/dev/null || { echo "SHA-256 mismatch for $tb" >&2; exit 1; }
for arch in "$@"; do
  case $arch in
    x86_64)  zt=x86_64-linux-musl;  host=x86_64-linux-musl ;;
    aarch64) zt=aarch64-linux-musl; host=aarch64-linux-musl ;;
    *) echo "bad arch $arch" >&2; exit 2 ;;
  esac
  w=/tmp/db-$arch; rm -rf "$w"; mkdir "$w"; tar -xjf "$tb" -C "$w" --strip-components=1
  cd "$w"
  printf '#!/bin/sh\nexec zig cc -target %s -Os "$@"\n' "$zt" > /tmp/zcc-$arch; chmod +x /tmp/zcc-$arch
  printf '#!/bin/sh\nexec zig ar "$@"\n' > /tmp/zar; chmod +x /tmp/zar
  printf '#!/bin/sh\nexec zig ranlib "$@"\n' > /tmp/zranlib; chmod +x /tmp/zranlib
  # No zlib (no compression; keeps it dependency free), no PAM/utmp/lastlog:
  # a client and a minimal server for bare hosts.
  CC=/tmp/zcc-$arch AR=/tmp/zar RANLIB=/tmp/zranlib \
    ./configure --host="$host" --enable-static --disable-zlib --disable-pam \
      --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp --disable-wtmpx \
      --disable-pututline --disable-pututxline >/tmp/db-conf-$arch.log 2>&1 || { tail -30 /tmp/db-conf-$arch.log; exit 1; }
  make -j"$(nproc)" PROGRAMS="dropbear dbclient dropbearkey scp" MULTI=1 STATIC=1 \
    >/tmp/db-$arch.log 2>&1 || { tail -40 /tmp/db-$arch.log; exit 1; }
  zig objcopy --strip-all dropbearmulti /src/out/flathead-dropbearmulti-$arch
  cd /
  echo "built out/flathead-dropbearmulti-$arch: $(wc -c < /src/out/flathead-dropbearmulti-$arch) bytes"
done
