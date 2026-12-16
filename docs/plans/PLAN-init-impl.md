# flathead: detailed plan

Expands [init-plan.md](init-plan.md). Where this document makes a decision the
init plan left open, it is marked **Decision**. Open questions are collected at
the end.

## 1. Goal and non-goals

**Goal.** One static executable, copied over SSH to a fresh Linux VPS, that
checks baseline requirements and then configures the host without using the
distro package manager and without assuming `curl`, `wget` or a package index.
It runs as the current user (use `sudo` or `su` for root), works on any
distribution (glibc or musl) on x86_64 and aarch64, and supports IPv4 and
IPv6. Everything it needs is inside the one file.

**Non-goals (v1).**
- No non-Linux targets, no 32-bit, no musl/glibc dynamic builds.
- No configuration-management DSL, and no built-in setup script. What gets
  configured is whatever scripts are embedded: ordinary shell plus a few
  embedded binaries.
- No signing or authenticity checks, no compression (section 9, section 3).
- No self-update.

## 2. Architecture overview

```
flathead (one file)
┌──────────────────────────────┐
│ Go launcher (static ELF)     │  <- built with CGO_ENABLED=0
├──────────────────────────────┤
│ payload blobs (concatenated) │  <- busybox, curl, scripts, data
│ index                        │
│ footer (fixed size, magic)   │  <- always the last bytes of the file
└──────────────────────────────┘
```

The launcher is a normal ELF and runs without the trailer (it then has an
empty payload set; only `embed` and `stripped` are useful). The trailer is
read from the end of the launcher's own file via `/proc/self/exe`, falling
back to `os.Executable()`.

Everything is Linux-only, so the launcher may use `golang.org/x/sys/unix`
(`MemfdCreate`, `Execveat`) directly.

## 3. Trailer format (version 1)

All integers little-endian. No padding between fields.

### Footer (fixed 64 bytes, the last bytes of the file)

The magic is last, so detection is one read at `EOF-64`.

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | format version (u32, starts at 1) |
| 4 | 4 | flags (u32, reserved, must be 0) |
| 8 | 8 | `trailer_len`: bytes from trailer start to EOF, footer included |
| 16 | 8 | `index_off`: offset of the index from trailer start |
| 24 | 8 | `index_len` |
| 32 | 4 | `entry_count` |
| 36 | 4 | reserved, zero |
| 40 | 16 | reserved, zero |
| 56 | 8 | magic `"FLATHEAD"` |

The index is immediately followed by its own 32-byte SHA-256 (`index_len`
excludes that hash). The original launcher length is `filesize - trailer_len`.

**Decision.** The exact layout is fixed in `format.go` and pinned by a golden
test file, not by this table.

### Index

A sequence of `entry_count` records, each:

| Field | Type | Notes |
|---|---|---|
| name | u16 length + bytes | no `/`, no NUL, not `.`/`..`, unique, ≤255 bytes |
| type | u8 | 1 binary, 2 script, 3 data, 4 busybox (see below) |
| mode | u16 | permission bits used on extract (e.g. 0755) |
| offset | u64 | from trailer start |
| length | u64 | |
| sha256 | 32 bytes | of the stored bytes |

Types: `binary` (ELF run via `execute`), `script` (`#!` text run via `run`),
`data` (opaque, only `extract`), and `busybox`. The `busybox` type is a special
case but still an ordinary index entry: a prebuilt static BusyBox, always
named `busybox`, at most one per file, run like a `binary` and used for applet
dispatch. A trailer with two `busybox` entries or a wrongly named one is
invalid.

### Versioning rules

- A launcher refuses a trailer whose version is higher than it knows, with a
  message naming both versions.
- It accepts lower versions only if a reader for them is still compiled in
  (v1 only, for now).
- Unknown `type` values are skipped by listing commands but cannot be run.
- **No compression.** Payloads are stored verbatim so they can be executed
  straight from memory, with no decompression step. (A future version would
  need a new flag and a version bump.)

### Reading and validating

1. `stat` self; need at least footer-size bytes.
2. Read last footer bytes; check magic then version.
3. Check `trailer_len` ≤ file size and ≥ footer size.
4. Read the index, check its SHA-256 against the footer, then parse it.
5. For every entry, check `offset+length` lies inside the payload area and
   entries do not overlap.
