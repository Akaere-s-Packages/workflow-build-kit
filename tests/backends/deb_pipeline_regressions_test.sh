#!/usr/bin/env bash
set -euo pipefail

# Regression tests for backends/deb/{publish,test,ci-matrix,seed_intra_deps}.sh:
# 1. publish.sh R2 transient failure & anti-wipe guard (never wipes pool/versions.json on dists sync failure)
# 2. publish.sh Debian policy version ordering (1.2.0-1 > 1.2.0~rc1-1, 1.2.0+dfsg-1 > 1.2.0-1) & retirement pruning
# 3. test.sh empty .deps TEST_DEPS under nullglob, 1.0 vs 11.0 disambiguation, and Debian stable default image
# 4. ci-matrix.sh GitHub PR merge commit when main advances past BASE_SHA
# 5. seed_intra_deps.sh seeding already-published intra-repo dependencies for PR repo-verify

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
deb_kit="$repo_root/backends/deb"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for tool in gpg jq xz gzip bsdtar ar; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "SKIP: $tool not installed"
    exit 0
  }
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/shimbin"
if ! command -v dpkg-deb >/dev/null 2>&1; then
  cat > "$tmp/shimbin/dpkg-deb" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "-f" ]] || { echo "shim dpkg-deb only supports -f" >&2; exit 2; }
deb="$2"
field="${3:-}"
ctrl="$(bsdtar -xOf "$deb" 'control.tar*' | bsdtar -xOf - ./control)"
if [[ -z "$field" ]]; then
  printf '%s\n' "$ctrl"
else
  awk -v k="$field" 'index($0, k ": ") == 1 { print substr($0, length(k) + 3); exit }' <<< "$ctrl"
fi
EOF
  chmod +x "$tmp/shimbin/dpkg-deb"
fi

if ! command -v dpkg >/dev/null 2>&1; then
  cat > "$tmp/shimbin/dpkg" <<EOF
#!/usr/bin/env bash
set -euo pipefail
[[ "\$1" == "--compare-versions" ]] || exit 2
# shellcheck source=/dev/null
source "$deb_kit/lib.sh"
v1="\$2"; op="\$3"; v2="\$4"
case "\$op" in
  gt|">>") deb_version_gt_awk "\$v1" "\$v2" ;;
  ge|">=") [[ "\$v1" == "\$v2" ]] || deb_version_gt_awk "\$v1" "\$v2" ;;
  eq|"=")  [[ "\$v1" == "\$v2" ]] ;;
  le|"<=") [[ "\$v1" == "\$v2" ]] || deb_version_gt_awk "\$v2" "\$v1" ;;
  lt|"<<") deb_version_gt_awk "\$v2" "\$v1" ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "$tmp/shimbin/dpkg"
fi

if ! command -v apt-ftparchive >/dev/null 2>&1; then
  cat > "$tmp/shimbin/apt-ftparchive" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
arch=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) arch="$2"; shift 2 ;;
    -o) shift 2 ;;
    packages)
      pool_dir="$2"
      while IFS= read -r -d '' deb; do
        deb_arch="$(dpkg-deb -f "$deb" Architecture)"
        [[ -z "$arch" || "$deb_arch" == "$arch" || "$deb_arch" == "all" ]] || continue
        dpkg-deb -f "$deb"
        printf 'Filename: %s\n' "${deb#./}"
        printf 'Size: %s\n' "$(stat -c %s "$deb")"
        printf 'SHA256: %s\n\n' "$(sha256sum "$deb" | awk '{print $1}')"
      done < <(find "$pool_dir" -type f -name '*.deb' -print0 | LC_ALL=C sort -z)
      exit 0
      ;;
    release)
      dists_dir="$2"
      echo "Origin: Akaere"
      echo "Suite: stable"
      echo "Codename: stable"
      echo "SHA256:"
      (
        cd "$dists_dir"
        for f in main/binary-*/Packages*; do
          [[ -f "$f" ]] || continue
          printf ' %s %s %s\n' "$(sha256sum "$f" | awk '{print $1}')" "$(stat -c %s "$f")" "$f"
        done
      )
      exit 0
      ;;
    *) shift ;;
  esac
