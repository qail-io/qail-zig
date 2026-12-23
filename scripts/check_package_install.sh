#!/usr/bin/env bash
# Installs this checkout into an empty project with `zig fetch --save`, then builds the
# quick start from docs/ and README.md against it. `zig build` in this repo cannot catch a
# broken dependency: it never compiles the build.zig of packages in build.zig.zon.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

mkdir -p "${WORK_DIR}/install_check/src"
cd "${WORK_DIR}/install_check"
zig init --minimal >/dev/null 2>&1
zig fetch --save "${ROOT_DIR}"

cat > build.zig <<'EOF'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{
        .name = "install_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });
    const qail = b.dependency("qail_zig", .{});
    exe.root_module.addImport("qail", qail.module("qail"));
    b.installArtifact(exe);
}
EOF

for page in docs/src/getting-started/quickstart.md README.md; do
  # The first zig block of each page is its quick start.
  awk '/^```zig$/ { inside = 1; next } /^```$/ && inside { exit } inside' "${ROOT_DIR}/${page}" > src/main.zig
  if ! grep -q "pub fn main" src/main.zig; then
    echo "no quick start program found in ${page}" >&2
    exit 1
  fi
  zig build
  echo "ok: ${page} builds against the installed package"
done
