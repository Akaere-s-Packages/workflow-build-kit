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

images=${DEB_IMAGES:-${PKG_DEB_IMAGES:-"docker.io/library/debian:13 docker.io/library/ubuntu:24.04"}}
engine=$(container_engine)

shopt -s nullglob
debs=("$DIST/${name}_"*"${version}-${RELEASE}_${arch}.deb")
shopt -u nullglob
[[ ${#debs[@]} -eq 1 ]] || die "expected one deb for $name $version-$RELEASE ($arch) in $DIST, found ${#debs[@]}"

host_arch=$(host_deb_arch)
if [[ $host_arch != "$arch" ]]; then
  qemu_name=$(gnu_arch "$arch")
  if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-$qemu_name && ! -e /proc/sys/fs/binfmt_misc/buildkit-qemu-$qemu_name ]]; then
    die "cannot execute $arch containers on $host_arch host without qemu-$qemu_name binfmt"
  fi
fi

deps_dir=$DIST/.deps
built_dep() (
  load_package "$1"
  shopt -s nullglob
  printf '%s\n' "$deps_dir/${1}_"*"${version}-${RELEASE}_${arch}.deb"
)
for dep in "${TEST_DEPS[@]}"; do
  [[ $(built_dep "$dep" | wc -l) -eq 1 ]] || DIST=$deps_dir "$DEB_KIT_DIR/build.sh" "$dep" "$version" "$arch"
  mapfile -t found < <(built_dep "$dep")
  [[ ${#found[@]} -eq 1 ]] || die "could not build dependency $dep $version $arch"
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
