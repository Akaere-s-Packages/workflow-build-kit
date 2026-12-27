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

# Ubuntu 24.04 GitHub Actions runners ship ShellCheck 0.9.0, which does not
# support `--rcfile` (added in ShellCheck 0.10.0). Guard against reintroducing
# `--rcfile` in workflows or scripts.
self_rel="tests/lib/workflow_context_test.sh"
bad_rcfile="$(
  grep -rn -- '--rcfile' \
    "$repo_root/.github/workflows" \
    "$repo_root/backends" \
    "$repo_root/scripts" \
    "$repo_root/tests" 2>/dev/null |
    grep -vF "$repo_root/$self_rel:" || true
)"
if [[ -n "$bad_rcfile" ]]; then
  echo "FAIL: disallowed 'shellcheck --rcfile' flag (unsupported on Ubuntu 24.04 ShellCheck 0.9.0):" >&2
  echo "$bad_rcfile" >&2
  exit 1
fi

if command -v shellcheck >/dev/null 2>&1; then
  (cd "$repo_root/backends/deb" && shellcheck -x ./*.sh)
  tmp_sc="$(mktemp -d)"
  mkdir -p "$tmp_sc/deb/packages/demo"
  cp "$repo_root/backends/deb/.shellcheckrc" "$tmp_sc/deb/.shellcheckrc"
  cat > "$tmp_sc/deb/packages/demo/package.sh" <<'EOF'
# shellcheck shell=bash
ARCHS=(amd64 arm64)
BRANCHES=("*")
RELEASE=1
TEST_CMD='out=$(demo --version); echo "$out" | grep -q 1.0'
prepare() { :; }
EOF
  (cd "$tmp_sc/deb" && shellcheck -x packages/*/*.sh)
  rm -rf "$tmp_sc"
fi

echo "workflow context checks passed"
