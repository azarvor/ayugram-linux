#!/usr/bin/env bash
# Shared helpers for AyuGram Linux build and packaging scripts.
# shellcheck disable=SC2034

set -euo pipefail

APP_ID="com.ayugram.desktop"
BINARY_NAME="AyuGram"
SUBMODULE_PATH="upstream/AyuGramDesktop"
UPSTREAM_REPO="AyuGram/AyuGramDesktop"
ICON_SIZES="16 32 48 64 128 256 512"

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

need_cmd() {
  have "$1" || die "missing required command: $1"
}

repo_root() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  cd "${here}/.." && pwd
}

read_version_field() {
  local field="$1" root
  root="$(repo_root)"
  python3 - "${root}/VERSION.json" "$field" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
val = data.get(sys.argv[2], "")
if val is None:
    val = ""
print(val)
PY
}

read_tracked_version() { read_version_field "version"; }
read_tracked_tag()     { read_version_field "upstream_tag"; }
read_tracked_commit()  { read_version_field "upstream_commit"; }
read_docker_image()    { read_version_field "docker_image"; }

asset_tarball()  { printf 'AyuGram-%s-linux-x86_64.tar.xz\n' "$1"; }
asset_appimage() { printf 'AyuGram-%s-x86_64.AppImage\n' "$1"; }

download() {
  local url="$1" dest="$2"
  mkdir -p "$(dirname "$dest")"
  if have curl; then
    curl -fsSL --retry 3 --retry-delay 2 --proto '=https' -o "$dest" "$url"
  elif have wget; then
    wget -q -O "$dest" "$url"
  else
    die "need curl or wget to download $url"
  fi
}

# Never cache a partial download or use a stale version of a packaging tool.
download_verified() {
  local url="$1" sha="$2" dest="$3" tmp
  need_cmd sha256sum
  if [[ -f "$dest" ]] && printf '%s  %s\n' "$sha" "$dest" | sha256sum --status -c -; then
    return
  fi
  mkdir -p "$(dirname "$dest")"
  tmp="$(mktemp "${dest}.XXXXXX")"
  log "downloading ${url}"
  if ! download "$url" "$tmp" || ! printf '%s  %s\n' "$sha" "$tmp" | sha256sum --status -c -; then
    rm -f "$tmp"
    die "could not download and verify ${url}"
  fi
  mv -f "$tmp" "$dest"
}

# Stage hicolor icons into $1.
# Priority:
#   1. Upstream submodule checkout (upstream/AyuGramDesktop/Telegram/Resources/art)
#   2. Build staging directory (build/staging/icons/hicolor)
#   3. Cached download from upstream GitHub tag (build/icons-cache/<tag>)
stage_icons() {
  local dest="$1" root src_art staged tag cache_dir size icon
  root="$(repo_root)"
  src_art="${root}/${SUBMODULE_PATH}/Telegram/Resources/art"
  staged="${root}/build/staging/icons/hicolor"
  tag="${UPSTREAM_TAG:-$(read_tracked_tag)}"
  cache_dir="${root}/build/icons-cache/${tag}"

  mkdir -p "$dest"

  if [[ -f "${src_art}/icon256.png" ]]; then
    for size in $ICON_SIZES; do
      icon="${src_art}/icon${size}.png"
      if [[ -f "$icon" ]]; then
        install -Dm644 "$icon" "${dest}/${size}x${size}/apps/${APP_ID}.png"
      fi
    done
    return 0
  fi

  if [[ -d "$staged" ]] && [[ -n "$(ls -A "$staged" 2>/dev/null)" ]]; then
    cp -a "${staged}/." "${dest}/"
    return 0
  fi

  log "fetching icons for ${tag} from ${UPSTREAM_REPO}"
  for size in $ICON_SIZES; do
    icon="${cache_dir}/icon${size}.png"
    if [[ ! -f "$icon" ]]; then
      download "https://raw.githubusercontent.com/${UPSTREAM_REPO}/${tag}/Telegram/Resources/art/icon${size}.png" \
        "$icon" >/dev/null 2>&1 || warn "could not fetch ${size}px icon"
    fi
    if [[ -f "$icon" ]]; then
      install -Dm644 "$icon" "${dest}/${size}x${size}/apps/${APP_ID}.png"
    fi
  done
}

