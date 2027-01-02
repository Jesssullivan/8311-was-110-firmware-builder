#!/usr/bin/env bash
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

sha256() { sha256sum "$1" | awk '{print $1}'; }
sz() { stat -c '%s' "$1" 2>/dev/null || stat -f '%z' "$1"; }
write_sums() {
  (
    cd "$1"
    find . -type f ! -name SHA256SUMS -print | LC_ALL=C sort | while IFS= read -r f; do
      sha256sum "$f"
    done > SHA256SUMS
  )
}

BFW="$TMP/bfw.img"
BASIC="$TMP/basic"
PINS="$TMP/inputs.json"
mkdir -p "$BASIC"
printf 'bfw-vendor-image\n' > "$BFW"
printf 'bootcore\n' > "$BASIC/bootcore.bin"
printf 'kernel\n' > "$BASIC/kernel.bin"
printf 'rootfs\n' > "$BASIC/rootfs.img"
cp "$BASE_DIR/pins/inputs.json" "$PINS"

"$BASE_DIR/pins/update-from-files.sh" \
  --pins "$PINS" \
  --vendor-version test-v1 \
  --source-url file://fixture \
  "$BFW" \
  "$BASIC" >/dev/null

test "$(jq -r '.inputs.bfw_image.sha256' "$PINS")" = "$(sha256 "$BFW")"
test "$(jq -r '.inputs.bfw_image.size_bytes' "$PINS")" = "$(sz "$BFW")"
test "$(jq -r '.inputs.bfw_image.vendor_version' "$PINS")" = "test-v1"
test "$(jq -r '.inputs.basic_image_dir.files["bootcore.bin"].sha256' "$PINS")" = "$(sha256 "$BASIC/bootcore.bin")"
test "$(jq -r '.inputs.basic_image_dir.files["kernel.bin"].size_bytes' "$PINS")" = "$(sz "$BASIC/kernel.bin")"
test "$(jq -r '.inputs.basic_image_dir.files["rootfs.img"].sha256' "$PINS")" = "$(sha256 "$BASIC/rootfs.img")"
"$BASE_DIR/pins/verify.sh" --pins "$PINS" --strict "$BFW" "$BASIC" >/dev/null

jq -e '
  .kind == "8311-was-110-public-community-source-lock"
  and .sources.bfw_image.asset_sha256
  and .sources.basic_image_dir.extract.files["kernel.bin"].sha256
' "$BASE_DIR/pins/public-source-lock.json" >/dev/null
"$BASE_DIR/pins/fetch-public-inputs.sh" --help >/dev/null 2>&1
"$BASE_DIR/audit/collect-running-bundle.sh" --help >/dev/null 2>&1
"$BASE_DIR/pins/verify-public-source-lock.sh" >/dev/null

# Exercise the report reader without running Bazel or loading vendor files.
FIXTURE="$TMP/fixture.SHA256SUMS"
PREFIX='external/+local_repository+was110_vendor_blobs/'
check_handoff() {
  python3 -IB "$BASE_DIR/pins/verify_public_handoff.py" "$1"
}
{
  jq -r --arg prefix "$PREFIX" '
    .inputs |
    (.bfw_image.sha256 + "  " + $prefix + "bfw.img"),
    (.basic_image_dir.files | to_entries[] |
      .value.sha256 + "  " + $prefix + "basic/" + .key)
  ' "$BASE_DIR/pins/inputs.json"
  printf '%s  %spins.inputs.json\n' "$(sha256 "$BASE_DIR/pins/inputs.json")" "$PREFIX"
} > "$FIXTURE"
check_handoff "$FIXTURE" >/dev/null
for change in '1d' '1p' 's|basic/kernel.bin|other/kernel.bin|' \
  's|was110_vendor_blobs|other_repository|' '/pins.inputs.json/s/^./x/'; do
  sed "$change" "$FIXTURE" > "$TMP/wrong-handoff"
  if check_handoff "$TMP/wrong-handoff" >/dev/null 2>&1; then
    echo "invalid public handoff unexpectedly passed: $change" >&2
    exit 1
  fi
done

VENDOR_REPO="$TMP/vendor-repo"
"$BASE_DIR/pins/import-vendor-blobs.sh" \
  --pins "$PINS" \
  --visibility '@//firmware/was110:__pkg__' \
  "$BFW" \
  "$BASIC" \
  "$VENDOR_REPO" >/dev/null
test -f "$VENDOR_REPO/BUILD.bazel"
test -f "$VENDOR_REPO/REPO.bazel"
test -f "$VENDOR_REPO/pins.inputs.json"
test -f "$VENDOR_REPO/vendor_blobs.meta.json"
grep -q 'pins_inputs' "$VENDOR_REPO/BUILD.bazel"
grep -q '@//firmware/was110:__pkg__' "$VENDOR_REPO/BUILD.bazel"
(
  cd "$VENDOR_REPO"
  sha256sum -c SHA256SUMS >/dev/null
)
jq -e '.kind == "8311-was-110-private-vendor-blob-repo" and .files["bfw.img"].sha256' "$VENDOR_REPO/vendor_blobs.meta.json" >/dev/null
"$BASE_DIR/pins/verify.sh" --pins "$VENDOR_REPO/pins.inputs.json" --strict "$VENDOR_REPO/bfw.img" "$VENDOR_REPO/basic" >/dev/null
"$BASE_DIR/pins/verify-vendor-repo.sh" "$VENDOR_REPO" >/dev/null
cp -a "$VENDOR_REPO" "$TMP/vendor-repo-tampered"
chmod u+w "$TMP/vendor-repo-tampered/bfw.img"
printf 'tamper\n' >> "$TMP/vendor-repo-tampered/bfw.img"
if "$BASE_DIR/pins/verify-vendor-repo.sh" "$TMP/vendor-repo-tampered" >/dev/null 2>&1; then
  echo "tampered vendor repo unexpectedly passed" >&2
  exit 1
