#!/usr/bin/env bash
set -euo pipefail

# Generate WebSite-Kit's per-repo data shards:
#   src/_data/repos/<distro>.json
#   src/_data/packageDetails/<distro>/<name>.json
# from the Registry + this run's build artifacts. Distro-agnostic:
# upstream metadata comes from each package's own
# backends/<distro>/fetch-info.sh / fetch-sources.sh, never AUR directly.
#
# Sharded by <distro> so independent pipelines (e.g. archlinux pacman vs deb
# APT) write and prune completely disjoint directories under src/_data/,
# eliminating cross-pipeline overwrites and git rebase conflicts. WebSite-Kit
# aggregates src/_data/repos/*.json into packages, stats, and updates at
# Eleventy build time.
#
# Usage:
#   gen_data.sh --registry-root <Registry checkout>
#               --website-data-dir <WebSite-Kit checkout>/src/_data
#               [--built <built_packages.json>]

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"

registry_root="" website_data_dir="" built_path=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --registry-root) registry_root="$2"; shift 2 ;;
    --website-data-dir) website_data_dir="$2"; shift 2 ;;
    --built) built_path="$2"; shift 2 ;;
    *) echo "gen_data.sh: unrecognized argument: $1" >&2; exit 2 ;;
  esac
done
: "${registry_root:?--registry-root required}"
: "${website_data_dir:?--website-data-dir required}"
registry_root="$(cd "$registry_root" && pwd)"

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

"$script_dir/../registry/load_registry.sh" --registry-root "$registry_root" > "$work_dir/entries.json"

if [[ -n "$built_path" && -f "$built_path" ]]; then
  cp "$built_path" "$work_dir/built_list.json"
else
  echo '[]' > "$work_dir/built_list.json"
fi

details_root="$website_data_dir/packageDetails"
repos_dir="$website_data_dir/repos"
mkdir -p "$details_root" "$repos_dir"

# --- fetch upstream info, grouped by distro ---
echo '{}' > "$work_dir/info.json"
distros="$(jq -r '[.[].distro] | unique | .[]' "$work_dir/entries.json")"
while IFS= read -r distro; do
  [[ -z "$distro" ]] && continue
  mkdir -p "$details_root/$distro"
  backend="$repo_root/backends/$distro/fetch-info.sh"
  if [[ -x "$backend" ]]; then
    jq -c --arg d "$distro" '[.[] | select(.distro == $d) | .name]' "$work_dir/entries.json" \
      | "$backend" > "$work_dir/distro_info.json"
    jq -cs --arg d "$distro" '.[0] + {($d): .[1]}' "$work_dir/info.json" "$work_dir/distro_info.json" > "$work_dir/info.json.new"
    mv "$work_dir/info.json.new" "$work_dir/info.json"
  else
    echo "::warning::no fetch-info.sh backend for distro '$distro', its packages get no upstream metadata refresh" >&2
  fi
done <<<"$distros"
rm -f "$work_dir/distro_info.json"

# --- fetch sources, once per (distro, pkgbase) pair ---
echo '{}' > "$work_dir/sources.json"
jq -r '[.[] | {pkgbase, distro}] | unique_by([.pkgbase, .distro]) | .[] | "\(.distro)\t\(.pkgbase)"' "$work_dir/entries.json" \
  | while IFS=$'\t' read -r distro pkgbase; do
      [[ -z "$pkgbase" ]] && continue
      backend="$repo_root/backends/$distro/fetch-sources.sh"
      [[ -x "$backend" ]] || continue
      if "$backend" "$pkgbase" > "$work_dir/one_source.json" 2>/dev/null; then
        jq -c --arg key "${distro}:${pkgbase}" --slurpfile s "$work_dir/one_source.json" '.[$key] = $s[0]' "$work_dir/sources.json" > "$work_dir/sources.json.new"
        mv "$work_dir/sources.json.new" "$work_dir/sources.json"
      fi
    done
rm -f "$work_dir/one_source.json"

now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

first_added_date() {
  local rel_path="$1" earliest
  earliest="$(git -C "$registry_root" log --follow --diff-filter=A --format=%aI -- "$rel_path" 2>/dev/null | tail -1)"
  [[ -z "$earliest" ]] && return
  date -u -d "$earliest" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true
}

