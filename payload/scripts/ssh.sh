#!/bin/sh
# usage: ssh [dbclient args...]   (dropbear's ssh client, embedded; options differ from OpenSSH)
set -eu
: "${FLATHEAD:?must be launched via flathead run}"
exec "$FLATHEAD" execute dropbearmulti dbclient "$@"