fi

# Exercise the production packer with the private override from this test.
BUILDER="$TMP/fixture-builder"
mkdir -p "$BUILDER/pins"
cp -R "$BASE_DIR/audit" "$BUILDER/audit"
cp "$PINS" "$BUILDER/pins/inputs.json"

OUT="$TMP/out"
mkdir -p "$OUT"
printf 'Linux version fixture\n' > "$OUT/kernel.bin"
cp "$BASIC/bootcore.bin" "$OUT/bootcore.bin"
printf 'rootfs artifact\n' > "$OUT/rootfs.img"
jq -n --arg hash "$(sha256 "$OUT/kernel.bin")" '{
  schema_version: 1, kind: "8311-was-110-kernel-build",
  source: {repo: "fixture", rev: "fixture"}, kernel: {release: "fixture"}, outputs: {kernel_bin_sha256: $hash}
}' > "$OUT/kernel-build.json"
jq -n \
  --arg kernel "$(sha256 "$OUT/kernel.bin")" --argjson kernel_size "$(sz "$OUT/kernel.bin")" \
  --arg bootcore "$(sha256 "$OUT/bootcore.bin")" --argjson bootcore_size "$(sz "$OUT/bootcore.bin")" \
  --arg provenance "$(sha256 "$OUT/kernel-build.json")" --slurpfile record "$OUT/kernel-build.json" \
  '{
  "schema_version": 1,
  "firmware": {"variant": "basic", "version": "test", "revision": "test"},
  "kernel": {
    "variant": "external",
    "source": "external:kernel-bundle",
    "source_path": "/tmp/kernel.bin",
    "sha256": $kernel,
    "size_bytes": $kernel_size,
    "banner": "Linux version fixture",
    "modules_source": "/tmp/lib/modules",
    "firmware_source": "",
    "allow_module_mismatch": false,
    "build_provenance_path": "/tmp/kernel-build.json",
    "build_provenance_sha256": $provenance,
    "build_provenance": $record[0]
  },
  "bootcore": {
    "variant": "basic",
    "source": "basic-image-dir:bootcore.bin",
    "source_path": "/tmp/bootcore.bin",
    "sha256": $bootcore,
    "size_bytes": $bootcore_size
  },
  "rootfs": {
    "bfw_source_path": "/tmp/rootfs-bfw.img",
    "basic_source_path": "/tmp/rootfs.img"
  }
}' > "$OUT/build-inputs.json"

"$BASE_DIR/audit/fingerprint.sh" "$OUT" >/dev/null
jq -e '.artifacts["kernel.bin"].sha256 and .build_inputs.kernel.source == "external:kernel-bundle" and .build_inputs.kernel.build_provenance.kind == "8311-was-110-kernel-build"' "$OUT/manifest.json" >/dev/null

"$BASE_DIR/audit/provenance.sh" "$OUT/manifest.json" "$OUT/provenance.intoto.json" >/dev/null
jq -e '.predicateType == "https://slsa.dev/provenance/v1" and (.subject | length) >= 3 and .predicate.buildDefinition.externalParameters.kernel_build_provenance.kind == "8311-was-110-kernel-build"' "$OUT/provenance.intoto.json" >/dev/null

"$BUILDER/audit/release-pack.sh" "$OUT" >/dev/null
test -f "$OUT/inputs.json"
test -f "$OUT/audit-summary.md"
test -f "$OUT/SHA256SUMS"
grep -q 'manifest.json' "$OUT/SHA256SUMS"
grep -q 'kernel-build.json' "$OUT/SHA256SUMS"
grep -q 'audit-summary.md' "$OUT/SHA256SUMS"
grep -q 'WAS-110 Release Audit Summary' "$OUT/audit-summary.md"
"$BASE_DIR/audit/verify-release-pack.sh" "$OUT" >/dev/null

# Recompute outer checksums when testing the inner manifest and statement.
VERIFY="$BASE_DIR/audit/verify-release-pack.sh"
BAD="$TMP/bad-pack"
unexpected=0
reset_pack() {
  rm -rf "$BAD"
  cp -R "$OUT" "$BAD"
}
reject_pack() {
  if "$VERIFY" "$BAD" >"$TMP/result" 2>&1; then
    echo "invalid pack accepted: $1" >&2
    unexpected=$((unexpected+1))
  fi
}
reject_edit() {
  reset_pack
  jq "$2" "$OUT/$1" > "$BAD/$1"
  write_sums "$BAD"
  reject_pack "$1 $2"
}