build_detail() {
  jq -n \
    --slurpfile entry_arr <(printf '%s' "$1") \
    --slurpfile aur_arr <(printf '%s' "$2") \
    --slurpfile built_arr <(printf '%s' "$3") \
    --slurpfile existing_arr <(printf '%s' "$4") \
    --slurpfile sources_arr <(printf '%s' "$5") \
    --slurpfile build_meta_arr <(printf '%s' "$6") \
    --slurpfile file_list_arr <(printf '%s' "$7") \
    --arg now_iso "$now_iso" \
    --arg first_added "$8" '
    ($entry_arr[0]) as $entry | ($aur_arr[0]) as $aur | ($built_arr[0]) as $built
    | ($existing_arr[0] // {}) as $base | ($sources_arr[0]) as $sources
    | ($build_meta_arr[0] // {}) as $build_meta | ($file_list_arr[0] // {}) as $file_list
    | $base
    | .repo = $entry.distro
    | .distro = $entry.distro
    | .name = $entry.name
    | .pkgbase = $entry.pkgbase
    | .source_type = $entry.type
    | .maintainer = ($aur.maintainer // null)
    | .submitter = ($aur.submitter // null)
    | .votes = ($aur.votes // null)
    | .popularity = ($aur.popularity // null)
    | .first_submitted = (if $aur.first_submitted then $aur.first_submitted else (.first_submitted // null) end)
    | .first_added = (if $first_added != "" then $first_added else (.first_added // null) end)
    | .description = (if $build_meta.description then $build_meta.description
                       elif $aur.description then $aur.description
                       else (.description // null) end)
    | .url = (if $build_meta.url then $build_meta.url
              elif $aur.url then $aur.url
              else (.url // null) end)
    | .licenses = (if (($build_meta.licenses // []) | length) > 0 then $build_meta.licenses
                   elif (($aur.license // []) | length) > 0 then $aur.license
                   else (.licenses // []) end)
    | (if $sources != null then .sources = $sources else . end)
    | if $built == null then
        .version = (.version // $entry.version)
        | .build_status = (.build_status // "unknown")
        | .build_run_url = (.build_run_url // null)
        | .package_size_bytes = (.package_size_bytes // null)
        | .dependencies = (.dependencies // [])
        | .sources = (.sources // [])
        | .files = (.files // [])
        | .last_updated = (.last_updated // null)
        | .packager = (.packager // null)
        | .filename = (.filename // null)
        | .sha256 = (.sha256 // null)
      else
        .build_status = $built.build_status
        | .build_run_url = ($built.job_url // null)
        | if $built.build_status == "published" then
            .version = $entry.version
            | .last_updated = $now_iso
            | .packager = ($build_meta.packager // null)
            | .dependencies = ($build_meta.dependencies // [])
            | .package_size_bytes = ($file_list.package_size_bytes // null)
            | .files = ($file_list.files // [])
            | .filename = ($built.filename // null)
            | .sha256 = ($built.sha256 // null)
            | .sources = (.sources // [])
          else
            .version = (.version // $entry.version)
            | .last_updated = (.last_updated // null)
            | .packager = (.packager // null)
            | .dependencies = (.dependencies // [])
            | .sources = (.sources // [])
            | .files = (.files // [])
            | .package_size_bytes = (.package_size_bytes // null)
            | .filename = null
            | .sha256 = null
          end
      end
  '
}

mkdir -p "$work_dir/summaries"

entry_count="$(jq 'length' "$work_dir/entries.json")"
for (( i = 0; i < entry_count; i++ )); do
  entry_json="$(jq -c ".[$i]" "$work_dir/entries.json")"
  distro="$(jq -r '.distro' <<<"$entry_json")"
  name="$(jq -r '.name' <<<"$entry_json")"
  pkgbase="$(jq -r '.pkgbase' <<<"$entry_json")"
  toml_path="$(jq -r '.toml_path' <<<"$entry_json")"

  mkdir -p "$details_root/$distro"

  aur_json="$(jq -c --arg d "$distro" --arg n "$name" '.[$d][$n] // {}' "$work_dir/info.json")"
  built_json="$(jq -c --arg d "$distro" --arg n "$name" '[.[] | select((.distro // $d) == $d and .name == $n)][0] // null' "$work_dir/built_list.json")"

  existing_path="$details_root/$distro/$name.json"
  legacy_path="$details_root/$name.json"
  if [[ -f "$existing_path" ]]; then
    existing_json="$(cat "$existing_path")"
  elif [[ -f "$legacy_path" ]]; then
    existing_json="$(cat "$legacy_path")"
  else
    existing_json="null"
  fi

  sources_json="$(jq -c --arg key "${distro}:${pkgbase}" '.[$key] // null' "$work_dir/sources.json")"

  build_meta_json="{}"
  file_list_json="{}"
  if [[ "$(jq -r '.build_status // empty' <<<"$built_json")" == "published" ]]; then
    artifact_dir="$(jq -r '.artifact_dir' <<<"$built_json")"
    [[ -f "$artifact_dir/build_meta.json" ]] && build_meta_json="$(cat "$artifact_dir/build_meta.json")"
    [[ -f "$artifact_dir/file_list.json" ]] && file_list_json="$(cat "$artifact_dir/file_list.json")"
  fi

  rel_path="${toml_path#"$registry_root"/}"
  added="$(first_added_date "$rel_path")"

  detail_json="$(build_detail "$entry_json" "$aur_json" "$built_json" "$existing_json" "$sources_json" "$build_meta_json" "$file_list_json" "$added")"
  jq '.' <<<"$detail_json" > "$existing_path"
  cp "$existing_path" "$work_dir/current_detail.json"

  aur_version="$(jq -r '.version // empty' <<<"$aur_json")"
  detail_version="$(jq -r '.version // empty' <<<"$detail_json")"
  is_outdated=false
  if [[ -n "$aur_version" && "$aur_version" != "$detail_version" ]]; then
    is_outdated=true
  fi

  jq -cn \
    --arg repo "$distro" \
    --arg name "$name" \
    --arg pkgbase "$pkgbase" \
    --argjson outdated "$is_outdated" \
    --slurpfile d "$work_dir/current_detail.json" '
    ($d[0]) as $d
    | {
        repo: $repo,
        distro: $d.distro,
        source_type: $d.source_type,
        name: $name,
        pkgbase: $pkgbase,
        version: $d.version,
        description: $d.description,
        maintainer: $d.maintainer,
        last_updated: $d.last_updated,
        first_added: $d.first_added,
        outdated: $outdated,
        build_status: $d.build_status,
        detail_url: ("/packages/" + $repo + "/" + $name + "/")
      }
  ' >> "$work_dir/summaries/$distro.ndjson"
done

# Write per-distro summary shards and prune stale detail files ONLY within each
# processed distro subdirectory (never touching other repositories like deb/).
while IFS= read -r distro; do
  [[ -z "$distro" ]] && continue
  if [[ -f "$work_dir/summaries/$distro.ndjson" ]]; then
    jq -cs 'sort_by(.name)' "$work_dir/summaries/$distro.ndjson" | jq '.' > "$repos_dir/$distro.json"
  else
    echo '[]' > "$repos_dir/$distro.json"
  fi

  jq -r --arg d "$distro" '.[] | select(.distro == $d) | .name' "$work_dir/entries.json" | LC_ALL=C sort -u > "$work_dir/tracked_$distro.txt"
  pruned=0
  for detail_file in "$details_root/$distro"/*.json; do
    [[ -e "$detail_file" ]] || break
    detail_name="$(basename "$detail_file" .json)"
    if ! grep -qxF "$detail_name" "$work_dir/tracked_$distro.txt"; then
      echo "pruning stale packageDetails/$distro/$detail_name.json (no longer in Registry)"
      rm -f "$detail_file"
      pruned=$((pruned + 1))
    fi
  done
  (( pruned == 0 )) || echo "::notice::pruned $pruned stale packageDetails/$distro file(s)"
done <<<"$distros"

# Clean up pre-sharding legacy flat metadata files once per-distro shards are written,
# so WebSite-Kit transitions atomically without manual git edits under src/_data/.
rm -f \
  "$website_data_dir/packages.json" \
  "$website_data_dir/stats.json" \
  "$website_data_dir/updates.json"
for legacy_detail in "$details_root"/*.json; do
  [[ -f "$legacy_detail" ]] || break
  rm -f "$legacy_detail"
done

echo "wrote repos/*.json and $entry_count packageDetails/<distro>/*.json shard(s)"