done
EOF
  chmod +x "$tmp/shimbin/apt-ftparchive"
fi
export PATH="$tmp/shimbin:$PATH"

make_deb() {
  local out_deb="$1" pkg="$2" ver="$3" arch="$4" deps="${5:-}"
  local d="$tmp/mkdeb-$pkg-$ver-$arch"
  rm -rf "$d"
  mkdir -p "$d/root/usr/bin" "$d/ctrl"
  printf '#!/bin/sh\necho "%s %s"\n' "$pkg" "$ver" > "$d/root/usr/bin/$pkg"
  chmod 0755 "$d/root/usr/bin/$pkg"
  {
    echo "Package: $pkg"
    echo "Version: $ver"
    echo "Architecture: $arch"
    echo "Maintainer: Akaere <ci@packages.pysio.online>"
    [[ -z "$deps" ]] || echo "Depends: $deps"
    echo "Description: Test package $pkg"
  } > "$d/ctrl/control"
  printf '2.0\n' > "$d/debian-binary"
  (cd "$d/ctrl" && bsdtar --format=gnutar -czf "$d/control.tar.gz" ./control)
  (cd "$d/root" && bsdtar --format=gnutar -czf "$d/data.tar.gz" .)
  mkdir -p "$(dirname "$out_deb")"
  ar rcs "$out_deb" "$d/debian-binary" "$d/control.tar.gz" "$d/data.tar.gz" >/dev/null 2>&1
  rm -rf "$d"
}

export GNUPGHOME="$tmp/gnupg"
mkdir -m700 "$GNUPGHOME"
gpg --batch --passphrase "" --quick-gen-key "Akaere Test <test@packages.pysio.online>" ed25519 sign never >/dev/null 2>&1
export GPG_KEY_ID
GPG_KEY_ID="$(gpg --list-secret-keys --with-colons | awk -F: '/^fpr:/ { print $10; exit }')"

# ==============================================================================
# 1. publish.sh R2 error handling & anti-wipe invariant
# ==============================================================================
r2_reg="$tmp/r2_reg"
mkdir -p "$r2_reg/deb/packages/alpha" "$r2_reg/deb/dist/manifest" "$tmp/mockbin"
cat > "$r2_reg/deb/packages/alpha/package.sh" <<'EOF'
ARCHS=(amd64)
BRANCHES=("*")
RELEASE=1
prepare() { :; }
EOF
jq -n '{"existing-pkg": ["1.0.0-1"]}' > "$r2_reg/deb/versions.json"
make_deb "$r2_reg/deb/dist/alpha_2.0.0-1_amd64.deb" "alpha" "2.0.0-1" "amd64"
touch "$r2_reg/deb/dist/manifest/alpha@2.0.0@amd64"

# Mock aws CLI supporting 3 modes via MOCK_AWS_MODE:
#   dists_error: `aws s3 sync s3://.../deb/dists` fails with 503
#   empty_dists_with_pool: `sync` succeeds with 0 files, but `ls .../deb/pool/` returns existing-pkg
#   bootstrap_ok: empty bucket initial bootstrap
cat > "$tmp/mockbin/aws" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$MOCK_AWS_LOG"
# Strip `--endpoint-url <val>`
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --endpoint-url) shift 2 ;;
    s3) shift ;;
    --only-show-errors) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
sub="${args[0]}"
case "${MOCK_AWS_MODE}" in
  dists_error)
    if [[ "$sub" == "sync" ]]; then
      echo "An error occurred (SlowDown) when calling the ListObjectsV2 operation: 503" >&2
      exit 255
    fi
    ;;
  empty_dists_with_pool)
    if [[ "$sub" == "sync" ]]; then
      exit 0
    elif [[ "$sub" == "ls" && "${args[*]}" == *"deb/pool/"* ]]; then
      echo "2026-12-25 00:00:00 1234 deb/pool/main/e/existing-pkg/existing-pkg_1.0.0-1_amd64.deb"
      exit 0
    fi
    ;;
  bootstrap_ok)
    if [[ "$sub" == "sync" ]]; then
      exit 0
    elif [[ "$sub" == "ls" && "${args[*]}" == *"deb/pool/"* ]]; then
      # AWS CLI exits 1 with empty stderr on missing prefix
      exit 1
    elif [[ "$sub" == "ls" ]]; then
      exit 0
    elif [[ "$sub" == "cp" ]]; then
      exit 0
    fi
    ;;
