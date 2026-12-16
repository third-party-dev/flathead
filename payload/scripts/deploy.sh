#!/bin/sh
# usage: deploy [ssh args...] <[user@]host> [-- flathead args...]
#   args before "--" go to ssh (the destination host is the last of them);
#   args after "--" are passed to the flathead run on the remote host.
set -eu
: "${FLATHEAD:?must be launched via flathead run}"

# ssh joins its command arguments into one string for the remote shell, so
# each remote argument has to be shell-quoted. ash has no printf %q.
q() { printf "'%s' " "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }

# Walk the args once: ssh args are rotated to the end of "$@" (so they stay
# properly separated), args after "--" are quoted into $rargs.
rargs=""; seen=0; n=$#
while [ "$n" -gt 0 ]; do
  a=$1; shift; n=$((n-1))
  if [ "$seen" = 1 ]; then
    rargs="$rargs$(q "$a")"
  elif [ "$a" = -- ]; then
    seen=1
  else
    set -- "$@" "$a"
  fi
done
[ $# -gt 0 ] || { echo "usage: deploy [ssh args...] host [-- flathead args...]" >&2; exit 2; }

ssh "$@" 'f=$(mktemp /tmp/flathead.XXXXXX) && cat > "$f" && chmod +x "$f" && "$f" '"$rargs"'; rc=$?; rm -f "$f"; exit $rc' < "$FLATHEAD"
