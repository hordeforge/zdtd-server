#!/usr/bin/env bash
# Smoke-test the release artifact produced by `make release`.
# Verifies --version, --help, stripped binary, sha256 sidecar, and one-tick start.
# Invoked by CI after `make release`; runnable locally via `make smoke`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Must match the default in scripts/release-build.sh and Makefile, so an
# operator building for another arch is not failed by a stale x86_64 literal.
release_target="${RELEASE_TARGET:-x86_64-linux-gnu}"

bin=zig-out/bin/zdtd
test -f "$bin" || { echo "smoke-release: missing $bin (run make release first)" >&2; exit 1; }
test -x "$bin" || { echo "smoke-release: $bin is not executable" >&2; exit 1; }
command -v timeout >/dev/null 2>&1 || {
  echo "smoke-release: missing required tool: timeout" >&2
  exit 127
}

product=$(sed -n 's/^pub const product = "\([^"]*\)";/\1/p' src/version.zig | head -n1)
wire=$(sed -n 's/^pub const stock_wire = "\([^"]*\)";/\1/p' src/version.zig | head -n1)
if [[ -z "$product" || -z "$wire" ]]; then
  echo "smoke-release: could not read product/wire from src/version.zig" >&2
  exit 1
fi

# Must match src/main.zig --version format (product + stock wire).
ver_out="$("$bin" --version 2>&1)"
if [[ "$ver_out" != "zdtd $product (stock wire $wire)" ]]; then
  echo "smoke-release: --version mismatch:" >&2
  echo "  got:  $ver_out" >&2
  echo "  want: zdtd $product (stock wire $wire)" >&2
  exit 1
fi

# Help is the operator onboarding surface; empty or truncated is a ship-blocker.
help_out="$("$bin" --help 2>&1)"
if [[ -z "$help_out" ]]; then
  echo "smoke-release: --help produced no output" >&2
  exit 1
fi
if ! grep -q '^Usage: zdtd' <<< "$help_out"; then
  echo "smoke-release: --help missing 'Usage: zdtd' header" >&2
  exit 1
fi

# Operator artifact must be stripped (make release uses -Dstrip=true).
# Prefer `file`; fall back to absence of .debug_* sections via readelf.
if command -v file >/dev/null 2>&1; then
  # ", stripped" (never bare "stripped"): file reports unstripped binaries
  # as ", not stripped", which a bare 'stripped' grep would also match.
  file_out="$(file "$bin")"
  if ! grep -q ', stripped' <<< "$file_out"; then
    echo "smoke-release: $bin is not stripped" >&2
    exit 1
  fi
else
  command -v readelf >/dev/null 2>&1 || {
    echo "smoke-release: need file or readelf to verify stripped binary" >&2
    exit 127
  }
  sections="$(readelf -S "$bin")"
  if grep -q '[[:space:]]\.debug_' <<< "$sections"; then
    echo "smoke-release: $bin contains debug sections" >&2
    exit 1
  fi
fi

# Sidecar hash must match the binary we ship.
test -f "$bin.sha256"
(cd zig-out/bin && sha256sum -c zdtd.sha256)

# Provenance record must exist and name the same hash (make release writes both).
test -f zig-out/bin/buildinfo.txt
sidecar_hash="$(cut -d' ' -f1 zig-out/bin/zdtd.sha256)"
if ! grep -q "binary_sha256=$sidecar_hash" zig-out/bin/buildinfo.txt; then
  echo "smoke-release: buildinfo.txt does not record binary_sha256=$sidecar_hash" >&2
  exit 1
fi
if ! grep -qx "target=$release_target" zig-out/bin/buildinfo.txt; then
  echo "smoke-release: buildinfo.txt does not identify target=$release_target" >&2
  exit 1
fi

# Attribution: the binary statically links Apache-2.0 zwasm, so the shipped
# artifact must carry the license texts (make release copies them).
for lic in LICENSE THIRD_PARTY.md; do
  test -s "zig-out/bin/$lic" || {
    echo "smoke-release: missing zig-out/bin/$lic beside the binary" >&2
    exit 1
  }
done

# Operator files: preset packs resolve as presets/<name>.toml from the server's CWD,
# the example configs are the documented starting point, and the AssignIds dump
# must sit flat beside the binary (maxdamage.zig tryMergeBundledAssignIds) or a
# --game-dir run without .blocks.nim silently loses the block id map.
for operator_file in zdtd.toml.example serverconfig.example.xml assignids_v314.embed.txt presets/default.toml; do
  test -s "zig-out/bin/$operator_file" || {
    echo "smoke-release: missing zig-out/bin/$operator_file in the release artifact" >&2
    exit 1
  }
done

# Dependency bill of materials: buildinfo.txt must name every pinned dependency
# hash from build.zig.zon so the artifact traces to its sources.
dep_bom="$(bash scripts/dep-bom.sh)"
while IFS= read -r dep; do
  if ! grep -qx "$dep" zig-out/bin/buildinfo.txt; then
    echo "smoke-release: buildinfo.txt does not record $dep" >&2
    exit 1
  fi
