#!/usr/bin/env bash
# Verify the release contents before signing or after extracting the archive.
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec python3 -IB "$BASE_DIR/verify_release_pack.py" "${1:-out}"
