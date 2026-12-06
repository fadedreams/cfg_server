#!/usr/bin/env bash
# Universal k6 installer for Linux
# Supports: Debian/Ubuntu (+Mint, Pop, Kali...), Fedora/RHEL/Rocky/Alma/CentOS (dnf/yum),
#           Arch/Manjaro/EndeavourOS, Alpine, openSUSE, and a generic binary fallback.
# Usage:  chmod +x k6.sh && ./k6.sh
#         FORCE_BINARY=1 ./k6.sh   # skip package managers, install the release tarball
#         FORCE=1 ./k6.sh          # reinstall even if k6 is already installed
#
# Shell setup: if k6 ends up in /usr/local/bin (binary install) and that
# directory is not on your PATH, a line is appended to the end of every existing
# ZDOTDIR/.zshrc, ~/.config/zsh/.zshrc, ~/.zshrc and ~/.bashrc (or ~/.bashrc is
# created if none exist). Package-manager installs are already on PATH.

set -euo pipefail

BIN_DIR="/usr/local/bin"

log()  { printf '\033[1;34m[k6]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[k6]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[k6]\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ---- privilege handling ------------------------------------------------------
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif have sudo; then
  SUDO="sudo"
elif have doas; then
  SUDO="doas"
else
  die "Need root privileges: run as root or install sudo/doas."
fi

# ---- already installed? ------------------------------------------------------
if have k6 && [ "${FORCE:-0}" != "1" ]; then
  log "k6 is already installed: $(k6 version 2>/dev/null | head -n1)"
  log "Set FORCE=1 to reinstall."
  exit 0
fi

# ---- detect distro -----------------------------------------------------------
ID=""; ID_LIKE=""
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
fi
DISTRO="${ID:-unknown} ${ID_LIKE:-}"

is_like() {
  for d in "$@"; do
    case " $DISTRO " in *" $d "*) return 0 ;; esac
  done
  return 1
}

fetch() { # fetch URL -> stdout
  if have curl; then curl -fsSL "$1"
  elif have wget; then wget -qO- "$1"
  else die "curl or wget is required."
  fi
}

# ---- installers --------------------------------------------------------------
install_deb() {
  log "Using APT (Debian/Ubuntu family)"
  $SUDO apt-get update -y
  $SUDO apt-get install -y ca-certificates gnupg curl
  $SUDO mkdir -p /usr/share/keyrings
  fetch https://dl.k6.io/key.gpg | $SUDO gpg --batch --yes --dearmor \
    -o /usr/share/keyrings/k6-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/k6-archive-keyring.gpg] https://dl.k6.io/deb stable main" \
    | $SUDO tee /etc/apt/sources.list.d/k6.list >/dev/null
  $SUDO apt-get update -y
  $SUDO apt-get install -y k6
}

install_rpm() {
  log "Using DNF/YUM (RHEL/Fedora/Rocky/Alma/CentOS family)"
  local pm="dnf"
  have dnf || pm="yum"
  $SUDO "$pm" install -y https://dl.k6.io/rpm/repo.rpm
  $SUDO "$pm" install -y k6
}

install_arch() {
  log "Using pacman (Arch family)"
  $SUDO pacman -Sy --noconfirm k6
}

install_alpine() {
  log "Using apk (Alpine)"
  $SUDO apk add --no-cache k6
}

install_suse() {
  log "openSUSE: no official k6 repo, using the RPM repo via zypper"
  $SUDO zypper --non-interactive --gpg-auto-import-keys install https://dl.k6.io/rpm/repo.rpm || true
  $SUDO zypper --non-interactive install k6 || return 1
}

install_binary() {
  log "Installing from the official GitHub release tarball"
  have tar || die "tar is required."

  local arch
  case "$(uname -m)" in
    x86_64|amd64)  arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
  esac

  local tag
  if have curl; then
    tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/grafana/k6/releases/latest | sed 's#.*/##')"
  else
    tag="$(wget -qO- --max-redirect=0 https://github.com/grafana/k6/releases/latest 2>&1 | sed -n 's#.*/tag/\(v[0-9.]*\).*#\1#p' | head -n1)"
  fi
  [ -n "$tag" ] || die "Could not determine the latest k6 version."

  local tmp; tmp="$(mktemp -d)"
  # Expand $tmp now: it is local, so it would be unset when the EXIT trap fires
  trap "rm -rf '$tmp'" EXIT
  local url="https://github.com/grafana/k6/releases/download/${tag}/k6-${tag}-linux-${arch}.tar.gz"
  log "Downloading ${url}"
  fetch "$url" > "$tmp/k6.tar.gz"
  tar -xzf "$tmp/k6.tar.gz" -C "$tmp"
  $SUDO install -m 0755 "$tmp"/k6-*/k6 "$BIN_DIR/k6"
  BINARY_INSTALLED=1
}