6. Entry payload SHA-256 is checked **lazily, at use** (init plan: "verify
   before use"). `flathead verify` checks all of them.

No trailer, bad magic, or failed index hash are distinct, clearly named errors.
A file with the magic but corrupt contents is an error, never "treated as no
trailer".

## 4. Dispatch

```
name := basename(argv[0]); name = strings.TrimLeft(name, "-")
if strings.HasPrefix(name, "flathead") -> subcommand parser
else if index has name                  -> run entry by type
else if busybox applet list has name    -> busybox exec
else                                    -> "flathead: <name>: not found", exit 127
```

- The applet list is obtained once by running the embedded `busybox --list`
  and cached in memory for that process; it is never used to retry after a
  failed exec. Only entries are authoritative, so no "try A, fall back to B on
  error" logic anywhere in dispatch.
- Embedded entries win over applets of the same name. That is how an embedded
  `curl` shadows a BusyBox `wget`-style applet if one ever shares a name.
- Reading `argv[0]` only works for symlinks/hardlinks if the launcher
  identifies its own file through `/proc/self/exe` (not `argv[0]`). Do that.
- `flathead` prefix match is intentional so copies such as `flathead-arm64`
  work.
- A dispatched entry gets `argv[0]` = the name used, and the remaining args
  unchanged.

## 5. Subcommands

| Command | Behaviour |
|---|---|
| `flathead` / `help` | no arguments prints this help: usage, version, trailer version, entry count |
| `list` | name, type, size, short hash of each entry |
| `verify` | check every entry hash; non-zero exit on any failure |
| `busybox [applet [args]]` | no args: list applets. Otherwise exec the applet |
| `embed [-t type] [-m mode] NAME FILE` | add or replace an entry (see below) |
| `execute NAME [args]` | exec an embedded binary (section 6) |
| `run [--dry-run] NAME [args]` | run an embedded script, supervised (sections 6.3 and 8) |
| `extract NAME DEST` | write an entry to DEST, mode from the index; refuse to overwrite unless `-f` |
| `stripped DEST` | write the launcher bytes before the trailer to DEST (mode 0755) |
| `preflight` | run only the baseline checks (section 7) |

`execute` replaces the process (`exec`) so exit status and signals pass through
untouched. `run` supervises the script and passes its exit status through
(section 10).

There is no `install` subcommand for now; install behaviour can be an embedded
script later.

**`embed` semantics.** Build the complete new file in a temp file **in the same
directory** as the destination (same filesystem, so `rename` is atomic), `fsync`
it, copy the mode, then `rename` over the target. Never edit in place. Steps:
read old trailer, copy launcher bytes, copy surviving payloads, append the new
payload, write a fresh index and footer. `-o OUT` writes elsewhere instead of
replacing self; replacing a running executable is allowed on Linux because
`rename` leaves the old inode alive. Re-embedding the same name replaces it
and the old bytes are dropped (no dead space).

## 6. Execution

### 6.1 Binaries

1. Locate entry, read bytes, verify SHA-256, else abort.
2. `memfd_create("flathead:NAME", MFD_CLOEXEC | MFD_EXEC)`; on `EINVAL`
   (kernel < 6.3 doesn't know `MFD_EXEC`) retry once **without** `MFD_EXEC`.
   That is feature detection on a specific errno for a flag, not a retry of a
   failed run.
3. Write the bytes, then seal with
   `F_ADD_SEALS` (`F_SEAL_WRITE|SHRINK|GROW|SEAL`) so nothing can modify it.
4. `execveat(fd, "", argv, envp, AT_EMPTY_PATH)`.
5. If steps 2-4 fail (`EPERM` from `vm.memfd_noexec=2`, `ENOSYS`, `EACCES` on
   hardened kernels), fall back to **extract-and-exec**:
   - Make a private directory with `mkdtemp` (mode 0700) under the first
     candidate in `$XDG_RUNTIME_DIR`, `/run/user/UID`, `/run` (if writable),
     `/dev/shm`, `$TMPDIR`, `/tmp`, `/var/tmp` where exec works. "Where exec works" is tested, not guessed: check the mount
     flags from `/proc/self/mountinfo` for `noexec`, and the final test is the
     actual `execve`.
   - Write file `0700`, `fsync`, close, exec.
   - If the exec fails with `EACCES`/`EPERM` on a candidate, remove the file
     and try the next directory.
6. If every option fails, exit 126 with one message listing each attempt and
   its errno.

Because `exec` replaces the launcher, nobody is left to delete the temp file
afterwards. See section 10 for how that is handled.

### 6.2 `argv[0]` and busybox

For applets run `memfd busybox` with `argv = [applet, args...]` and
`argv[0]` set to the applet name. BusyBox picks the applet from `argv[0]`, so
this works even though the file is a memfd. When invoked as plain
`flathead busybox ash -c ...` pass `["busybox", "ash", ...]`.

### 6.3 Scripts

A shebang script cannot be `execveat`'d from a memfd by the kernel: the
kernel re-opens `/proc/self/fd/N`-style paths for the interpreter and the
close-on-exec fd is gone by then. So:

1. Verify entry; write script text to a sealed memfd (without `MFD_CLOEXEC`
   so the interpreter inherits it).
2. Parse only the first line for `#!interp [arg]`. `/bin/sh`, `/bin/ash`,
   `/usr/bin/env sh` and `/usr/bin/env busybox` are **rewritten** to the
   embedded busybox ash, so scripts do not depend on the host's shell. Any
   other interpreter resolves through PATH.
3. Exec `interp [arg] /proc/self/fd/N args...` (via the memfd for busybox
   itself, section 6.1).
4. **stdin stays free**: the script is read by path, never piped, so scripts
   can read stdin and `ssh -t` interactivity works.
5. Needs `/proc` mounted. Preflight checks that. If it is missing, fall back
   to extracting the script to a private temp file as in 6.1.

### 6.4 Environment for children

Before exec-ing a script, `run` builds a private "bin" directory
(`$RUNDIR/bin`) containing symlinks, created internally (this is not the
dropped `install` subcommand), for every embedded binary and `busybox`, and puts it **first** on `PATH`. This makes
`curl` and the other embedded tools resolvable from any child process,
including children of children, which shell functions would not.

Symlinks point at the flathead file path. Dispatch then maps `curl`, `jq`,
etc. back to the embedded entry (section 4). The cost is one extra exec hop
(launcher then memfd binary); acceptable.

Environment set for children:

- `PATH=$RUNDIR/bin:$PATH`
- `FLATHEAD=<absolute path of the file>`, `FLATHEAD_RUNDIR=$RUNDIR`,
  `FLATHEAD_BIN=$RUNDIR/bin`, `FLATHEAD_FACTS=$RUNDIR/facts.env`
- `CURL_CA_BUNDLE` / `SSL_CERT_FILE` pointing at the extracted CA file (the
  CA bundle is a `data` entry extracted lazily into `$RUNDIR`)

### 6.5 BusyBox ash and PATH overrides

BusyBox is a prebuilt static binary (section 11), so its build options are
not ours to choose. If it was built with `FEATURE_SH_STANDALONE` or
`FEATURE_PREFER_APPLETS`, ash runs an applet in-process and ignores PATH
overrides of that applet's name.

**Decision.** Do not depend on overriding an applet name by PATH. Embedded
tools that are not BusyBox applets (`curl`) resolve by bare name through
`$RUNDIR/bin` as intended. Anything that would shadow an applet is called by
explicit path (`$FLATHEAD_BIN/NAME`). A test records what the embedded
BusyBox actually does (`busybox ash -c 'PATH=/x:$PATH; type wget'`) so a change
in a new BusyBox release is noticed.

## 7. Baseline preflight

Runs before a script starts and before anything is changed. Checks are ordered
cheapest and most fundamental first. Each reports `ok`, `warn` or `FAIL` with a
one-line reason. Any `FAIL` stops with exit 2 and no side effects. `warn`
continues. `--check-only` stops after reporting. `--force` turns a FAIL of a
non-critical check (anything except arch and exec capability) into a warn.

flathead runs as the **current user**. It never checks for or requires root by
itself; a script that needs root says so (section 8) and the user re-runs the
command under `sudo` or `su`.

| Check | Fails when | Notes |
|---|---|---|
| arch | the embedded payloads do not match `runtime.GOARCH` | A mismatched launcher cannot start at all, so this is the "wrong embedded binaries" case |
| kernel | < 3.19 (no `execveat`) → warn only, extract fallback | `memfd_create` needs 3.17 |
| privilege | the script declares `needs-root` and euid ≠ 0 | Message says to re-run with `sudo` or `su`. Otherwise the euid is only reported |
| /proc | not mounted | warn (script fallback, section 6.3) |
| exec capability | neither memfd-exec nor any extract dir works | FAIL; tested by actually executing the embedded busybox (`busybox true`) |
| clock | system time before the embedded build timestamp, or more than 24 h after it | Bad clocks break TLS. The build date is in the trailer metadata. FAIL if clearly in the past |
| disk space | less than the script's `min-disk` (default 100 MiB) free where the rundir lives | `statfs`; extra paths may be named by the script |
| memory | < 256 MiB total | warn |
| DNS | name resolution fails | Checked **per address family**: A and AAAA separately, for the script's declared hosts (default `example.com`). Pass if at least one family works; warn if exactly one does; FAIL if neither. Uses Go's pure resolver, so no libc is needed |
| connectivity | TCP connect to port 443 of the declared hosts fails | Also per family (IPv4 and IPv6), same pass/warn/FAIL rule. Skipped if the script declares no hosts |
| init system | PID 1 is not systemd, openrc, runit or s6 | warn; exported as `INIT=unknown`. Read `/proc/1/comm` and `/run/systemd/system` |
| libc | none | informational: `LIBC=glibc\|musl\|unknown`, found by looking for `ld-musl-*` or `ld-linux-*` loaders. The embedded binaries are static, so this only informs scripts |
| distro | none | informational: `ID` and `VERSION_ID` from `/etc/os-release` |
| lock | an `exclusive` script is already running (section 10) | FAIL with the holder's PID |
| SELinux/AppArmor | enforcing | warn (can block memfd exec) |

Preflight writes the facts it found as shell-sourceable `KEY=value` lines to
`$RUNDIR/facts.env` (path in `$FLATHEAD_FACTS`) so scripts can source it
instead of re-probing. The standalone `flathead preflight` runs the same
checks with no script declarations.

## 8. Running embedded scripts

Everything lives in the one file: scripts are ordinary `script` entries, and
there is **no special setup script and no fixed entry point**. A bare
`flathead` prints help. The user names what to run:

```sh
scp flathead user@vps: && ssh -t user@vps 'sudo ./flathead run NAME [args]'
```

`flathead run NAME [args]` does, in order:

1. Read the `#flathead:` header lines of the script (below).
2. Preflight, including the script's declared requirements.
3. If the script is `exclusive`, take the lock (section 10).
4. Build the rundir and PATH (section 6.4).
5. Run the script (section 6.3), supervised.

Scripts may call other embedded scripts and binaries by bare name through
`PATH`, or with `flathead run NAME`. Shared shell helpers are just another
script entry that a script copies out with
`flathead extract lib.sh "$FLATHEAD_RUNDIR/lib.sh"` and sources.

### Header lines

Read only from the leading comment block, before the first non-comment line:

```sh
#!/bin/sh
#flathead: needs-root
#flathead: needs-host github.com
#flathead: min-disk 2G
#flathead: needs-init systemd
#flathead: exclusive
```

| Key | Meaning |
|---|---|
| `needs-root` | FAIL unless euid is 0 |
| `needs-host H` | add H to the DNS and connectivity checks (repeatable) |
| `min-disk SIZE [PATH]` | free space needed under PATH (default: the rundir) |
| `needs-init NAME` | FAIL unless the init system matches |
| `exclusive` | take the per-user lock for the whole run |

An unknown `#flathead:` key is a FAIL: a typo must not silently disable a check.

## 9. Integrity

- The SHA-256 of each entry and of the index detects **corruption** (a
  truncated `scp`, flipped bits). It does not detect tampering, because
  anyone who can edit the file can edit the hashes.
- **Decision.** No signing in v1 and no embedded keys. The build writes a
  `flathead-ARCH.sha256` file beside each artifact; users may compare it
  after copying, but nothing depends on it.
- Downloads a script performs itself (with the embedded curl) should pin the
  expected SHA-256 in the script and never trust "latest".
- Never `eval` fetched text and never pipe curl to a shell.
- Entry names are validated on `embed` and on extract (no path separators).
- `extract` and `stripped` write a temp file and `rename` it into place, using
  `O_EXCL|O_NOFOLLOW`, so a pre-planted symlink cannot redirect them.

## 10. Temp files, concurrency, safe reruns

### Rundir

- `$RUNDIR` is created per invocation with `mkdtemp`, mode 0700, owned by the
  current euid, in the first usable base from section 6.1: `$XDG_RUNTIME_DIR`,
  `/run/user/UID`, `/dev/shm`, `$TMPDIR`, `/tmp`, `/var/tmp` (and `/run` when
  writable, as root). The name begins `flathead.`.
- Every temp artefact (extracted binaries, the symlink `bin`, facts, the CA
  bundle) lives inside it.

### Cleanup despite `exec`

`execve` replaces the launcher, so nobody is left to delete files afterwards.

- **Supervised (default for `run`).** The launcher does not exec the script.
  It forks the child, forwards `SIGINT`, `SIGTERM`, `SIGHUP` and `SIGQUIT`,
  waits, removes `$RUNDIR`, and exits with the child's status (`128+signal` if
  killed). `SIGKILL` or power loss leaves a stale dir (below).
- **Direct (`execute`, dispatch by name).** Plain `exec`. The memfd path
  leaves nothing on disk, so nothing needs cleaning.
- Rule: **any code path that leaves a file on disk is supervised.** If the
  extract fallback is needed in direct mode, the launcher switches to
  supervised.

### Stale dirs

At startup the launcher scans the base dirs for `flathead.*` entries owned by
the current user whose lock is not held (`flock` try) and removes them. It
never touches other users' directories.

### Locking

- Only `exclusive` scripts lock; other scripts may run concurrently.
- One `flock(LOCK_EX|LOCK_NB)` per user on `$XDG_RUNTIME_DIR/flathead.lock`
  (falling back to `/tmp/flathead-UID.lock`), held by the supervising launcher
  and inherited by children. A second run fails fast with the holder's PID,
  which is written into the lock file.
- The kernel releases the lock on death, so there is no stale-lock cleanup.
- `embed` and `stripped` take no lock: they touch only their own output paths
  and are atomic by `rename`.

### Safe reruns

The launcher keeps no state between runs. Rerun safety is a convention for
script authors, documented here and not enforced:

- Check, then act; never blind-append.
- Before changing a config file for the first time, copy it to
  `FILE.flathead-orig` if that copy does not exist.
- Honour `FLATHEAD_DRY_RUN=1` (set by `flathead run --dry-run`) by printing what
  would change instead of changing it.

## 11. Build pipeline

Layout (proposed):

```
flathead/
  cmd/flathead/main.go
  internal/trailer/   format.go reader.go writer.go
  internal/exec/      memfd.go extract.go
  internal/preflight/
  import/             third-party payloads (below)
    SOURCES           name, version, URL, SHA-256, date fetched
    busybox-x86_64  busybox-aarch64
    curl-x86_64     curl-aarch64
    cacert.pem
  payload/
    manifest.toml     what to embed, per arch
    scripts/          embedded scripts
    data/
  Makefile  (or build.sh)
  test/
```

### The import folder

- `import/` holds every prebuilt third-party file the build embeds. `SOURCES`
  pins each by version and SHA-256; `make import` downloads missing files and
  fails on a hash mismatch. The downloaded binaries are **not committed to
  git** (`import/*` is git-ignored except `SOURCES` and the fetcher scripts);
  the fetcher scripts and `SOURCES` are committed, so any checkout can
  reproduce `import/` with `make import`.
- **BusyBox comes from Alpine's `busybox-static` package** (static musl, so it
  runs on glibc and musl hosts; published for x86_64 and aarch64; kept
  current with security fixes). `make import` downloads the pinned `.apk` from
  `dl-cdn.alpinelinux.org`, extracts `bin/busybox.static` to
  `import/busybox-ARCH`, and checks its SHA-256 against `SOURCES`. Only that
  hash is verified; Alpine's package signature is not checked. Fallbacks, in
  order: the prebuilt binaries on busybox.net (older), then a one-time musl
  container build kept in `import/`.
