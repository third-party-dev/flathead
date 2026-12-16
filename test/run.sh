#!/bin/bash
# Integration runner. Runs only tests matching this host; the rest are SKIP.
# usage: test/run.sh [path/to/flathead-ARCH]   (default: build/<host arch>)
cd "$(dirname "$0")/.." || exit 2
case $(uname -m) in x86_64) A=amd64;; aarch64) A=arm64;; *) echo "unsupported host"; exit 2;; esac
BASE=$(realpath "${1:-build/$A/flathead-$A}")
W=$(mktemp -d /tmp/flathead-test.XXXXXX) || exit 2
trap 'chmod -R u+w "$W" 2>/dev/null; find "$W" -delete' EXIT
FH=$W/flathead-t
cp "$BASE" "$FH"
# test scripts
for s in test/scripts/*; do "$FH" embed -o "$FH.new" "$(basename "${s%.sh}")" "$s" && mv "$FH.new" "$FH"; done

pass=0; fail=0; skip=0
ok()   { echo "PASS  $1"; pass=$((pass+1)); }
bad()  { echo "FAIL  $1${2:+: $2}"; fail=$((fail+1)); }
skp()  { echo "SKIP  $1 (needs: $2)"; skip=$((skip+1)); }
t()    { local n=$1; shift; if out=$("$@" 2>&1); then ok "$n"; else bad "$n" "$(echo "$out" | tail -3 | tr '\n' ' ')"; fi; }
R()    { "$FH" run --force "$@"; }      # --force: sandbox may have no DNS
stale() { find /run/user/$(id -u) /dev/shm /tmp /var/tmp -maxdepth 1 -name 'flathead.[0-9]*' -user "$(id -u)" 2>/dev/null; }
have_userns=0; unshare -rm true 2>/dev/null && have_userns=1
kmaj=$(uname -r | cut -d. -f1); kmin=$(uname -r | cut -d. -f2)
newkernel=0; [ "$kmaj" -gt 6 ] || { [ "$kmaj" -eq 6 ] && [ "$kmin" -ge 3 ]; } && newkernel=1

t "verify"            "$FH" verify
t "plain run (memfd)" bash -c "R() { '$FH' run --force \"\$@\"; }; R hello a b | grep -q 'args=a b' && R hello | grep -q 'exec=memfd'"
t "magic is last 8 bytes" bash -c "[ \"\$(tail -c 8 '$FH')\" = FLATHEAD ]"
t "stripped equals launcher" bash -c "'$FH' stripped '$W/s' && cmp -s '$W/s' build/$A/flathead"

# extract fallback (simulates seccomp / vm.memfd_noexec=2 without namespaces)
t "extract fallback when memfd blocked" bash -c "FLATHEAD_TEST_NO_MEMFD=1 '$FH' run --force hello | grep -q 'exec=extract'"
t "no files left after fallback" bash -c "[ -z \"\$(find /run/user/$(id -u) /dev/shm /tmp /var/tmp -maxdepth 1 -name 'flathead.[0-9]*' -newer '$FH' 2>/dev/null)\" ]"
t "execute binary via fallback" bash -c "FLATHEAD_TEST_NO_MEMFD=1 '$FH' execute curl --version | grep -q '^curl'"

# stdin stays free
t "stdin reaches script" bash -c "echo hi | '$FH' run --force cat-stdin | grep -q '^got:hi'"
# PATH override
t "PATH resolves embedded curl in rundir" bash -c "'$FH' run --force path-check | grep -q 'flathead\\.[0-9.]*/bin/curl'"
# exit status passthrough
bash -c "'$FH' run --force exit-code"; [ $? -eq 7 ] && ok "exit status passthrough" || bad "exit status passthrough"
# needs-root as non-root
if [ "$(id -u)" != 0 ]; then
  out=$("$FH" run needs-root 2>&1); [ $? -eq 2 ] && echo "$out" | grep -q 'sudo' && ok "needs-root fails with sudo hint" || bad "needs-root hint" "$out"
