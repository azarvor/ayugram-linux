#!/usr/bin/env bash
# Install menu entries for this unpacked portable folder without root.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXE="${HERE}/AyuGram"
APP_ID="com.ayugram.desktop"
DATA_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}"
DEST="${DATA_HOME}/applications/${APP_ID}.desktop"

[[ -x "$EXE" ]] || { printf 'error: %s not found\n' "$EXE" >&2; exit 1; }
mkdir -p "${DATA_HOME}/applications" "${DATA_HOME}/icons/hicolor"
cp -a "${HERE}/share/icons/hicolor/." "${DATA_HOME}/icons/hicolor/"

# Exec arguments have a quoting layer in addition to desktop entry escaping.
# Print paths as data so characters such as & and | are never sed operators.
try_exec="${EXE//\\/\\\\}"
quoted="${EXE//\\/\\\\}"
quoted="${quoted//\"/\\\"}"
quoted="${quoted//\$/\\\$}"
quoted="${quoted//\`/\\\`}"
quoted="${quoted//%/%%}"
quoted="${quoted//\\/\\\\}"

tmp="$(mktemp "${DEST}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
while IFS= read -r line; do
  case "$line" in
    TryExec=*) printf 'TryExec=%s\n' "$try_exec" ;;
    Exec=env\ *) printf 'Exec=env DESKTOPINTEGRATION=1 "%s" -- %%U\n' "$quoted" ;;
    Exec=*\ -quit) printf 'Exec="%s" -quit\n' "$quoted" ;;
    *) printf '%s\n' "$line" ;;
  esac
done < "${HERE}/share/applications/${APP_ID}.desktop" > "$tmp"
chmod 644 "$tmp"
mv -f "$tmp" "$DEST"

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q "${DATA_HOME}/applications" ||
        printf 'warning: could not refresh the desktop database\n' >&2
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t -f "${DATA_HOME}/icons/hicolor" ||
        printf 'warning: could not refresh the icon cache\n' >&2
fi
printf 'Installed desktop entry for %s into %s\n' "$EXE" "$DEST"
