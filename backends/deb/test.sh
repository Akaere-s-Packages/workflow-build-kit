#!/usr/bin/env bash
# Usage: test.sh NAME VERSION ARCH
# Installs the built .deb in clean Debian/Ubuntu containers, runs TEST_CMD,
# and verifies clean removal via apt-get purge.

source "$(dirname "$0")/lib.sh"

[[ $# -eq 3 ]] || die "usage: $0 NAME VERSION ARCH"
name=$1
version=$2
arch=$3
load_package "$name"
[[ -n $TEST_CMD ]] || die "$name: TEST_CMD is empty"

images=${DEB_IMAGES:-${PKG_DEB_IMAGES:-"docker.io/library/debian:12 docker.io/library/debian:13 docker.io/library/ubuntu:22.04 docker.io/library/ubuntu:24.04"}}
engine=$(container_engine)

find_built_debs() (
  local dir=$1 pkg=$2 ver=$3 target_arch=$4
  load_package "$pkg"
  shopt -s nullglob
  local cand
  for cand in \
    "$dir/${pkg}_${ver}-${RELEASE}_${target_arch}.deb" \
    "$dir/${pkg}_"[0-9]*":${ver}-${RELEASE}_${target_arch}.deb"; do
    [[ -f $cand ]] && printf '%s\n' "$cand"
  done
  return 0
)

mapfile -t debs < <(find_built_debs "$DIST" "$name" "$version" "$arch")
[[ ${#debs[@]} -eq 1 ]] || die "expected one deb for $name $version-$RELEASE ($arch) in $DIST, found ${#debs[@]}"

host_arch=$(host_deb_arch)
if [[ $host_arch != "$arch" ]]; then
  qemu_name=$(gnu_arch "$arch")
  if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-$qemu_name && ! -e /proc/sys/fs/binfmt_misc/buildkit-qemu-$qemu_name ]]; then
    die "cannot execute $arch containers on $host_arch host without qemu-$qemu_name binfmt"
  fi
fi

deps_dir=$DIST/.deps
for dep_spec in "${TEST_DEPS[@]}"; do
  dep=${dep_spec%@*}
  if [[ $dep_spec == *@* ]]; then
    dep_ver=${dep_spec#*@}
  elif (load_package "$dep" && branch_of "$version" >/dev/null 2>&1); then
    dep_ver=$version
  else
    dep_ver=$(load_package "$dep" && versions | sort -rV | head -n1)
    [[ -n $dep_ver ]] || die "could not resolve version for dependency $dep"
  fi
  mapfile -t found < <(find_built_debs "$deps_dir" "$dep" "$dep_ver" "$arch")
  if [[ ${#found[@]} -ne 1 ]]; then
    DIST=$deps_dir "$DEB_KIT_DIR/build.sh" "$dep" "$dep_ver" "$arch"
    mapfile -t found < <(find_built_debs "$deps_dir" "$dep" "$dep_ver" "$arch")
  fi
  [[ ${#found[@]} -eq 1 ]] || die "could not build dependency $dep $dep_ver ($arch)"
  debs+=("${found[0]}")
done

container_pkgs() {
  local f out=()
  for f in "$@"; do
    out+=("/pkg/${f#"$DIST"/}")
  done
  echo "${out[*]}"
}

pkg_args=$(container_pkgs "${debs[@]}")
net_args=()
[[ -z $(container_net_args) ]] || net_args+=("$(container_net_args)")

for image in $images; do
  log "test ${pkg_args//\/pkg\//} on $image ($arch)"
  "$engine" run --rm --platform "linux/$arch" "${net_args[@]}" \
    -v "$DIST:/pkg:ro" \
    -e PKG="$pkg_args" \
    -e NAME="$name" \
    -e TEST_CMD="$TEST_CMD" \
    "$image" bash -euxc '
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      # shellcheck disable=SC2086
      apt-get install -y -qq $PKG
      bash -euxc "$TEST_CMD"
      apt-get purge -y -qq "$NAME"
    '
done
