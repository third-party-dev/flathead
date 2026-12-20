# flathead

One file you copy to a fresh host. It embeds and runs binaries, scripts and
data. A flathead file holds your payload; started under another name (a
symlink) it runs the embedded entry of that name, else an applet of the
embedded busybox, else exits 127.

![example](./assets/flathead.png)

Current version: see `FH_VERSION` in `posix/flathead.sh` (`flathead --version`).

## Variants

Three variants are released, each with the same CLI and the same payload
format. Every file that contains a busybox also contains its license
(`flathead license busybox`).

| variant | file | host needs | busybox | size |
|---|---|---|---|---|
| **shell** | `flathead.sh` | `/bin/sh` and ~15 base tools (see below) | none unless you embed one | 26 KB |
| **mini** (ELF) | `flathead-mini-x86_64`, `flathead-mini-aarch64` | nothing, not even a shell | mini: ash + 15 applets | ~230 KB |
| **full** (ELF) | `flathead-full-x86_64`, `flathead-full-aarch64` | nothing, not even a shell | full BusyBox, plus curl, `dropbearmulti` (ssh client), `cacert.pem` and the scripts in `payload/scripts/` | ~12 MB |

`flathead.sh` is architecture independent, so the one file serves x86_64 and
aarch64 (3 variants x 2 architectures = 5 release files).

- **shell**: use it when the target is known to have `/bin/sh`. The script uses
  `dd tail cksum sha256sum cat mkdir chmod mv ln rm ls id uname readlink kill`
  plus shell builtins; anything else comes from an embedded busybox (extracted
  at run time) or is simply not available.
- **mini**: a 6 KB Rust stub, `flathead.sh`, and a busybox built with only the
  applets `flathead.sh` itself needs. It runs anywhere (an empty container,
  `FROM scratch`), but a script you run with `flathead run` only has those
  applets, so it likely lacks what you want (`curl`, `grep`, `sed`, `awk`,
  ...). Embed what you need, or replace the busybox (below).
- **full**: the same stub and script with the full-featured BusyBox (default
  applet set, static, ash resolving applets by itself so it works with no host
  tools), static curl, a static `dropbearmulti` (run `flathead run ssh user@host`, or `ssh` by symlink name; same as `flathead execute dropbearmulti dbclient user@host`; it also holds `dropbear`, `dropbearkey`, `scp`) and a CA bundle. This is the "drop it on a bare host and
  run a deployment script" variant.

Replacing the busybox in any ELF file is an ordinary
`flathead embed -l LICENSE busybox ./your-busybox`; use `-l`, otherwise the
previous busybox's license entry stays behind. A busybox you supply must have
ash standalone mode (`FEATURE_SH_STANDALONE`) if the file will run on a host
without those tools.

## Usage

```sh
flathead list                          # name, type, size, mode, short hash
flathead verify                        # exit 1 if any entry is corrupt
flathead embed [-t type] [-m mode] [-l LICENSE] [-b BASE] [-o OUT] NAME FILE
flathead extract [-f] NAME DEST        # '-' = stdout
flathead run [--dry-run] NAME [args]   # run an embedded script
flathead execute NAME [args]           # run an embedded binary
flathead busybox [applet [args]]
flathead license NAME
flathead stripped [-f] DEST
ln -s flathead curl && ./curl --version     # run by name
```

`embed` rewrites the whole file through a temp file, so it can be run on the
file itself. Any entry can be replaced with no flag, including `busybox` and
`flathead.sh` (replace them with something broken and that is what you get).

`stripped`: in shell form the script alone; in ELF form the stub,
`flathead.sh`, the busybox entry and its license.

Details of the two forms, run-time behaviour and the file format are in
[posix/README.md](posix/README.md).

## Building

Needs a container engine (podman or docker) and `sh`. No Rust, C or Go
toolchain on the host.

```sh
./build.sh                 # build/flathead.sh, flathead-mini-ARCH, flathead-full-ARCH, SHA256SUMS
                           # and dist/release/: flathead.sh, one .tar.gz per ELF file, SHA256SUMS
./build.sh x86_64          # one architecture
make test                  # shell-form tests (dash, bash, busybox sh) + ELF tests
test/elf.sh build/flathead-mini-x86_64     # or -full-; includes an image with no shell
```

