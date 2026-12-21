#!/usr/bin/env bash
# Compile AyuGram Desktop from the upstream/AyuGramDesktop git submodule
# inside the official Rocky Linux 8 / CentOS portable Docker environment.
#
# Output binary is staged into: build/staging/AyuGram
# Then package into ./output/ with: ./scripts/package-all.sh
#
# Environment variables:
#   TDESKTOP_API_ID       Telegram API ID (default: public docs pair 2040)
#   TDESKTOP_API_HASH     Telegram API Hash (default: public docs pair)
#   TDESKTOP_IMAGE        Docker image (default: VERSION.json docker_image)
#   BUILD_DOCKER_IMAGE=1  Build centos_env image locally from submodule Dockerfile (Docker only)
#   AUTO_BUILD_DOCKER_IMAGE=1  Fall back to the upstream Dockerfile on pull/configure failure
#   CONTAINER_RUNNER      Container backend: auto | docker | bwrap (default: auto)
#   BWRAP_ENV_DIR         Rootfs/blobs dir for rootless bwrap fallback (default: <repo>/build/centos_env)
#   CCACHE_DIR            Host ccache directory (default: <repo>/.ccache)
#   CCACHE_MAXSIZE        Max ccache size inside container (default: 4G)
#   CONFIG                CMake build config (default: Release)
#   JOBS                  Parallel compile jobs (default: empty = ninja auto)
#   STRIP                 Strip debug symbols from binary (default: 1)
#   CMAKE_EXTRA_ARGS      Optional extra CMake arguments

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
. "${HERE}/common.sh"

ROOT="$(repo_root)"
SRC="${ROOT}/${SUBMODULE_PATH}"
STAGING="${ROOT}/build/staging"
CCACHE_DIR="${CCACHE_DIR:-${ROOT}/.ccache}"
CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-4G}"
CONFIG="${CONFIG:-Release}"
STRIP="${STRIP:-1}"

RUNNER="${CONTAINER_RUNNER:-auto}" # auto | docker | bwrap

need_cmd git
need_cmd python3
python3 "$HERE/upstream.py" metadata

if [[ -n "${TDESKTOP_API_ID:-}" && -z "${TDESKTOP_API_HASH:-}" ]] ||
   [[ -z "${TDESKTOP_API_ID:-}" && -n "${TDESKTOP_API_HASH:-}" ]]; then
  die "set TDESKTOP_API_ID and TDESKTOP_API_HASH together"
fi
API_ID="${TDESKTOP_API_ID:-2040}"
API_HASH="${TDESKTOP_API_HASH:-b18441a1ff607e10a989891a5462e627}"
[[ "$API_ID" =~ ^[1-9][0-9]*$ ]] || die "TDESKTOP_API_ID must be a positive integer"
[[ "$API_HASH" =~ ^[0-9a-fA-F]{32}$ ]] || die "TDESKTOP_API_HASH must have 32 hexadecimal characters"
IMAGE="${TDESKTOP_IMAGE:-$(read_docker_image)}"
if [[ -z "$IMAGE" && "${BUILD_DOCKER_IMAGE:-0}" != "1" ]]; then
  die "missing docker_image in VERSION.json"
fi

USE_BWRAP=0
if [[ "$RUNNER" == "bwrap" ]]; then
  need_cmd bwrap
  need_cmd oci-pull
  need_cmd centos-env-run
  USE_BWRAP=1
elif [[ "$RUNNER" == "docker" ]]; then
  need_cmd docker
  docker info >/dev/null 2>&1 || die "Docker daemon is not running."
else
  if have docker && docker info >/dev/null 2>&1; then
    USE_BWRAP=0
  elif have bwrap && have oci-pull && have centos-env-run; then
    warn "Docker daemon unavailable; falling back to rootless bwrap (centos-env-run)"
    USE_BWRAP=1
  else
    die "Docker daemon is not running (and rootless bwrap fallback tools are not in PATH). Start Docker or put oci-pull/centos-env-run in PATH."
  fi
fi

