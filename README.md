# flathead

One static Linux executable that you copy to a fresh VPS over SSH. It checks
the host, then runs the scripts and tools packed inside it, without using the
distro package manager and without needing `curl`, `wget` or Python on the
host. It works on x86_64 and aarch64, glibc or musl, IPv4 and IPv6, and runs as
the current user (use `sudo` or `su` when a script needs root).

The file holds a small Go launcher plus a payload trailer: a static BusyBox,
a static curl with a CA bundle, your scripts and any data. See
[PLAN.md](PLAN.md) for the design and [init-plan.md](init-plan.md) for the
original summary.

## Synopsis

```sh
flathead COMMAND [args]
flathead --version

  list                          show embedded entries
  verify                        check every entry hash
  busybox [applet [args]]       list applets, or run one
  embed [-t type] [-m mode] [-l LICENSE] [-b BASE] [-o OUT] NAME FILE
                                add or replace an entry (FILE '-' reads stdin)
  execute NAME [args]           exec an embedded binary
  run [--dry-run] [--check-only] [--force] NAME [args]
                                run an embedded script (preflight, supervised)
  license NAME                  print the license stored with an entry
  extract [-f] NAME DEST        write an entry to DEST ('-' = stdout)
  stripped [-f] DEST            write the launcher without its trailer
  preflight [--force]           run the baseline checks only
```

flathead looks at the name it was started under. A name that starts with
`flathead` (`flathead`, `flathead-arm64`, `-flathead`) selects the commands
above. Any other name, for example a symlink called `curl` or `ash`, runs the
embedded entry with that name, then a BusyBox applet of that name, otherwise it
exits 127.

## Examples

Push the file to a new host and run a script from it:

```sh
scp flathead-amd64 user@vps:flathead
ssh -t user@vps 'sudo ./flathead run demo'
```

Look around:

```sh
./flathead list                 # name, type, size, mode, short hash
./flathead verify               # exit 1 if any entry is corrupt
./flathead preflight            # baseline checks only, changes nothing
./flathead run --check-only demo
./flathead run --dry-run demo   # script sees FLATHEAD_DRY_RUN=1
./flathead run --force demo     # turn non-critical FAILs into warnings
```

Run embedded tools:

```sh
./flathead execute curl --version
./flathead busybox                  # list applets
./flathead busybox ls -l /
ln -s flathead ash && ./ash -c 'echo hi'     # dispatch by name
```

Add and read entries (the file is rewritten atomically, never edited in place):

```sh
./flathead embed setup ./setup.sh               # type detected: script
./flathead embed -t data -m 0600 token ./token
printf 'hello\n' | ./flathead embed note -      # read from stdin
./flathead embed -o flathead-new setup ./setup.sh   # write elsewhere

./flathead embed -l ./LICENSE tool ./tool       # also store its license
./flathead license tool                         # print it to stdout

./flathead extract setup ./setup.sh             # refuses to overwrite
./flathead extract -f setup ./setup.sh
./flathead extract setup - | less               # '-' writes to stdout
./flathead stripped ./flathead-bare             # launcher only, no payload
```

A script declares what it needs in `#flathead:` header lines. They sit in the
leading comment block and are plain comments to the shell:

```sh
#!/bin/sh
#flathead: needs-root
#flathead: needs-host github.com
#flathead: min-disk 2G /var
#flathead: needs-init systemd
#flathead: exclusive
```

Inside a script, `flathead run` provides:

| Variable | Meaning |
|---|---|
| `FLATHEAD`, `FLATHEAD_RUNDIR`, `FLATHEAD_BIN` | the file, a private temp dir, and a `bin/` of symlinks to embedded tools (first on `PATH`) |
| `FLATHEAD_FACTS` | a sourceable `KEY='value'` file (`ARCH`, `LIBC`, `ID`, `INIT`, `EXEC_METHOD`, ...) |
| `FLATHEAD_DRY_RUN` | `1` under `--dry-run` |
| `CURL_CA_BUNDLE`, `SSL_CERT_FILE` | the embedded CA bundle |

Exit codes: `0` ok, `2` preflight failed (nothing changed), `126` could not
execute, `127` not found, otherwise the script's own status (`128+N` if killed
by signal N).

## Layout

```
flathead-ARCH   (one file)
┌─────────────────────────────────────────────┐
│ Go launcher                                 │  static ELF, CGO_ENABLED=0
├─────────────────────────────────────────────┤  <- trailer start (offsets are
│ payload blobs, stored verbatim              │     relative to here)
│   busybox   curl   cacert.pem   demo ...    │
│   meta.json (build time, versions, hashes)  │
├─────────────────────────────────────────────┤
│ index: name, type, mode, offset, length,    │  one record per entry
│        sha256 of each blob                  │
│ sha256 of the index (32 bytes)              │
├─────────────────────────────────────────────┤
│ footer (64 bytes, ends with "FLATHEAD")     │  always the last bytes
└─────────────────────────────────────────────┘
```