- **BusyBox is embedded as a prebuilt static binary.** No source build, no
  custom `.config`, no fork or patches. It is a special entry in the trailer:
  type `busybox`, the fixed name `busybox`, at most one per file (section 3).
- curl is a separate `binary` entry, never linked into the launcher.

### Steps (`make ARCH=amd64|arm64`, plus `make all`)

1. Build the launcher: `CGO_ENABLED=0 GOOS=linux GOARCH=$ARCH go build
   -trimpath -ldflags '-s -w -buildid=' -o build/$ARCH/launcher`. It is
   reproducible with a pinned Go version.
2. Verify `import/` against `SOURCES`.
3. Check that each binary is static (`readelf`: no INTERP) and has the right
   machine (x86-64 or AArch64).
4. Embed **last**, using the launcher's own `embed`, so the build exercises the
   same code the users run.
5. Emit `flathead-$ARCH` and `flathead-$ARCH.sha256`. A JSON `meta` entry in
   the trailer records names, versions, hashes, the cacert date and the
   build timestamp used by the clock check.
6. Final gate: run `verify` on the artefact and the host-matching tests
   (section 12).

### Rules from the init plan, enforced

- **Trailer last.** Nothing post-processes the final file: no `strip`,
  `objcopy`, UPX, or `go build` after step 4. A build check confirms the magic
  is the last 8 bytes.