esac
exit 0
EOF
chmod +x "$tmp/mockbin/aws"

export MOCK_AWS_LOG="$tmp/aws.log"
: > "$MOCK_AWS_LOG"
if PATH="$tmp/mockbin:$PATH" MOCK_AWS_MODE=dists_error R2_RETRY_ATTEMPTS=2 R2_RETRY_DELAY=0 \
  DEB_ROOT="$r2_reg/deb" R2_BUCKET=test-bkt R2_ENDPOINT=https://r2.invalid R2_ACCESS_KEY_ID=k R2_SECRET_ACCESS_KEY=s \
  "$deb_kit/publish.sh" >/dev/null 2>&1; then
  fail "publish.sh must fail when R2 deb/dists sync returns 503"
fi
grep -q ' rm ' "$MOCK_AWS_LOG" && fail "publish.sh must never delete R2 pool objects on dists failure"
[[ "$(jq -r '.["existing-pkg"][0]' "$r2_reg/deb/versions.json")" == "1.0.0-1" ]] \
  || fail "versions.json must remain intact after R2 dists sync failure"

: > "$MOCK_AWS_LOG"
if PATH="$tmp/mockbin:$PATH" MOCK_AWS_MODE=empty_dists_with_pool R2_RETRY_ATTEMPTS=1 R2_RETRY_DELAY=0 \
  DEB_ROOT="$r2_reg/deb" R2_BUCKET=test-bkt R2_ENDPOINT=https://r2.invalid R2_ACCESS_KEY_ID=k R2_SECRET_ACCESS_KEY=s \
  "$deb_kit/publish.sh" >/dev/null 2>&1; then
  fail "publish.sh must abort when deb/dists is empty while deb/pool/ and versions.json are non-empty"
fi
grep -q ' rm ' "$MOCK_AWS_LOG" && fail "publish.sh must never run aws s3 rm when anti-wipe invariant triggers"

# Initial bootstrap (empty versions.json + empty R2 prefix) must succeed
echo '{}' > "$r2_reg/deb/versions.json"
: > "$MOCK_AWS_LOG"
PATH="$tmp/mockbin:$PATH" MOCK_AWS_MODE=bootstrap_ok R2_RETRY_ATTEMPTS=1 R2_RETRY_DELAY=0 \
  DEB_ROOT="$r2_reg/deb" R2_BUCKET=test-bkt R2_ENDPOINT=https://r2.invalid R2_ACCESS_KEY_ID=k R2_SECRET_ACCESS_KEY=s \
  "$deb_kit/publish.sh" >/dev/null 2>&1 || fail "initial empty R2 bootstrap should succeed"
[[ "$(jq -r '.alpha[0]' "$r2_reg/deb/versions.json")" == "2.0.0-1" ]] \
  || fail "expected alpha 2.0.0-1 in versions.json after bootstrap"

# ==============================================================================
# 2. Debian version sorting (tilde / plus / multi-digit) & package retirement
# ==============================================================================
ver_reg="$tmp/ver_reg"
mkdir -p "$ver_reg/deb/packages/verpkg" "$ver_reg/deb/packages/retireme" "$ver_reg/deb/dist/manifest"
cat > "$ver_reg/deb/packages/verpkg/package.sh" <<'EOF'
ARCHS=(amd64)
BRANCHES=("1.10.0" "1.2.0+dfsg" "1.2.0" "1.2.0~rc1")
RELEASE=1
prepare() { :; }
EOF
cat > "$ver_reg/deb/packages/retireme/package.sh" <<'EOF'
ARCHS=(amd64)
BRANCHES=(1)
RELEASE=1
prepare() { :; }
EOF
echo '{}' > "$ver_reg/deb/versions.json"