# ---- PATH / rc files ---------------------------------------------------------
# Appends $BIN_DIR to PATH at the END of every existing rc file among:
#   ZDOTDIR/.zshrc (if ~/.zshenv sets it), ~/.config/zsh/.zshrc, ~/.zshrc, ~/.bashrc
# and creates ~/.bashrc if none of them exist. Does nothing if $BIN_DIR is
# already on PATH. Targets the invoking user (also under sudo).
ensure_bin_on_path() {
  case ":$PATH:" in
    *":$BIN_DIR:"*) log "$BIN_DIR is already on PATH."; return 0 ;;
  esac

  local target_user target_home line rc real zd found=0
  target_user="${SUDO_USER:-$(id -un)}"
  target_home="$(getent passwd "$target_user" | cut -d: -f6)"
  if [ -z "$target_home" ] || [ ! -d "$target_home" ]; then
    warn "Could not find home for $target_user; skipping rc file update."
    return 0
  fi
  # shellcheck disable=SC2016
  line="export PATH=\$PATH:$BIN_DIR"

  add_rc_line() {
    local f="$1"
    if grep -qs "$BIN_DIR" "$f"; then
      log "$BIN_DIR already referenced in $f"
      return 0
    fi
    # Make sure the last line ends with a newline before appending
    if [ -s "$f" ] && [ -n "$(tail -c1 "$f")" ]; then
      printf '\n' >> "$f"
    fi
    printf '\n# k6\n%s\n' "$line" >> "$f"
    chown "$target_user": "$f" 2>/dev/null || true
    log "Added $BIN_DIR to PATH at the end of $f"
  }

  local candidates=(
    "$target_home/.config/zsh/.zshrc"
    "$target_home/.zshrc"
    "$target_home/.bashrc"
  )
  # Honor a custom ZDOTDIR if the user's zsh sets one (e.g. in ~/.zshenv)
  if [ -r "$target_home/.zshenv" ]; then
    zd="$(sed -n 's/^[[:space:]]*\(export[[:space:]]\+\)\{0,1\}ZDOTDIR=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}.*/\2/p' \
      "$target_home/.zshenv" | tail -n1)"
    zd="${zd//\$HOME/$target_home}"
    zd="${zd//\~/$target_home}"
    if [ -n "$zd" ]; then candidates=("$zd/.zshrc" "${candidates[@]}"); fi
  fi

  declare -A seen=()
  for rc in "${candidates[@]}"; do
    [ -f "$rc" ] || continue
    real="$(readlink -f "$rc" 2>/dev/null || echo "$rc")"
    if [ -n "${seen[$real]:-}" ]; then continue; fi
    seen[$real]=1
    found=1
    add_rc_line "$rc"
  done

  if [ "$found" -eq 0 ]; then
    warn "No zshrc/bashrc found; creating $target_home/.bashrc"
    add_rc_line "$target_home/.bashrc"
  fi
  warn "Run 'source ~/.bashrc' (or open a new terminal) to pick up the new PATH."
}

# ---- main --------------------------------------------------------------------
BINARY_INSTALLED=0

if [ "${FORCE_BINARY:-0}" = "1" ]; then
  install_binary
elif is_like debian ubuntu; then
  install_deb
elif is_like fedora rhel centos rocky almalinux ol amzn; then
  install_rpm
elif is_like arch archlinux manjaro endeavouros; then
  install_arch
elif is_like alpine; then
  install_alpine
elif is_like suse opensuse opensuse-leap opensuse-tumbleweed sles; then
  install_suse || { warn "zypper install failed, falling back to binary."; install_binary; }
else
  warn "Unknown distro (${DISTRO}), falling back to binary install."
  install_binary
fi

if [ "$BINARY_INSTALLED" -eq 1 ]; then
  ensure_bin_on_path
fi

if have k6; then
  log "Success: $(k6 version | head -n1)"
elif [ -x "$BIN_DIR/k6" ]; then
  log "Success: $("$BIN_DIR/k6" version | head -n1)"
else
  die "Installation finished but 'k6' was not found."
fi
