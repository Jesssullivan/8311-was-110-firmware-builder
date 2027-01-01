"""Compare the public Bazel fixture with the locked files, without opening its paths."""

import hashlib
import json
from pathlib import Path
import sys


def verify(report):
    pins = Path(__file__).resolve().parent
    sources = json.loads((pins / "public-source-lock.json").read_text())["sources"]
    basic = sources["basic_image_dir"]["extract"]["files"]
    payloads = {
        "bfw.img": sources["bfw_image"]["extract"]["sha256"],
        "pins.inputs.json": hashlib.sha256(
            (pins / "inputs.json").read_bytes()
        ).hexdigest(),
        **{
            f"basic/{name}": basic[name]["sha256"]
            for name in ("bootcore.bin", "kernel.bin", "rootfs.img")
        },
    }
    # Bazel 9.1.0 expands the injected repository to this canonical name.
    prefix = "external/+local_repository+was110_vendor_blobs/"
    expected = {
        f"{digest}  {prefix}{name}".encode() for name, digest in payloads.items()
    }
    rows = report.read_bytes().removesuffix(b"\n").split(b"\n")
    if len(rows) != len(expected) or set(rows) != expected:
        sys.exit("Bazel handoff differs from the five pinned public inputs")
    print("verified all five public Bazel input paths and hashes")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: verify_public_handoff.py <fixture.SHA256SUMS>")
    verify(Path(sys.argv[1]))
