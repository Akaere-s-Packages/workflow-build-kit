#!/usr/bin/env bash
# Usage: check.sh [NAME[@VERSION]...]
# Prints a JSON array of {package, version, arch} entries that need building.

source "$(dirname "$0")/lib.sh"

names=("$@")
[[ ${#names[@]} -gt 0 ]] || mapfile -t names < <(list_packages)

for arg in "${names[@]}"; do
  name=${arg%@*}
  load_package "$name"
  todo=()
  if [[ $arg == *@* ]]; then
    todo=("${arg#*@}")
  else
    mapfile -t upstream < <(versions | sort -rV)
    [[ ${#upstream[@]} -gt 0 ]] || { warn "$name: no upstream versions found, skipped"; continue; }
    mapfile -t published < <(published_versions "$name")
    branch_of "${upstream[0]}" >/dev/null ||
      warn "$name ${upstream[0]} is newer than BRANCHES (${BRANCHES[*]}); update deb/packages/$name/package.sh"
    for branch in "${BRANCHES[@]}"; do
      latest=
      for v in "${upstream[@]}"; do
        [[ $(branch_of "$v" || true) == "$branch" ]] && { latest=$v; break; }
      done
      if [[ -z $latest ]]; then
        warn "$name: no upstream release in branch $branch"
      elif [[ " ${published[*]} " != *" $latest-$RELEASE "* ]]; then
        todo+=("$latest")
      fi
    done
  fi

  for v in "${todo[@]}"; do
    for a in "${ARCHS[@]}"; do
      jq -nc --arg p "$name" --arg v "$v" --arg a "$a" '{package: $p, version: $v, arch: $a}'
    done
  done
done | jq -sc .
