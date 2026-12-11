# horizon-server 26.4 — Docker (amd64 / arm64 / armv7 / 386)

Este repo es solo el servidor: `Dockerfile` + Compose + los archivos preparados de
Minecraft 26.4. El `Dockerfile` clona el código de Horizon al construir (commit pinneado,
args `HORIZON_*`), le aplica los parches de `patches/` y compila cruzado para la
plataforma destino, sin emulación.

## Arquitecturas

| Plataforma | Triple Rust | Estado |
|---|---|---|
| `linux/amd64` | `x86_64-unknown-linux-gnu` | ✅ soportada (verificada con `cargo check`) |
| `linux/arm64` | `aarch64-unknown-linux-gnu` | ✅ soportada (verificada con `cargo check`) |
| `linux/arm/v7` | `armv7-unknown-linux-gnueabihf` | ⚠️ experimental con el parche de `patches/`: `cargo check` completo, link de ambos binarios y arranque verificados bajo QEMU (`horizon-server --version`, `horizon-engine --help`); servidor real bajo carga sin probar |
| `linux/386` | `i686-unknown-linux-gnu` | ⚠️ experimental con el parche: `cargo check` completo; el supervisor linkea y corre (verificado); el engine, solo `cargo check` |

El build corta con un mensaje claro si la plataforma pedida no está en la tabla.

### El parche 32-bit

`patches/0001-horizon-threads-32bit-sampler.patch` toca solo `crates/horizon-threads`:
el sampler de stacks asume 64-bit (`native()` solo existe para x86_64/aarch64 en
framehop, y varios lugares tratan `usize` como 8 bytes). El parche gatea el unwinding a
64-bit (en 32-bit las stack copies sin unwind devuelven 0 frames) y corrige los anchos.
En 32-bit la sesión de muestreo sigue fallando limpio con `Unsupported` (el handler
nunca se instala): el server funciona igual, solo se pierde el profiling de stacks.
Wasmtime/Cranelift, en cambio, sí compilan en 32-bit sin tocar nada. En 64-bit el
parche no-op en comportamiento (mismo código, solo más `cfg`). Ojo: 32-bit tiene
~2–4 GB de espacio virtual direccionable; para servidores livianos. Y el juego exige
~136 MiB de stack en el hilo principal: el compose fija `ulimits.stack` en 256 MiB
porque con el hard limit por defecto el bootstrap de stack no puede levantarlo.

### Parches para que entre un cliente vanilla 26.4

El pin de upstream solo estaba probado Horizon↔Horizon. Los parches 0002–0007 corrigen
bugs de wire del layout pineado que hacían desconectar a un cliente vanilla 26.4 (cada
uno verificado contra el jar 26.4); con ellos el join y el juego vanilla están probados,
incluido con OP:

- `0002` sincroniza `minecraft:dispense_behavior` (sin esto: "Missing element …/default").
- `0003` boolean `startImmediately` en los deltas `VecDelta`/`PositionPath`.
- `0004` tercer float `yHeadRot` en `EntityPositionSync`.
- `0005` índices propios de `ZombieVillager` +1 (26.4 agregó un campo a `Zombie`).
- `0006` paquete `Explode` en layout 26.4 (sin knockback; particle/sound opcionales).
- `0007` propiedades de contexto de los argumentos validatables (`loot_*`, `slot_source`,
  `context_*_provider`): sin esto el paquete `commands` no decodifica — solo con OP.

## Contenido

- `Dockerfile` — builder en `$BUILDPLATFORM` que cross-compila `horizon-engine` +
  `horizon-server` para `$TARGETPLATFORM`; runtime `debian:bookworm-slim`. Rust 1.97
  (el `Cargo.lock` lo exige vía wasmtime 50.0.1).
- `patches/` — parches aplicados al código clonado durante el build.
- `compose.yaml` — servicio `horizon`, puerto 25565, bind mounts de esta carpeta.
- `assets/26.4/` — archivos de Minecraft 26.4 preparados con `horizon-prepare` desde una
  copia legal del juego (644 MB). Se monta de solo lectura.
- `data/` — datos del servidor (los crea el primer arranque): `server.toml`, mundo, backups.
- `.env` — valores del primer arranque y uid/gid del host.

## Uso

Build recomendado: **BuildKit/buildx** (`docker buildx version` tiene que responder), necesario
para el build cruzado. El Dockerfile también tolera el **builder clásico** en el host nativo:
los `FROM` usan `${BUILDPLATFORM:-linux/arm64}`/`${TARGETPLATFORM:-linux/arm64}` y, si
`TARGETPLATFORM` viene vacío, el triple se infiere con `uname -m`. En un host arm64 el clásico
anda sin args extra (`docker compose build` tal cual); en amd64/armv7/386 hay que pasarle ambos
args a mano, si no el stage de runtime asume arm64 y el build corta con un mensaje que lo dice:

```sh
docker compose build --build-arg BUILDPLATFORM=linux/amd64 --build-arg TARGETPLATFORM=linux/amd64
```

Con buildx los args automáticos nunca vienen vacíos, así que los fallbacks no se usan. (En
Debian/Raspberry Pi OS con `docker.io` el plugin se instala con `apt install docker-buildx`;
con Docker CE desde el repo de Docker es `docker-buildx-plugin`.)

En el host destino, nativo:

