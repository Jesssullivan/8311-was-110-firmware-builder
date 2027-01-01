"""Check the complete unsigned release pack produced by release-pack.sh."""

import hashlib
import json
from pathlib import Path
import re
import sys


MANIFEST = "manifest.json"
STATEMENT = "provenance.intoto.json"
SUMS = "SHA256SUMS"
METADATA = {MANIFEST, STATEMENT, "audit-summary.md"}
# The signing workflow adds these after packing. Check signatures with cosign.
BUNDLES = {name + ".bundle" for name in (MANIFEST, STATEMENT, SUMS)}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique_object(pairs):
    result = {}
    for name, value in pairs:
        require(name not in result, f"duplicate entry {name!r}")
        result[name] = value
    return result


def document(path):
    value = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_object)
    require(isinstance(value, dict), f"expected an object in {path.name}")
    return value


def checksums(path):
    entries = []
    for line in path.read_bytes().removesuffix(b"\n").split(b"\n"):
        match = re.fullmatch(rb"([a-f0-9]{64})  \./([^/\\\r]+)", line)
        require(match, "malformed SHA256SUMS entry")
        digest, name = match.groups()
        entries.append((name.decode("utf-8"), digest.decode("ascii")))
    return unique_object(entries)


def verify_statement(statement, expected):
    require(statement["_type"] == "https://in-toto.io/Statement/v1", "wrong statement type")
    require(statement["predicateType"] == "https://slsa.dev/provenance/v1", "wrong predicate type")
    subjects = statement["subject"]
    require(isinstance(subjects, list), "expected a list of provenance subjects")
    actual = unique_object((s["name"], s["digest"]["sha256"]) for s in subjects)
    require(actual == expected, "provenance subjects differ from manifest artifacts")


def verify(root):
    files = set()
    for path in root.iterdir():
        require(not path.is_symlink() and path.is_file(), f"expected regular file {path.name!r}")
        files.add(path.name)
    require(METADATA | {SUMS, "inputs.json"} <= files, "missing release metadata or inputs")

    manifest = document(root / MANIFEST)
    require(manifest["kind"] == "8311-was-110-firmware-build-manifest", "wrong manifest kind")
    artifacts = manifest["artifacts"]
    require(isinstance(artifacts, dict) and artifacts, "expected manifest artifacts")
    # Only open entries listed directly by the directory, never a path from a document.
    payload = files - METADATA - BUNDLES - {SUMS}
    require(artifacts.keys() == payload, "directory contents differ from manifest artifacts")
    sums = checksums(root / SUMS)
    require(sums.keys() == payload | METADATA, "incomplete or unexpected checksum entries")

    kernel = manifest["build_inputs"]["kernel"]
    require(kernel["allow_module_mismatch"] is False, "kernel module mismatch must be disabled")
    if kernel["variant"] == "external":
        require(kernel.get("build_provenance"), "external kernel lacks build provenance")

    hashes = {name: item["sha256"] for name, item in artifacts.items()}
    verify_statement(document(root / STATEMENT), hashes)
    for name, expected in sorted(sums.items()):
        path = root / name
        if name in artifacts:
            require(hashes[name] == expected, f"manifest hash mismatch for {name!r}")
            size = artifacts[name]["size_bytes"]
            require(type(size) is int and size == path.stat().st_size, f"size mismatch for {name!r}")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        require(digest.hexdigest() == expected, f"sha256 mismatch for {name!r}")
    print(f"ok     {len(hashes)} manifest artifacts and subjects, {len(sums)} checksums")


if __name__ == "__main__":
    try:
        verify(Path(sys.argv[1]))
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"FAIL   invalid release pack: {error}")