reset_pack
for name in SHA256SUMS manifest.json provenance.intoto.json; do
  printf 'detached signature fixture\n' > "$BAD/$name.bundle"
done
"$VERIFY" "$BAD" >/dev/null

for name in SHA256SUMS provenance.intoto.json audit-summary.md kernel.bin; do
  reset_pack
  rm "$BAD/$name"
  if [ "$name" != SHA256SUMS ]; then write_sums "$BAD"; fi
  reject_pack "missing $name"
done

reset_pack
sed '1d' "$OUT/SHA256SUMS" > "$BAD/SHA256SUMS"
reject_pack "incomplete checksums"
reset_pack
head -1 "$OUT/SHA256SUMS" >> "$BAD/SHA256SUMS"
reject_pack "duplicate checksum"
reset_pack
echo 'bad checksum' >> "$BAD/SHA256SUMS"
reject_pack "malformed checksum"
reset_pack
tr '\n' '\r' < "$OUT/SHA256SUMS" > "$BAD/SHA256SUMS"
reject_pack "carriage returns instead of newlines"
reset_pack
printf 'Linux version Fixture\n' > "$BAD/kernel.bin"
test "$(sz "$BAD/kernel.bin")" = "$(sz "$OUT/kernel.bin")"
reject_pack "same-size kernel changed"
reset_pack
printf 'extra\n' > "$BAD/extra.img"
reject_pack "unlisted file"
write_sums "$BAD"
reject_pack "file absent from manifest"
reset_pack
mv "$BAD/kernel.bin" "$TMP/link-target"
ln -s "$TMP/link-target" "$BAD/kernel.bin"
reject_pack "linked kernel"
reset_pack
printf 'changed\n' >> "$BAD/kernel.bin"
write_sums "$BAD"
reject_pack "kernel differs from manifest"
reset_pack
echo '{' > "$BAD/manifest.json"
write_sums "$BAD"
reject_pack "malformed manifest"
reset_pack
awk '{ print } NR == 1 { print "  \"artifacts\": {}," }' "$OUT/manifest.json" > "$BAD/manifest.json"
write_sums "$BAD"
reject_pack "duplicate JSON key"

reject_edit manifest.json '.artifacts = {}'
reject_edit manifest.json '.artifacts["kernel.bin"].size_bytes += 1'
reject_edit manifest.json '.build_inputs.kernel.allow_module_mismatch = true'
reject_edit manifest.json 'del(.build_inputs.kernel.build_provenance)'
reject_edit provenance.intoto.json '.subject = []'
reject_edit provenance.intoto.json '.subject |= .[1:]'
reject_edit provenance.intoto.json '.subject += [.subject[0]]'
reject_edit provenance.intoto.json '.subject[0].name = "../other"'
reject_edit provenance.intoto.json '.subject[0].digest.sha256 = "wrong"'
reject_edit provenance.intoto.json '._type = "other"'
reject_edit provenance.intoto.json '.predicateType = "other"'
reject_edit manifest.json '.pinned_inputs.bfw_image.size_bytes += 1'
reject_edit manifest.json '.build_inputs.bootcore.size_bytes += 1'
reject_edit manifest.json '.kernel.rebuilt_from_source = false'
reject_edit manifest.json '.kernel.banner = "other"'
reject_edit manifest.json '.schema_version = true'
reject_edit manifest.json '.git.commit_epoch += 1'
reject_edit provenance.intoto.json 'del(.predicate)'
reject_edit provenance.intoto.json '.predicate.buildDefinition.buildType = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.externalParameters.firmware_variant = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.externalParameters.kernel_variant = "basic"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.externalParameters.bootcore_variant = "bfw"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.externalParameters.allow_module_mismatch = 0'
reject_edit provenance.intoto.json '.predicate.buildDefinition.externalParameters.kernel_build_provenance.source.rev = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.internalParameters.source_date_epoch += 1'
reject_edit provenance.intoto.json '.predicate.buildDefinition.internalParameters.host_uname = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.resolvedDependencies |= .[1:]'
reject_edit provenance.intoto.json '.predicate.buildDefinition.resolvedDependencies[0].digest.gitCommit = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.resolvedDependencies[0].uri = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.resolvedDependencies[1].digest.sha256 = "other"'
reject_edit provenance.intoto.json '.predicate.buildDefinition.resolvedDependencies += [.predicate.buildDefinition.resolvedDependencies[0]]'
reject_edit provenance.intoto.json '.predicate.runDetails.metadata.startedOn = "other"'
reject_edit provenance.intoto.json '.predicate.runDetails.metadata.finishedOn = "other"'
reject_edit provenance.intoto.json '.predicate.runDetails.byproducts[0].value = "other"'

# A change of order alone does not change a dependency.
reset_pack
jq '.predicate.buildDefinition.resolvedDependencies |= reverse' \
  "$OUT/provenance.intoto.json" > "$BAD/provenance.intoto.json"
write_sums "$BAD"
"$VERIFY" "$BAD" >/dev/null

