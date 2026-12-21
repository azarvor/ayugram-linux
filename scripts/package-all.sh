#!/usr/bin/env bash
# Package compiled AyuGram binary into portable .tar.xz + .AppImage + SHA256SUMS in ./output/.
#
# Usage:
#   ./scripts/package-all.sh [path/to/AyuGram]

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
. "${HERE}/common.sh"

ROOT="$(repo_root)"
VERSION="${VERSION:-$(read_tracked_version)}"
BIN_IN="${1:-${ROOT}/build/staging/${BINARY_NAME}}"
OUTPUT_DIR="${OUTPUT_DIR:-${ROOT}/output}"

[[ -x "$BIN_IN" ]] || die "binary not found or not executable: $BIN_IN (run ./scripts/build-source.sh first)"

if [[ "${SKIP_ELF_VERIFY:-0}" != "1" ]]; then
  verify_elf_binary "$BIN_IN"
fi

mkdir -p "$OUTPUT_DIR"

export VERSION OUTPUT_DIR
bash "${HERE}/package-tarball.sh" "$BIN_IN"
bash "${HERE}/package-appimage.sh" "$BIN_IN"

TARBALL_NAME="$(asset_tarball "$VERSION")"
APPIMAGE_NAME="$(asset_appimage "$VERSION")"

(
  cd "$OUTPUT_DIR"
  sha256sum -- "$TARBALL_NAME" "$APPIMAGE_NAME" > SHA256SUMS
)

log "output contents (${OUTPUT_DIR}):"
ls -lh "$OUTPUT_DIR"
cat "${OUTPUT_DIR}/SHA256SUMS"
