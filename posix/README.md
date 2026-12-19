# flathead, POSIX sh variant

`flathead.sh` is the same idea as the Go launcher in `../`, as one `#!/bin/sh`
file that needs no compiler: the script, then your payload appended after its
last statement (`exit`), which the shell never reads. The CLI follows the Go
version; the file format is its own and **not** compatible with it.

```sh
cp flathead.sh flathead && chmod +x flathead
./flathead embed busybox ./busybox-x86_64      # type detected: busybox
./flathead embed setup ./setup.sh              # script
./flathead embed -t data -m 0600 token ./token
./flathead list; ./flathead verify
ln -s flathead ls && ./ls /                    # busybox applet by name
ln -s flathead setup && ./setup                # embedded script by name
```

Commands: `list verify busybox embed execute run license extract stripped
--version help`, with the same arguments as the Go version (`embed [-t type]
[-m mode] [-l LICENSE] [-b BASE] [-o OUT] NAME FILE`, `extract [-f] NAME DEST`,
`-` for stdin/stdout, ...).

Started under a name that does not begin with `flathead` and is not the file's own name (i.e. through a symlink), it runs, in order:

1. the embedded entry of that name (`binary`, `busybox`, or `script` via `run`),
2. an applet of the embedded busybox (else of a `busybox` found on `PATH`),
3. otherwise it exits 127, except when the name is the file's own name
   (e.g. a copy renamed to `fh`): then the normal CLI runs. A `data` entry exits 126.

## Differences from the Go version

- No `preflight`, `run --check-only`, `needs-root`/`min-disk`/... header checks
  or `exclusive` lock. `run` accepts `--dry-run`; `--force`/`-v` are ignored.
- Binaries cannot run from memory: they are extracted (CRC-checked) to a
  private `0700` dir on an exec-capable filesystem (`$FLATHEAD_TMPDIR`,
  `$XDG_RUNTIME_DIR`, `/run/user/UID`, `/dev/shm`, `$TMPDIR`, `/tmp`, `/var/tmp`;
  noexec mounts are skipped) and removed on exit, including on INT/TERM/HUP.
  Inside `run` the directory is shared, so each tool is extracted once. Dirs
  left by `kill -9` are reaped by the next run of the same user.
- `argv[0]` of an embedded binary is its path under the run dir, whose last
  component is the entry name (so busybox-style multi-call binaries work).
- Entry names: letters, digits and `. _ + @ % , : = -` (no spaces, no `/`).
- No `meta.json` build-info entry; `NAME.license` entries work as before.
- Hashes: CRC (`cksum`, always) and SHA-256 (`sha256sum`/`shasum`/`openssl`,
  if the host has one). They detect corruption, not tampering.
- `extract ... -` streams without verifying; use `verify`.
- A signal sent to the shell alone takes effect after its foreground child
  ends (Ctrl-C, which hits the whole process group, is unaffected).

## File format

```
launcher (this script, LLEN bytes) | zero pad to 512
blob | zero pad to 512   (repeated, stored verbatim)
"\n"
NAME TYPE MODE BLOCK LENGTH CRC SHA256     one text line per entry
FLATHEAD-SH 1 LLEN NLINES                  last line of the file
```

BLOCK is an absolute 512-byte block number, so `dd bs=512 skip=BLOCK` plus a
`bs=1` read for the last partial block cuts out any entry with POSIX tools only.
`embed` rewrites the whole file through a temp file and `mv`.

## Tests

```sh
./test.sh dash        # or: bash, "busybox sh"
```

Uses `../import/busybox-*` and `curl-*` (run `make import`) when present.
