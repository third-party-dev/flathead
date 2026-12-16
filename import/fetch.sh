#!/bin/sh
# Download and verify the payloads listed in SOURCES into this directory.
# usage: fetch.sh [OUTFILE...]   (default: all). Existing files are kept.
# Fails on any SHA-256 mismatch. Only POSIX sh + curl/wget + tar + sha256sum.
set -eu
cd "$(dirname "$0")"
want="$*"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fetch() { if command -v curl >/dev/null; then curl -fsSL -o "$2" "$1"; else wget -q -O "$2" "$1"; fi; }
grep -v '^#' SOURCES | grep -v '^[[:space:]]*$' | while read -r out kind member ver date sha url; do
  if [ -n "$want" ]; then case " $want " in *" $out "*) ;; *) continue;; esac; fi
  [ -s "$out" ] && { echo "have  $out"; continue; }
  echo "fetch $out ($ver)"
  fetch "$url" "$tmp/dl"
  got=$(sha256sum "$tmp/dl" | cut -d' ' -f1)
  [ "$got" = "$sha" ] || { echo "SHA-256 mismatch for $out: got $got want $sha" >&2; exit 1; }
  case "$kind" in
    raw) cp "$tmp/dl" "$out.part" ;;
    apk) tar -xzf "$tmp/dl" -C "$tmp" "$member" 2>/dev/null && cp "$tmp/$member" "$out.part" ;;
    txz) tar -xJf "$tmp/dl" -C "$tmp" "$member" && cp "$tmp/$member" "$out.part" ;;
    *) echo "unknown kind $kind" >&2; exit 1 ;;
  esac
  mv "$out.part" "$out"
  rm -rf "$tmp/dl" "$tmp/bin" "$tmp/curl"
done
