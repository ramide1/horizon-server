# horizon-server 26.4 — Docker (amd64 / arm64 / armv7 / 386)

This repo is only the server side: `Dockerfile` + Compose + the prepared
Minecraft 26.4 files. The `Dockerfile` clones Horizon's source at build time
(pinned commit, `HORIZON_*` args), applies the patches in `patches/` and
cross-compiles for the target platform, without emulation.

## Architectures

| Platform | Rust triple | Status |
|---|---|---|
| `linux/amd64` | `x86_64-unknown-linux-gnu` | ✅ supported (verified with `cargo check`) |
| `linux/arm64` | `aarch64-unknown-linux-gnu` | ✅ supported (verified with `cargo check`) |
| `linux/arm/v7` | `armv7-unknown-linux-gnueabihf` | ⚠️ experimental with the `patches/` patch: full `cargo check`, both binaries linked and started under QEMU (`horizon-server --version`, `horizon-engine --help`); a real server under load is untested |
| `linux/386` | `i686-unknown-linux-gnu` | ⚠️ experimental with the patch: full `cargo check`; the supervisor links and runs (verified); the engine is `cargo check` only |

The build stops with a clear message if the requested platform is not in the
table.

### The 32-bit patch

`patches/0001-horizon-threads-32bit-sampler.patch` touches only
`crates/horizon-threads`: the stack sampler assumes 64-bit (`native()` only
exists for x86_64/aarch64 in framehop, and several places treat `usize` as 8
bytes). The patch gates unwinding to 64-bit (on 32-bit, stack copies without
unwind return 0 frames) and fixes the widths. On 32-bit the sampling session
still fails cleanly with `Unsupported` (the handler is never installed): the
server works the same, only stack profiling is lost. Wasmtime/Cranelift, by
contrast, compile on 32-bit with no changes. On 64-bit the patch is a
behavioral no-op (same code, just more `cfg`). Keep in mind: 32-bit has ~2–4 GB
of addressable virtual space; fine for lightweight servers. The game also
needs ~136 MiB of stack on the main thread: the compose file sets
`ulimits.stack` to 256 MiB because with the default hard limit the stack
bootstrap cannot raise it.

### Patches so a vanilla 26.4 client can join

The pinned base is `maintainer/26.4-consolidated` from `horizon-rust/horizon`
(the 26.4 stack merged with `main` by the maintainer), which already carries
fixed the wire bugs that used to be patches 0002–0004/0006/0007 of this repo —
verified one by one: synchronized `dispense_behavior`, the `startImmediately`
boolean in `VecDelta`/`PositionPath` deltas, `EntityPositionSync`'s third
float, the `Explode` packet in the 26.4 layout and `minecraft:commands`
context properties, in equal or better form than those patches (which no
longer apply on this base). One functional patch remains from the old series:

- `0002` (was `0005`) `ZombieVillager`'s own indices +1 (26.4 added
  `DATA_FROSTBITE_CONVERSION_ID` to `Zombie`, shifting what follows): without
  it, a vanilla 26.4 client dies receiving a zombie villager's
  `SetEntityData`.

With the old full series, joining and playing vanilla were tested on the Pi,
OP included; on the consolidated base the protocol tests and the pristine
application of this series were re-verified. The real join is re-tested when
the image is rebuilt.

## Contents

- `Dockerfile` — builder on `$BUILDPLATFORM` that cross-compiles
  `horizon-engine` + `horizon-server` for `$TARGETPLATFORM`; runtime
  `debian:bookworm-slim`. Rust 1.97 (the `Cargo.lock` requires it through
  wasmtime 50.0.1).
- `patches/` — patches applied to the cloned source during the build.
- `compose.yaml` — `horizon` service, port 25565, bind mounts from this folder.
- `assets/26.4/` — Minecraft 26.4 files prepared with `horizon-prepare` from a
  legal copy of the game (644 MB). Mounted read-only.
- `data/` — server data (the first boot creates it): `server.toml`, world,
  backups.
- `.env` — first-boot values and the host uid/gid.

## Usage

Recommended build: **BuildKit/buildx** (`docker buildx version` must answer),
required for the cross build. The Dockerfile also tolerates the **classic
builder** on the native host: the `FROM`s use
`${BUILDPLATFORM:-linux/arm64}`/`${TARGETPLATFORM:-linux/arm64}` and, when
`TARGETPLATFORM` comes empty, the triple is inferred with `uname -m`. On an
arm64 host the classic builder works with no extra args (`docker compose build`
as is); on amd64/armv7/386 both args must be passed by hand, otherwise the
runtime stage assumes arm64 and the build stops with a message saying so:

```sh
docker compose build --build-arg BUILDPLATFORM=linux/amd64 --build-arg TARGETPLATFORM=linux/amd64
```