- **Curl stays separate** from the launcher so it can be replaced without a
  rebuild.

### Curl and CA bundle updates

- Source: stunnel/static-curl release artefacts (8.22.0 or later). A
  `make update-curl VERSION=x.y.z` target downloads, prints the hashes, and
  edits `import/SOURCES` for a human to review and commit.
- The CA bundle is curl.se's `cacert.pem`, pinned with its published SHA-256
  and date.
- **A bundle older than 120 days produces a warning**, never a failure: once
  at build time, and again from `flathead list` and `preflight`, which read the
  date from the `meta` entry.
- Check per release whether static-curl already carries its CA store. Either
  way, scripts set `CURL_CA_BUNDLE` explicitly to the embedded bundle.

## 12. Tests

### Execution policy

Write the whole matrix, but **run only the tests that match the build host**.
There is no QEMU, no cross-architecture run, and no pulling of other distros
to execute tests.

- Each test declares what it needs (`arch`, `libc`, minimum kernel, root or
  user-namespace support, a tool such as `unshare`).
- The runner detects the host (`uname -m`, glibc or musl, kernel version, and
  whether `unshare -rm` works) and reports each test as `PASS`, `FAIL` or
  `SKIP (needs: ...)`. A skipped test is never a failure.
- Mount and sysctl scenarios use `unshare --user --map-root-user --mount
  --pid` where available so they work without real root.
