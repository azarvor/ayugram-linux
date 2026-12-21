#!/usr/bin/env bash
# Package a compiled AyuGram binary into a portable x86_64 AppImage in ./output/.
#
# Usage:
#   ./scripts/package-appimage.sh [path/to/AyuGram]
#
# Env:
#   VERSION       Package version (default: VERSION.json)
#   OUTPUT_DIR    Destination directory (default: <repo>/output)
#   APPIMAGETOOL  Optional path to appimagetool binary (otherwise resolved via PATH or auto-downloaded)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
. "${HERE}/common.sh"

ROOT="$(repo_root)"
VERSION="${VERSION:-$(read_tracked_version)}"
BIN_IN="${1:-${ROOT}/build/staging/${BINARY_NAME}}"
OUTPUT_DIR="${OUTPUT_DIR:-${ROOT}/output}"
APPDIR="${ROOT}/build/AppDir"
OUTPUT="${OUTPUT_DIR}/$(asset_appimage "$VERSION")"

[[ -x "$BIN_IN" ]] || die "binary not found or not executable: $BIN_IN (run ./scripts/build-source.sh first)"

log "packaging AppImage: ${OUTPUT}"

rm -rf "$APPDIR"
mkdir -p \
  "${APPDIR}/usr/bin" \
  "${APPDIR}/usr/share/applications" \
  "${APPDIR}/usr/share/metainfo" \
  "${APPDIR}/usr/share/icons/hicolor" \
  "$OUTPUT_DIR"

install -Dm755 "$BIN_IN" "${APPDIR}/usr/bin/${BINARY_NAME}"
install -Dm755 "${ROOT}/packaging/appimage/AppRun" "${APPDIR}/AppRun"
stage_icons "${APPDIR}/usr/share/icons/hicolor"
stage_license "${APPDIR}/LICENSE"
render_metainfo "$VERSION" "${APPDIR}/usr/share/metainfo/${APP_ID}.metainfo.xml"
render_appimage_desktop "${APPDIR}/usr/share/applications/${APP_ID}.desktop"
cp -f "${APPDIR}/usr/share/applications/${APP_ID}.desktop" "${APPDIR}/${APP_ID}.desktop"

ICON256="${APPDIR}/usr/share/icons/hicolor/256x256/apps/${APP_ID}.png"
[[ -f "$ICON256" ]] || die "256x256 icon missing at ${ICON256}; appimagetool requires it"
cp -f "$ICON256" "${APPDIR}/${APP_ID}.png"
ln -sfn "${APP_ID}.png" "${APPDIR}/.DirIcon"

TOOL="${APPIMAGETOOL:-}"
ARGS=(--no-appstream)
if [[ -z "$TOOL" && -z "${GITHUB_ACTIONS:-}" ]] && have appimagetool; then
  TOOL="$(command -v appimagetool)"
fi
if [[ -z "$TOOL" ]]; then
  # Pin both components. Otherwise appimagetool fetches a moving runtime
  # from the continuous release, even when the tool itself is pinned.
  TOOL="${ROOT}/build/tools/appimagetool-x86_64.AppImage"
  RUNTIME="${ROOT}/build/tools/runtime-x86_64"
  download_verified \
    "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage" \
    "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0" "$TOOL"
  download_verified \
    "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64" \
    "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d" "$RUNTIME"
  chmod +x "$TOOL"
  ARGS+=(--runtime-file "$RUNTIME")
fi
[[ -x "$TOOL" ]] || die "appimagetool is not executable: $TOOL"
rm -f "$OUTPUT"

# APPIMAGE_EXTRACT_AND_RUN=1 allows running appimagetool without FUSE (CI / Docker / WSL).
ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$TOOL" "${ARGS[@]}" "$APPDIR" "$OUTPUT"

[[ -f "$OUTPUT" ]] || die "appimagetool did not produce ${OUTPUT}"
chmod 755 "$OUTPUT"
log "wrote ${OUTPUT} ($(du -h "$OUTPUT" | awk '{print $1}'))"