for v in "1.2.0~rc1" "1.2.0" "1.2.0+dfsg" "1.10.0"; do
  make_deb "$ver_reg/deb/dist/verpkg_${v}-1_amd64.deb" "verpkg" "${v}-1" "amd64"
  touch "$ver_reg/deb/dist/manifest/verpkg@${v}@amd64"
done
make_deb "$ver_reg/deb/dist/retireme_1.0.0-1_amd64.deb" "retireme" "1.0.0-1" "amd64"
touch "$ver_reg/deb/dist/manifest/retireme@1.0.0@amd64"

local_repo="$tmp/local_repo"
DEB_ROOT="$ver_reg/deb" REPO_DEST="$local_repo" "$deb_kit/publish.sh" >/dev/null 2>&1

got_order="$(jq -c '.verpkg' "$ver_reg/deb/versions.json")"
expected_order='["1.10.0-1","1.2.0+dfsg-1","1.2.0-1","1.2.0~rc1-1"]'
[[ "$got_order" == "$expected_order" ]] \
  || fail "expected Debian version sort $expected_order, got $got_order"

# Now retire `retireme` with empty dist and ALLOW_EMPTY_PUBLISH=true
rm -rf "$ver_reg/deb/packages/retireme" "$ver_reg/deb/dist"
mkdir -p "$ver_reg/deb/dist"
ALLOW_EMPTY_PUBLISH=true DEB_ROOT="$ver_reg/deb" REPO_DEST="$local_repo" "$deb_kit/publish.sh" >/dev/null 2>&1
[[ "$(jq 'has("retireme")' "$ver_reg/deb/versions.json")" == "false" ]] \
  || fail "retired package must be removed from versions.json"
[[ ! -e "$local_repo/deb/pool/main/r/retireme/retireme_1.0.0-1_amd64.deb" ]] \
  || fail "retired package .deb must be removed from pool"

# ==============================================================================
# 3. test.sh empty .deps TEST_DEPS + 1.0 vs 11.0 disambiguation + Debian stable default image
# ==============================================================================
t_reg="$tmp/t_reg"
case "$(uname -m)" in
  x86_64) t_arch="amd64" ;;
  aarch64|arm64) t_arch="arm64" ;;
  *) t_arch="amd64" ;;
esac
mkdir -p "$t_reg/deb/packages/mainapp" "$t_reg/deb/packages/helperdep" "$t_reg/deb/dist"
cat > "$t_reg/deb/packages/mainapp/package.sh" <<EOF
ARCHS=($t_arch)
BRANCHES=(1 11)
RELEASE=1
TEST_DEPS=(helperdep)
TEST_CMD="mainapp"
versions() { printf '11.0\n1.0\n'; }
prepare() { :; }
EOF
cat > "$t_reg/deb/packages/mainapp/nfpm.yaml" <<'EOF'
name: mainapp
EOF
cat > "$t_reg/deb/packages/helperdep/package.sh" <<EOF
ARCHS=($t_arch)
BRANCHES=(1)
RELEASE=1
TEST_CMD="helperdep"
versions() { echo "1.0"; }
prepare() { :; }
EOF
cat > "$t_reg/deb/packages/helperdep/nfpm.yaml" <<'EOF'
name: helperdep
EOF

# Place BOTH 1.0-1 and 11.0-1 in DIST to verify 1.0 does not collide with 11.0
make_deb "$t_reg/deb/dist/mainapp_1.0-1_${t_arch}.deb" "mainapp" "1.0-1" "$t_arch" "helperdep"
make_deb "$t_reg/deb/dist/mainapp_11.0-1_${t_arch}.deb" "mainapp" "11.0-1" "$t_arch" "helperdep"

# Mock nfpm so `build.sh helperdep 1.0` creates `.deps/helperdep_1.0-1_<arch>.deb`
cat > "$tmp/mockbin/nfpm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
target=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) target="$2"; shift 2 ;;
    *) shift ;;
  esac
