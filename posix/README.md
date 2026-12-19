# flathead.sh

The launcher and CLI, as one POSIX `#!/bin/sh` file that needs no compiler: the
script, then your payload appended after its last statement (`exit`), which the
shell never reads. The top-level [README](../README.md) has the overview; this
file is the detail.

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
--version help`; `embed [-t type] [-m mode] [-l LICENSE] [-b BASE] [-o OUT]
NAME FILE`, `extract [-f] NAME DEST`, `-` for stdin/stdout.

Started under a name that does not begin with `flathead` (i.e. through a
symlink) it runs, in order:

1. the embedded entry of that name (`binary`, `busybox`, or `script` via `run`),
2. an applet of the embedded busybox (else of a `busybox` found on `PATH`),
3. otherwise it exits 127, except when the name is the file's own name
   (e.g. a copy renamed to `fh`): then the normal CLI runs.

A `data` entry exits 126. An explicit entry always wins over a busybox applet.

## Two forms

- **Shell form**: this file as is, run by the host's `/bin/sh`. It uses about 15
  base tools (`dd tail cksum sha256sum cat mkdir chmod mv ln rm ls id uname
  readlink kill`); everything else is shell builtins.
- **ELF form**: the same script embedded as the entry `flathead.sh` in a file
  whose launcher is the Rust stub (`../stub`), plus a `busybox` entry. The stub
  runs the busybox from a memfd as `sh -c <script> NAME args...` and sets
  `FLATHEAD_SELF` (real path of the file) and `FLATHEAD_ARGV0` (the name it was
  started under); the script reads and unsets them. The busybox is mini
  (`../busybox`): just those applets, with ash's standalone mode so applets
  resolve without `PATH`. Needs `/proc` mounted.
  The stub also acts as the embedded busybox when started as `busybox` or with
  `FLATHEAD_AS=busybox`; that is how the script reaches applets and how the
  `busybox` entry is run by name.

Replacing the `busybox` entry (say with a full busybox) is an ordinary `embed`.
`stripped` writes the script alone in shell form, and in ELF form the stub,
`flathead.sh`, the busybox entry and its license.

## Behaviour notes

- No preflight (`run --check-only`, `#flathead:` header checks, `exclusive`
  lock). `run` accepts `--dry-run`; `--force` and `-v` are accepted and ignored.
- Binaries other than the busybox are extracted (CRC-checked) to a private
  `0700` dir and removed on exit, including on INT/TERM/HUP. Candidates, in
  order: `$FLATHEAD_TMPDIR`, `$XDG_RUNTIME_DIR`, `/run/user/UID`, `/dev/shm`,
  `$TMPDIR`, `/tmp`, `/var/tmp`, `$HOME`, the file's own directory; noexec
  mounts are skipped on the first pass and used only as a last resort (enough
  for scripts, not for binaries). Inside `run` the directory is shared, so each
  tool is extracted once. Dirs left by `kill -9` are reaped by the next run of
  the same user.
- `argv[0]` of an extracted binary is its path under the run dir, whose last
  component is the entry name (so multi-call binaries work).
- Entry names: letters, digits and `. _ + @ % , : = -` (no spaces, no `/`).
- Hashes: CRC (`cksum`, always) and SHA-256 (`sha256sum`/`shasum`/`openssl`, if
  there is one). They detect corruption, not tampering.
- `extract ... -` streams without verifying; use `verify`.
- A signal sent to the shell alone takes effect after its foreground child ends
  (Ctrl-C, which hits the whole process group, is unaffected).

## File format

```
launcher (script or stub, LLEN bytes) | zero pad to 512
blob | zero pad to 512   (repeated, stored verbatim)
"\n"
NAME TYPE MODE BLOCK LENGTH CRC SHA256     one text line per entry
FLATHEAD-SH 1 LLEN NLINES                  last line of the file
```

BLOCK is an absolute 512-byte block number, so `dd bs=512 skip=BLOCK` plus a
`bs=1` read for the last partial block cuts out any entry with POSIX tools only.
`embed` rewrites the whole file through a temp file and `mv`. The format is its
own; it is not the old Go trailer.

## Tests

```sh
./test.sh dash        # or: bash, "busybox sh"
```

Uses `../import/busybox-*` and `curl-*` (`import/fetch.sh`) when present. The
ELF form is tested by `../test/elf.sh`.