# Regenerate the manifest, provenance and checksums for inconsistent build records.
repack() {
  "$BUILDER/audit/release-pack.sh" "$BAD" >/dev/null
}
reject_input() {
  reset_pack
  jq "$1" "$OUT/build-inputs.json" > "$BAD/build-inputs.json"
  repack
  reject_pack "repacked $1"
}
reject_input '.kernel.sha256 = .bootcore.sha256'
reject_input '.bootcore.sha256 = .kernel.sha256'
reject_input '.kernel.size_bytes += 1'
reject_input '.bootcore.size_bytes += 1'
reject_input '.kernel.build_provenance_sha256 = .kernel.sha256'
reject_input '.kernel.build_provenance.source.rev = "other"'
reject_input '.kernel.variant = "basic"'
reject_input '.kernel.source = "external:kernel-file"'
reject_input '.bootcore.source = "bfw-image:bootcore.bin"'
reject_input '.kernel.banner = "different"'

# An external kernel can reuse vendor firmware when no firmware tree is supplied.
reset_pack
jq '.kernel += {firmware_tree_sha256: "", installed_firmware_tree_sha256: ("c" * 64)}' \
  "$OUT/build-inputs.json" > "$BAD/build-inputs.json"
repack
"$VERIFY" "$BAD" >/dev/null

for tree in modules firmware; do
  reset_pack
  field="${tree}_tree_sha256"
  jq --arg f "$field" '.kernel[$f] = ("b" * 64) | .kernel["installed_" + $f] = .kernel[$f]' \
    "$OUT/build-inputs.json" > "$BAD/build-inputs.json"
  repack
  "$VERIFY" "$BAD" >/dev/null
  reject_input ".kernel.$field = (\"b\" * 64) | .kernel.installed_$field = (\"c\" * 64)"
  reject_input ".kernel.$field = \"invalid\" | .kernel.installed_$field = .kernel.$field"
done

reset_pack
rm "$BAD/kernel-build.json"
repack
reject_pack "missing external provenance"

# Even an updated external record and its matching digest must refer to this kernel.
for edit in '.outputs.kernel_bin_sha256 = ("f" * 64)' '.kernel.release = "different"'; do
  reset_pack
  jq "$edit" "$OUT/kernel-build.json" > "$BAD/kernel-build.json"
  jq --arg hash "$(sha256 "$BAD/kernel-build.json")" --slurpfile record "$BAD/kernel-build.json" \
    '.kernel.build_provenance_sha256 = $hash | .kernel.build_provenance = $record[0]' \
    "$OUT/build-inputs.json" > "$BAD/build-inputs.json"
  repack
  reject_pack "external kernel $edit"
done

# A change to the pin file outside .inputs still changes the material hash.
reset_pack
jq '.materials["pins/inputs.json"].sha256 = ("c" * 64)' "$OUT/manifest.json" > "$BAD/manifest.json"
"$BASE_DIR/audit/provenance.sh" "$BAD/manifest.json" "$BAD/provenance.intoto.json" >/dev/null
write_sums "$BAD"
reject_pack "pin material and provenance disagree with shipped inputs"

# A public lock describes the input files, before any root filesystem changes.
reset_pack
rm "$BAD/kernel-build.json"
jq '.kernel |= (.variant = "basic" | .source = "basic-image-dir:kernel.bin" |
  .build_provenance = null | .build_provenance_path = "" | .build_provenance_sha256 = "")' \
  "$OUT/build-inputs.json" > "$BAD/build-inputs.json"
jq --slurpfile build "$BAD/build-inputs.json" \
  '.inputs.basic_image_dir.files["kernel.bin"] = ($build[0].kernel | {sha256, size_bytes})' \
  "$PINS" > "$BUILDER/pins/inputs.json"
jq '{
  schema_version: 1,
  kind: "8311-was-110-public-community-source-lock",
  version_label: .inputs.bfw_image.vendor_version,
  sources: {
    bfw_image: {extract: (.inputs.bfw_image | {sha256, size_bytes})},
    basic_image_dir: {extract: {files: .inputs.basic_image_dir.files}}
  }
}' "$BUILDER/pins/inputs.json" > "$BAD/public-source-lock.json"
repack
"$VERIFY" "$BAD" >/dev/null
cp -R "$BAD" "$TMP/public"
for edit in \
  '.sources.bfw_image.extract.size_bytes += 1' \
  '.sources.basic_image_dir.extract.files["bootcore.bin"].sha256 = ("a" * 64)' \
  '.sources.basic_image_dir.extract.files["kernel.bin"].size_bytes += 1' \
  'del(.sources.basic_image_dir.extract.files["rootfs.img"])' \
  '.version_label = "other"'; do
  jq "$edit" "$TMP/public/public-source-lock.json" > "$BAD/public-source-lock.json"
  repack
  reject_pack "source lock $edit"
done
for part in kernel bootcore; do
  rm -rf "$BAD"
  cp -R "$TMP/public" "$BAD"
  printf 'extra\n' >> "$BAD/$part.bin"
  jq --arg part "$part" --arg hash "$(sha256 "$BAD/$part.bin")" --argjson size "$(sz "$BAD/$part.bin")" \
    '.[$part].sha256 = $hash | .[$part].size_bytes = $size' \
    "$TMP/public/build-inputs.json" > "$BAD/build-inputs.json"
  repack
  reject_pack "basic $part differs from the pin"