With buildx the automatic args are never empty, so the fallbacks are unused.
(On Debian/Raspberry Pi OS with `docker.io` the plugin installs with
`apt install docker-buildx`; with Docker CE from Docker's repo it is
`docker-buildx-plugin`.)

On the target host, natively:

```sh
mkdir -p data                 # if data/ did not travel
id -u; id -g                  # if not 1000/1000, adjust HORIZON_UID/HORIZON_GID in .env
# Edit .env: HORIZON_PLAYERS / HORIZON_OP with your Minecraft name.

docker compose build          # slow: it compiles the Rust game
docker compose up -d
docker compose logs -f        # or: docker compose exec horizon horizon-server status
```

Cross-building from an x86-64 host (with BuildKit/buildx), without emulation:

```sh
docker run --privileged --rm tonistiigi/binfmt --install aarch64   # once: the runtime
                                                                  # stage's RUN useradd is
                                                                  # arm64; without binfmt
                                                                  # it fails "exec format error"
docker buildx build --platform linux/arm64 -t horizon-server:26.4 --load .
docker compose up -d --no-build
```

Note: the **classic cross builder does not work** (with both `--build-arg`s it
compiles the arm64 binaries but ignores the runtime `FROM`'s `--platform` and
tags the image `amd64`; verified). The classic builder is only for a **native**
build on the target host.

### Building on a small arm64 host (SBC): it freezes / SSH stops answering

Typical symptom: `docker compose build` runs for a while and the machine stops
answering over SSH without showing any error. It is not the arm64 code
(verified with `cargo check`, and the 32-bit patch is a no-op on 64-bit): it is
the **host OOM during the build**. `cargo build --release` without a job limit
launches one `rustc` per core, and upstream's release profile (`lto = "thin"`,
`codegen-units = 1`) makes each big `rustc` and the final linker/LTO peak at
several GiB per process. Without enough memory or swap, the kernel goes into
reclaim/thrashing (or the OOM-killer kills buildkit/`rustc`/`ld`) and the system
gets so loaded that SSH does not answer; that is why "it gives no error": the
process that had to report it is the one that dies or never gets to run.

Confirm it on the host, after rebooting (the previous boot):

```sh
free -h; swapon --show; df -h   # RAM/swap/disk of the build host
sudo journalctl -b -1 -k | grep -i -E 'oom|killed process|out of memory'
```

If `oom-killer` / `Killed process ... rustc|ld|buildkitd` lines appear, it is
this.

What the `Dockerfile` does now (nothing to set): if `CARGO_BUILD_JOBS` is not
passed, it computes parallelism from `MemAvailable` (~3 GiB per job, minimum 1,
capped at `nproc`) and logs the chosen value. With less than 8 GiB available it
forces 1 job and disables LTO (`codegen-units=16`, like upstream's
`profile.fast`: a somewhat less optimized binary in exchange for a link that
fits in little RAM). It can be forced with
`CARGO_BUILD_JOBS=N docker compose build` (or `--build-arg CARGO_BUILD_JOBS=N`).

Even so, **the recommended thing on an SBC is not to build there**: build
cross on a builder with ≥16 GiB and move the image (`docker buildx build
--platform linux/arm64 --load` + `docker save`/`load`, or a registry). If there
is no alternative, then native but: swap ≥ RAM (a file on SSD/NVMe/USB, not on
the SD card if possible: thrashing on SD wears it out), ≥20 GiB free, and the
build detached from SSH (tmux/nohup) so an SSH drop does not take the build or
its log with it:

```sh
tmux new -s build
docker compose build 2>&1 | tee build.log
# in another session: watch -n5 'free -h; uptime'   # available RAM should not touch 0
```

With 4–8 GiB the native build takes hours and can still die linking the engine
if there is no swap; with swap it makes it, slowly.

Players (Horizon or vanilla 26.4 clients): `host:25565`.

## Notes

- The first boot writes `data/server.toml` from `.env` (`HORIZON_EULA=true`
  accepts the Minecraft EULA for this server). After that, changes go in
  `data/server.toml` + `docker compose restart`. Add players if they were not
  set in `.env`: `docker compose exec horizon horizon-server whitelist add NAME`.
- Stop with `docker compose down`: `stop_grace_period: 180s` gives the server
  time to save the world before Docker kills the container.
- The assets are from your copy of Minecraft: keep them out of git (they are
  already in `.gitignore`).
- To rebuild with another commit of the cloned branch:
  `docker compose build --build-arg HORIZON_COMMIT=<sha>` (or empty it to use
  the branch tip).
- The default pin is `0396c4c5ac` of `maintainer/26.4-consolidated` in
  `horizon-rust/horizon` (the 26.4 stack consolidated with `main` by the
  maintainer; protocol 778, save 26.4). The world is stored in the 26.4 format
  (`DataVersion 5136`): back up `data/` before rebuilding, because older code
  refuses to open an already migrated world. The only functional patch left is
  `0002` for `ZombieVillager` indices (plus the 32-bit `0001`).