The stub (`stub/`, Rust `no_std`, raw syscalls) and the two busybox builds
(`busybox/`: `mini.config` on `allnoconfig`, `full.config` on `defconfig`, a
pinned source in `busybox/SOURCE`, zig as the cross compiler) are built in
containers for both architectures, without emulation. `import/` holds the
pinned curl and CA bundle used by the full variant. aarch64 files are built but
the tests here only run x86_64.

The build checks that `posix/flathead.sh`, `stub/Cargo.toml` and
`stub/Cargo.lock` carry the same version, and that every file containing a
busybox also contains `busybox.license` (generated from
`payload/legal/busybox-LICENSE` and `busybox-built-notice.txt`; it fails if
busybox/SOURCE and the committed license text are for different BusyBox
versions).

## Releasing

The version lives in three places, set together by `bump-version.sh`:
`FH_VERSION` in `posix/flathead.sh` (what `--version` prints), and the stub's
`Cargo.toml` and `Cargo.lock`. CI (`.github/workflows/build.yml`) builds on a
push to the `publish` branch (artifact only) or a tag starting with `v`
(artifact plus a GitHub release). The release contains exactly five files:
`flathead.sh` (uncompressed) and one `flathead-{mini,full}-ARCH-VERSION.tar.gz`
per ELF file, each holding that single executable. `dist/release/SHA256SUMS`
is produced by the build but not published. On a tag it fails if the version files do not say the tag's version.

```sh
# 1. Bump the version everywhere and look at the result
./bump-version.sh 0.4.1
git diff

# 2. Check it builds and passes from this exact tree
./build.sh && make test

# 3. Commit
git add -A
git commit -m "Release 0.4.1"

# 4. (optional) dry run on CI: builds and uploads the files, no release
git push origin HEAD:publish

# 5. Tag and push; CI builds and publishes the release
git tag -a v0.4.1 -m "flathead 0.4.1"
git push origin main v0.4.1
```

If a tag has to be redone, delete the GitHub release first (in the web UI or
with `gh release delete v0.4.1`), then the tag, fix, and tag again:

```sh
git push origin --delete v0.4.1
git tag -d v0.4.1
```

If you change the BusyBox version: update `busybox/SOURCE` (version, SHA-256,
URL), then `payload/legal/busybox-LICENSE`, its line in `payload/legal/SOURCES`
and `payload/legal/SHA256SUMS`, so the license text is from the same release.

## Layout

```
posix/flathead.sh   the launcher/CLI (POSIX sh) and its tests
stub/               no_std Rust stub (ELF forms)
busybox/            busybox builds (Containerfile, mini.config, full.config, SOURCE pin)
import/             pinned payloads for the full variant (SOURCES, fetch.sh)
payload/            scripts and legal texts embedded by the full variant
test/elf.sh         ELF-form tests, including an image with no shell
build.sh            assembles the release files
bump-version.sh     sets the version in all three places
```

The earlier Go launcher was retired; it is in git history (`b2126ea` and
before), and `docs/plans/` still describes its design.

## Demo

![flathead demo](demo/flathead.gif)

`demo/flathead.gif` (animated) and `demo/flathead.png` (the whole session on
one image) are rendered from `demo/flathead.cast`, an
[asciinema](https://asciinema.org/) recording of about a minute: the variants, `embed`/`list`/`extract`, running entries and
busybox applets by symlink name, the full variant running with nothing but the
file in an empty root filesystem, and finally flathead copying itself over ssh
to a bare Alpine host without curl and running its embedded demo script there
(`flathead run deploy HOST -- run demo`).

```sh
asciinema play demo/flathead.cast
```

To re-record it (needs `./build.sh` done, podman, ssh, asciinema and network
access; the "VPS" is a throwaway Alpine container with sshd):

```sh
demo/record.sh                  # writes demo/flathead.cast
```

The commands in `demo/narrate.sh` are really executed; only the typing is
simulated.

The GIF and PNG are made from the cast by `demo/render.py` (Python with Pillow
and DejaVu Sans Mono; no asciinema tools needed):

```sh
python3 demo/render.py          # demo/flathead.cast -> flathead.gif, flathead.png
```

## Licensing

The embedded BusyBox is GPLv2; curl, dropbear and the CA bundle have their own terms.
The build attaches their licenses as `NAME.license` entries
(`flathead license busybox`, `flathead license curl`, `flathead license dropbearmulti`). If you distribute a
flathead file you are responsible for the licenses and source offers of
everything in it, including your own entries (`embed -l`); the attached texts
are a convenience, not legal advice.
