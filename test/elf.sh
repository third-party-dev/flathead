#!/bin/sh
# Tests of an ELF-mode flathead file (stub + flathead.sh + busybox).
# usage: test/elf.sh [build/flathead-ARCH]   (default: build/flathead-<host arch>)
# Runs natively; if podman/docker is available also inside an image with no
# shell at all (FROM scratch), which is the case ELF mode exists for.
cd "$(dirname "$0")/.." || exit 2
A=$(uname -m)
BASE=$(realpath "${1:-build/flathead-mini-$A}") || exit 2
W=$(mktemp -d "${TMPDIR:-/tmp}/flathead-elf-test.XXXXXX") || exit 2
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { echo "PASS  $1"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1${2:+: $2}"; fail=$((fail + 1)); }
t()   { n=$1; shift; if o=$("$@" 2>&1); then ok "$n"; else bad "$n" "$(echo "$o" | tail -2 | tr '\n' ' ')"; fi; }
mine() { ls -d /dev/shm/flathead.[0-9]* /tmp/flathead.[0-9]* "/run/user/$(id -u)"/flathead.[0-9]* 2>/dev/null; }

FH=$W/flathead; cp "$BASE" "$FH"; chmod 755 "$FH"
mkdir "$W/l"; for n in ls busybox hello envs nosuch; do ln -s ../flathead "$W/l/$n"; done
printf '#!/bin/sh\necho "hello args=$*"\n' > "$W/hello.sh"
cat > "$W/env.sh" <<'EOT'
#!/bin/sh
. "$FLATHEAD_FACTS"
echo "args=$* arch=$ARCH exec=$EXEC_METHOD"
case $PATH in "$FLATHEAD_BIN":*) echo path-ok ;; esac
read x; echo "stdin=$x"
busybox ls -d / >/dev/null && echo busybox-in-path
exit 7
EOT
"$FH" embed hello "$W/hello.sh" && "$FH" embed envs "$W/env.sh" || { echo "cannot embed"; exit 1; }

echo "== native ($(uname -m))"
t "version" "$FH" --version
names=$("$FH" list | cut -d' ' -f1 | tr '\n' ' ')
case $names in "flathead.sh busybox busybox.license "*"hello envs ") ok "list: stub entries, busybox with its license" ;; *) bad "list" "$names" ;; esac
case $names in *"curl "*) full=1 ;; *) full=0 ;; esac
t "verify" "$FH" verify
[ -n "$("$W/l/ls" -d /)" ] && ok "applet by name (ls)" || bad "applet"
[ "$("$W/l/busybox" ls -d /)" = / ] && ok "busybox entry by name (passthrough)" || bad "busybox name"
[ "$("$FH" busybox ls -d /)" = / ] && ok "flathead busybox APPLET" || bad "busybox subcommand"
"$FH" busybox --list | grep -qx ash && ok "busybox --list" || bad "busybox --list"
[ "$("$W/l/hello" a b)" = "hello args=a b" ] && ok "script by name" || bad "script by name"
"$W/l/nosuch" 2>/dev/null; [ $? -eq 127 ] && ok "unknown name -> 127" || bad "127"
echo in | "$FH" run --dry-run envs a 'b c' > "$W/run.out" 2>&1; rc=$?
[ $rc -eq 7 ] && ok "run: exit status" || bad "run status" "rc=$rc"
grep -q 'args=a b c arch=' "$W/run.out" && grep -q path-ok "$W/run.out" && grep -q stdin=in "$W/run.out" &&
  grep -q busybox-in-path "$W/run.out" && ok "run: facts, PATH, stdin, busybox" || bad "run env" "$(cat "$W/run.out")"
