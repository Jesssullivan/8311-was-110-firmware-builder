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


def same(left, right, message):
    # Python considers True, 1 and 1.0 equal. JSON records keep their types.
    def canonical(value):
        return json.dumps(value, sort_keys=True, allow_nan=False)

    require(canonical(left) == canonical(right), message)


def verify_part(record, expected, label):
    size, digest = record["size_bytes"], record["sha256"]
    require(type(size) is int and size > 0, f"invalid {label} size")
    require(re.fullmatch(r"[a-f0-9]{64}", digest), f"invalid {label} hash")
    same(size, expected["size_bytes"], f"{label} size mismatch")
    require(digest == expected["sha256"], f"{label} hash mismatch")


def verify_public_lock(lock, pins):
    require(lock["kind"] == "8311-was-110-public-community-source-lock", "wrong source lock")
    same(lock["schema_version"], 1, "wrong source lock version")
    for group in ("bfw_image", "basic_image_dir"):
        require(pins[group]["vendor_version"] == lock["version_label"], "vendor version mismatch")
    sources = lock["sources"]
    verify_part(pins["bfw_image"], sources["bfw_image"]["extract"], "bfw image pin")
    basic = sources["basic_image_dir"]["extract"]["files"]
    for name in ("bootcore.bin", "kernel.bin", "rootfs.img"):
        verify_part(pins["basic_image_dir"]["files"][name], basic[name], f"{name} input pin")


def verify_kernel(root, kernel, artifacts, metadata):
    require(kernel["allow_module_mismatch"] is False, "kernel module mismatch must be disabled")
    require((kernel["banner"] or "(unreadable)") == metadata["banner"], "kernel banner mismatch")
    external = kernel["variant"] == "external"
    require(metadata["rebuilt_from_source"] is external, "kernel rebuild claim mismatch")
    if not external:
        require(
            "kernel-build.json" not in artifacts
            and kernel.get("build_provenance") is None
            and not kernel.get("build_provenance_sha256")
            and not kernel.get("build_provenance_path"),
            "unexpected external provenance for vendor kernel",
        )
        return
    require("kernel-build.json" in artifacts, "missing kernel-build.json")
    provenance = document(root / "kernel-build.json")
    same(kernel["build_provenance"], provenance, "kernel build record differs")
    require(provenance["kind"] == "8311-was-110-kernel-build", "wrong kernel build kind")
    require(
        kernel["build_provenance_sha256"] == artifacts["kernel-build.json"]["sha256"],
        "kernel build record digest differs",
    )
    # Use the same release and output checks as verify-kernel-bundle.sh.
    declared = provenance.get("kernel", {})
    require(isinstance(declared, dict), "invalid kernel metadata")
    release = declared.get("release")
    banner = re.match(r"^Linux version ([^ ]+)", kernel["banner"])
    if banner and release not in (None, "", "TBD", "null"):
        require(release == banner.group(1), "kernel release differs from banner")

    for tree in ("modules", "firmware"):
        field = f"{tree}_tree_sha256"
        source = kernel.get(field)
        if source not in (None, ""):
            require(re.fullmatch(r"[a-f0-9]{64}", source), f"invalid {tree} source digest")
            require(source == kernel[f"installed_{field}"], f"installed {tree} differs from source")

    outputs = provenance.get("outputs", {})
    require(isinstance(outputs, dict), "invalid kernel outputs")
    for field, name in (
        ("kernel_bin_sha256", "sha256"),
        ("modules_tree_sha256", "modules_tree_sha256"),
        ("firmware_tree_sha256", "firmware_tree_sha256"),
    ):
        digest = outputs.get(field)
        if digest not in (None, "", "TBD", "null"):
            require(digest == kernel[name], f"kernel output differs for {field}")


def verify_inputs(root, manifest):
    artifacts = manifest["artifacts"]
    inputs = document(root / "inputs.json")
    build = document(root / "build-inputs.json")
    for label, record in (("manifest", manifest), ("inputs", inputs), ("build inputs", build)):
        same(record["schema_version"], 1, f"wrong {label} schema")
    pins = inputs["inputs"]
    same(pins, manifest["pinned_inputs"], "pinned inputs differ from inputs.json")
    require(
        manifest["materials"]["pins/inputs.json"]["sha256"] == artifacts["inputs.json"]["sha256"],
        "pin material differs from inputs.json",
    )
    same(build, manifest["build_inputs"], "build input record differs")
    if "public-source-lock.json" in artifacts:
        verify_public_lock(document(root / "public-source-lock.json"), pins)

    require(build["firmware"]["variant"] in ("basic", "bfw"), "unknown firmware variant")
    for role in ("kernel", "bootcore"):
        record = build[role]
        name = role + ".bin"
        sources = {"basic": "basic-image-dir:" + name, "bfw": "bfw-image:" + name}
        if role == "kernel":
            sources["external"] = "external:kernel-bundle"
        require(record["source"] == sources[record["variant"]], f"{role} source mismatch")
        verify_part(record, artifacts[name], name)
        if record["variant"] == "basic":
            verify_part(record, pins["basic_image_dir"]["files"][name], f"basic {name}")
    verify_kernel(root, build["kernel"], artifacts, manifest["kernel"])


