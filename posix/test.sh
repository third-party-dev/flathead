#!/bin/sh
# Tests for posix/flathead.sh.   usage: posix/test.sh [SHELL]   (default: sh)
# Runs the launcher under SHELL (e.g. dash, bash, "busybox sh"). Uses the
# payloads in ../import when present (make import), else only small ones.
SH=${1:-sh}
here=$(cd "$(dirname "$0")" && pwd)
imp=$here/../import
case $(uname -m) in x86_64|aarch64) a=$(uname -m) ;; *) echo "unsupported host"; exit 2 ;; esac
W=$(mktemp -d "${TMPDIR:-/tmp}/flathead-sh-test.XXXXXX") || exit 2
trap 'rm -rf "$W"' EXIT
FH="$W/dir with space/flathead"; mkdir -p "$W/dir with space"
cp "$here/flathead.sh" "$FH"
cd "$W" || exit 2
BB=$imp/busybox-$a; CURL=$imp/curl-$a

pass=0; fail=0
ok()  { echo "PASS  $1"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1${2:+: $2}"; fail=$((fail + 1)); }
t()   { n=$1; shift; if o=$("$@" 2>&1); then ok "$n"; else bad "$n" "$(echo "$o" | tail -2 | tr '\n' ' ')"; fi; }
fh()  { $SH "$FH" "$@"; }
mine() { ls -d /dev/shm/flathead.[0-9]* /tmp/flathead.[0-9]* "/run/user/$(id -u)"/flathead.[0-9]* 2>/dev/null; }

echo "== shell: $SH"
printf '#!/bin/sh\necho "hello args=$*"\n' > hello.sh
printf '#!/bin/sh\necho MY-LS\n' > myls.sh
printf 'secret\n' > token
cat > env.sh <<'EOF'
#!/bin/sh
#flathead: needs-root
. "$FLATHEAD_FACTS"
echo "args=$* dry=${FLATHEAD_DRY_RUN:-0} exec=$EXEC_METHOD rundir=$FLATHEAD_RUNDIR"
case $PATH in "$FLATHEAD_BIN":*) echo path-ok ;; esac
read x; echo "stdin=$x"
sh -c 'exit 7'
EOF

t "embed script/data/stdin" sh -c "
  $SH '$FH' embed hello hello.sh && $SH '$FH' embed -t data -m 0600 token token &&
  printf 'x\n' | $SH '$FH' embed note - && $SH '$FH' embed envs env.sh"
fh list | grep -q '^hello  *script' && fh list | grep -q '^token  *data .* 0600' && ok "list: types and modes" || bad "list"
t "verify" fh verify
[ -z "$(fh list | grep '^note' | grep -v data)" ] && ok "stdin entry detected as data" || bad "stdin type"
t "bad name rejected" sh -c "! $SH '$FH' embed 'a b' hello.sh && ! $SH '$FH' embed a/b hello.sh"
t "bad type rejected" sh -c "! $SH '$FH' embed -t nope x hello.sh"
t "busybox name reserved" sh -c "! $SH '$FH' embed -t script busybox hello.sh && ! $SH '$FH' embed -t busybox other hello.sh"

# extract / stripped / license
fh extract token t1 && cmp -s t1 token && ok "extract" || bad extract
fh extract token t1 2>/dev/null && bad "extract overwrote" || ok "extract refuses overwrite"
t "extract -f" fh extract -f token t1
[ "$(fh extract token -)" = secret ] && ok "extract to stdout" || bad "extract stdout"
mkdir dd && fh extract hello dd && [ -x dd/hello ] && ok "extract into dir keeps mode" || bad "extract dir"
fh stripped flathead-bare && cmp -s flathead-bare "$here/flathead.sh" && ok "stripped == original launcher" || bad stripped
[ "$($SH flathead-bare list)" = "no payload trailer" ] && ok "bare launcher has no payload" || bad "bare list"
fh embed -l token -o flathead-lic hello hello.sh && [ "$($SH flathead-lic license hello)" = secret ] && ok "-l license, -o out" || bad license
fh embed -b flathead-lic -o flathead-b token token >/dev/null && $SH flathead-b list | grep -q hello.license && ok "-b base" || bad "-b"
fh embed -m 0700 hello hello.sh && fh list | grep -q '^hello .* 0700' && ok "replace entry in place" || bad replace

# corruption
cp "$FH" "$W/flathead-bad"; printf 'Z' | dd of="$W/flathead-bad" bs=1 seek=$(( ( ($(wc -c < "$here/flathead.sh") + 511) / 512 ) * 512 + 3 )) conv=notrunc 2>/dev/null
$SH "$W/flathead-bad" verify >/dev/null 2>&1 && bad "corruption undetected" || ok "corruption detected"

