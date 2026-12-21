#!/usr/bin/env bash
# Package a compiled AyuGram binary into a portable .tar.xz archive in ./output/.
#
# Usage:
#   ./scripts/package-tarball.sh [path/to/AyuGram]
#
# Env:
#   VERSION     Package version (default: VERSION.json)
#   OUTPUT_DIR  Destination directory (default: <repo>/output)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
. "${HERE}/common.sh"

ROOT="$(repo_root)"
VERSION="${VERSION:-$(read_tracked_version)}"
BIN_IN="${1:-${ROOT}/build/staging/${BINARY_NAME}}"
OUTPUT_DIR="${OUTPUT_DIR:-${ROOT}/output}"
STAGE_ROOT="${ROOT}/build/tarball"
BUNDLE_NAME="AyuGram-${VERSION}-linux-x86_64"
BUNDLE_DIR="${STAGE_ROOT}/${BUNDLE_NAME}"
ARCHIVE="${OUTPUT_DIR}/$(asset_tarball "$VERSION")"

[[ -x "$BIN_IN" ]] || die "binary not found or not executable: $BIN_IN (run ./scripts/build-source.sh first)"
need_cmd tar
need_cmd xz

log "packaging portable tarball: ${ARCHIVE}"

rm -rf "$BUNDLE_DIR"
mkdir -p \
  "$BUNDLE_DIR" \
  "${BUNDLE_DIR}/share/applications" \
  "${BUNDLE_DIR}/share/metainfo" \
  "${BUNDLE_DIR}/share/icons/hicolor" \
  "$OUTPUT_DIR"

install -Dm755 "$BIN_IN" "${BUNDLE_DIR}/${BINARY_NAME}"
stage_icons "${BUNDLE_DIR}/share/icons/hicolor"
stage_license "${BUNDLE_DIR}/LICENSE"
render_metainfo "$VERSION" "${BUNDLE_DIR}/share/metainfo/${APP_ID}.metainfo.xml"
render_portable_desktop "${BINARY_NAME}" "${BUNDLE_DIR}/share/applications/${APP_ID}.desktop"

install -Dm755 "${ROOT}/packaging/linux/install-desktop.sh" "${BUNDLE_DIR}/install-desktop.sh"

cat > "${BUNDLE_DIR}/README.txt" <<EOF
AyuGram Desktop ${VERSION} — Portable Linux x86_64 Build

Run directly without installing:
  ./AyuGram

Optional: register menu entry, icons, and tg:// links for your user (no root):
  ./install-desktop.sh

Upstream source: https://github.com/${UPSTREAM_REPO}
EOF

rm -f "$ARCHIVE"
tar -C "$STAGE_ROOT" --owner=0 --group=0 --numeric-owner -cJf "$ARCHIVE" "$BUNDLE_NAME"

[[ -f "$ARCHIVE" ]] || die "failed to create tarball: $ARCHIVE"
log "wrote ${ARCHIVE} ($(du -h "$ARCHIVE" | awk '{print $1}'))"
