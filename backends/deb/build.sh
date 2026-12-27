#!/usr/bin/env bash
# Usage: build.sh NAME VERSION [ARCH...]
# Downloads upstream binaries for NAME at VERSION, verifies checksums, and wraps
# them into .deb artifacts under $DIST using nfpm.

source "$(dirname "$0")/lib.sh"

[[ $# -ge 2 ]] || die "usage: $0 NAME VERSION [ARCH...]"
name=$1
version=$2
shift 2
load_package "$name"
archs=("$@")
[[ ${#archs[@]} -gt 0 ]] || archs=("${ARCHS[@]}")

command -v nfpm >/dev/null 2>&1 || die "nfpm not found in PATH"
mkdir -p "$DIST"

for arch in "${archs[@]}"; do
  [[ " ${ARCHS[*]} " == *" $arch "* ]] || die "$name has no $arch build (supported: ${ARCHS[*]})"

  stage=$WORK/$name-$version-$arch
  rm -rf "$stage"
  mkdir -p "$stage/dl"
  cp -RL "$PKG_DIR/." "$stage/"
  rm -f "$stage/README.md"

  log "prepare $name $version ($arch)"
  (cd "$stage" && prepare "$version" "$arch")

  log "package $name $version-$RELEASE ($arch)"
  (
    cd "$stage" || exit 1
    export VERSION=$version ARCH=$arch RELEASE=$RELEASE
    nfpm package --config nfpm.yaml --packager deb --target "$DIST/"
  )

  mkdir -p "$DIST/manifest"
  touch "$DIST/manifest/$name@$version@$arch"
done