A license is stored as an ordinary `data` entry named `NAME.license` (so the
trailer format is unchanged); `flathead license NAME` prints it.

Builds attach the licenses of the bundled third-party software this way:
`flathead license busybox` (GPLv2, from the BusyBox release tarball) and
`flathead license curl` (curl plus the libraries statically linked into it, from
static-curl's `licenses/` directory). curl's texts are pinned in
`import/SOURCES` like the binaries; the small BusyBox and musl texts are committed in
`payload/legal/` (with their origin in `payload/legal/SOURCES`), together with the
notice templates.

To display the bundled license data explicitly:

```sh
./flathead license busybox          # BusyBox GPLv2 text, source locations, musl notice
./flathead license curl             # curl and library licenses, source locations, musl notice
./flathead license busybox | less   # page it, or redirect: > busybox-license.txt
./flathead license curl > curl-license.txt
```

These print to stdout and nothing else. `flathead list` shows the underlying
`busybox.license` and `curl.license` entries, and `./flathead extract busybox.license -`
prints the same bytes.

**Licensing is your responsibility.** If you distribute a flathead file, or any
binary embedded in it, you are responsible for providing whatever licenses,
notices and source code the law and the licenses of the embedded software
require. The license text and notices that the official build attaches to
`busybox` and `curl` are a convenience, not legal advice, and they do not
cover anything you embed yourself. Use `-l` to attach the license of your own
entries, and check the terms of every binary you add.

Entry types are `binary`, `script`, `data` and `busybox` (always named
`busybox`, at most one). Nothing is compressed, so binaries can run straight
from memory (`memfd_create` + `execveat`). If that is blocked, flathead extracts
to a private directory on an executable filesystem and cleans up afterwards.
The hashes detect corruption, not tampering; there is no signing.

Source tree:

```
cmd/flathead/        launcher: dispatch and commands
internal/trailer/    trailer format, reader, writer
internal/fexec/      memfd exec, extract fallback, rundir, locks
internal/preflight/  header parsing and host checks
import/               pinned third-party payloads (SOURCES, fetch.sh)
payload/scripts/     scripts embedded into every build
test/                integration runner and test scripts
```

## Building

Needs Go, `make`, `curl` or `wget`, `tar` and `readelf`.

```sh
make test          # go vet and unit tests
make all           # build/amd64/flathead-amd64 and build/arm64/flathead-arm64
make integration   # integration tests that match this host (others are SKIP)
make container     # the same as test + all, inside a container (podman or docker)
make update-curl VERSION=8.25.0   # print new SOURCES lines for review
```

`make container` (`container-build.sh`) needs only podman or docker. It builds
an image from `Containerfile.build` (Go 1.24 on Alpine plus the tools above),
bind-mounts the tree and runs `make test all`; pass other make targets as
arguments, or set `ENGINE=docker`. Output lands in `build/` owned by you.

`make` downloads the payloads pinned in `import/SOURCES` and fails on a hash
mismatch. The downloaded binaries are not committed. Each build writes the
launcher alone as `build/ARCH/flathead`, the full file as
`build/ARCH/flathead-ARCH`, and `flathead-ARCH.sha256`.

## Releasing

CI is `.github/workflows/build.yml`.

- A push to the `publish` branch builds both architectures and uploads the
  files as a workflow artifact.
- A tag that starts with `v` builds the same files and creates a GitHub
  release with them.

The version printed by `--version` is the `version` variable in
`cmd/flathead/main.go`. CI does not set it from the tag, so update it before
tagging.

```sh
# 1. Bump the version and commit
$EDITOR cmd/flathead/main.go          # var version = "0.2.0"
git add cmd/flathead/main.go
git commit -m "Release 0.2.0"

# 2. Check that it builds from the same commit CI will see
make test && make all && make integration

# 3. (optional) dry run on CI: push the commit to the publish branch
git push origin HEAD:publish

# 4. Tag and push the tag; CI builds and publishes the release
git tag -a v0.2.0 -m "flathead 0.2.0"
git push origin main v0.2.0
```

If a tag needs to be redone, delete the GitHub release first, then the tag:

```sh
git push origin --delete v0.2.0
git tag -d v0.2.0
```

A release contains `flathead-amd64`, `flathead-arm64` and their `.sha256`
files, plus `flathead-launcher-amd64`, `flathead-launcher-arm64` (the bare
launchers) and `flathead-launcher.sha256`.