done
test "$unexpected" -eq 0

POLICY_OUT="$TMP/policy-out"
mkdir -p "$POLICY_OUT"
required_artifacts=(
  kernel.bin
  bootcore.bin
  rootfs.img
  local-upgrade.img
  local-upgrade.tar
  multicast_upgrade.img
  multicast_reset.img
  whole-image.img
  whole-image-endian.img
)
for artifact in "${required_artifacts[@]}"; do
  printf '%s\n' "$artifact" > "$POLICY_OUT/$artifact"
done
artifacts_json=$(
  for artifact in "${required_artifacts[@]}"; do
    jq -n \
      --arg name "$artifact" \
      --arg sha "$(sha256 "$POLICY_OUT/$artifact")" \
      --argjson size "$(sz "$POLICY_OUT/$artifact")" \
      '{($name): {"sha256": $sha, "size_bytes": $size}}'
  done | jq -s 'add'
)
pin_hash="$(sha256 "$BFW")"
cat > "$POLICY_OUT/manifest.json" <<JSON
{
  "schema_version": 1,
  "kind": "8311-was-110-firmware-build-manifest",
  "git": {"rev": "abcdef1234567890", "rev_short": "abcdef1", "tag": "", "dirty": false, "commit_epoch": 1234567890},
  "kernel": {"banner": "Linux version 4.9.308+ fixture", "rebuilt_from_source": false},
  "build_inputs": {
    "kernel": {"variant": "basic", "allow_module_mismatch": false},
    "firmware": {"variant": "basic", "version": "test-v1"},
    "bootcore": {"variant": "basic"}
  },
  "pinned_inputs": {
    "bfw_image": {"sha256": "$pin_hash", "size_bytes": 1},
    "basic_image_dir": {
      "files": {
        "bootcore.bin": {"sha256": "$pin_hash"},
        "kernel.bin": {"sha256": "$pin_hash"},
        "rootfs.img": {"sha256": "$pin_hash"}
      }
    }
  },
  "artifacts": $artifacts_json
}
JSON
"$BASE_DIR/audit/verify-release-policy.sh" "$POLICY_OUT" >/dev/null
cp "$BASE_DIR/audit/cve-baseline-template.csv" "$TMP/cve-template.csv"
"$BASE_DIR/audit/verify-cve-baseline.sh" --allow-template "$TMP/cve-template.csv" >/dev/null
cat > "$POLICY_OUT/cve-baseline.csv" <<'CSV'
release_id,kernel_banner,cve_id,source,affected_component,affected_versions,upstream_fix,was110_status,evidence,notes
test-v1,Linux version 4.9.308+ fixture,CVE-2024-12345,NVD,kernel net,4.9.x,upstream-commit,unknown,https://example.invalid/advisory,fixture
CSV
"$BASE_DIR/audit/verify-cve-baseline.sh" "$POLICY_OUT/cve-baseline.csv" "$POLICY_OUT/manifest.json" >/dev/null
"$BASE_DIR/audit/verify-release-policy.sh" --cve-baseline "$POLICY_OUT/cve-baseline.csv" "$POLICY_OUT" >/dev/null
jq '.git.dirty = true' "$POLICY_OUT/manifest.json" > "$POLICY_OUT/dirty-manifest.json"
if "$BASE_DIR/audit/verify-release-policy.sh" "$POLICY_OUT/dirty-manifest.json" >/dev/null 2>&1; then
  echo "dirty release policy unexpectedly passed" >&2
  exit 1
fi

"$BASE_DIR/audit/verify-fwenv-profile.sh" "$BASE_DIR/audit/fwenv-profile.example.json" >/dev/null
cat > "$TMP/fwenv.txt" <<'EOF'
8311_fix_vlans=1
8311_console_en=1
8311_persist_root=0
8311_mib_file=/etc/mibs/prx300_1V.ini
EOF
"$BASE_DIR/audit/verify-fwenv-profile.sh" "$BASE_DIR/audit/fwenv-profile.example.json" "$TMP/fwenv.txt" >/dev/null
sed 's/8311_console_en=1/8311_console_en=0/' "$TMP/fwenv.txt" > "$TMP/fwenv-bad.txt"
if "$BASE_DIR/audit/verify-fwenv-profile.sh" "$BASE_DIR/audit/fwenv-profile.example.json" "$TMP/fwenv-bad.txt" >/dev/null 2>&1; then
  echo "bad fwenv profile unexpectedly passed" >&2
  exit 1
fi

FAKE_SSH_DIR="$TMP/fake-ssh-bin"
mkdir -p "$FAKE_SSH_DIR"
printf '#!%s\n' "$(command -v bash)" > "$FAKE_SSH_DIR/ssh"
cat >> "$FAKE_SSH_DIR/ssh" <<'EOF'
set -euo pipefail

args=" $* "

if printf '%s\n' "$args" | grep -q ' sh -s -- '; then
  cat >/dev/null
  if [ "${FAKE_SSH_ACTIVE_DIFF:-}" = "1" ]; then
    cat <<REMOTE
