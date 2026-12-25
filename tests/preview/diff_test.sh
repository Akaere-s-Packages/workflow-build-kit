#!/usr/bin/env bash
set -euo pipefail

# Regression test for a real production failure: visual-studio-code-bin's
# file list (~9000 files, nearly all resized by the version bump) produced
# a diff comment body over GitHub's hard 65536-character limit on an
# issue/PR comment, and `comment` job in pr-preview.yml failed outright
# with a 422 ("Body is too long") instead of posting anything at all.
# diff.sh now caps the file table to a fixed character budget
# (MAX_ROWS_CHARS) and notes how many rows got left out, rather than
# emitting an unbounded table.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A domain guaranteed to never resolve to a real published-data endpoint —
# forces fetch_published() to fail and treat everything as newly added,
# so this test never depends on (or is slowed by) a real network call.
bogus_base_url="http://invalid.invalid"

# --- large file list: must stay under GitHub's real 65536-char cap ---
jq -n '[range(3000)] | map({
    path: ("/usr/share/fake/locale-file-" + ((tostring | ("0000" + .))[-5:]) + ".pak"),
    size_bytes: (1000 + .)
  }) | {files: ., package_size_bytes: (map(.size_bytes) | add)}' > "$tmp/big_file_list.json"

body="$("$repo_root/scripts/preview/diff.sh" \
  --name visual-studio-code-bin --old-version 1.0-1 --new-version 1.1-1 \
  --build-status success --job-url https://example.com/job \
  --file-list "$tmp/big_file_list.json" \
  --published-base-url "$bogus_base_url" 2>/dev/null)"

body_len=${#body}
(( body_len < 65536 )) || {
  echo "FAIL: comment body is $body_len chars, still over GitHub's 65536 limit" >&2
  exit 1
}

grep -q '(truncated)' <<< "$body" || {
  echo "FAIL: expected a truncation notice in the comment body for a file list this large" >&2
  exit 1
}

# --- small file list: must NOT be truncated (no false positive) ---
jq -n '{files: [{path: "/usr/bin/foo", size_bytes: 100}], package_size_bytes: 100}' > "$tmp/small_file_list.json"

small_body="$("$repo_root/scripts/preview/diff.sh" \
  --name foo --new-version 1.0-1 --build-status success --job-url https://example.com/job \
  --file-list "$tmp/small_file_list.json" \
  --published-base-url "$bogus_base_url" 2>/dev/null)"

if grep -q '(truncated)' <<< "$small_body"; then
  echo "FAIL: a 1-file diff should never be truncated" >&2
  exit 1
fi
grep -q '/usr/bin/foo' <<< "$small_body" || {
  echo "FAIL: expected the single file's row in the untruncated output" >&2
  exit 1
}

# --- sharded /packageDetails/<distro>/<name>.json lookup ---
mkdir -p "$tmp/site/packageDetails/deb"
jq -n '{files: [{path: "/usr/bin/storcli", size_bytes: 100}], package_size_bytes: 100}' \
  > "$tmp/site/packageDetails/deb/storcli.json"
jq -n '{files: [{path: "/usr/bin/storcli", size_bytes: 150}, {path: "/usr/bin/storcli-legacy", size_bytes: 80}], package_size_bytes: 230}' \
  > "$tmp/new_storcli.json"

deb_body="$("$repo_root/scripts/preview/diff.sh" \
  --distro deb --name storcli --old-version 007.3811.0000-1 --new-version 007.3811.0000-2 \
  --build-status success --job-url https://example.com/job \
  --file-list "$tmp/new_storcli.json" \
  --published-base-url "file://$tmp/site" 2>/dev/null)"

grep -q '### 📦 deb/storcli build preview' <<< "$deb_body" || {
  echo "FAIL: expected deb/storcli heading in diff output: $deb_body" >&2
  exit 1
}
grep -q '| added | `/usr/bin/storcli-legacy` | +80 B |' <<< "$deb_body" || {
  echo "FAIL: expected added storcli-legacy row against sharded baseline: $deb_body" >&2
  exit 1
}
grep -q '| changed | `/usr/bin/storcli` | +50 B |' <<< "$deb_body" || {
  echo "FAIL: expected changed storcli row against sharded baseline: $deb_body" >&2
  exit 1
}

echo "PASS: diff.sh caps comment body under GitHub's 65536-char limit"