# dispatch: scripts, precedence, exit codes
L=$W/links; mkdir "$L"
for n in hello token nope ls ash curl -flathead; do ln -s "$FH" "$L/$n"; done
[ "$($SH "$L/hello" a b)" = "hello args=a b" ] && ok "script by symlink name" || bad "symlink script"
$SH "$L/nope" 2>/dev/null; [ $? -eq 127 ] && ok "unknown name -> 127" || bad "127"
$SH "$L/token" 2>/dev/null; [ $? -eq 126 ] && ok "data entry -> 126" || bad "126"
[ "$($SH "$L/-flathead" --version)" = "flathead-sh $(sed -n 's/^FH_VERSION=//p' "$here/flathead.sh")" ] && ok "leading '-' stripped" || bad "login name"

# run
echo in | fh run --dry-run envs a 'b c' > run.out 2>&1; rc=$?
[ $rc -eq 7 ] && ok "run: exit status passthrough" || bad "run exit" "rc=$rc"
grep -q 'args=a b c dry=1 exec=extract' run.out && grep -q path-ok run.out && grep -q stdin=in run.out && ok "run: env, facts, PATH, stdin" || bad "run env" "$(cat run.out)"
[ -z "$(mine)" ] && ok "run: rundir removed" || bad "leftover" "$(mine)"

# busybox
if [ -r "$BB" ]; then
  fh embed busybox "$BB" && fh verify >/dev/null && ok "embed busybox (1MB)" || bad "embed busybox"
  fh list | grep -q '^busybox  *busybox' && ok "busybox type detected" || bad "busybox type"
  [ "$($SH "$L/ls" "$W")" ] && ok "applet fallback (ls)" || bad "applet"
  fh embed ls myls.sh && [ "$($SH "$L/ls")" = MY-LS ] && ok "explicit embed beats busybox applet" || bad "precedence"
  fh busybox | grep -qx ash && ok "busybox: list applets" || bad "busybox list"
  [ "$(fh busybox echo hi)" = hi ] && ok "busybox APPLET args" || bad "busybox run"
  [ "$($SH "$L/ash" -c 'echo hi')" = hi ] && ok "ash by name" || bad "ash"
  cat > sh1.sh <<'EOF'
#!/bin/sh
echo "bb=$(busybox echo viabb) ash=${BASH_VERSION:-no}"
busybox true && command -v busybox | grep -q flathead && echo found-in-path
EOF
  fh embed sh1 sh1.sh && fh run sh1 | grep -q 'bb=viabb ash=no' && ok "run: script sees embedded busybox in PATH" || bad "run busybox"
  [ -z "$(mine)" ] && ok "no leftovers (busybox)" || bad "leftover bb" "$(mine)"
  # signals: rundir is removed when the shell is terminated
  printf '#!/bin/sh\nsleep 5\n' > sleeper.sh; fh embed sleeper sleeper.sh
  { $SH "$FH" run sleeper & p=$!; } 2>/dev/null; sleep 1
  [ -n "$(mine)" ] && ok "rundir exists while running" || bad "no rundir while running"
  pkill -TERM -P "$p" 2>/dev/null; kill -TERM "$p" 2>/dev/null; { wait "$p"; } 2>/dev/null
  i=0; while [ -n "$(mine)" ] && [ $i -lt 25 ]; do sleep 0.2; i=$((i + 1)); done
  [ -z "$(mine)" ] && ok "rundir removed after SIGTERM" || bad "leftover after TERM" "$(mine)"
else
  echo "SKIP  busybox tests ($BB missing)"
fi

# host busybox fallback when none embedded
if command -v busybox >/dev/null 2>&1; then
  cp "$here/flathead.sh" flathead-nobb; ln -s "$W/flathead-nobb" "$L/wc"
  printf 'a b c\n' | $SH "$L/wc" -w | grep -q 3 && ok "host busybox fallback" || bad "host busybox"
fi

# larger binary
if [ -r "$CURL" ]; then
  s=$(date +%s)
  fh embed curl "$CURL" && fh verify >/dev/null && ok "embed+verify curl ($(( $(wc -c < "$CURL") / 1048576 ))MB, $(( $(date +%s) - s ))s)" || bad "curl"
  "$L/curl" --version 2>/dev/null | head -1 | grep -q '^curl' && ok "embedded curl runs by name" || bad "curl run"
  fh extract curl c1 && cmp -s c1 "$CURL" && ok "extract curl byte-identical" || bad "curl extract"
fi

echo "---- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