- The other architecture and libc are still **built**; they are simply
  untested until someone runs the suite on such a host.

### Unit (Go, run anywhere)

- Trailer: round-trip write and read; golden bytes for v1; corrupt magic,
  truncated footer, bad index hash, overlapping or out-of-range entries,
  hostile names (`../x`, NUL, too long), duplicate names, a second `busybox`
  entry, a higher version.
- `embed`: add and replace; atomic rename (a kill between write and rename
  leaves the original intact); mode preserved; trailer still last.
- `stripped`: output equals the original launcher bytes exactly.
- Dispatch: `flathead`, `-flathead`, `flathead-arm64`, entry beats applet,
  applet, unknown → 127.
- Preflight: header parsing, unknown key rejected, per-family DNS and
  connectivity pass/warn/FAIL combinations (with stubbed resolver).

### Integration (table-driven)

Each case runs `flathead verify && flathead run test-script` unless noted.

| Scenario | How | Expect | Needs |
|---|---|---|---|
| plain | normal host or container | memfd path used | any |
| `/tmp` `noexec` | remount in a mount namespace | memfd still works; with memfd off the fallback skips /tmp | `unshare` |
| `vm.memfd_noexec=1` | sysctl in a pid namespace | `MFD_EXEC` path works | kernel ≥ 6.3, `unshare` |
| `vm.memfd_noexec=2` | same | falls back to an extract dir | kernel ≥ 6.3, `unshare` |
| kernel without `MFD_EXEC` | host kernel | `EINVAL` retry works | kernel < 6.3 |
| nothing executable | every dir `noexec`, memfd blocked | exit 126, every attempt listed, no files left | `unshare` |
| no `/proc` | minimal chroot | script fallback or clear warning | `unshare` |
| seccomp denies `memfd_create` | container runtime option | extract fallback | docker or podman |
| read-only root | `ro` rootfs with tmpfs | works | `unshare` |
| full disk | tiny tmpfs | preflight FAIL, no partial files | `unshare` |
| nothing but sh | rootfs with no curl, wget or python | works | any |
| non-root user | run as an unprivileged user | works; `needs-root` script fails with the sudo hint | any |
| IPv4-only and IPv6-only | network namespace with one family | warn, still runs | `unshare --net` |
| SIGINT or SIGTERM during `run` | send signal | child gets it; rundir removed | any |
| SIGKILL of the supervisor | `kill -9` | stale dir; the next run reaps it | any |
| concurrent `exclusive` scripts | start two | second fails fast with the PID | any |
| concurrent non-exclusive | start two | both run | any |
| PATH override | `type curl` inside a script | resolves to the rundir symlink | any |
| stdin | `echo hi \| flathead run cat-stdin` | script reads `hi` | any |
| clock skew | clock set in the past (namespace or `faketime`) | clock check FAILs | `unshare --time` or `faketime` |
| libc and arch | the host's own | same results on glibc and musl hosts, x86_64 and aarch64 | host-decided |

