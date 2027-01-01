# Listing tasks must not start Bazel.
default:
    @just --list

# Verify the two mirrored archives and the five files Bazel received.
public-handoff $archive_dir="vendor-blobs/public-archive-mirror":
    #!/usr/bin/env bash
    set -euo pipefail
    umask 077
    work=$(mktemp -d "${TMPDIR:-/tmp}/was110-handoff.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    work=$(cd "$work" && pwd -P)
    if [[ $(git rev-parse --show-toplevel 2>/dev/null || :) == "$(pwd -P)" ]]; then
        for file in pins/inputs.json pins/public-source-lock.json; do
            git cat-file blob "HEAD:$file" | cmp - "$file" || {
                echo "The handoff requires the committed $file" >&2
                exit 1
            }
        done
    fi
    ./pins/verify-public-source-lock.sh
    ./pins/fetch-public-inputs.sh --offline --archive-dir "$archive_dir" \
        --out-dir "$work/inputs" --vendor-repo "$work/repo"
    ./pins/verify-vendor-repo.sh "$work/repo"
    cmp pins/inputs.json "$work/repo/pins.inputs.json"
    USE_BAZEL_VERSION=9.1.0 bazelisk --batch --ignore_all_rc_files build \
        --jobs=2 --lockfile_mode=error --symlink_prefix="$work/bazel-" \
        --action_env="PATH=$(dirname "$(command -v sha256sum)"):/bin:/usr/bin" \
        --inject_repository="was110_vendor_blobs=$work/repo" \
        //:public_vendor_handoff_fixture
    report="$work/bazel-bin/public_vendor_handoff_fixture.SHA256SUMS"
    python3 -IB pins/verify_public_handoff.py "$report"
    cat "$report"
