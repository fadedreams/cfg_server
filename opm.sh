#!/usr/bin/env bash
# Build and install OpenResty from source on any common Linux distro.
# Supports: apt (Debian/Ubuntu), dnf/yum (Fedora/RHEL/Alma/Rocky/Amazon),
#           zypper (openSUSE), pacman (Arch), apk (Alpine).
#
# Usage:  bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg_server/main/opm.sh?$(date +%s)")
#         VER=1.29.2.5 bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg_server/main/opm.sh?$(date +%s)")
#         PREFIX=/opt/openresty bash <(curl -fsSL ...same URL...)
set -euo pipefail

VER="${VER:-1.29.2.5}"
PREFIX="${PREFIX:-/usr/local/openresty}"
JOBS="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

main() {
# Everything runs inside main() so a truncated download can't execute half a script.

# --- privilege helper -------------------------------------------------------
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
else
  command -v sudo >/dev/null 2>&1 || die "run as root or install sudo"
  SUDO="sudo"
fi

# --- remove dead OpenResty apt repo (stops `apt update` errors) -------------
if command -v apt-get >/dev/null 2>&1; then
  log "Removing stale OpenResty apt repo (if any)"
  $SUDO rm -f /etc/apt/sources.list.d/openresty.list /usr/share/keyrings/openresty.gpg
fi

# --- install build dependencies --------------------------------------------
log "Installing build dependencies"
if command -v apt-get >/dev/null 2>&1; then
  $SUDO apt-get update || true   # don't abort on unrelated broken repos
  $SUDO apt-get install -y build-essential libpcre2-dev libssl-dev zlib1g-dev \
    perl curl ca-certificates tar gzip
elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
  PM="dnf"; command -v dnf >/dev/null 2>&1 || PM="yum"
  # curl is skipped if present (avoids curl vs curl-minimal conflicts)
  $SUDO $PM install -y gcc gcc-c++ make pcre2-devel openssl-devel zlib-devel \
    perl ca-certificates tar gzip
  command -v curl >/dev/null 2>&1 || $SUDO $PM install -y curl
elif command -v zypper >/dev/null 2>&1; then
  $SUDO zypper --non-interactive install gcc gcc-c++ make pcre2-devel \
    libopenssl-devel zlib-devel perl curl ca-certificates tar gzip
elif command -v pacman >/dev/null 2>&1; then
  $SUDO pacman -Sy --needed --noconfirm base-devel pcre2 openssl zlib perl curl
elif command -v apk >/dev/null 2>&1; then
  $SUDO apk add --no-cache build-base linux-headers pcre2-dev openssl-dev \
    zlib-dev perl curl ca-certificates tar gzip
else
  die "unsupported distro: no apt/dnf/yum/zypper/pacman/apk found"
fi

# --- download, build, install ----------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log "Downloading OpenResty $VER"
curl -fL --retry 3 -o "$WORK/openresty.tar.gz" \
  "https://openresty.org/download/openresty-$VER.tar.gz"
tar xzf "$WORK/openresty.tar.gz" -C "$WORK"

log "Building (jobs: $JOBS)"
cd "$WORK/openresty-$VER"
./configure --prefix="$PREFIX" -j"$JOBS" --with-pcre-jit
make -j"$JOBS"

log "Installing to $PREFIX"
$SUDO make install

# --- PATH setup (idempotent) -----------------------------------------------
BIN_DIRS="$PREFIX/bin:$PREFIX/nginx/sbin"
PATH_LINE="export PATH=\"$BIN_DIRS:\$PATH\""

log "Configuring PATH"
# System-wide for bash/zsh/sh login shells
printf '%s\n' "$PATH_LINE" | $SUDO tee /etc/profile.d/openresty.sh >/dev/null

# System-wide for fish, if installed
if [ -d /etc/fish ]; then
  $SUDO mkdir -p /etc/fish/conf.d
  printf 'fish_add_path %s %s/nginx/sbin\n' "$PREFIX/bin" "$PREFIX" \
    | $SUDO tee /etc/fish/conf.d/openresty.fish >/dev/null
fi

# Current user's interactive shells (non-login terminals skip /etc/profile.d)
TARGET_HOME="${SUDO_USER:+$(getent passwd "$SUDO_USER" | cut -d: -f6)}"
TARGET_HOME="${TARGET_HOME:-$HOME}"
for rc in "$TARGET_HOME/.bashrc" "$TARGET_HOME/.zshrc"; do
  if [ -f "$rc" ] && ! grep -qF "$PREFIX/bin" "$rc"; then
    printf '%s\n' "$PATH_LINE" >> "$rc"
  fi
done

export PATH="$BIN_DIRS:$PATH"
log "Done: $(openresty -v 2>&1)"
echo "Open a new terminal (or run: source /etc/profile.d/openresty.sh) to pick up PATH."
echo "opm is included at $PREFIX/bin/opm - no separate package needed."
}

main "$@"
