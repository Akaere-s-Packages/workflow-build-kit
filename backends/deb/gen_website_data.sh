#!/usr/bin/env bash
set -euo pipefail

# Generate WebSite-Kit's deb repository data shards:
#   src/_data/repos/deb.json
#   src/_data/packageDetails/deb/<name>.json
# from Registry's deb/packages/* + deb/versions.json + newly built .deb files.
#
# Usage:
#   gen_website_data.sh --registry-root <Registry checkout>
#                       --website-data-dir <WebSite-Kit checkout>/src/_data
#                       [--dist-dir <deb/dist directory>]
#                       [--run-url <GitHub Actions run URL>]

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

registry_root="" website_data_dir="" dist_dir="" run_url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --registry-root) registry_root="$2"; shift 2 ;;
    --website-data-dir) website_data_dir="$2"; shift 2 ;;
    --dist-dir) dist_dir="$2"; shift 2 ;;
    --run-url) run_url="$2"; shift 2 ;;
    *) echo "gen_website_data.sh: unrecognized argument: $1" >&2; exit 2 ;;
  esac
done
: "${registry_root:?--registry-root required}"
: "${website_data_dir:?--website-data-dir required}"

registry_root="$(cd "$registry_root" && pwd)"
export DEB_ROOT="$registry_root/deb"
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

details_dir="$website_data_dir/packageDetails/deb"
repos_dir="$website_data_dir/repos"
mkdir -p "$details_dir" "$repos_dir"

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

first_added_date() {
  local rel_path="$1" earliest
  earliest="$(git -C "$registry_root" log --follow --diff-filter=A --format=%aI -- "$rel_path" 2>/dev/null | tail -1 || true)"
  [[ -z "$earliest" ]] && return
  date -u -d "$earliest" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true
}

