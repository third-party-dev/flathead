#!/bin/sh
#flathead: needs-host curl.se
#flathead: min-disk 50M
# M6 end-to-end demo: embedded busybox ash, embedded curl, embedded CA bundle.
set -eu
. "$FLATHEAD_FACTS"
echo "host: $ID $VERSION_ID ($LIBC, init=$INIT, arch=$ARCH)"
echo "shell: $(busybox sh -c 'echo busybox ash')"
echo "curl:  $(curl --version | head -n1)"
if [ "${FLATHEAD_DRY_RUN:-}" = 1 ]; then echo "dry run: would fetch https://curl.se/"; exit 0; fi
curl --cacert "$CURL_CA_BUNDLE" -fsS -o /dev/null -w 'https://curl.se/ -> HTTP %{http_code} (TLS verified with embedded CA bundle)\n' https://curl.se/