active bank: A
kernelA    DIFF-ACTIVE   9999999999999999999999999999999999999999999999999999999999999999
bootcoreA  MATCH         bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
rootfsA    MATCH         cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
kernelB    DIFF-INACTIVE dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
REMOTE
  else
    cat <<REMOTE
active bank: A
kernelA    MATCH         aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
bootcoreA  MATCH         bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
rootfsA    MATCH         cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
kernelB    DIFF-INACTIVE dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
REMOTE
  fi
  exit 0
fi

case "$args" in
  *"cat /proc/version"*)
    if [ "${FAKE_SSH_BAD_BANNER:-}" = "1" ]; then
      echo "Linux version 4.9.0-wrong (fixture)"
    else
      echo "Linux version 4.9.308+ (fixture)"
    fi
    ;;
  *"cat /etc/8311_version"*)
    echo "test-v1"
    ;;
  *"cat /proc/mounts"*)
    echo "/dev/ubi0_2 /rom squashfs ro,relatime 0 0"
    ;;
  *"cat /proc/mtd"*)
    echo "mtd0: 00100000 00020000 \"u-boot\""
    ;;
  *"fw_printenv"*)
    cat <<FWENV
8311_fix_vlans=1
8311_console_en=1
8311_persist_root=0
8311_mib_file=/etc/mibs/prx300_1V.ini
FWENV
    ;;
  *)
    echo "unexpected fake ssh invocation: $*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$FAKE_SSH_DIR/ssh"

DEVICE_MANIFEST="$TMP/device-manifest.json"
cat > "$DEVICE_MANIFEST" <<'JSON'
{
  "schema_version": 1,
  "kind": "8311-was-110-firmware-build-manifest",
  "kernel": {"banner": "Linux version 4.9.308+ (fixture)"},
  "artifacts": {
    "kernel.bin": {
      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "size_bytes": 10
    },
    "bootcore.bin": {
      "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      "size_bytes": 11
    },
    "rootfs.img": {
      "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "size_bytes": 12
    }
  }
}
JSON

PATH="$FAKE_SSH_DIR:$PATH" "$BASE_DIR/audit/verify-device.sh" \
  --fwenv-profile "$BASE_DIR/audit/fwenv-profile.example.json" \
  fixture-host root "$DEVICE_MANIFEST" > "$TMP/verify-device-good.txt"
grep -q 'kernel banner: MATCH' "$TMP/verify-device-good.txt"
grep -q 'kernelA    MATCH' "$TMP/verify-device-good.txt"
grep -q 'DIFF-INACTIVE' "$TMP/verify-device-good.txt"

if FAKE_SSH_ACTIVE_DIFF=1 PATH="$FAKE_SSH_DIR:$PATH" "$BASE_DIR/audit/verify-device.sh" \
  fixture-host root "$DEVICE_MANIFEST" >/dev/null 2>&1; then
  echo "verify-device active volume mismatch unexpectedly passed" >&2
  exit 1
fi

if FAKE_SSH_BAD_BANNER=1 PATH="$FAKE_SSH_DIR:$PATH" "$BASE_DIR/audit/verify-device.sh" \
  fixture-host root "$DEVICE_MANIFEST" >/dev/null 2>&1; then
  echo "verify-device banner mismatch unexpectedly passed" >&2
  exit 1
fi

RUNNING_BUNDLE="$TMP/running-bundle"
mkdir -p \
  "$RUNNING_BUNDLE/metadata" \
  "$RUNNING_BUNDLE/observed-kernel-bundle" \
  "$RUNNING_BUNDLE/sensitive" \
  "$RUNNING_BUNDLE/mtd" \
  "$RUNNING_BUNDLE/trees" \
  "$RUNNING_BUNDLE/volumes"
