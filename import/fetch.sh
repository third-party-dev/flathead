#!/bin/sh
# Download and verify the payloads listed in SOURCES into this directory.
# usage: fetch.sh [OUTFILE...]   (default: all). Existing files are kept.
# Fails on any SHA-256 mismatch. Needs sh, curl or wget, tar, sha256sum.
set -eu
cd "$(dirname "$0")"
want="$*"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fetch() { if command -v curl >/dev/null; then curl -fsSL --connect-timeout 20 --retry 3 -o "$2" "$1"; else wget -q -T 20 -t 3 -O "$2" "$1"; fi; }
grep -v '^#' SOURCES | grep -v '^[[:space:]]*$' | while read -r out kind member ver date sha url; do
  if [ -n "$want" ]; then case " $want " in *" $out "*) ;; *) continue;; esac; fi
  [ -s "$out" ] && { echo "have  $out"; continue; }
  echo "fetch $out ($ver)"
  work=$tmp/$out
  mkdir "$work"
  fetch "$url" "$work/dl"
  got=$(sha256sum "$work/dl" | cut -d' ' -f1)
  [ "$got" = "$sha" ] || { echo "SHA-256 mismatch for $out: got $got want $sha" >&2; exit 1; }
  case "$kind" in
    raw)    cp "$work/dl" "$out.part" ;;
    apk|tgz) tar -xzf "$work/dl" -C "$work" "$member" && cp "$work/$member" "$out.part" ;;
    txz)    tar -xJf "$work/dl" -C "$work" "$member" && cp "$work/$member" "$out.part" ;;
    tbz)    tar -xjf "$work/dl" -C "$work" "$member" && cp "$work/$member" "$out.part" ;;
    # txzdir: concatenate every file of a directory in the archive, each
    # under a "=== name ===" header (used for per-library license files).
    txzdir) tar -xJf "$work/dl" -C "$work" "$member"
            : > "$out.part"
            for f in "$work/$member"/*; do
              printf '=== %s ===\n' "$(basename "$f")" >> "$out.part"
              cat "$f" >> "$out.part"
              printf '\n' >> "$out.part"
            done ;;
    *) echo "unknown kind $kind" >&2; exit 1 ;;
  esac
  mv "$out.part" "$out"
done
