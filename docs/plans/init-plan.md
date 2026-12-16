# flathead: plan summary

## Goal
A single static executable pushed over SSH to a new Linux VPS (no curl
assumed) that can configure the system without the distro package manager.
It checks baseline dependencies first and stops if any are missing.

## Design
- Outer launcher in Go (CGO_ENABLED=0). No BusyBox fork or patches.
- Embedded: static BusyBox, static curl with CA bundle (e.g.
  stunnel/static-curl 8.22.0+), scripts, data and other binaries.
- Payloads live in a trailer appended to the launcher, not in ELF sections,
  so they can change without recompiling. The trailer has an index (name,
  type, offset, length, SHA-256) and a fixed-size footer with a magic value.
- Targets: x86_64 and aarch64, one build per architecture.

## Dispatch (basename of argv[0], leading "-" stripped)
- Name starts with "flathead": parse subcommands.
- Otherwise: embedded entry of that name, else BusyBox applet, else error.
  Decide from the index and `busybox --list`, never by retrying on failure.

## Subcommands
- busybox [applet [args]]
- embed: add data, scripts or binaries (write a new file, then rename)
- execute NAME [args]: run an embedded binary
- run NAME [args]: run an embedded #! script
- extract NAME DEST
- stripped DEST: copy the original flathead without a trailer to DEST.
- install DIR (proposed): create the symlinks

## Execution
- Verify each entry's SHA-256 before use.
- Binaries: memfd_create + execveat(AT_EMPTY_PATH). If that fails, extract
  to a private temp directory on an executable filesystem (try /run,
  /dev/shm, $TMPDIR, /tmp, /var/tmp), then execute. If both fail, report it.
- Scripts: pass to the interpreter through a memfd; keep stdin free.
- Child scripts find curl and others through symlinks on PATH, not shell
  functions.
- BusyBox ash should not prefer its own applets over PATH overrides.

## Constraints
- Append the trailer last: strip, objcopy or UPX may discard it.
- The trailer hashes detect corruption, not tampering. Sign or pin the
  final file and verify it before pushing.
- Keep curl as separate executables rather than linking them.

## To flesh out
- Trailer binary format and versioning
- Baseline preflight checks (root, clock, DNS, disk space, init system)
- Entry point: how the setup script is chosen and invoked
- Temp file cleanup, concurrency and safe reruns
- Build pipeline, curl and CA bundle updates
- Tests, including noexec mounts and vm.memfd_noexec