printf 'Linux version 4.9.308+ (fixture)\n' > "$RUNNING_BUNDLE/metadata/proc-version"
printf 'fixture 4.9.308+\n' > "$RUNNING_BUNDLE/metadata/uname"
printf 'rootfsname=rootfsA\n' > "$RUNNING_BUNDLE/metadata/cmdline"
printf 'mtd0: 00100000 00020000 "u-boot"\n' > "$RUNNING_BUNDLE/metadata/proc-mtd"
printf 'Volume ID: 0\n' > "$RUNNING_BUNDLE/metadata/ubinfo"
printf '8311_fix_vlans=1\n' > "$RUNNING_BUNDLE/metadata/fwenv-filtered"
printf 'active kernel\n' > "$RUNNING_BUNDLE/volumes/kernelA.bin"
printf 'active bootcore\n' > "$RUNNING_BUNDLE/volumes/bootcoreA.bin"
printf 'active rootfs\n' > "$RUNNING_BUNDLE/volumes/rootfsA.bin"
cp "$RUNNING_BUNDLE/volumes/kernelA.bin" "$RUNNING_BUNDLE/observed-kernel-bundle/kernel.bin"
mkdir -p "$TMP/empty-tree" "$TMP/modules-tree"
tar -czf "$RUNNING_BUNDLE/trees/proc-device-tree.tar.gz" -C "$TMP/empty-tree" .
tar -czf "$RUNNING_BUNDLE/trees/modules-4.9.308+.tar.gz" -C "$TMP/modules-tree" .
cat > "$RUNNING_BUNDLE/manifest.json" <<'JSON'
{
  "schema_version": 1,
  "kind": "8311-was-110-running-device-bundle",
  "collected_at": "20260501T000000Z",
  "target": {"host": "fixture-host", "user": "root"},
  "active_bank": "A",
  "kernel_release": "4.9.308+",
  "expected_manifest": "",
  "options": {
    "include_inactive": false,
    "include_sensitive": false,
    "include_mtd": false,
    "volume_dump": true
  }
}
JSON
RUNNING_EXPECTED="$TMP/running-expected-manifest.json"
cat > "$RUNNING_EXPECTED" <<JSON
{
  "schema_version": 1,
  "kind": "8311-was-110-firmware-build-manifest",
  "kernel": {"banner": "Linux version 4.9.308+ (fixture)"},
  "artifacts": {
    "kernel.bin": {
      "sha256": "$(sha256 "$RUNNING_BUNDLE/volumes/kernelA.bin")",
      "size_bytes": $(sz "$RUNNING_BUNDLE/volumes/kernelA.bin")
    },
    "bootcore.bin": {
      "sha256": "$(sha256 "$RUNNING_BUNDLE/volumes/bootcoreA.bin")",
      "size_bytes": $(sz "$RUNNING_BUNDLE/volumes/bootcoreA.bin")
    },
    "rootfs.img": {
      "sha256": "$(sha256 "$RUNNING_BUNDLE/volumes/rootfsA.bin")",
      "size_bytes": $(sz "$RUNNING_BUNDLE/volumes/rootfsA.bin")
    }
  }
}
JSON
write_sums "$RUNNING_BUNDLE"
"$BASE_DIR/audit/verify-running-bundle.sh" \
  --strict \
  --reject-sensitive \
  --expected-manifest "$RUNNING_EXPECTED" \
  "$RUNNING_BUNDLE" >/dev/null
tar -czf "$TMP/running-bundle.tar.gz" -C "$TMP" running-bundle
"$BASE_DIR/audit/verify-running-bundle.sh" \
  --strict \
  --reject-sensitive \
  --expected-manifest "$RUNNING_EXPECTED" \
  "$TMP/running-bundle.tar.gz" >/dev/null

RUNNING_TAMPERED="$TMP/running-bundle-tampered"
cp -a "$RUNNING_BUNDLE" "$RUNNING_TAMPERED"
printf 'tamper\n' >> "$RUNNING_TAMPERED/metadata/proc-version"
if "$BASE_DIR/audit/verify-running-bundle.sh" "$RUNNING_TAMPERED" >/dev/null 2>&1; then
  echo "tampered running bundle unexpectedly passed" >&2
  exit 1
fi

RUNNING_UNKNOWN_BANK="$TMP/running-bundle-unknown-bank"
cp -a "$RUNNING_BUNDLE" "$RUNNING_UNKNOWN_BANK"
jq '.active_bank = ""' "$RUNNING_BUNDLE/manifest.json" > "$RUNNING_UNKNOWN_BANK/manifest.json"
write_sums "$RUNNING_UNKNOWN_BANK"
if "$BASE_DIR/audit/verify-running-bundle.sh" --strict "$RUNNING_UNKNOWN_BANK" >/dev/null 2>&1; then
  echo "running bundle with unknown active bank unexpectedly passed strict mode" >&2
  exit 1
fi

RUNNING_SENSITIVE="$TMP/running-bundle-sensitive"
cp -a "$RUNNING_BUNDLE" "$RUNNING_SENSITIVE"
printf 'secret-ish fixture\n' > "$RUNNING_SENSITIVE/sensitive/fwenv-full.txt"
write_sums "$RUNNING_SENSITIVE"
if "$BASE_DIR/audit/verify-running-bundle.sh" --reject-sensitive "$RUNNING_SENSITIVE" >/dev/null 2>&1; then
  echo "running bundle with sensitive files unexpectedly passed reject-sensitive mode" >&2
  exit 1
fi

BAD_BUNDLE="$TMP/bad-kernel-bundle"
mkdir -p "$BAD_BUNDLE/lib/modules/4.9.999"
printf 'not a uimage\n' > "$BAD_BUNDLE/kernel.bin"
printf 'module\n' > "$BAD_BUNDLE/lib/modules/4.9.999/test.ko"
if "$BASE_DIR/audit/verify-kernel-bundle.sh" "$BAD_BUNDLE" >/dev/null 2>&1; then
  echo "bad kernel bundle unexpectedly passed" >&2
  exit 1
fi

TAR_BIN="${TAR:-tar}"
if ! "$TAR_BIN" --version 2>/dev/null | grep -qi 'gnu tar' && command -v gtar >/dev/null; then
  TAR_BIN=gtar
fi