```sh
mkdir -p data                 # si data/ no viajó
id -u; id -g                  # si no da 1000/1000, ajustar HORIZON_UID/HORIZON_GID en .env
# Editar .env: HORIZON_PLAYERS / HORIZON_OP con tu nombre de Minecraft.

docker compose build          # tarda: compila el juego en Rust
docker compose up -d
docker compose logs -f        # o: docker compose exec horizon horizon-server status
```

Cruzado desde un host x86-64 (con BuildKit/buildx), sin emulación:

```sh
docker run --privileged --rm tonistiigi/binfmt --install aarch64   # 1 vez: el RUN useradd
                                                                  # de la etapa runtime es
                                                                  # arm64; sin binfmt da
                                                                  # "exec format error"
docker buildx build --platform linux/arm64 -t horizon-server:26.4 --load .
docker compose up -d --no-build
```

Ojo: el builder **clásico cruzado no sirve** (con ambos `--build-arg` compila los
binarios arm64 pero ignora el `--platform` del `FROM` de runtime y etiqueta la imagen
`amd64`; verificado). El clásico queda solo para build **nativo** en el host destino.

### Compilar en un host arm64 chico (SBC): se congela / no responde el SSH

Síntoma típico: `docker compose build` corre un rato y la máquina deja de responder
por SSH sin mostrar ningún error. No es el código para arm64 (verificado con
`cargo check`, y el parche de 32-bit es no-op en 64-bit): es el **OOM del host durante
el build**. `cargo build --release` sin límite de jobs lanza un `rustc` por núcleo, y
el perfil release de upstream (`lto = "thin"`, `codegen-units = 1`) hace que cada
`rustc` grande y el linker/LTO final piquen a varios GiB por proceso. Sin memoria ni
swap suficientes, el kernel entra en reclaim/thrashing (o el OOM-killer mata al
buildkit/`rustc`/`ld`) y el sistema queda tan cargado que el SSH no contesta; por eso
"no da error": el proceso que tenía que reportarlo es el que muere o nunca llega a correr.

Confirmarlo en el host, tras reiniciar (el arranque anterior):

```sh
free -h; swapon --show; df -h   # RAM/swap/disco del host de build
sudo journalctl -b -1 -k | grep -i -E 'oom|killed process|out of memory'
```

Si aparecen líneas `oom-killer` / `Killed process ... rustc|ld|buildkitd`, es esto.

Qué hace ahora el `Dockerfile` (sin tocar nada): si no se pasa `CARGO_BUILD_JOBS`,
calcula el paralelismo desde `MemAvailable` (~3 GiB por job, mínimo 1, tope `nproc`) y
loguea el valor elegido. Con menos de 8 GiB disponibles fuerza 1 job y desactiva el LTO
(`codegen-units=16`, como el `profile.fast` de upstream: binario algo menos optimizado
a cambio de un link que entra en poca RAM). Se puede forzar con
`CARGO_BUILD_JOBS=N docker compose build` (o `--build-arg CARGO_BUILD_JOBS=N`).

Aun así, **lo recomendado en un SBC es no compilar ahí**: construir cruzado en un
builder con ≥16 GiB y llevar la imagen (`docker buildx build --platform linux/arm64
--load` + `docker save`/`load`, o un registry). Si no hay alternativa, nativo pero:

```sh
# swap >= RAM (archivo en SSD/NVMe/USB, no en la SD si se puede: el thrashing sobre
# SD además la gasta), >=20 GiB libres, y el build desacoplado del SSH (tmux/nohup)
# para que un corte del SSH no se lleve el build ni se pierda el log:
tmux new -s build
docker compose build 2>&1 | tee build.log
# en otra sesión: watch -n5 'free -h; uptime'   # la RAM disponible no debería tocar 0
```

En 4–8 GiB el build nativo lleva horas y puede seguir muriendo en el linkeo del
engine si no hay swap; con swap alcanza, pero lento.

Jugadores (cliente Horizon o vanilla 26.4): `host:25565`.

## Notas

- El primer arranque escribe `data/server.toml` desde `.env` (`HORIZON_EULA=true` acepta el
  EULA de Minecraft para este servidor). Después, los cambios van en `data/server.toml` +
  `docker compose restart`. Agregar jugadores si no se pusieron en `.env`:
  `docker compose exec horizon horizon-server whitelist add NOMBRE`.
- Parar con `docker compose down`: el `stop_grace_period: 180s` da tiempo a que el server
  guarde el mundo antes de que Docker mate el contenedor.
- Los assets son de tu copia de Minecraft: mantenelos fuera de git (ya están en `.gitignore`).
- Para reconstruir con otro commit de la rama clonada:
  `docker compose build --build-arg HORIZON_COMMIT=<sha>` (o vaciarlo para usar el tip actual).
- El pin por defecto es el tip de la pila 26.4 de upstream (#21345 + #21603/#21616/#21617/
  #21632/#21689), no #21345 solo: #21345 anunciaba el protocolo 778 pero mandaba el spawn
  info y los biomas en formato 26.3, y un cliente vanilla 26.4 desconectaba con error de
  protocolo al entrar. Con el pin nuevo el mundo se guarda en formato 26.4
  (`DataVersion 5136`): hacé backup de `data/` antes de reconstruir, porque el código viejo
  se niega a abrir un mundo ya migrado. Los parches de `patches/` cierran el resto de las
  incompatibilidades con el cliente vanilla (ver “Parches para que entre un cliente
  vanilla 26.4” arriba).
