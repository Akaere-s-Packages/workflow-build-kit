#!/usr/bin/env bash
# Usage: seed_intra_deps.sh REPO_DEST [LIVE_REPO_URL]
# Seeds REPO_DEST/deb/{pool,dists} with already-published intra-repo Registry
# deb dependencies needed by newly built .deb packages in $DIST (for PR/branch
# repo-verify runs where unchanged intra-repo dependencies were not rebuilt).

source "$(dirname "$0")/lib.sh"

[[ $# -ge 1 && $# -le 2 ]] || die "usage: $0 REPO_DEST [LIVE_REPO_URL]"
repo_dest=$1
live_repo_url=${2:-https://repo.lilithya.su}
live_repo_url=${live_repo_url%/}

shopt -s nullglob
dist_debs=("$DIST"/*.deb)
shopt -u nullglob
(( ${#dist_debs[@]} > 0 )) || exit 0

declare -A built_pkgs=()
for f in "${dist_debs[@]}"; do
  p=$(dpkg-deb -f "$f" Package)
  [[ -n $p ]] && built_pkgs[$p]=1
done

extract_intra_deps() {
  local depends_raw=$1 clause alt dep
  while read -r clause; do
    clause=${clause#"${clause%%[![:space:]]*}"}
    clause=${clause%"${clause##*[![:space:]]}"}
    [[ -n $clause ]] || continue
    while read -r alt; do
      read -r dep _ <<< "${alt//[()]/ }"
      dep=${dep%%:*}
      [[ -n $dep ]] || continue
      if [[ -f $DEB_ROOT/packages/$dep/package.sh ]]; then
        echo "$dep"
      fi
    done < <(tr '|' '\n' <<< "$clause")
  done < <(tr ',' '\n' <<< "$depends_raw")
}

declare -A needed=()
for f in "${dist_debs[@]}"; do
  while read -r dep; do
    [[ -n $dep && -z ${built_pkgs[$dep]:-} ]] || continue
    needed[$dep]=1
  done < <(extract_intra_deps "$(dpkg-deb -f "$f" Depends)")
done

(( ${#needed[@]} > 0 )) || exit 0

tmp_seed=$(mktemp -d)
trap 'rm -rf "$tmp_seed"' EXIT

seeded_any=false
for arch in amd64 arm64; do
  pkg_idx="$tmp_seed/Packages-$arch"
  if ! curl -fsSL --retry 3 --retry-delay 2 "$live_repo_url/deb/dists/stable/main/binary-$arch/Packages" -o "$pkg_idx" 2>/dev/null; then
    if curl -fsSL --retry 3 --retry-delay 2 "$live_repo_url/deb/dists/stable/main/binary-$arch/Packages.gz" -o "$pkg_idx.gz" 2>/dev/null; then
      gzip -dc "$pkg_idx.gz" > "$pkg_idx"
    else
      warn "could not fetch live APT Packages index for $arch from $live_repo_url/deb; skipping live seed for $arch"
      continue
    fi
  fi

  declare -A arch_wanted=()
  for k in "${!needed[@]}"; do
    arch_wanted[$k]=1
  done

  # Transitively expand intra-repo dependencies from the live Packages index.
  while :; do
    added_more=false
    for dep in "${!arch_wanted[@]}"; do
      dep_line=$(awk -v RS= -v target="$dep" '{
        pkg = ""; deps = ""
        for (i = 1; i <= split($0, l, "\n"); i++) {
          if (l[i] ~ /^Package: /) pkg = substr(l[i], 10)
          else if (l[i] ~ /^Depends: /) deps = substr(l[i], 10)
        }
        if (pkg == target && deps != "") print deps
      }' "$pkg_idx")
      [[ -n $dep_line ]] || continue
      while read -r subdep; do
        if [[ -n $subdep && -z ${built_pkgs[$subdep]:-} && -z ${arch_wanted[$subdep]:-} ]]; then
          arch_wanted[$subdep]=1
          added_more=true
        fi
      done < <(extract_intra_deps "$dep_line")
    done
    $added_more || break
  done

  for dep in "${!arch_wanted[@]}"; do
    mapfile -t rel_files < <(awk -v RS= -v target="$dep" '{
      pkg = ""; fn = ""
      for (i = 1; i <= split($0, l, "\n"); i++) {
        if (l[i] ~ /^Package: /) pkg = substr(l[i], 10)
        else if (l[i] ~ /^Filename: /) fn = substr(l[i], 11)
      }
      if (pkg == target && fn != "") print fn
    }' "$pkg_idx")
    for rel in "${rel_files[@]}"; do
      [[ -n $rel ]] || continue
      dest_file="$repo_dest/deb/$rel"
      if [[ ! -f $dest_file ]]; then
        mkdir -p "$(dirname "$dest_file")"
        log "seed intra-repo dependency $dep ($arch) from $live_repo_url/deb/$rel"
        curl -fsSL --retry 3 --retry-delay 2 "$live_repo_url/deb/$rel" -o "$dest_file"
      fi
      seeded_any=true
    done
  done
  unset arch_wanted
done

if $seeded_any; then
  for arch in amd64 arm64; do
    mkdir -p "$repo_dest/deb/dists/stable/main/binary-$arch"
    (cd "$repo_dest/deb" && apt-ftparchive --arch "$arch" packages pool) \
      > "$repo_dest/deb/dists/stable/main/binary-$arch/Packages"
  done
fi