if [[ "$USE_BWRAP" -eq 1 && "${BUILD_DOCKER_IMAGE:-0}" == "1" ]]; then
  die "BUILD_DOCKER_IMAGE=1 requires Docker (not supported with rootless bwrap runner)"
fi

if [[ "$API_ID" == "2040" ]]; then
  warn "using public Telegram Desktop API credentials (set TDESKTOP_API_ID and TDESKTOP_API_HASH for custom builds)"
fi

log "initializing git submodule ${SUBMODULE_PATH} (recursive)"
# Mirror fallback for cppgir in case gitlab.com rate-limits or drops connections.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="url.https://github.com/repomansez/cppgir.git.insteadOf"
export GIT_CONFIG_VALUE_0="https://gitlab.com/mnauw/cppgir.git"

git -C "$ROOT" submodule sync --recursive
if ! git -C "$ROOT" -c submodule.fetchJobs=2 submodule update --init --recursive --depth 1; then
  warn "shallow recursive submodule update failed; retrying without a depth limit"
  git -C "$ROOT" -c submodule.fetchJobs=1 submodule update --init --recursive --no-recommend-shallow
fi

[[ -f "${SRC}/Telegram/CMakeLists.txt" ]] || die "submodule ${SUBMODULE_PATH} is incomplete"
[[ "$(git -C "$SRC" rev-parse HEAD)" == "$(read_tracked_commit)" ]] ||
  die "checked-out AyuGram sources do not match VERSION.json"

mkdir -p "$CCACHE_DIR" "${SRC}/out"

CMAKE_ARGS=(
  -D "TDESKTOP_API_ID=${API_ID}"
  -D "TDESKTOP_API_HASH=${API_HASH}"
  -D "DESKTOP_APP_DISABLE_AUTOUPDATE=ON"
)

if [[ -n "${CMAKE_EXTRA_ARGS:-}" ]]; then
  read -r -a EXTRA_ARR <<< "$CMAKE_EXTRA_ARGS"
  CMAKE_ARGS+=( "${EXTRA_ARR[@]}" )
fi

if [[ "$USE_BWRAP" -eq 1 ]]; then
  BWRAP_ENV_DIR="${BWRAP_ENV_DIR:-${ROOT}/build/centos_env}"
  log "pulling OCI image ${IMAGE} into ${BWRAP_ENV_DIR}"
  oci-pull "$IMAGE" "${BWRAP_ENV_DIR}/blobs" "$BWRAP_ENV_DIR"
  log "compiling AyuGram Desktop (${CONFIG}) with rootless bwrap"
  CENTOS_ENV_ROOTFS="${BWRAP_ENV_DIR}/rootfs" \
  CENTOS_ENV_ENV_JSON="${BWRAP_ENV_DIR}/env.json" \
  CONFIG="$CONFIG" \
  JOBS="${JOBS:-4}" \
  CCACHE_MAXSIZE="$CCACHE_MAXSIZE" \
  centos-env-run \
    "$SRC" \
    "$CCACHE_DIR" \
    /usr/src/tdesktop/Telegram/build/docker/centos_env/build.sh \
    "${CMAKE_ARGS[@]}"