### Release gate

- `verify` passes on both artefacts, and the trailer magic is the last 8 bytes.
- All host-matching tests pass; the report lists the skipped tests so it is
  clear what was not exercised.
- A real-host smoke run on each architecture is recommended, not required.

## 13. Milestones

1. **M1: trailer and dispatch.** Format, reader and writer, `list`, `verify`,
   `embed`, `extract`, `stripped`, unit tests. No exec yet.
2. **M2: execution.** memfd path, extract fallback, scripts via memfd,
   supervised cleanup, `busybox`, `execute`, `run`, internal PATH symlinks.
3. **M3: preflight and `run` features.** All checks (both address families),
   facts file, header parsing, locking, stale reaping.
4. **M4: build pipeline.** `import/` with pinned payloads, both architectures,
   reproducible-build check, `.sha256` files.
5. **M5: test matrix.** Written alongside M1 to M4; this milestone completes
   the integration scenarios and the host-matching runner.
6. **M6: end-to-end demo.** One small embedded script that exercises busybox,
   curl and the CA bundle.

Each milestone is usable on its own: after M2 you can push the file and run
embedded scripts.

## 14. Risks

| Risk | Mitigation |
|---|---|
| A hardened kernel blocks both memfd exec and every writable exec dir | Fail clearly (126) with the attempts listed; preflight detects it before any change |
| `vm.memfd_noexec` behaves differently across kernels | Scenarios are written for 6.3+ and pre-6.3; run where the host allows |
| Prebuilt BusyBox may have `FEATURE_SH_STANDALONE` or `PREFER_APPLETS` on, so ash ignores PATH overrides of applet names | Never rely on overriding an applet name. Scripts call a non-applet by bare name (`curl`) or any override by explicit path (`$FLATHEAD_BIN/NAME`). A test records the actual behaviour |
| Static curl release disappears or changes layout | Pin by hash; keep the artefact in `import/` |
| Stale CA bundle breaks TLS on a new host | 120-day warning; scripts pass `--cacert` explicitly |
| A tool in the build chain drops the trailer | Trailer-last rule and the EOF-magic gate |
| Untested arch or libc | Tests exist but only host-matching ones run; the skip report makes the gap visible |
| Large file over a slow link | Document `scp -C`; no compression by design |

## 15. Decisions and open items

### Decided (by the project owner)

- No signing or authenticity checking in v1; SHA-256 integrity only.
- Bare `flathead` prints help.
- Runs as the current user; use `sudo` or `su` for root. No root check except
  when a script declares `needs-root`.
- No compression: payloads are stored verbatim and run directly from memory.
- Be distribution agnostic. All tests are written but only host-matching
  tests are run.
- IPv4 and IPv6 are both supported.
- BusyBox comes from Alpine's `busybox-static` package, pinned by SHA-256 in
  `import/SOURCES`. It is a prebuilt static binary and a special trailer
  entry, with no
  custom config.
- No `install` subcommand for now; install behaviour can be an embedded script
  later. (The rundir PATH symlinks in section 6.4 stay as an internal detail.)
- A CA bundle older than 120 days warns, never fails.
- No setup script: everything is self-contained in the single file and the
  user names the script to run.
- Third-party artefacts live in an `import/` folder in the project. The
  binaries are not committed to git; the fetcher scripts and `SOURCES` are.

### Still open

1. Whether `run` should offer a default entry name later (deliberately omitted
   for now).
