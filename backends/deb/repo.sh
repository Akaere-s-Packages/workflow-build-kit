#!/usr/bin/env bash
# Configures the Akaere APT repository on Debian 12+ and Ubuntu 22.04+.
#
#   curl -fsSL https://repo.lilithya.su/deb/repo.sh | sudo bash
#
# Must run as root. Safe to run repeatedly.

set -euo pipefail

REPO_URL=${REPO_URL:-https://repo.lilithya.su}
KEY_FILENAME=${KEY_FILENAME:-akaere.gpg}

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

[[ $(id -u) -eq 0 ]] || fail "run this as root (e.g. via sudo)"
[[ -r /etc/os-release ]] || fail "cannot detect distribution: /etc/os-release is missing"
# shellcheck source=/dev/null
. /etc/os-release

version_ge() { [[ $(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1) == "$2" ]]; }

setup_apt() {
  local arch keyring=/usr/share/keyrings/akaere.asc sources=/etc/apt/sources.list.d/akaere.sources
  command -v curl >/dev/null 2>&1 || fail "curl is required: apt-get install -y curl"
  arch=$(dpkg --print-architecture)
  [[ $arch == amd64 || $arch == arm64 ]] || fail "unsupported architecture $arch (amd64 and arm64 only)"

  if ! curl -fsSL "$REPO_URL/deb/$KEY_FILENAME" -o "$keyring.tmp" 2>/dev/null; then
    curl -fsSL "$REPO_URL/$KEY_FILENAME" -o "$keyring.tmp" ||
      fail "cannot download signing key from $REPO_URL/deb/$KEY_FILENAME or $REPO_URL/$KEY_FILENAME"
  fi
  mv "$keyring.tmp" "$keyring"
  chmod 644 "$keyring"

  rm -f /etc/apt/sources.list.d/akaere.list
  cat > "$sources" <<EOF
Types: deb
URIs: $REPO_URL/deb
Suites: stable
Components: main
Architectures: $arch
Signed-By: $keyring
EOF

  apt-get update -qq || fail "apt-get update failed"
  echo "Akaere APT repository configured ($REPO_URL/deb). Install packages with: apt install <package>"
}

case ${ID:-} in
  debian)
    [[ -z ${VERSION_ID:-} ]] || version_ge "$VERSION_ID" 12 ||
      fail "Debian $VERSION_ID is not supported; Debian 12 or newer is required"
    setup_apt
    ;;
  ubuntu)
    version_ge "${VERSION_ID:-0}" 22.04 ||
      fail "Ubuntu ${VERSION_ID:-unknown} is not supported; Ubuntu 22.04 or newer is required"
    setup_apt
    ;;
  *)
    fail "${PRETTY_NAME:-this distribution} is not supported (Debian 12+ and Ubuntu 22.04+ only)"
    ;;
esac
