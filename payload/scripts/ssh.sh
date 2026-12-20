#!/bin/sh
# usage: dbclient [dbclient args...]   (dropbear's ssh client, embedded)
set -eu
: "${FLATHEAD:?must be launched via flathead run}"
exec "$FLATHEAD" execute dropbearmulti dbclient "$@"
