#!/usr/bin/env bash
# Usage: ci-matrix.sh [BASE_COMMIT]
# Computes which deb packages in Registry/deb/ need building for changes since BASE_COMMIT.

source "$(dirname "$0")/lib.sh"

base=${1:-}
all=true
repo=true
names=()

if [[ -n $base && $base != "0000000000000000000000000000000000000000" ]] &&
  changed=$(git -C "$REPO_ROOT" diff --name-only "$base" HEAD -- deb/ .github/workflows/deb-repo.yml 2>/dev/null); then
  all=false
  repo=false
  while read -r f; do
    [[ -n $f ]] || continue
    case $f in
      deb/*.md | deb/site/* | deb/versions.json) ;;
      deb/packages/_shared/*)
        shared=${f#deb/packages/_shared/}
        shared=${shared%%/*}
        while read -r link; do
          names+=("$(basename "$(dirname "$link")")")
        done < <(
          find "$DEB_ROOT/packages" -mindepth 2 -maxdepth 2 -type l -lname "../_shared/$shared/*" 2>/dev/null || true
          grep -l "_shared/$shared/" "$DEB_ROOT"/packages/*/package.sh 2>/dev/null || true
        )
        ;;
      deb/packages/*/*)
        names+=("$(cut -d/ -f3 <<< "$f")")
        ;;
      *)
        all=true
        repo=true
        ;;
    esac
  done <<< "$changed"
fi

if $all; then
  matrix=$(VERSIONS_FILE=/dev/null "$DEB_KIT_DIR/check.sh")
else
  mapfile -t names < <(
    for n in "${names[@]}"; do
      [[ -f $DEB_ROOT/packages/$n/package.sh ]] && echo "$n"
    done | sort -u
  )
  if [[ ${#names[@]} -gt 0 ]]; then
    matrix=$(VERSIONS_FILE=/dev/null "$DEB_KIT_DIR/check.sh" "${names[@]}")
  else
    matrix='[]'
  fi
fi

echo "all=$all"
echo "repo=$repo"
echo "matrix=$matrix"