if command -v mkimage >/dev/null && "$TAR_BIN" --version 2>/dev/null | grep -qi 'gnu tar'; then
  GOOD_BUNDLE="$TMP/good-kernel-bundle"
  mkdir -p "$GOOD_BUNDLE/lib/modules/4.9.999" "$GOOD_BUNDLE/lib/firmware"
  printf 'Linux version 4.9.999 (fixture)\nkernel payload\n' > "$TMP/kernel-payload.bin"
  mkimage \
    -A mips \
    -O linux \
    -T kernel \
    -C none \
    -a 0x80000000 \
    -e 0x80000000 \
    -n test-was110-kernel \
    -d "$TMP/kernel-payload.bin" \
    "$GOOD_BUNDLE/kernel.bin" >/dev/null
  printf 'vermagic=4.9.999 SMP mod_unload\nmodule\n' > "$GOOD_BUNDLE/lib/modules/4.9.999/test.ko"
  printf 'firmware\n' > "$GOOD_BUNDLE/lib/firmware/test.bin"
  cat > "$GOOD_BUNDLE/kernel-build.json" <<'JSON'
{
  "schema_version": 1,
  "kind": "8311-was-110-kernel-build",
  "kernel": {
    "release": "4.9.999"
  },
  "outputs": {
    "kernel_bin_sha256": "TBD",
    "modules_tree_sha256": "TBD",
    "firmware_tree_sha256": "TBD"
  }
}
JSON
  "$BASE_DIR/audit/verify-kernel-bundle.sh" "$GOOD_BUNDLE" >/dev/null
  STALE_BUNDLE="$TMP/stale-kernel-bundle"
  cp -a "$GOOD_BUNDLE" "$STALE_BUNDLE"
  jq '.outputs.kernel_bin_sha256 = "0000000000000000000000000000000000000000000000000000000000000000"' \
    "$GOOD_BUNDLE/kernel-build.json" > "$STALE_BUNDLE/kernel-build.json"
  if "$BASE_DIR/audit/verify-kernel-bundle.sh" "$STALE_BUNDLE" >/dev/null 2>&1; then
    echo "stale kernel-build.json hash unexpectedly passed" >&2
    exit 1
  fi
  BAD_VERMAGIC_BUNDLE="$TMP/bad-vermagic-kernel-bundle"
  cp -a "$GOOD_BUNDLE" "$BAD_VERMAGIC_BUNDLE"
  printf 'vermagic=4.9.998 SMP mod_unload\nmodule\n' > "$BAD_VERMAGIC_BUNDLE/lib/modules/4.9.999/bad.ko"
  if "$BASE_DIR/audit/verify-kernel-bundle.sh" "$BAD_VERMAGIC_BUNDLE" >/dev/null 2>&1; then
    echo "mixed kernel module vermagic unexpectedly passed" >&2
    exit 1
  fi
  EXTRA_RELEASE_BUNDLE="$TMP/extra-release-kernel-bundle"
  cp -a "$GOOD_BUNDLE" "$EXTRA_RELEASE_BUNDLE"
  mkdir -p "$EXTRA_RELEASE_BUNDLE/lib/modules/4.9.998"
  printf 'vermagic=4.9.998 SMP mod_unload\nmodule\n' > "$EXTRA_RELEASE_BUNDLE/lib/modules/4.9.998/extra.ko"
  if "$BASE_DIR/audit/verify-kernel-bundle.sh" "$EXTRA_RELEASE_BUNDLE" >/dev/null 2>&1; then
    echo "extra kernel module release unexpectedly passed" >&2
    exit 1
  fi
  WRONG_RELEASE_BUNDLE="$TMP/wrong-release-kernel-bundle"
  cp -a "$GOOD_BUNDLE" "$WRONG_RELEASE_BUNDLE"
  jq '.kernel.release = "4.9.998"' \
    "$GOOD_BUNDLE/kernel-build.json" > "$WRONG_RELEASE_BUNDLE/kernel-build.json"
  if "$BASE_DIR/audit/verify-kernel-bundle.sh" "$WRONG_RELEASE_BUNDLE" >/dev/null 2>&1; then
    echo "wrong kernel-build.json release unexpectedly passed" >&2
    exit 1
  fi
  TAR="$TAR_BIN" "$BASE_DIR/audit/pack-kernel-bundle.sh" "$GOOD_BUNDLE" "$TMP/kernel-bundle.tar" >/dev/null
  test -s "$TMP/kernel-bundle.tar"
  first_bundle_sha=$(sha256 "$TMP/kernel-bundle.tar")
  TAR="$TAR_BIN" "$BASE_DIR/audit/pack-kernel-bundle.sh" "$GOOD_BUNDLE" "$TMP/kernel-bundle.tar" >/dev/null
  test "$first_bundle_sha" = "$(sha256 "$TMP/kernel-bundle.tar")"
  "$TAR_BIN" -tf "$TMP/kernel-bundle.tar" | grep -q './kernel.bin'
  KERNEL_VENDOR_REPO="$TMP/vendor-repo-kernel"
  "$BASE_DIR/pins/import-vendor-blobs.sh" \
    --pins "$PINS" \
    --kernel-bundle-tar "$TMP/kernel-bundle.tar" \
    "$BFW" \
    "$BASIC" \
    "$KERNEL_VENDOR_REPO" >/dev/null
  grep -q 'kernel_bundle_tar' "$KERNEL_VENDOR_REPO/BUILD.bazel"
  grep -q 'kernel-bundle.tar' "$KERNEL_VENDOR_REPO/SHA256SUMS"
else
  echo "skipping positive kernel bundle pack test (mkimage or GNU tar unavailable)"
fi

echo "audit tool tests passed"