done <<< "$dep_bom"

# Standard SBOM: scanners need a machine-readable inventory, not only the
# human-oriented buildinfo lines. Verify that it names the pinned runtime and
# its Zig content hash before publishing the artifact.
sbom=zig-out/bin/zdtd.cdx.json
test -s "$sbom" || {
  echo "smoke-release: missing $sbom" >&2
  exit 1
}
if ! grep -q '"bomFormat": "CycloneDX"' "$sbom"; then
  echo "smoke-release: $sbom is not a CycloneDX document" >&2
  exit 1
fi
if ! grep -q '"name": "zwasm"' "$sbom"; then
  echo "smoke-release: $sbom does not name the zwasm runtime dependency" >&2
  exit 1
fi
# Read the single dep_zwasm= line out of buildinfo.txt, not out of the dep-bom
# blob: a second dependency would make the blob multi-line and the whole blob
# would then be grepped for as one string.
zwasm_hash="$(sed -n 's/^dep_zwasm=//p' zig-out/bin/buildinfo.txt | head -n1)"
if [ -z "$zwasm_hash" ]; then
  echo "smoke-release: buildinfo.txt has no dep_zwasm line" >&2
  exit 1
fi
if ! grep -Fq "\"value\": \"$zwasm_hash\"" "$sbom"; then
  echo "smoke-release: $sbom does not record the zwasm hash $zwasm_hash from build.zig.zon" >&2
  exit 1
fi
# The webui pages are embedded in the binary, so the packages bundled into them
# belong in the inventory too (see THIRD_PARTY.md).
for webui_pkg in preact clsx tailwind-merge class-variance-authority tailwindcss '@tailwindcss/cli'; do
  if ! grep -Fq "\"name\": \"$webui_pkg\"" "$sbom"; then
    echo "smoke-release: $sbom does not name the embedded webui package $webui_pkg" >&2
    exit 1
  fi
done

# Startup smoke: bind sockets, run one tick, save, exit.
# Use zig-out (gitignored, disk-backed) rather than /tmp (tmpfs on some hosts).
smoke_world=zig-out/smoke-world
smoke_backups=zig-out/smoke-backups
smoke_restored=zig-out/smoke-restored-world
rm -rf "$smoke_world" "$smoke_backups" "$smoke_restored"
mkdir -p "$smoke_world"
trap 'rm -rf "$smoke_world" "$smoke_backups" "$smoke_restored"' EXIT
# High fixed port: avoids clashing with stock dedi 26902 and common local 27002.
smoke_port=27111
if ! timeout 15s "$bin" --port "$smoke_port" --world "$smoke_world" --once >"$smoke_world/once.log" 2>&1; then
  echo "smoke-release: --once failed; log:" >&2
  cat "$smoke_world/once.log" >&2 || true
  exit 1
fi
if ! grep -q 'zdtd --once complete' "$smoke_world/once.log"; then
  echo "smoke-release: --once did not print completion marker; log:" >&2
  cat "$smoke_world/once.log" >&2 || true
  exit 1
fi

# Disaster recovery smoke: verify backup creation, restore safeguards, and restored world execution.
# The scratch tree shares one filesystem, which backup-world.sh refuses by
# default: the opt-in keeps this smoke about the copy/restore path.
ZDTD_BACKUP_ALLOW_SAME_FS=1 bash scripts/backup-world.sh "$smoke_world" "$smoke_backups" 3 >/dev/null
backup_item=$(find "$smoke_backups" -mindepth 1 -maxdepth 1 -type d | head -n1)
if [[ -z "$backup_item" ]]; then
  echo "smoke-release: backup-world.sh produced no backup directory" >&2
  exit 1
fi

# Restore without --force to existing non-empty directory must fail closed.
if bash scripts/restore-world.sh "$backup_item" "$smoke_world" >/dev/null 2>&1; then
  echo "smoke-release: restore-world.sh without --force unexpectedly succeeded over non-empty target" >&2
  exit 1
fi

# Restore to fresh target directory must succeed.
bash scripts/restore-world.sh "$backup_item" "$smoke_restored" >/dev/null

# Restored world must load and execute cleanly with --once.
if ! timeout 15s "$bin" --port "$smoke_port" --world "$smoke_restored" --once >"$smoke_restored/once.log" 2>&1; then
  echo "smoke-release: restored world --once failed; log:" >&2
  cat "$smoke_restored/once.log" >&2 || true
  exit 1
fi
if ! grep -q 'zdtd --once complete' "$smoke_restored/once.log"; then
  echo "smoke-release: restored world --once did not print completion marker; log:" >&2
  cat "$smoke_restored/once.log" >&2 || true
  exit 1
fi

# Force restore over existing directory must preserve pre-restore state.
bash scripts/restore-world.sh "$backup_item" "$smoke_restored" --force >/dev/null

echo "smoke-release: ok $bin (product $product, stock wire $wire; backup+restore verified)"
