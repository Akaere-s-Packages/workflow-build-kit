# shellcheck shell=bash
# Sourced, not run standalone: shared helpers for backends/deb/*.sh and
# Registry's deb/packages/*/package.sh recipes.

set -euo pipefail

DEB_KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEB_ROOT="${DEB_ROOT:-$PWD/deb}"
if [[ -d "$DEB_ROOT" ]]; then
  DEB_ROOT="$(cd "$DEB_ROOT" && pwd)"
fi
REPO_ROOT="$(cd "$(dirname "$DEB_ROOT")" && pwd)"
DIST="${DIST:-$DEB_ROOT/dist}"
WORK="${WORK:-$DEB_ROOT/work}"
VERSIONS_FILE="${VERSIONS_FILE:-$DEB_ROOT/versions.json}"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
warn() {
  if [[ -n ${GITHUB_ACTIONS:-} ]]; then
    printf '::warning::%s\n' "$*" >&2
  else
    printf 'warning: %s\n' "$*" >&2
  fi
}

gnu_arch() {
  case $1 in
    amd64) echo x86_64 ;;
    arm64) echo aarch64 ;;
    *) die "unknown arch $1" ;;
  esac
}

host_deb_arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) echo "unknown" ;;
  esac
}

container_engine() {
  if [[ -n ${CONTAINER_ENGINE:-} ]]; then
    echo "$CONTAINER_ENGINE"
  elif command -v docker >/dev/null 2>&1; then
    echo docker
  elif command -v podman >/dev/null 2>&1; then
    echo podman
  else
    die "neither docker nor podman found"
  fi
}

container_net_args() {
  local p="${http_proxy:-}${HTTP_PROXY:-}${https_proxy:-}${HTTPS_PROXY:-}"
  if [[ $p == *localhost* || $p == *127.0.0.1* ]]; then
    echo "--network=host"
  fi
}

download() {
  local base
  base=$(basename "$2")
  if [[ -n ${CACHE_DIR:-} && -f $CACHE_DIR/$base ]]; then
    log "cached $base"
    cp "$CACHE_DIR/$base" "$2"
    return 0
  fi
  log "download $1"
  curl -fsSL --retry 3 --retry-delay 5 -o "$2" "$1"
  if [[ -n ${CACHE_DIR:-} && -d $CACHE_DIR ]]; then
    cp "$2" "$CACHE_DIR/$base" || true
  fi
}

verify_sha256() {
  echo "$2  $1" | sha256sum -c --quiet - || die "sha256 mismatch for $1"
}

verify_b2() {
  echo "$2  $1" | b2sum -c --quiet - || die "b2sum mismatch for $1"
}

verify_sums() {
  local name sum
  name=$(basename "$2")
  sum=$(awk -v f="$name" '$2 == f || $2 == "*" f || $2 == "./" f { print $1; exit }' "$1")
  [[ -n $sum ]] || die "no checksum for $name in $(basename "$1")"
  case ${#sum} in
    64) verify_sha256 "$2" "$sum" ;;
    128) echo "$sum  $2" | sha512sum -c --quiet - || die "sha512 mismatch for $2" ;;
    *) die "unrecognised checksum for $name in $(basename "$1")" ;;
  esac
}

MAX_GLIBC=2.35

check_glibc() {
  local f need
  for f in "$@"; do
    need=$({ objdump -T "$f" 2>/dev/null || true; } | { grep -o 'GLIBC_[0-9.]*' || true; } | cut -d_ -f2 | sort -uV | tail -n1)
    [[ -z $need ]] && continue
    [[ $(printf '%s\n%s\n' "$need" "$MAX_GLIBC" | sort -V | tail -n1) == "$MAX_GLIBC" ]] ||
      die "$(basename "$f") needs glibc $need, newer than allowed MAX_GLIBC=$MAX_GLIBC"
  done
}

gh_api() {
  local cache_key
  cache_key="gh_${1//[^A-Za-z0-9._-]/_}.json"
  if [[ -n ${CACHE_DIR:-} && -f $CACHE_DIR/$cache_key ]]; then
    cat "$CACHE_DIR/$cache_key"
    return 0
  fi
  local -a headers=(
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28"
  )
  if [[ -n ${GH_TOKEN:-} ]]; then
    headers+=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  local out
  out=$(curl -fsSL --retry 3 --retry-delay 5 "${headers[@]}" "https://api.github.com/$1")
  if [[ -n ${CACHE_DIR:-} && -d $CACHE_DIR ]]; then
    printf '%s\n' "$out" > "$CACHE_DIR/$cache_key" || true
  fi
  printf '%s\n' "$out"
}

gh_asset_sha256() {
  local sum
  sum=$(gh_api "repos/$1/releases/tags/$2" | jq -r --arg f "$3" '.assets[] | select(.name == $f) | .digest // empty')
  [[ $sum == sha256:* ]] || die "GitHub has no sha256 digest for $3 in $1 $2"
  echo "${sum#sha256:}"
}

gh_versions() {
  gh_api "repos/$1/releases?per_page=${2:-100}" |
    jq -r '.[] | select(.draft | not) | select(.prerelease | not) | .tag_name | sub("^v"; "")'
}

