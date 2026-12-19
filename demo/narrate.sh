#!/bin/bash
# The scripted terminal session that record.sh records. Commands are really
# executed; only the typing is simulated. usage: narrate.sh WORKDIR
cd "$1" || exit 2
export PS1='$ ' TERM=${TERM:-xterm-256color}
G=$'\e[1;32m'; C=$'\e[2;36m'; R=$'\e[0m'
type_out() { local s=$1 i; for ((i = 0; i < ${#s}; i++)); do printf '%s' "${s:i:1}"; sleep 0.022; done; }
say()  { printf '%s' "$C"; type_out "# $*"; printf '%s\n' "$R"; sleep 0.5; }
run()  { printf '%s$%s ' "$G" "$R"; type_out "$*"; sleep 0.4; printf '\n'; eval "$*"; sleep "${PAUSE:-1.3}"; }
gap()  { sleep "${1:-1}"; printf '\n'; }

clear
say "flathead: one file that carries a busybox, curl and your scripts"
run 'ls -lhgG flathead.sh flathead-mini-x86_64 flathead-full-x86_64'
say "the full variant is the one we use here"
run 'cp flathead-full-x86_64 flathead && ./flathead --version'
run './flathead list'
gap

say "embed your own script and data (the file is rewritten atomically)"
run 'cat hello.sh'
run './flathead embed hello hello.sh'
run "printf 'deploy token\\n' | ./flathead embed -t data -m 0600 token -"
run './flathead list | tail -3'
gap

say "run things by name: a symlink is enough"
run 'ln -s flathead hello && ./hello world'
say "no embedded 'ls', so the busybox applet answers"
run 'ln -s flathead ls && ./ls -lnd flathead hello'
say "unknown names are an error"
run 'ln -s flathead nosuch; ./nosuch; echo "exit status: $?"'
say "everything comes back out"
run './flathead extract token -'
gap

say "the file needs nothing from its host: an empty root filesystem"
run 'ls -A emptyroot | wc -l'
run 'podman run --rm -v $PWD/flathead:/flathead:ro --rootfs $PWD/emptyroot /flathead run demo'
gap 1.5

say "now a bare VPS over ssh: no curl installed"
run "ssh -F ssh_config vps 'uname -sm; command -v curl || echo \"curl: not installed\"'"
say "flathead copies itself over ssh and runs its embedded demo script there"
run './flathead run deploy -F ssh_config vps -- run demo'
sleep 2
