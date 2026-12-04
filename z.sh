#!/usr/bin/env bash
# setup-zsh.sh - install zsh, dependencies, and the fadedreams/zsh config
# Supports: Arch, Debian/Ubuntu, Fedora/RHEL, openSUSE, Alpine, Void, macOS
set -euo pipefail

REPO_URL="https://github.com/fadedreams/zsh.git"
TARGET_DIR="$HOME/.config/zsh"
BIN_DIR="$HOME/.local/bin"

# Token must come from the environment, never hardcoded.
# If it is not set, ask for it silently (input is not echoed or stored).
if [[ -z "${GITHUB_ZSH_TOKEN:-}" ]]; then
  if [[ -r /dev/tty ]]; then
    read -rsp "GitHub token for fadedreams/zsh (read-only): " GITHUB_ZSH_TOKEN </dev/tty
    echo
  fi
fi
if [[ -z "${GITHUB_ZSH_TOKEN:-}" ]]; then
  echo "Error: set GITHUB_ZSH_TOKEN first, e.g. read -rs GITHUB_ZSH_TOKEN && export GITHUB_ZSH_TOKEN" >&2
  exit 1
fi
export GITHUB_ZSH_TOKEN

# Git runs with a one-off credential helper that reads the token from the
# environment, so it never appears in the remote URL or in the process list.
git_auth() {
  git -c credential.helper= \
      -c 'credential.helper=!f() { echo username=x-access-token; echo "password=$GITHUB_ZSH_TOKEN"; }; f' \
      "$@"
}

# Use sudo only when not root and sudo exists
SUDO=""
if [[ $EUID -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
fi

mkdir -p "$BIN_DIR"
export PATH="$BIN_DIR:$PATH"

# Detect package manager
detect_pm() {
  if [[ "$(uname)" == "Darwin" ]]; then echo brew
  elif command -v pacman >/dev/null 2>&1; then echo pacman
  elif command -v apt-get >/dev/null 2>&1; then echo apt
  elif command -v dnf >/dev/null 2>&1; then echo dnf
  elif command -v zypper >/dev/null 2>&1; then echo zypper
  elif command -v apk >/dev/null 2>&1; then echo apk
  elif command -v xbps-install >/dev/null 2>&1; then echo xbps
  else echo unknown
  fi
}
PM="$(detect_pm)"
echo "==> Detected package manager: $PM"

refresh_index() {
  case "$PM" in
    pacman) $SUDO pacman -Sy --noconfirm ;;
    apt)    $SUDO apt-get update ;;
    zypper) $SUDO zypper --non-interactive refresh ;;
    apk)    $SUDO apk update ;;
    xbps)   $SUDO xbps-install -S ;;
  esac
}

install_pkgs() {
  case "$PM" in
    brew)   brew install "$@" ;;
    pacman) $SUDO pacman -S --needed --noconfirm "$@" ;;
    apt)    $SUDO apt-get install -y "$@" ;;
    dnf)    $SUDO dnf install -y "$@" ;;
    zypper) $SUDO zypper --non-interactive install "$@" ;;
    apk)    $SUDO apk add "$@" ;;
    xbps)   $SUDO xbps-install -y "$@" ;;
    *)      return 1 ;;
  esac
}

# Package names differ between distros
case "$PM" in
  apt|dnf) FD_PKG="fd-find" ;;
  *)       FD_PKG="fd" ;;
esac

echo "==> Installing dependencies"
if [[ "$PM" == "unknown" ]]; then
  echo "Unknown package manager. Install zsh, git, curl, neovim, fzf, ripgrep, bat, fd, eza, zoxide, starship manually, then rerun." >&2
  exit 1
fi

refresh_index || true

# Core packages (required)
install_pkgs zsh git curl neovim fzf ripgrep

# Optional packages: try each one, don't fail the whole run
for pkg in bat eza zoxide starship; do
  install_pkgs "$pkg" 2>/dev/null || echo "Note: $pkg not in repos, will use fallback if needed"
done
install_pkgs "$FD_PKG" 2>/dev/null || echo "Note: $FD_PKG not in repos, will use fallback if needed"

# Fallbacks from official sources, installed to ~/.local/bin
if ! command -v zoxide >/dev/null 2>&1; then
  echo "==> Installing zoxide from official installer"
  curl -sSfL https://raw.githubusercontent.com/ajeetdsouza/zoxide/main/install.sh | sh -s -- --bin-dir "$BIN_DIR"
fi

if ! command -v starship >/dev/null 2>&1; then
  echo "==> Installing starship from official installer"
  curl -sSfL https://starship.rs/install.sh | sh -s -- -y -b "$BIN_DIR"
fi

if ! command -v eza >/dev/null 2>&1; then
  echo "==> Installing eza from GitHub release"
  case "$(uname -m)" in
    x86_64)  EZA_ARCH="x86_64-unknown-linux-gnu" ;;
    aarch64) EZA_ARCH="aarch64-unknown-linux-gnu" ;;
    *)       EZA_ARCH="" ;;
  esac
  if [[ -n "$EZA_ARCH" && "$(uname)" == "Linux" ]]; then
    curl -sSfL "https://github.com/eza-community/eza/releases/latest/download/eza_${EZA_ARCH}.tar.gz" \
      | tar -xz -C "$BIN_DIR" eza
  else
    echo "Warning: no eza fallback for this architecture, skipping" >&2
  fi
fi

# Debian/Ubuntu install bat and fd under different names
if ! command -v bat >/dev/null 2>&1 && command -v batcat >/dev/null 2>&1; then
  ln -sf "$(command -v batcat)" "$BIN_DIR/bat"
fi
if ! command -v fd >/dev/null 2>&1 && command -v fdfind >/dev/null 2>&1; then
  ln -sf "$(command -v fdfind)" "$BIN_DIR/fd"
fi

echo "==> Cloning config to $TARGET_DIR"
if [[ -d "$TARGET_DIR/.git" ]]; then
  git_auth -C "$TARGET_DIR" pull --ff-only
else
  git_auth clone "$REPO_URL" "$TARGET_DIR"
fi

echo "==> Creating directories"
mkdir -p "$HOME/.local/state/zsh" "$HOME/.cache/zsh"

echo "==> Pointing zsh at the config directory"
if [[ ! -f "$HOME/.zshenv" ]] || ! grep -q 'ZDOTDIR' "$HOME/.zshenv"; then
  echo 'export ZDOTDIR="$HOME/.config/zsh"' >> "$HOME/.zshenv"
fi

echo "==> Updating plugins"
for d in "$TARGET_DIR"/plugins/*/; do
  [[ -d "$d/.git" ]] || continue
  echo "Updating $d"
  git -C "$d" pull --ff-only || echo "Skipped $d (pull failed)"
done

echo "==> Setting zsh as default shell"
ZSH_PATH="$(command -v zsh)"
if command -v chsh >/dev/null 2>&1 && [[ "${SHELL:-}" != "$ZSH_PATH" ]]; then
  grep -qxF "$ZSH_PATH" /etc/shells 2>/dev/null || echo "$ZSH_PATH" | $SUDO tee -a /etc/shells >/dev/null
  chsh -s "$ZSH_PATH" || echo "Could not change default shell. Run: chsh -s $ZSH_PATH"
fi

echo "Done. Open a new terminal, or run: exec zsh"