[ -z "$(mine)" ] && ok "run: no leftover run dirs" || bad "leftover" "$(mine)"
# replace + upgrade to a bigger busybox, no flag needed
if [ -r import/busybox-$A ]; then
  cp "$FH" "$W/up"; "$W/up" embed busybox import/busybox-$A && "$W/up" verify >/dev/null && ok "replace busybox with the full one" || bad "upgrade"
  ln -s up "$W/awk"; [ "$("$W/awk" 'BEGIN{print 6*7}')" = 42 ] && ok "full busybox applet (awk)" || bad "awk"
  [ "$("$W/up" list | wc -l)" -eq "$("$FH" list | wc -l)" ] && ok "replace keeps one busybox entry" || bad "entries after upgrade"
fi
"$FH" stripped "$W/min" && [ "$("$W/min" list | cut -d' ' -f1 | tr '\n' ' ')" = "flathead.sh busybox busybox.license " ] && ok "stripped: stub + flathead.sh + busybox + its license" || bad stripped
printf '#!/bin/sh\necho BROKEN\n' > "$W/b.sh"; "$FH" embed -o "$W/br" flathead.sh "$W/b.sh" && [ "$("$W/br" x)" = BROKEN ] && ok "flathead.sh is replaceable without a flag" || bad "replace flathead.sh"
if [ $full = 0 ]; then [ "$(wc -c < "$FH")" -lt 400000 ] && ok "size: $(wc -c < "$FH") bytes" || bad "size $(wc -c < "$FH")"; fi
"$FH" license busybox | grep -q 'GNU GENERAL PUBLIC LICENSE' && ok "busybox license text is embedded" || bad "busybox license"
if [ $full = 1 ]; then
  [ "$("$W/l/ls" /)" ] && ok "full: applets without host tools" || bad "full applets"
  "$FH" execute curl --version | grep -q '^curl' && ok "full: embedded curl runs" || bad "curl"
  "$FH" license curl | grep -q . && ok "full: curl license embedded" || bad "curl license"
  "$FH" execute dropbearmulti dbclient -V 2>&1 | grep -q '^Dropbear' && ok "full: embedded dropbear dbclient runs" || bad "dbclient"
  "$FH" run dbclient -V 2>&1 | grep -q '^Dropbear' && ok "full: dbclient script (run)" || bad "dbclient script"
  ln -s ../flathead "$W/l/dbclient"
  "$W/l/dbclient" -V 2>&1 | grep -q '^Dropbear' && ok "full: dbclient by name" || bad "dbclient by name"
  "$FH" license dropbearmulti | grep -q 'Matt Johnston' && ok "full: dropbear license embedded" || bad "dropbear license"
fi

# image without any shell
ENG=$(command -v podman || command -v docker)
if [ -n "$ENG" ] && [ "$A" = "$(uname -m)" ]; then
  echo "== image FROM scratch ($ENG)"
  C=$W/ctx; mkdir "$C"; cp "$FH" "$C/flathead"; cp -a "$W/l" "$C/l"
  printf 'FROM scratch\nCOPY flathead /flathead\nCOPY l /l\n' > "$C/Containerfile"
  if "$ENG" build -q -t flathead-elf-test "$C" >/dev/null 2>&1; then
    R() { c=$1; shift; "$ENG" run --rm --entrypoint "$c" flathead-elf-test "$@"; }
    "$ENG" run --rm --entrypoint /bin/sh flathead-elf-test -c true >/dev/null 2>&1 && bad "image has a shell?!" || ok "image really has no /bin/sh"
    t "scratch: version" R /flathead --version
    t "scratch: verify" R /flathead verify
    [ "$(R /l/ls -d /)" = / ] && ok "scratch: applet by name" || bad "scratch applet"
    [ "$(R /l/hello x)" = "hello args=x" ] && ok "scratch: script by name" || bad "scratch script"
    R /flathead run envs </dev/null >"$W/s.out" 2>&1; [ $? -eq 7 ] && grep -q path-ok "$W/s.out" && ok "scratch: run (no /tmp, noexec /dev/shm)" || bad "scratch run" "$(cat "$W/s.out")"
    t "scratch: embed writes a new file" R /flathead embed -o /out.fh hello /l/hello
    "$ENG" rmi -f flathead-elf-test >/dev/null 2>&1
  else
    echo "SKIP  scratch image (build failed)"
  fi
fi
echo "---- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