def verify_predicate(predicate, manifest):
    definition = predicate["buildDefinition"]
    require(
        definition["buildType"] == "https://github.com/8311-was-110-firmware-builder/release-build@v1",
        "wrong release build type",
    )
    inputs, build = manifest["build_inputs"], manifest["build"]
    external = {name + "_variant": inputs[name]["variant"] for name in ("firmware", "kernel", "bootcore")}
    external.update(
        allow_module_mismatch=inputs["kernel"]["allow_module_mismatch"],
        kernel_build_provenance=inputs["kernel"].get("build_provenance"),
    )
    same(definition["externalParameters"], external, "external build parameters differ")
    internal = {name: build[name] for name in ("source_date_epoch", "host_uname")}
    same(definition["internalParameters"], internal, "internal build parameters differ")

    revision = manifest["git"]["rev"]
    require(isinstance(revision, str) and revision, "empty source revision")
    same(build["source_date_epoch"], manifest["git"]["commit_epoch"], "source date differs from commit")
    sources = {"git+local://8311-was-110-firmware-builder@" + revision: {"gitCommit": revision}}
    for name, record in manifest["materials"].items():
        require(re.fullmatch(r"[a-f0-9]{64}", record["sha256"]), "invalid material hash")
        sources["file://" + name] = {"sha256": record["sha256"]}
    dependencies = unique_object((d["uri"], d["digest"]) for d in definition["resolvedDependencies"])
    same(dependencies, sources, "provenance dependencies differ")

    details = predicate["runDetails"]
    for field in ("startedOn", "finishedOn"):
        require(details["metadata"][field] == build["built_on_utc"], "provenance build time differs")
    same(
        details["byproducts"],
        [{"name": "kernel-banner", "value": manifest["kernel"]["banner"]}],
        "provenance kernel banner differs",
    )


def verify_statement(statement, expected, manifest):
    require(statement["_type"] == "https://in-toto.io/Statement/v1", "wrong statement type")
    require(statement["predicateType"] == "https://slsa.dev/provenance/v1", "wrong predicate type")
    subjects = statement["subject"]
    require(isinstance(subjects, list), "expected a list of provenance subjects")
    actual = unique_object((s["name"], s["digest"]["sha256"]) for s in subjects)
    require(actual == expected, "provenance subjects differ from manifest artifacts")
    verify_predicate(statement["predicate"], manifest)


def verify(root):
    files = set()
    for path in root.iterdir():
        require(not path.is_symlink() and path.is_file(), f"expected regular file {path.name!r}")
        files.add(path.name)
    required = {SUMS, "inputs.json", "build-inputs.json", "kernel.bin", "bootcore.bin"}
    require(METADATA | required <= files, "missing release metadata or inputs")

    manifest = document(root / MANIFEST)
    require(manifest["kind"] == "8311-was-110-firmware-build-manifest", "wrong manifest kind")
    artifacts = manifest["artifacts"]
    require(isinstance(artifacts, dict) and artifacts, "expected manifest artifacts")
    # Only open entries listed directly by the directory, never a path from a document.
    payload = files - METADATA - BUNDLES - {SUMS}
    require(artifacts.keys() == payload, "directory contents differ from manifest artifacts")
    sums = checksums(root / SUMS)
    require(sums.keys() == payload | METADATA, "incomplete or unexpected checksum entries")

    hashes = {name: item["sha256"] for name, item in artifacts.items()}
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
    verify_inputs(root, manifest)
    verify_statement(document(root / STATEMENT), hashes, manifest)
    print(f"ok     {len(hashes)} manifest artifacts and subjects, {len(sums)} checksums")


if __name__ == "__main__":
    try:
        verify(Path(sys.argv[1]))
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"FAIL   invalid release pack: {error}")