done
name="$(awk '/^name:/ {print $2}' nfpm.yaml)"
touch "${target%/}/${name}_${VERSION}-${RELEASE}_${ARCH}.deb"
EOF
chmod +x "$tmp/mockbin/nfpm"

export MOCK_DOCKER_LOG="$tmp/docker.log"
: > "$MOCK_DOCKER_LOG"
cat > "$tmp/mockbin/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
pkg=""
img=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e)
      [[ "$2" == PKG=* ]] && pkg="${2#PKG=}"
      shift 2
      ;;
    docker.io/*)
      img="$1"
      break
      ;;
    *) shift ;;
  esac
done
echo "${img}|${pkg}" >> "$MOCK_DOCKER_LOG"
EOF
chmod +x "$tmp/mockbin/mock-docker"

PATH="$tmp/mockbin:$PATH" CONTAINER_ENGINE="$tmp/mockbin/mock-docker" DEB_ROOT="$t_reg/deb" \
  "$deb_kit/test.sh" mainapp 1.0 "$t_arch" >"$tmp/test.out" 2>&1 \
  || fail "test.sh failed with empty .deps and multi-branch 1.0 vs 11.0: $(cat "$tmp/test.out")"

[[ -f "$t_reg/deb/dist/.deps/helperdep_1.0-1_${t_arch}.deb" ]] \
  || fail "expected test.sh to build missing TEST_DEPS helperdep into .deps/ (log: $(cat "$tmp/test.out"); files: $(find "$t_reg" -maxdepth 5))"
[[ "$(wc -l < "$MOCK_DOCKER_LOG" | tr -d '[:space:]')" == "1" ]] \
  || fail "expected 1 container run (debian:stable), got: $(cat "$MOCK_DOCKER_LOG")"
grep -q "^docker.io/library/debian:stable|/pkg/mainapp_1.0-1_${t_arch}.deb /pkg/.deps/helperdep_1.0-1_${t_arch}.deb$" "$MOCK_DOCKER_LOG" \
  || fail "unexpected PKG args passed to debian:stable container: $(cat "$MOCK_DOCKER_LOG")"

# ==============================================================================
# 4. ci-matrix.sh GitHub PR merge commit when main advances past BASE_SHA
# ==============================================================================
cm_reg="$tmp/cm_reg"
mkdir -p "$cm_reg/deb/packages/pkg-base" "$cm_reg/deb/packages/pkg-pr" "$cm_reg/deb/packages/pkg-main"
for p in pkg-base pkg-pr pkg-main; do
  cat > "$cm_reg/deb/packages/$p/package.sh" <<'EOF'
ARCHS=(amd64)
BRANCHES=(1)
RELEASE=1
versions() { echo "1.0.0"; }
prepare() { :; }
EOF
done
git -C "$cm_reg" init -q -b main
git -C "$cm_reg" config user.email test@example.com
git -C "$cm_reg" config user.name test
git -C "$cm_reg" config commit.gpgsign false
git -C "$cm_reg" add deb/packages/pkg-base
git -C "$cm_reg" commit -q -m "base"
base_sha="$(git -C "$cm_reg" rev-parse HEAD)"

git -C "$cm_reg" checkout -q -b feat-pr
git -C "$cm_reg" add deb/packages/pkg-pr
git -C "$cm_reg" commit -q -m "add pkg-pr"
pr_sha="$(git -C "$cm_reg" rev-parse HEAD)"

git -C "$cm_reg" checkout -q main
git -C "$cm_reg" add deb/packages/pkg-main
git -C "$cm_reg" commit -q -m "advance main with pkg-main"
main_sha="$(git -C "$cm_reg" rev-parse HEAD)"

# Simulate GitHub refs/pull/<N>/merge (HEAD^1 = main_sha, HEAD^2 = pr_sha, while BASE_SHA is older base_sha)
git -C "$cm_reg" checkout -q --detach "$main_sha"
git -C "$cm_reg" merge -q --no-ff -m "Merge $pr_sha into $main_sha" "$pr_sha"

cm_out="$(DEB_ROOT="$cm_reg/deb" "$deb_kit/ci-matrix.sh" "$base_sha")"
cm_pkgs="$(sed -n 's/^matrix=//p' <<< "$cm_out" | jq -r '[.[].package] | unique | join(",")')"
[[ "$cm_pkgs" == "pkg-pr" ]] \
  || fail "expected ci-matrix.sh to select only pkg-pr on stale BASE_SHA merge ref, got: $cm_pkgs"

# Changing .github/workflows/deb-pr.yml in a PR must select all=true
mkdir -p "$cm_reg/.github/workflows"
echo "name: deb-pr" > "$cm_reg/.github/workflows/deb-pr.yml"
git -C "$cm_reg" add .github/workflows/deb-pr.yml
git -C "$cm_reg" commit -q -m "touch deb-pr.yml"
cm_wf_out="$(DEB_ROOT="$cm_reg/deb" "$deb_kit/ci-matrix.sh" "$main_sha")"
grep -q '^all=true$' <<< "$cm_wf_out" \
  || fail "expected ci-matrix.sh to set all=true when .github/workflows/deb-pr.yml changes, got: $cm_wf_out"

# ==============================================================================
# 5. seed_intra_deps.sh for PR modifying B which depends on already-published A
# ==============================================================================
seed_reg="$tmp/seed_reg"
mkdir -p "$seed_reg/deb/packages/pkga" "$seed_reg/deb/packages/pkgb" "$seed_reg/deb/dist/manifest"
for p in pkga pkgb; do
  cat > "$seed_reg/deb/packages/$p/package.sh" <<'EOF'
ARCHS=(amd64)
BRANCHES=(1)
RELEASE=1
versions() { echo "1.0.0"; }
prepare() { :; }
EOF
done

# First publish pkga into a simulated "live" repo
make_deb "$seed_reg/deb/dist/pkga_1.0.0-1_amd64.deb" "pkga" "1.0.0-1" "amd64"
touch "$seed_reg/deb/dist/manifest/pkga@1.0.0@amd64"
live_repo="$tmp/live_apt_repo"
DEB_ROOT="$seed_reg/deb" REPO_DEST="$live_repo" VERSIONS_FILE="$tmp/live_versions.json" "$deb_kit/publish.sh" >/dev/null 2>&1

# Now simulate a PR that only builds pkgb (which Depends on pkga >= 1.0.0)
rm -rf "$seed_reg/deb/dist"
mkdir -p "$seed_reg/deb/dist/manifest"
make_deb "$seed_reg/deb/dist/pkgb_1.0.0-1_amd64.deb" "pkgb" "1.0.0-1" "amd64" "pkga (>= 1.0.0)"
touch "$seed_reg/deb/dist/manifest/pkgb@1.0.0@amd64"

verify_repo="$tmp/verify_apt_repo"
verify_attest="$tmp/verify_attest"
DEB_ROOT="$seed_reg/deb" "$deb_kit/seed_intra_deps.sh" "$verify_repo" "file://$live_repo" >/dev/null 2>&1
DEB_ROOT="$seed_reg/deb" REPO_DEST="$verify_repo" VERSIONS_FILE="$tmp/verify_versions.json" ATTEST_DIR="$verify_attest" \
  "$deb_kit/publish.sh" >/dev/null 2>&1

[[ -e "$seed_reg/deb/dist/manifest/pkgb@1.0.0@amd64" ]] \
  || fail "pkgb manifest must not be dropped when intra-repo dep pkga is seeded from live repo"
[[ -f "$verify_repo/deb/pool/main/p/pkga/pkga_1.0.0-1_amd64.deb" && -f "$verify_repo/deb/pool/main/p/pkgb/pkgb_1.0.0-1_amd64.deb" ]] \
  || fail "expected both pkga and pkgb in verify_repo pool"
[[ -f "$verify_attest/pkgb_1.0.0-1_amd64.deb" && ! -e "$verify_attest/pkga_1.0.0-1_amd64.deb" ]] \
  || fail "ATTEST_DIR must contain only newly built pkgb, not seeded pkga"

echo "PASS: deb_pipeline_regressions_test"
