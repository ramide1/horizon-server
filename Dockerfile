# horizon-server (Minecraft 26.4) multi-arquitectura, autocontenido: no necesita el repo al lado.
# En el build clona el código y lo compila cruzado para la plataforma destino
# ($TARGETPLATFORM) desde un builder en $BUILDPLATFORM, sin emulación.
#
# Soportadas (verificadas con cargo check del mismo código):
#   linux/amd64   (x86_64-unknown-linux-gnu)
#   linux/arm64   (aarch64-unknown-linux-gnu)
#   linux/arm/v7  (armv7-unknown-linux-gnueabihf)  experimental, con el parche de patches/
#   linux/386     (i686-unknown-linux-gnu)         experimental, con el parche de patches/
# El parche (0001-horizon-threads-32bit-sampler.patch) gatea el sampler de
# horizon-threads a 64-bit: en 32-bit no hay muestreo de stacks (framehop no provee
# unwinder nativo ahí), el server funciona igual y solo se pierde el profiling. Sin
# parche el código upstream no compila en 32-bit (el sampler asume usize de 8 bytes).
# El parche (0002-synced-dispense-behavior.patch) agrega minecraft:dispense_behavior a los
# registros sincronizados: sin él, un cliente vanilla 26.4 muere al terminar la
# configuración buscando dispense_behavior/default ("error de protocolo de red").
# El parche (0003-vecdelta-start-immediately.patch) escribe/lee el boolean startImmediately
# de los deltas Stepped (VecDelta y PositionPath): sin él, un cliente vanilla 26.4 muere
# decodificando move_entity_pos_rot ("error de protocolo de red" en play).
# El parche (0004-entity-position-sync-head-rot.patch) agrega el float yHeadRot que vanilla
# 26.4 espera en EntityPositionSync (entre pitch y onGround): sin él, un cliente vanilla
# 26.4 muere decodificando entity_position_sync.
# El parche (0005-zombie-villager-data-index.patch) corre +1 los índices de ZombieVillager
# (converting 19->20, villager_data 20->21): vanilla 26.4 agregó DATA_FROSTBITE_CONVERSION_ID
# a Zombie y todo lo que sigue en esa jerarquía se desplaza; sin esto, un cliente vanilla
# 26.4 muere al recibir el SetEntityData de un zombie villager ("Invalid entity data item
# type for field 20").
# El parche (0006-explode-packet-26-4.patch) pasa el paquete explode al layout 26.4 (sin
# knockback ni flag de sonido al final; particle y sound como opcionales): sin él, un cliente
# vanilla 26.4 muere decodificando minecraft:explode al explotar algo.
# El parche (0007-command-context-properties.patch) manda las propiedades de contexto de
# los argumentos validatables 26.4 (context_float/int_provider, loot_*, slot_source):
# son el id del param set en minecraft:context_key_set y upstream mandaba vacío, así que
# el cliente vanilla desincronizaba y moría decodificando minecraft:commands — solo con
# OP (gamemaster+), porque esos nodos (/execute, /loot, /compute) no van en el árbol público.
# La imagen lleva solo los dos binarios del server (supervisor horizon-server + engine):
# el engine es horizon-client --no-default-features --dedicated (así lo empaqueta upstream;
# un engine sin nada de cliente es trabajo futuro, docs/server.md §2/3). Se compila con
# strip de símbolos (CARGO_PROFILE_RELEASE_STRIP): el engine baja de ~181 a ~133 MiB;
# a cambio los crash reports pierden nombres de funciones (el profiling por unwind sigue,
# usa eh_frame/dynsym).
# Otras plataformas cortan con error.
#
#   docker build -t horizon-server:26.4 .                                  # host nativo
#   docker buildx build --platform linux/arm64 -t horizon-server:26.4 --load .   # cruzado desde x86-64
#   docker build --build-arg HORIZON_COMMIT=<otro-commit> -t horizon-server:26.4 .
#
# Compatible con el builder clásico (sin buildx) en el host nativo: los FROM usan
# ${BUILDPLATFORM:-linux/arm64}/${TARGETPLATFORM:-linux/arm64} y el triple se infiere con
# uname -m si TARGETPLATFORM viene vacío. En un host amd64/armv7/386 con el clásico hay que
# pasar ambos args a mano (si no, el FROM de runtime asume arm64 y el RUN corta):
#   docker build --build-arg BUILDPLATFORM=linux/amd64 --build-arg TARGETPLATFORM=linux/amd64 -t horizon-server:26.4 .
# Ojo: no usar defaults en los ARG BUILDPLATFORM/TARGETPLATFORM: un default explícito le
# gana al valor automático de buildx y rompe el cruzado (docker/buildx#510).
#
# La imagen no lleva archivos de Minecraft: se montan en runtime (ver docker-compose.yml).
ARG BUILDPLATFORM
ARG TARGETPLATFORM
# Sin buildx (builder clásico) los args automáticos vienen vacíos: el fallback :-linux/arm64
# mantiene el FROM válido en el host arm64 nativo. Con buildx el valor automático nunca está
# vacío y el fallback no se usa.
FROM --platform=${BUILDPLATFORM:-linux/arm64} rust:1.97-slim-bookworm AS build
# 1.97: el Cargo.lock (wasmtime 50.0.1) exige rustc >= 1.97 aunque el workspace declara 1.95.
ARG TARGETPLATFORM
ARG HORIZON_REPO=https://github.com/NikitaMGrimm/horizon.git
# Tip de la pila apilada de horizon-rust/horizon: #21345 (port 26.4) -> #21603 (wire: spawn info
# sin seed/isDebug y biomas por bloque 16^3) -> #21616 (bake en worldgen) -> #21617 (cliente) ->
# #21632 (formato de save 26.4, DataVersion 5136) -> #21689 (LAN). #21345 solo anunciaba el
# protocolo 778 pero mandaba spawn info y biomas 4^3 de 26.3: un cliente vanilla 26.4
# desconectaba con error de protocolo (ver issue horizon-rust#21350). No volver al pin
# 6a123c44050cf36305b47fc2ae9d83e112467d7b (head de #21345) sin traer #21603+.
ARG HORIZON_REF=fix/26-4-block-biomes-lan
# HEAD de HORIZON_REF; vacío = tip de la rama al momento del build.
ARG HORIZON_COMMIT=2551f84cd533c817e03e3485c65993f4c2f8449e
# Paralelismo de cargo. Vacío (default) = se calcula en el RUN según la RAM disponible
# (~3 GiB por job, mínimo 1; en hosts con <8 GiB disponibles además se baja a 1 job y se
# desactiva el LTO/codegen-units=1 de upstream, cuyo pico de RAM en rustc+linker OOM-killea
# hosts chicos —SBC arm64 incluidos— hasta dejar el SSH sin respuesta, sin error visible).
# En un builder grande se puede forzar: --build-arg CARGO_BUILD_JOBS=4
ARG CARGO_BUILD_JOBS
COPY patches /patches
RUN bash -c 'set -e; \
    apt-get update && apt-get install -y --no-install-recommends git ca-certificates \
        gcc-aarch64-linux-gnu libc6-dev-arm64-cross gcc-x86-64-linux-gnu \
        gcc-arm-linux-gnueabihf libc6-dev-armhf-cross gcc-i686-linux-gnu libc6-dev-i386-cross \
    && rm -rf /var/lib/apt/lists/*; \
    INFERRED_FROM_HOST=; \
    case "${TARGETPLATFORM:-}" in \
      "") case "$(uname -m)" in \
            x86_64) TARGETPLATFORM=linux/amd64 ;; \
            aarch64) TARGETPLATFORM=linux/arm64 ;; \
            armv7l) TARGETPLATFORM=linux/arm/v7 ;; \
            i686|i386) TARGETPLATFORM=linux/386 ;; \
            *) echo "ERROR: TARGETPLATFORM vacío (builder sin buildx) y uname -m ($(uname -m)) no reconocido; pasar --build-arg BUILDPLATFORM/TARGETPLATFORM." >&2; exit 1 ;; \
          esac; INFERRED_FROM_HOST=1 ;; \
    esac; \
    if [ -n "$INFERRED_FROM_HOST" ] && [ "$TARGETPLATFORM" != "linux/arm64" ]; then \
      echo "ERROR: builder clásico sin TARGETPLATFORM: se infirió $TARGETPLATFORM del host, pero el FROM de runtime asume linux/arm64 (fallback). Repetir con: --build-arg BUILDPLATFORM=$TARGETPLATFORM --build-arg TARGETPLATFORM=$TARGETPLATFORM" >&2; exit 1; \
    fi; \
    case "$TARGETPLATFORM" in \
      linux/amd64) TRIPLE=x86_64-unknown-linux-gnu; \
        export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=x86_64-linux-gnu-gcc \
               CC_x86_64_unknown_linux_gnu=x86_64-linux-gnu-gcc \
               CXX_x86_64_unknown_linux_gnu=x86_64-linux-gnu-g++ ;; \
      linux/arm64) TRIPLE=aarch64-unknown-linux-gnu; \
        export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc \
               CC_aarch64_unknown_linux_gnu=aarch64-linux-gnu-gcc \
               CXX_aarch64_unknown_linux_gnu=aarch64-linux-gnu-g++ ;; \
      linux/arm/v7) TRIPLE=armv7-unknown-linux-gnueabihf; \
        export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_GNUEABIHF_LINKER=arm-linux-gnueabihf-gcc \
               CC_armv7_unknown_linux_gnueabihf=arm-linux-gnueabihf-gcc \
               CXX_armv7_unknown_linux_gnueabihf=arm-linux-gnueabihf-g++ ;; \
      linux/386) TRIPLE=i686-unknown-linux-gnu; \
        export CARGO_TARGET_I686_UNKNOWN_LINUX_GNU_LINKER=i686-linux-gnu-gcc \
               CC_i686_unknown_linux_gnu=i686-linux-gnu-gcc \
               CXX_i686_unknown_linux_gnu=i686-linux-gnu-g++ ;; \
      *) echo "ERROR: plataforma $TARGETPLATFORM no soportada (probadas: linux/amd64, linux/arm64, linux/arm/v7, linux/386)." >&2; exit 1 ;; \
    esac; \
    rustup target add $TRIPLE; \
    export CARGO_PROFILE_RELEASE_STRIP="${CARGO_PROFILE_RELEASE_STRIP:-true}"; \
    MEM_MB=$(awk "/^MemAvailable:/ {print int(\$2/1024)}" /proc/meminfo); \
    if [ "$MEM_MB" -lt 8192 ]; then \
      export CARGO_PROFILE_RELEASE_LTO="${CARGO_PROFILE_RELEASE_LTO:-false}" \
             CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-16}"; \
      echo "cargo: RAM baja (${MEM_MB} MiB disponibles): LTO desactivado y codegen-units=16 (perfil liviano, ver profile.fast upstream)"; \
    fi; \
    if [ -z "${CARGO_BUILD_JOBS:-}" ]; then \
      CARGO_BUILD_JOBS=$(( MEM_MB / 3072 )); \
      [ "$CARGO_BUILD_JOBS" -lt 1 ] && CARGO_BUILD_JOBS=1; \
      [ "$MEM_MB" -lt 8192 ] && CARGO_BUILD_JOBS=1; \
      NPROC=$(nproc); \
      [ "$CARGO_BUILD_JOBS" -gt "$NPROC" ] && CARGO_BUILD_JOBS=$NPROC; \
    fi; \
    export CARGO_BUILD_JOBS; \
    echo "cargo: CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS (MemAvailable=${MEM_MB} MiB)"; \
    git init /src; \
    cd /src && git remote add origin "$HORIZON_REPO"; \
    if [ -n "$HORIZON_COMMIT" ]; then git fetch --depth 1 origin "$HORIZON_COMMIT"; else git fetch --depth 1 origin "$HORIZON_REF"; fi; \
    git checkout FETCH_HEAD; \
    shopt -s nullglob; for p in /patches/*.patch; do git apply "$p"; done; \
    cargo build --release --locked --target $TRIPLE -p horizon-game --no-default-features --bin horizon-client; \
    cargo build --release --locked --target $TRIPLE -p horizon-server --bin horizon-server; \
    mkdir /out && cp target/$TRIPLE/release/horizon-client /out/horizon-engine && cp target/$TRIPLE/release/horizon-server /out/'

# Mismo criterio que el FROM de build: fallback arm64 solo si TARGETPLATFORM viene vacío
# (builder clásico); con buildx el automático manda y el fallback no se usa.
FROM --platform=${TARGETPLATFORM:-linux/arm64} debian:bookworm-slim
RUN useradd --system --home-dir /data --shell /usr/sbin/nologin horizon \
    && mkdir -p /data /opt/horizon/.local/horizon-client \
    && chown horizon:horizon /data
COPY --from=build /out/ /opt/horizon/
ENV PATH=/opt/horizon:$PATH \
    HORIZON_NO_AUDIO=1
WORKDIR /data
VOLUME /data
EXPOSE 25565
USER horizon
# SIGTERM hace que horizon-server guarde y pare limpio: dar --stop-timeout 180 (o stop_grace_period en compose).
CMD ["sh", "-c", "test -f server.toml || horizon-server init --yes || exit 1; exec horizon-server run"]
