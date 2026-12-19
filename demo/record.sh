#!/bin/bash
# Record demo/flathead.cast.
#
# Needs: ./build.sh done (build/), podman, ssh, asciinema (pip install asciinema),
# network access (the demo fetches https://curl.se/ and the target image installs
# sshd). The "VPS" is a throwaway Alpine container with sshd and no curl.
#   usage: demo/record.sh [output.cast]
set -eu
cd "$(dirname "$0")/.."
OUT=${1:-demo/flathead.cast}
ASCIINEMA=${ASCIINEMA:-asciinema}
ARCH=$(uname -m)
for f in build/flathead.sh "build/flathead-mini-$ARCH" "build/flathead-full-$ARCH"; do
  [ -f "$f" ] || { echo "missing $f (run ./build.sh)" >&2; exit 1; }
done
W=$(mktemp -d "${TMPDIR:-/tmp}/flathead-demo.XXXXXX")
NAME=flathead-demo-vps
cleanup() { podman rm -f "$NAME" >/dev/null 2>&1 || true; [ -n "${W:-}" ] && rm -rf "${W:?}"; }
trap cleanup EXIT

# --- the work directory the session runs in
cp build/flathead.sh "build/flathead-mini-$ARCH" "build/flathead-full-$ARCH" "$W/"
printf '#!/bin/sh\necho "hello from an embedded script, args: $*"\n' > "$W/hello.sh"
mkdir "$W/emptyroot"

# --- the target "VPS"
ssh-keygen -q -t ed25519 -N '' -f "$W/key" -C flathead-demo
PUB=$(cat "$W/key.pub")
podman rm -f "$NAME" >/dev/null 2>&1 || true
podman run -d --name "$NAME" -e PUB="$PUB" -p 127.0.0.1:2222:22 docker.io/library/alpine:3.22 sh -c '
  apk add --no-cache openssh >/dev/null 2>&1 && adduser -D -s /bin/sh demo &&
  echo "demo:$(head -c12 /dev/urandom | base64)" | chpasswd &&
  mkdir -p /home/demo/.ssh && echo "$PUB" > /home/demo/.ssh/authorized_keys &&
  chown -R demo:demo /home/demo/.ssh && chmod 700 /home/demo/.ssh && chmod 600 /home/demo/.ssh/authorized_keys &&
  ssh-keygen -A >/dev/null && exec /usr/sbin/sshd -D -e' >/dev/null
cat > "$W/ssh_config" <<EOT
Host vps
  HostName 127.0.0.1
  Port 2222
  User demo
  IdentityFile $W/key
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR
EOT
up=0
for _ in $(seq 1 60); do
  if ssh -F "$W/ssh_config" -o ConnectTimeout=2 vps true 2>/dev/null; then up=1; break; fi
  sleep 1
done
[ $up = 1 ] || { echo "the demo target did not come up" >&2; exit 1; }

# --- record (script(1) supplies a terminal when run without one)
CMD="bash $PWD/demo/narrate.sh $W"
if [ -t 0 ]; then
  "$ASCIINEMA" rec --overwrite -q -i 2 --cols 130 --rows 34 -t "flathead $(sed -n 's/^FH_VERSION=//p' posix/flathead.sh)" -c "$CMD" "$OUT"
else
  script -qefc "$ASCIINEMA rec --overwrite -q -i 2 --cols 130 --rows 34 -t 'flathead $(sed -n 's/^FH_VERSION=//p' posix/flathead.sh)' -c '$CMD' '$OUT'" /dev/null
fi
echo "recorded $OUT"
