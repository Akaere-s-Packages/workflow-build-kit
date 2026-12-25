#!/usr/bin/env bash
set -euo pipefail

# Unit test for backends/deb/gen_website_data.sh:
# - builds synthetic multi-arch (amd64 + arm64) .deb archives via tar + ar/bsdtar
# - verifies repos/deb.json and packageDetails/deb/<name>.json generation
# - verifies multi-arch `artifacts` list, `files` extraction (including spaces
#   and symlinks), `dependencies` constraint parsing, stale deb file pruning,
#   and complete isolation from archlinux shards.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/backends/deb/gen_website_data.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Create a minimal valid .deb (ar archive with debian-binary, control.tar.gz, data.tar.gz)
make_fake_deb() {
  local out_deb="$1" pkg="$2" ver="$3" arch="$4"
  local d="$tmp/mkdeb-$pkg-$arch"
  mkdir -p "$d/root/usr/bin" "$d/root/usr/share/demo" "$d/ctrl"
  printf '#!/bin/sh\necho hi\n' > "$d/root/usr/bin/$pkg"
  chmod 0755 "$d/root/usr/bin/$pkg"
  printf 'hello world\n' > "$d/root/usr/share/demo/File With Spaces.txt"
  ln -s "/usr/bin/$pkg" "$d/root/usr/bin/${pkg}-link"
  ln "$d/root/usr/bin/$pkg" "$d/root/usr/bin/${pkg}-hard"

  cat > "$d/ctrl/control" <<EOF
Package: $pkg
Version: $ver
Architecture: $arch
Maintainer: Akaere Packages <packages@pysio.online>
Description: Demo package
EOF
  printf '2.0\n' > "$d/debian-binary"
  (cd "$d/ctrl" && bsdtar --format=gnutar -czf "$d/control.tar.gz" ./control)
  (cd "$d/root" && bsdtar --format=gnutar -czf "$d/data.tar.gz" .)
  ar rcs "$out_deb" "$d/debian-binary" "$d/control.tar.gz" "$d/data.tar.gz" >/dev/null 2>&1
  rm -rf "$d"
}

reg="$tmp/registry"
mkdir -p "$reg/deb/packages/demo-multi" "$tmp/dist" "$tmp/wdata/packageDetails/archlinux" "$tmp/wdata/packageDetails/deb" "$tmp/wdata/repos"

cat > "$reg/deb/packages/demo-multi/package.sh" <<'EOF'
UPSTREAM=example/demo-multi
ARCHS=(amd64 arm64)
BRANCHES=(1)
RELEASE=1
prepare() { :; }
EOF

cat > "$reg/deb/packages/demo-multi/nfpm.yaml" <<'EOF'
name: demo-multi
arch: ${ARCH}
version: ${VERSION}
version_schema: none
release: ${RELEASE}
maintainer: Akaere Packages <packages@pysio.online>
homepage: https://example.com/demo-multi
license: MIT
description: |-
  Multi-arch demo package for testing
  Extended description line.
depends:
  - libc6 (>= 2.38)
  - libnuma1
EOF

jq -n '{"demo-multi": ["1.2.3-1"]}' > "$reg/deb/versions.json"
git -C "$reg" init -q -b main
git -C "$reg" config user.email test@example.com
git -C "$reg" config user.name test
git -C "$reg" add -A
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false git -C "$reg" commit -q -m init

# Seed archlinux shard & stale deb shard
jq -n '{repo:"archlinux", name:"demo-multi", version:"9.9-1"}' > "$tmp/wdata/packageDetails/archlinux/demo-multi.json"
jq -n '[{repo:"archlinux", name:"demo-multi", version:"9.9-1"}]' > "$tmp/wdata/repos/archlinux.json"
jq -n '{repo:"deb", name:"old-retired"}' > "$tmp/wdata/packageDetails/deb/old-retired.json"

make_fake_deb "$tmp/dist/demo-multi_1.2.3-1_amd64.deb" "demo-multi" "1.2.3-1" "amd64"
make_fake_deb "$tmp/dist/demo-multi_1.2.3-1_arm64.deb" "demo-multi" "1.2.3-1" "arm64"

LC_ALL=zh_CN.UTF-8 "$script" \
  --registry-root "$reg" \
  --website-data-dir "$tmp/wdata" \
  --dist-dir "$tmp/dist" \
  --run-url "https://github.com/example/Registry/actions/runs/123" >/dev/null

detail="$tmp/wdata/packageDetails/deb/demo-multi.json"
[[ -f "$detail" ]] || fail "missing packageDetails/deb/demo-multi.json"
[[ "$(jq -r '.repo' "$detail")" == "deb" ]] || fail "expected repo=deb"
[[ "$(jq -r '.version' "$detail")" == "1.2.3-1" ]] || fail "expected version 1.2.3-1"
[[ "$(jq -r '.description' "$detail")" == "Multi-arch demo package for testing" ]] || fail "unexpected description: $(jq -r '.description' "$detail")"
[[ "$(jq -c '.architectures' "$detail")" == '["amd64","arm64"]' ]] || fail "unexpected architectures: $(jq -c '.architectures' "$detail")"
[[ "$(jq '.artifacts | length' "$detail")" == "2" ]] || fail "expected 2 artifacts (amd64 + arm64)"
[[ "$(jq -r '.dependencies[0].name + " " + .dependencies[0].constraint' "$detail")" == "libc6 (>= 2.38)" ]] \
  || fail "unexpected dependency parsing: $(jq -c '.dependencies' "$detail")"
grep -qx '/usr/share/demo/File With Spaces.txt' < <(jq -r '.files[].path' "$detail") \
  || fail "expected exact path with spaces in files list: $(jq -c '.files' "$detail")"
grep -qx '/usr/bin/demo-multi' < <(jq -r '.files[].path' "$detail") \
  || fail "expected regular binary path under non-C locale: $(jq -c '.files' "$detail")"
grep -qx '/usr/bin/demo-multi-link' < <(jq -r '.files[].path' "$detail") \
  || fail "expected clean symlink path without ' -> target': $(jq -c '.files' "$detail")"
grep -qx '/usr/bin/demo-multi-hard' < <(jq -r '.files[].path' "$detail") \
  || fail "expected clean hardlink path without ' link to target': $(jq -c '.files' "$detail")"
[[ ! -e "$tmp/wdata/packageDetails/deb/old-retired.json" ]] || fail "expected old-retired.json to be pruned"
[[ -f "$tmp/wdata/packageDetails/archlinux/demo-multi.json" && -f "$tmp/wdata/repos/archlinux.json" ]] \
  || fail "archlinux shards must stay completely untouched"
[[ "$(jq -r '.[0].detail_url' "$tmp/wdata/repos/deb.json")" == "/packages/deb/demo-multi/" ]] \
  || fail "expected /packages/deb/demo-multi/ in repos/deb.json"

echo "PASS: deb_website_data_test"