load_package() {
  local dir="$DEB_ROOT/packages/$1"
  [[ -f $dir/package.sh ]] || die "unknown deb package $1 (looked in $dir/package.sh)"
  PKG_NAME=$1
  PKG_DIR=$dir
  UPSTREAM=
  ARCHS=(amd64 arm64)
  RELEASE=1
  BRANCHES=()
  MAX_GLIBC=2.35
  PKG_DEB_IMAGES=
  TEST_CMD=
  TEST_DEPS=()
  SUMMARY=
  unset -f versions prepare
  versions() { gh_versions "$UPSTREAM"; }
  # shellcheck source=/dev/null
  source "$dir/package.sh"
  declare -F prepare >/dev/null || die "$1: package.sh must define prepare()"
  [[ ${#BRANCHES[@]} -gt 0 ]] || die "$1: package.sh must set BRANCHES"
}

branch_of() {
  local b
  for b in "${BRANCHES[@]}"; do
    if [[ $b == "*" || $1 == "$b" || $1 == "$b".* ]]; then
      echo "$b"
      return 0
    fi
  done
  return 1
}

deb_version_gt_awk() {
  awk -v a="$1" -v b="$2" '
    function ord_deb(c,    o) {
      if (c == "~") return -2
      if (c == "") return -1
      o = index("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", c)
      if (o > 0) return o
      return 100 + index(" !\"#$%&'\''()*+,-./:;<=>?@[\\]^_`{|}~", c)
    }
    function cmp_part(x, y,    ix, iy, lx, ly, cx, cy, nx, ny, ox, oy) {
      ix = 1; iy = 1; lx = length(x); ly = length(y)
      while (ix <= lx || iy <= ly) {
        while ((ix <= lx && substr(x, ix, 1) !~ /[0-9]/) || (iy <= ly && substr(y, iy, 1) !~ /[0-9]/)) {
          cx = (ix <= lx && substr(x, ix, 1) !~ /[0-9]/) ? substr(x, ix, 1) : ""
          cy = (iy <= ly && substr(y, iy, 1) !~ /[0-9]/) ? substr(y, iy, 1) : ""
          if (cx == "" && cy == "") break
          ox = ord_deb(cx); oy = ord_deb(cy)
          if (ox != oy) return (ox > oy) ? 1 : -1
          if (cx != "") ix++
          if (cy != "") iy++
        }
        nx = ""; ny = ""
        while (ix <= lx && substr(x, ix, 1) ~ /[0-9]/) { nx = nx substr(x, ix, 1); ix++ }
        while (iy <= ly && substr(y, iy, 1) ~ /[0-9]/) { ny = ny substr(y, iy, 1); iy++ }
        sub(/^0+/, "", nx); sub(/^0+/, "", ny)
        if (length(nx) != length(ny)) return (length(nx) > length(ny)) ? 1 : -1
        if (nx != ny) return (nx > ny) ? 1 : -1
      }
      return 0
    }
    function split_ver(v, out,    colon, dash, i) {
      colon = index(v, ":")
      if (colon > 0) { out["e"] = substr(v, 1, colon - 1) + 0; v = substr(v, colon + 1) }
      else { out["e"] = 0 }
      dash = 0
      for (i = length(v); i >= 1; i--) {
        if (substr(v, i, 1) == "-") { dash = i; break }
      }
      if (dash > 0) { out["u"] = substr(v, 1, dash - 1); out["r"] = substr(v, dash + 1) }
      else { out["u"] = v; out["r"] = "0" }
    }
    BEGIN {
      split_ver(a, va); split_ver(b, vb)
      if (va["e"] != vb["e"]) exit (va["e"] > vb["e"] ? 0 : 1)
      c = cmp_part(va["u"], vb["u"])
      if (c != 0) exit (c > 0 ? 0 : 1)
      c = cmp_part(va["r"], vb["r"])
      exit (c > 0 ? 0 : 1)
    }
  '
}

version_gt() {
  if command -v dpkg >/dev/null 2>&1; then
    dpkg --compare-versions "$1" gt "$2"
  else
    deb_version_gt_awk "$1" "$2"
  fi
}

stale() {
  local name version file upstream branch key
  local -A best=() best_file=() newest=()
  local -a entries=()
  while read -r name version file; do
    [[ -n ${name:-} && -n ${version:-} && -n ${file:-} ]] || continue
    entries+=("$name $version $file")
    [[ -f $DEB_ROOT/packages/$name/package.sh ]] || continue
    load_package "$name"
    upstream=${version#*:}
    upstream=${upstream%-*}
    branch=$(branch_of "$upstream") || continue
    key=$name@$branch
    if [[ -z ${best[$key]:-} ]] || version_gt "$version" "${best[$key]}"; then
      best[$key]=$version
      best_file[$key]=$file
    fi
  done
  local -A keep=()
  for key in "${!best_file[@]}"; do
    keep[${best_file[$key]}]=1
    name=${key%@*}
    if [[ -z ${newest[$name]:-} ]] || version_gt "${best[$key]}" "${newest[$name]}"; then
      newest[$name]=${best[$key]}
    fi
  done
  local entry
  for entry in "${entries[@]}"; do
    read -r name version file <<< "$entry"
    if [[ " ${RETIRED:-} " == *" $name "* ]]; then
      echo "$file"
    elif [[ -f $DEB_ROOT/packages/$name/package.sh && -z ${keep[$file]:-} ]]; then
      upstream=${version#*:}
      upstream=${upstream%-*}
      if (load_package "$name" && branch_of "$upstream" >/dev/null) ||
        { [[ -n ${newest[$name]:-} ]] && version_gt "${newest[$name]}" "$version"; }; then
        echo "$file"
      fi
    fi
  done
  return 0
}

list_packages() {
  local d
  shopt -s nullglob
  for d in "$DEB_ROOT"/packages/*/package.sh; do
    local n
    n=$(basename "$(dirname "$d")")
    [[ $n == _* ]] || echo "$n"
  done
  shopt -u nullglob
}

published_versions() {
  [[ -f $VERSIONS_FILE ]] || return 0
  jq -r --arg p "$1" '.[$p] // [] | .[]' "$VERSIONS_FILE"
}
