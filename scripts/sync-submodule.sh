#!/usr/bin/env bash
# Keep the existing make sync and command-line entry points.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "${HERE}/upstream.py" sync "$@"