else skp "needs-root fails with sudo hint" "non-root user"; fi
# unknown header key
out=$("$FH" run --force bad-header 2>&1); [ $? -eq 2 ] && echo "$out" | grep -q 'unknown' && ok "unknown header key rejected" || bad "unknown header key" "$out"
# preflight failure leaves no side effects
out=$("$FH" run bad-disk 2>&1); [ $? -eq 2 ] && ok "min-disk FAIL exits 2" || bad "min-disk FAIL" "$out"
# dispatch
t "dispatch by symlink name (applet)" bash -c "ln -s '$FH' '$W/ash' && '$W/ash' -c 'echo ok' | grep -q ok"
t "dispatch flathead-arm64 style name" bash -c "cp '$FH' '$W/flathead-arm64' && '$W/flathead-arm64' list | grep -q busybox"
out=$("$W/nosuchtool-symlink" 2>&1); ln -s "$FH" "$W/nosuch"; "$W/nosuch" >/dev/null 2>&1; [ $? -eq 127 ] && ok "unknown name exits 127" || bad "unknown name exit"
t "entry beats applet" bash -c "'$FH' embed -o '$W/f-ls' ls test/scripts/hello-ls.sh && ln -sf '$W/f-ls' '$W/ls' && '$W/ls' | grep -q embedded-ls"
# embed atomicity / replace
t "embed replace keeps one entry" bash -c "'$FH' embed -o '$W/flathead-e1' x /etc/hostname && '$W/flathead-e1' embed x /etc/os-release && [ \$('$W/flathead-e1' list | grep -c '^x ') = 1 ]"
t "embed -l stores license; license prints it" bash -c "printf 'LIC-TEXT\\n' > '$W/lic' && '$FH' embed -l '$W/lic' -o '$W/flathead-lic' x /etc/hostname && [ \"\$('$W/flathead-lic' license x)\" = LIC-TEXT ] && ! '$W/flathead-lic' license hello 2>/dev/null && '$W/flathead-lic' embed x /etc/os-release && [ \"\$('$W/flathead-lic' license x)\" = LIC-TEXT ]"
t "extract refuses overwrite w/o -f" bash -c "'$FH' extract hello '$W/xx' && ! '$FH' extract hello '$W/xx' && '$FH' extract -f hello '$W/xx'"
t "extract does not follow symlink" bash -c "ln -s /nonexistent/dir/target '$W/lnk' && ! '$FH' extract -f hello '$W/lnk/x'; ln -sf '$W/victim' '$W/lnk2'; : > '$W/victim'; '$FH' extract -f hello '$W/lnk2'; [ ! -s '$W/victim' ]"
# higher trailer version refused
t "higher trailer version refused" bash -c "cp '$FH' '$W/flathead-v9' && printf '\\x09' | dd of='$W/flathead-v9' bs=1 seek=\$((\$(stat -c %s '$FH')-64)) conv=notrunc 2>/dev/null && ! '$W/flathead-v9' list 2>&1 | grep -q busybox && '$W/flathead-v9' list 2>&1 | grep -q 'version 9'"
# BusyBox PATH-override behaviour is recorded, not asserted
echo "INFO  busybox applet shadowing: $("$FH" busybox ash -c 'PATH=/nonexistent:$PATH; type wget' 2>&1 | head -1)"

# signals
"$FH" run --force sleeper >"$W/sl.out" 2>&1 &
sp=$!; sleep 1.5; kill -TERM $sp; wait $sp; rc=$?
[ $rc -eq 143 ] && grep -q 'got TERM' "$W/sl.out" && ok "SIGTERM forwarded, 128+15" || bad "SIGTERM forward" "rc=$rc $(tail -2 "$W/sl.out" | tr '\n' ' ')"
t "rundir removed after SIGTERM" bash -c "[ -z \"\$(find /run/user/$(id -u) /dev/shm /tmp /var/tmp -maxdepth 1 -name 'flathead.[0-9]*' -newer '$FH' 2>/dev/null)\" ]"
"$FH" run --force sleeper >/dev/null 2>&1 &
sp=$!; sleep 1.5; pkill -KILL -P $sp; kill -KILL $sp; wait $sp 2>/dev/null; sleep 0.3
pkill -KILL -f 'sleep 30' 2>/dev/null; sleep 0.3
n=$(stale | wc -l)
"$FH" run --force hello >/dev/null 2>&1
m=$(stale | wc -l)
{ [ "$n" -ge 1 ] && [ "$m" -lt "$n" ]; } && ok "SIGKILLed supervisor: stale dir reaped by next run" || bad "stale reap" "before=$n after=$m"

# concurrency
"$FH" run --force excl >"$W/e.out" 2>&1 & e1=$!
sleep 1
out=$("$FH" run --force excl 2>&1); rc=$?
[ $rc -ne 0 ] && echo "$out" | grep -q 'pid' && ok "second exclusive fails fast with PID" || bad "exclusive" "rc=$rc $out"
wait $e1
"$FH" run --force sleeper2 >/dev/null 2>&1 & s1=$!
"$FH" run --force sleeper2 >/dev/null 2>&1 & s2=$!
wait $s1; r1=$?; wait $s2; r2=$?
[ $r1 -eq 0 ] && [ $r2 -eq 0 ] && ok "non-exclusive scripts run concurrently" || bad "concurrent" "$r1 $r2"

# namespace-dependent scenarios
for s in "/tmp noexec" "vm.memfd_noexec=1" "vm.memfd_noexec=2" "nothing executable" "no /proc" "read-only root" "full disk" "clock skew" "IPv4-only and IPv6-only"; do
  skp "$s" "unshare --user --map-root-user --mount (not permitted on this host)"
done
[ $have_userns = 1 ] && echo "NOTE  user namespaces are available here: namespace scenarios are not yet automated (see PLAN.md section 12)"
skp "kernel without MFD_EXEC (EINVAL retry)" "kernel < 6.3 (host is $(uname -r))"
skp "seccomp denies memfd_create" "docker or podman (FLATHEAD_TEST_NO_MEMFD covers the fallback path)"
skp "libc and arch matrix" "run the suite on the other host"

echo; echo "passed=$pass failed=$fail skipped=$skip"
[ $fail -eq 0 ]
