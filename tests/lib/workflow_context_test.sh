#!/usr/bin/env bash
set -euo pipefail

# GitHub Actions forbids the `secrets` context inside job-level and step-level
# `if:` expressions (resolve secret presence via step `env:` + `$GITHUB_OUTPUT`
# instead).

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

bad="$(awk '
  /^[[:space:]]*if:[[:space:]]*(>-|>|\|-|\|)?[[:space:]]*$/ {
    in_if = 1
    if_indent = match($0, /[^[:space:]]/) - 1
    next
  }
  in_if {
    cur_indent = match($0, /[^[:space:]]/) - 1
    if ($0 ~ /^[[:space:]]*$/ || cur_indent > if_indent) {
      if ($0 ~ /(^|[^A-Za-z0-9_-])secrets\./) {
        printf "%s:%d: %s\n", FILENAME, FNR, $0
      }
      next
    }
    in_if = 0
  }
  /^[[:space:]]*if:[[:space:]]/ {
    if ($0 ~ /(^|[^A-Za-z0-9_-])secrets\./) {
      printf "%s:%d: %s\n", FILENAME, FNR, $0
    }
  }
' "$repo_root"/.github/workflows/*.yml)"

if [[ -n "$bad" ]]; then
  echo "FAIL: disallowed 'secrets.' context in workflow 'if:' expression:" >&2
  echo "$bad" >&2
  exit 1
fi

echo "workflow context checks passed"
