#!/usr/bin/env bash
set -euo pipefail

# Regenerate the package table in Registry/README.md between the
# PACKAGE_TABLE:START/END markers, leaving the rest of the file untouched.
# Includes both <distro>/<type>/<name>/<name>.toml entries and any deb/
# packages tracked under deb/packages/<name>/package.sh.
#
# Usage:
#   update_readme.sh --registry-root <Registry checkout>
#                     [--website-data-dir <WebSite-Kit checkout>/src/_data]
#                     [--pages-domain packages.pysio.online]

START="<!-- PACKAGE_TABLE:START -->"
END="<!-- PACKAGE_TABLE:END -->"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/../lib/toml.sh"

registry_root="" website_data_dir="" pages_domain=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --registry-root) registry_root="$2"; shift 2 ;;
    --website-data-dir) website_data_dir="$2"; shift 2 ;;
    --pages-domain) pages_domain="$2"; shift 2 ;;
    *) echo "update_readme.sh: unrecognized argument: $1" >&2; exit 2 ;;
  esac
done
: "${registry_root:?--registry-root required}"

readme_path="$registry_root/README.md"
if [[ ! -f "$readme_path" ]] || ! grep -qF "$START" "$readme_path" || ! grep -qF "$END" "$readme_path"; then
  echo "::error::README.md must already contain a $START / $END marker pair before this script can run; add them once by hand first." >&2
  exit 1
fi

rows_file="$(mktemp)"
trap 'rm -f "$rows_file"' EXIT

lookup_last_updated() {
  local distro="$1" name="$2"
  local lu=""
  if [[ -n "$website_data_dir" ]]; then
    local p="$website_data_dir/packageDetails/$distro/$name.json"
    [[ -f "$p" ]] || p="$website_data_dir/packageDetails/$name.json"
    if [[ -f "$p" ]]; then
      lu="$(jq -r '.last_updated // empty' "$p" 2>/dev/null || true)"
    fi
  fi
  if [[ -n "$lu" ]]; then
    echo "${lu:0:10}"
  else
    echo "-"
  fi
}

toml_paths=()
shopt -s nullglob
for f in "$registry_root"/*/*/*/*.toml; do toml_paths+=("$f"); done
shopt -u nullglob
mapfile -t toml_paths < <(printf '%s\n' "${toml_paths[@]:-}" | tr '/' '\001' | LC_ALL=C sort | tr '\001' '/')

row_count=0
for toml_path in "${toml_paths[@]:-}"; do
  [[ -z "$toml_path" ]] && continue
  rel="${toml_path#"$registry_root"/}"
  IFS='/' read -r distro source_type dirname filename <<<"$rel"
  [[ "$filename" == "${dirname}.toml" ]] || continue

  fields_json="$(toml_to_json "$toml_path")"
  name="$(jq -r '.name' <<<"$fields_json")"
  version="$(jq -r '.version' <<<"$fields_json")"
  autoupdate="no"
  [[ "$(jq -r '.autoupdate // false' <<<"$fields_json")" == "true" ]] && autoupdate="yes"

  last_updated="$(lookup_last_updated "$distro" "$name")"

  base=""
  [[ -n "$pages_domain" ]] && base="https://$pages_domain"
  link="${base}/packages/${distro}/${name}/"

  echo "| $name | $distro | $source_type | $version | $autoupdate | $last_updated | [details]($link) |" >> "$rows_file"
  row_count=$((row_count + 1))
done

# Include deb/packages/<name>/package.sh entries when present in Registry.
deb_pkg_scripts=()
shopt -s nullglob
for f in "$registry_root"/deb/packages/*/package.sh; do deb_pkg_scripts+=("$f"); done
shopt -u nullglob
if (( ${#deb_pkg_scripts[@]} > 0 )); then
  mapfile -t deb_pkg_scripts < <(printf '%s\n' "${deb_pkg_scripts[@]}" | tr '/' '\001' | LC_ALL=C sort | tr '\001' '/')
  deb_versions_file="$registry_root/deb/versions.json"
  for pkg_sh in "${deb_pkg_scripts[@]}"; do
    name="$(basename "$(dirname "$pkg_sh")")"
    [[ "$name" == _* ]] && continue
    version="-"
    if [[ -f "$deb_versions_file" ]]; then
      v="$(jq -r --arg p "$name" '.[$p][0] // empty' "$deb_versions_file" 2>/dev/null || true)"
      [[ -n "$v" ]] && version="$v"
    fi
    autoupdate="no"
    grep -qE '^[[:space:]]*UPSTREAM=[^[:space:]]+' "$pkg_sh" && autoupdate="yes"

    last_updated="$(lookup_last_updated "deb" "$name")"
    base=""
    [[ -n "$pages_domain" ]] && base="https://$pages_domain"
    link="${base}/packages/deb/${name}/"

    echo "| $name | deb | nfpm | $version | $autoupdate | $last_updated | [details]($link) |" >> "$rows_file"
    row_count=$((row_count + 1))
  done
fi

table_md="| Package | Distro | Source | Version | Autoupdate | Last Updated | Details |"$'\n'"|---|---|---|---|---|---|---|"
[[ -s "$rows_file" ]] && table_md+=$'\n'"$(cat "$rows_file")"

old_text="$(cat "$readme_path"; printf x)"
old_text="${old_text%x}"

before="${old_text%%"$START"*}"
rest="${old_text#*"$START"}"
after="${rest#*"$END"}"
new_text="${before}${START}"$'\n'"${table_md}"$'\n'"${END}${after}"

if [[ "$new_text" == "$old_text" ]]; then
  echo "README.md package table already up to date"
  exit 0
fi

printf '%s' "$new_text" > "$readme_path"
echo "updated README.md package table ($row_count packages)"