stage_license() {
  local dest="$1" root sub_license
  root="$(repo_root)"
  sub_license="${root}/${SUBMODULE_PATH}/LICENSE"
  if [[ -f "$sub_license" ]]; then
    cp -f "$sub_license" "$dest"
  elif [[ -f "${root}/build/staging/LICENSE" ]]; then
    cp -f "${root}/build/staging/LICENSE" "$dest"
  else
    cat > "$dest" <<EOF
AyuGram Desktop is licensed under the GNU General Public License v3.0
with the OpenSSL exception (same terms as Telegram Desktop).

Upstream source: https://github.com/${UPSTREAM_REPO}
EOF
  fi
}

render_metainfo() {
  local version="$1" dest="$2" root
  root="$(repo_root)"
  mkdir -p "$(dirname "$dest")"
  sed -e "s|@VERSION@|${version}|g" \
      -e "s|@DATE@|$(date -u +%Y-%m-%d)|g" \
      "${root}/packaging/linux/${APP_ID}.metainfo.xml" > "$dest"
}

render_appimage_desktop() {
  local dest="$1" root
  root="$(repo_root)"
  mkdir -p "$(dirname "$dest")"
  sed -e 's|^TryExec=.*|TryExec=AyuGram|' \
      -e 's|^Exec=env DESKTOPINTEGRATION=1 AyuGram |Exec=AyuGram |' \
      -e '/^DBusActivatable=/d' \
      "${root}/packaging/linux/${APP_ID}.desktop" > "$dest"
}

render_portable_desktop() {
  local exe="$1" dest="$2" root
  root="$(repo_root)"
  mkdir -p "$(dirname "$dest")"
  sed -e "s|^TryExec=.*|TryExec=${exe}|" \
      -e "s|^Exec=env DESKTOPINTEGRATION=1 AyuGram |Exec=env DESKTOPINTEGRATION=1 \"${exe}\" |" \
      -e "s|^Exec=AyuGram |Exec=\"${exe}\" |" \
      -e '/^DBusActivatable=/d' \
      "${root}/packaging/linux/${APP_ID}.desktop" > "$dest"
}

verify_elf_binary() {
    local bin="$1" limit="${MAX_GLIBC_MINOR:-28}" headers version minor libs

    [[ -x "$bin" ]] || die "binary is missing or not executable: $bin"
    [[ "$limit" =~ ^[0-9]+$ ]] || die "invalid MAX_GLIBC_MINOR: $limit"
    need_cmd objdump

    # Only the version references describe required symbols. A string in
    # program data can look like a version without being a dependency.
    headers="$(LC_ALL=C objdump -fp -- "$bin")" || die "cannot read $bin"
    grep -q 'file format elf64-x86-64$' <<< "$headers" ||
        die "$bin is not an ELF64 x86_64 binary"
    if [[ "$headers" == "In archive "* ]] ||
        ! grep -Eq '^start address 0x0*[1-9a-fA-F]' <<< "$headers"; then
        die "$bin is not an executable with an entry point"
    fi

    version="$(
        awk '/^Version References:/ { refs = 1 }
             refs && $NF ~ /^GLIBC_2\.[0-9]+(\.[0-9]+)?$/ { print $NF }' \
            <<< "$headers" | sort -V | tail -n 1
    )"
    if [[ -n "$version" ]]; then
        minor="${version#GLIBC_2.}"
        minor="${minor%%.*}"
        if (( 10#$limit > 0 && 10#$minor > 10#$limit )); then
            die "$bin requires ${version} (limit GLIBC_2.$limit)"
        fi
        log "ELF64 x86_64, highest required symbol version ${version}"
    else
        log "ELF64 x86_64 verified (no GLIBC version requirements)"
    fi

    if grep -q '^[[:space:]]*NEEDED ' <<< "$headers"; then
        need_cmd ldd
        libs="$(LC_ALL=C ldd "$bin" 2>&1)" || die "ldd failed for $bin: $libs"
        if grep -q "not found" <<< "$libs"; then
            printf '%s\n' "$libs" >&2
            die "cannot resolve shared libraries for $bin"
        fi
    fi
}