# Extract [{"path": "/...", "size_bytes": N}, ...] from a .deb archive using bsdtar.
# Uses paired `LC_ALL=C bsdtar -tvf` (type + size) and `LC_ALL=C bsdtar -tf`
# (raw member path) so non-English locale date tokens never drop columns and
# symlink/hardlink suffixes (` -> target` / ` link to target`) never pollute paths.
extract_deb_files() {
  local deb_file="$1"
  local tmp_extract
  tmp_extract="$(mktemp -d)"
  bsdtar -xf "$deb_file" -C "$tmp_extract" 'data.tar*'
  local data_tar
  data_tar="$(find "$tmp_extract" -maxdepth 1 -name 'data.tar*' | head -n1)"
  if [[ -z "$data_tar" ]]; then
    rm -rf "$tmp_extract"
    echo '[]'
    return 0
  fi
  LC_ALL=C bsdtar -tvf "$data_tar" | awk '{ print substr($1, 1, 1) "\t" $5 }' > "$tmp_extract/meta.tsv"
  LC_ALL=C bsdtar -tf "$data_tar" > "$tmp_extract/paths.txt"
  paste "$tmp_extract/meta.tsv" "$tmp_extract/paths.txt" | awk -F'\t' '
    {
      kind = $1
      size = $2
      path = $3
      for (i = 4; i <= NF; i++) path = path "\t" $i
      if (kind == "d") next
      sub(/^\.\//, "", path)
      sub(/^\//, "", path)
      if (path == "" || path == ".") next
      print size "\t" path
    }
  ' | jq -R -s '
    split("\n") | map(select(length > 0)) | map(split("\t"))
    | map({path: ("/" + (.[1:] | join("\t"))), size_bytes: (.[0] | tonumber)})
  '
  rm -rf "$tmp_extract"
}

# Parse simple top-level scalar and list fields from nfpm.yaml without requiring yq.
nfpm_scalar() {
  local file="$1" key="$2"
  sed -n "s/^${key}:[[:space:]]*//p" "$file" | head -n1 | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

nfpm_summary() {
  local file="$1"
  local inline
  inline="$(sed -n 's/^description:[[:space:]]*//p' "$file" | head -n1)"
  if [[ -n "$inline" && "$inline" != "|"* && "$inline" != ">"* ]]; then
    sed -e 's/^"//' -e 's/"$//' <<<"$inline"
  else
    sed -n '/^description:/{n;s/^[[:space:]]*//p;q;}' "$file"
  fi
}

nfpm_depends_json() {
  local file="$1"
  awk '
    /^depends:[[:space:]]*$/ { in_deps = 1; next }
    in_deps && /^[[:space:]]*-[[:space:]]*/ {
      line = $0
      sub(/^[[:space:]]*-[[:space:]]*/, "", line)
      gsub(/^["'\'']|["'\'']$/, "", line)
      print line
      next
    }
    in_deps && /^[^[:space:]]/ { in_deps = 0 }
  ' "$file" | while IFS= read -r spec; do
    [[ -n "$spec" ]] || continue
    dep_name="${spec%% *}"
    constraint=""
    [[ "$spec" == *" "* ]] && constraint="${spec#* }"
    jq -cn --arg name "$dep_name" --arg constraint "$constraint" '
      {name: $name, type: "depends"} + (if $constraint != "" then {constraint: $constraint} else {} end)
    '
  done | jq -sc .
}

summary_ndjson="$work_dir/deb_summary.ndjson"
: > "$summary_ndjson"

mapfile -t pkg_names < <(list_packages | LC_ALL=C sort)

for name in "${pkg_names[@]}"; do
  [[ -n "$name" ]] || continue
  load_package "$name"
  nfpm_file="$PKG_DIR/nfpm.yaml"

  published_ver=""
  if [[ -f "$VERSIONS_FILE" ]]; then
    published_ver="$(jq -r --arg p "$name" '.[$p][0] // empty' "$VERSIONS_FILE" 2>/dev/null || true)"
  fi

  existing_path="$details_dir/$name.json"
  if [[ -f "$existing_path" ]]; then
    cp "$existing_path" "$work_dir/existing.json"
  else
    echo '{}' > "$work_dir/existing.json"
  fi

  desc="${SUMMARY:-$(nfpm_summary "$nfpm_file")}"
  homepage="$(nfpm_scalar "$nfpm_file" homepage)"
  license_val="$(nfpm_scalar "$nfpm_file" license)"
  maint_full="$(nfpm_scalar "$nfpm_file" maintainer)"
  maint_short="${maint_full%% <*}"
  [[ -n "$maint_short" ]] || maint_short="Akaere Packages"

  archs_json="$(printf '%s\n' "${ARCHS[@]}" | jq -R . | jq -sc .)"
  deps_json="$(nfpm_depends_json "$nfpm_file")"

  if [[ -n "$UPSTREAM" ]]; then
    sources_json="$(jq -cn --arg u "https://github.com/$UPSTREAM/releases" --arg n "$UPSTREAM" '[{name: $n, url: $u}]')"
  else
    sources_json="$(jq -cn --arg u "$homepage" --arg n "$name" 'if $u != "" then [{name: $n, url: $u}] else [] end')"
  fi

  added="$(first_added_date "deb/packages/$name/package.sh")"

  # Check if --dist-dir holds freshly built .deb files for this package.
  built_debs=()
  if [[ -n "$dist_dir" && -d "$dist_dir" ]]; then
    shopt -s nullglob
    for arch in "${ARCHS[@]}"; do
      if [[ -n "$published_ver" ]]; then
        matches=(
          "$dist_dir/${name}_${published_ver}_${arch}.deb"
          "$dist_dir/${name}_"[0-9]*":${published_ver}_${arch}.deb"
        )
      else
        matches=("$dist_dir/${name}_"*"-${RELEASE}_${arch}.deb")
      fi
      for cand in "${matches[@]}"; do
        if [[ -f "$cand" ]]; then
          built_debs+=("${arch}:${cand}")
          break
        fi
      done
    done
    shopt -u nullglob
  fi

  if (( ${#built_debs[@]} > 0 )); then
    artifacts_ndjson="$work_dir/artifacts.ndjson"
    : > "$artifacts_ndjson"
    primary_deb=""
    for pair in "${built_debs[@]}"; do
      arch="${pair%%:*}"
      deb_path="${pair#*:}"
      [[ -z "$primary_deb" ]] && primary_deb="$deb_path"
      [[ "$arch" == "amd64" ]] && primary_deb="$deb_path"
      fsize="$(stat -c %s "$deb_path")"
      fsha="$(sha256sum "$deb_path" | awk '{print $1}')"
      jq -cn \
        --arg arch "$arch" \
        --arg filename "$(basename "$deb_path")" \
        --argjson size "$fsize" \
        --arg sha256 "$fsha" \
        '{arch: $arch, filename: $filename, package_size_bytes: $size, sha256: $sha256}' >> "$artifacts_ndjson"
    done
    jq -sc . "$artifacts_ndjson" > "$work_dir/artifacts.json"
    extract_deb_files "$primary_deb" > "$work_dir/files.json"

    if [[ -z "$published_ver" ]]; then
      bname="$(basename "$primary_deb" .deb)"
      ver_part="${bname#"${name}_"}"
      published_ver="${ver_part%_*}"
    fi

    primary_size="$(stat -c %s "$primary_deb")"
    primary_sha="$(sha256sum "$primary_deb" | awk '{print $1}')"
    primary_name="$(basename "$primary_deb")"

    jq -n \
      --slurpfile base "$work_dir/existing.json" \
      --slurpfile artifacts "$work_dir/artifacts.json" \
      --slurpfile files "$work_dir/files.json" \
      --arg name "$name" \
      --arg version "$published_ver" \
      --arg desc "$desc" \
      --arg url "$homepage" \
      --arg license "$license_val" \
      --arg maintainer "$maint_short" \
      --arg packager "$maint_full" \
      --arg now_iso "$now_iso" \
      --arg first_added "$added" \
      --arg run_url "$run_url" \
      --arg primary_name "$primary_name" \
      --arg primary_sha "$primary_sha" \
      --argjson primary_size "$primary_size" \
      --argjson archs "$archs_json" \
      --argjson deps "$deps_json" \
      --argjson sources "$sources_json" '
      ($base[0] // {})
      | .repo = "deb"
      | .distro = "deb"
      | .source_type = "nfpm"
      | .name = $name
      | .pkgbase = $name
      | .version = $version
      | .architectures = $archs
      | .description = (if $desc != "" then $desc else (.description // null) end)
      | .url = (if $url != "" then $url else (.url // null) end)
      | .licenses = (if $license != "" then [$license] else (.licenses // []) end)
      | .maintainer = $maintainer
      | .packager = (if $packager != "" then $packager else $maintainer end)
      | .first_added = (if $first_added != "" then $first_added else (.first_added // null) end)
      | .first_submitted = (.first_submitted // (if $first_added != "" then $first_added else null end))
      | .last_updated = $now_iso
      | .build_status = "published"
      | .build_run_url = (if $run_url != "" then $run_url else (.build_run_url // null) end)
      | .dependencies = $deps
      | .sources = $sources
      | .artifacts = $artifacts[0]
      | .files = $files[0]
      | .filename = $primary_name
      | .sha256 = $primary_sha
      | .package_size_bytes = $primary_size
    ' > "$existing_path"
  else
    jq -n \
      --slurpfile base "$work_dir/existing.json" \
      --arg name "$name" \
      --arg version "$published_ver" \
      --arg desc "$desc" \
      --arg url "$homepage" \
      --arg license "$license_val" \
      --arg maintainer "$maint_short" \
      --arg packager "$maint_full" \
      --arg first_added "$added" \
      --argjson archs "$archs_json" \
      --argjson deps "$deps_json" \
      --argjson sources "$sources_json" '
      ($base[0] // {})
      | .repo = "deb"
      | .distro = "deb"
      | .source_type = "nfpm"
      | .name = $name
      | .pkgbase = $name
      | .version = (if $version != "" then $version else (.version // "-") end)
      | .architectures = $archs
      | .description = (if $desc != "" then $desc else (.description // null) end)
      | .url = (if $url != "" then $url else (.url // null) end)
      | .licenses = (if $license != "" then [$license] else (.licenses // []) end)
      | .maintainer = $maintainer
      | .packager = (if $packager != "" then $packager else $maintainer end)
      | .first_added = (if $first_added != "" then $first_added else (.first_added // null) end)
      | .first_submitted = (.first_submitted // (if $first_added != "" then $first_added else null end))
      | .last_updated = (.last_updated // null)
      | .build_status = (.build_status // (if $version != "" then "published" else "unknown" end))
      | .build_run_url = (.build_run_url // null)
      | .dependencies = $deps
      | .sources = $sources
      | .artifacts = (.artifacts // [])
      | .files = (.files // [])
      | .filename = (.filename // null)
      | .sha256 = (.sha256 // null)
      | .package_size_bytes = (.package_size_bytes // null)
    ' > "$existing_path"
  fi

  jq -cn \
    --slurpfile d "$existing_path" '
    ($d[0]) as $d
    | {
        repo: "deb",
        distro: "deb",
        source_type: "nfpm",
        name: $d.name,
        pkgbase: $d.pkgbase,
        version: $d.version,
        architectures: $d.architectures,
        description: $d.description,
        maintainer: $d.maintainer,
        last_updated: $d.last_updated,
        first_added: $d.first_added,
        outdated: false,
        build_status: $d.build_status,
        detail_url: ("/packages/deb/" + $d.name + "/")
      }
  ' >> "$summary_ndjson"
done

if [[ -s "$summary_ndjson" ]]; then
  jq -cs 'sort_by(.name)' "$summary_ndjson" | jq '.' > "$repos_dir/deb.json"
else
  echo '[]' > "$repos_dir/deb.json"
fi

printf '%s\n' "${pkg_names[@]:-}" | sed '/^$/d' | LC_ALL=C sort -u > "$work_dir/tracked_deb.txt"
pruned=0
for detail_file in "$details_dir"/*.json; do
  [[ -e "$detail_file" ]] || break
  detail_name="$(basename "$detail_file" .json)"
  if ! grep -qxF "$detail_name" "$work_dir/tracked_deb.txt"; then
    echo "pruning stale packageDetails/deb/$detail_name.json (no longer in Registry)"
    rm -f "$detail_file"
    pruned=$((pruned + 1))
  fi
done
(( pruned == 0 )) || echo "::notice::pruned $pruned stale packageDetails/deb file(s)"

echo "wrote repos/deb.json (${#pkg_names[@]} packages) and packageDetails/deb/*.json"