else
  build_local_image() {
    IMAGE="${TDESKTOP_IMAGE:-ayugram-centos-env:$(read_tracked_commit)}"
    [[ "$IMAGE" != *@* ]] || die "building a local image requires a tag, not a digest"
    log "building Docker image ${IMAGE} from ${SUBMODULE_PATH}/Telegram/build/docker/centos_env"
    (
      cd "${SRC}/Telegram/build/docker/centos_env"
      if python3 -c "import jinja2" >/dev/null 2>&1; then
        DEBUG='' LTO='' JOBS="${JOBS:-}" python3 gen_dockerfile.py \
          | DOCKER_BUILDKIT=1 docker build -t "$IMAGE" -
      elif have poetry; then
        poetry install --no-interaction
        DEBUG='' LTO='' JOBS="${JOBS:-}" poetry run gen_dockerfile \
          | DOCKER_BUILDKIT=1 docker build -t "$IMAGE" -
      else
        die "need python3-jinja2 or poetry to generate centos_env Dockerfile"
      fi
    )
  }

  DOCKER_ENV_ARGS=(
    -e "HOME=/tmp"
    -e "CONFIG=${CONFIG}"
    -e "CCACHE_DIR=/var/cache/ccache"
    -e "CCACHE_BASEDIR=/usr/src/tdesktop"
    -e "CCACHE_COMPRESS=1"
    -e "CCACHE_MAXSIZE=${CCACHE_MAXSIZE}"
    -e "CCACHE_SLOPPINESS=pch_defines,time_macros"
  )
  if [[ -n "${JOBS:-}" ]]; then
    DOCKER_ENV_ARGS+=( -e "CMAKE_BUILD_PARALLEL_LEVEL=${JOBS}" )
  fi

  compile_in_image() {
    log "compiling AyuGram Desktop (${CONFIG}) with ${IMAGE}"
    docker run --rm \
      -u "$(id -u):$(id -g)" \
      -v "${SRC}:/usr/src/tdesktop" \
      -v "${CCACHE_DIR}:/var/cache/ccache" \
      "${DOCKER_ENV_ARGS[@]}" \
      "$IMAGE" \
      env -u CCACHE_DISABLE \
      /usr/src/tdesktop/Telegram/build/docker/centos_env/build.sh \
      "${CMAKE_ARGS[@]}"
  }

  # Never replace an explicit image or repeat a full, failed C++ build.
  fallback=0
  if [[ "${AUTO_BUILD_DOCKER_IMAGE:-0}" == "1" && -z "${TDESKTOP_IMAGE:-}" ]]; then
    fallback=1
  fi
  if [[ "${BUILD_DOCKER_IMAGE:-0}" == "1" ]]; then
    build_local_image
    compile_in_image
  elif ! docker pull "$IMAGE"; then
    [[ "$fallback" == "1" ]] || die "failed to pull ${IMAGE} (try BUILD_DOCKER_IMAGE=1)"
    warn "image unavailable, building the environment from the checked-out sources"
    build_local_image
    compile_in_image
  elif ! compile_in_image; then
    if [[ "$fallback" != "1" || -f "$SRC/out/build.ninja" || -f "$SRC/out/build-${CONFIG}.ninja" ]]; then
      die "AyuGram build failed with ${IMAGE}"
    fi
    warn "configuration failed before Ninja started, trying the upstream Dockerfile"
    build_local_image
    CMAKE_ARGS+=(--fresh)
    compile_in_image
  fi

  docker run --rm \
    -u "$(id -u):$(id -g)" \
    -v "${CCACHE_DIR}:/var/cache/ccache" \
    -e "HOME=/tmp" \
    -e "CCACHE_DIR=/var/cache/ccache" \
    -e "CCACHE_MAXSIZE=${CCACHE_MAXSIZE}" \
    "$IMAGE" \
    env -u CCACHE_DISABLE ccache -s || warn "could not read ccache statistics"
fi

BIN=""
for candidate in \
  "${SRC}/out/${CONFIG}/AyuGram" \
  "${SRC}/out/${CONFIG}/Telegram" \
  "${SRC}/out/AyuGram"
do
  if [[ -x "$candidate" ]]; then
    BIN="$candidate"
    break
  fi
done

[[ -n "$BIN" ]] || die "compilation completed but AyuGram binary was not found under ${SRC}/out"

rm -rf "$STAGING"
mkdir -p "$STAGING"
install -Dm755 "$BIN" "${STAGING}/${BINARY_NAME}"

if [[ "$STRIP" == "1" ]] && have strip; then
  log "stripping ${STAGING}/${BINARY_NAME}"
  strip --strip-unneeded "${STAGING}/${BINARY_NAME}"
fi

stage_icons "${STAGING}/icons/hicolor"
stage_license "${STAGING}/LICENSE"
verify_elf_binary "${STAGING}/${BINARY_NAME}"

log "staged binary: ${STAGING}/${BINARY_NAME} ($(du -h "${STAGING}/${BINARY_NAME}" | awk '{print $1}'))"
log "next step: ./scripts/package-all.sh"
