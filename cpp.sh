#!/usr/bin/env bash
# Detects the Linux distro and installs a C/C++ toolchain (gcc/g++, make, cmake, gdb)
# using the native package manager.
# Supported: Ubuntu, Debian (and Mint/Pop/etc.), Fedora, Rocky/Alma/RHEL/CentOS,
#            Arch (and derivatives such as Manjaro/EndeavourOS)
#
# Usage:
#   ./cpp.sh                  # gcc, g++, make, cmake, gdb
#   ./cpp.sh --clang          # also install clang
#   ./cpp.sh --clang-default  # install clang and make it the default (CC/CXX)
#   ./cpp.sh --minimal        # compiler + make only (no cmake/gdb)
#
# Run as a normal user (not with sudo). The script calls sudo only for the
# package manager. Running as root works too.
#
# Shell setup: the toolchain lives in /usr/bin, so no PATH change is needed.
# Only with --clang-default are `export CC=clang` / `export CXX=clang++` appended
# to the end of every existing ZDOTDIR/.zshrc, ~/.config/zsh/.zshrc, ~/.zshrc
# and ~/.bashrc (or ~/.bashrc is created if none exist).
set -euo pipefail

log()  { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

CLANG=0
CLANG_DEFAULT=0
MINIMAL=0

# Echoes: apt | dnf | pacman
detect_pm() {
  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release; unsupported system."
  # shellcheck disable=SC1091
  . /etc/os-release
  local ids=" ${ID:-} ${ID_LIKE:-} "
  case "$ids" in
    *" ubuntu "*|*" debian "*)                          echo apt ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*) echo dnf ;;
    *" arch "*)                                         echo pacman ;;
    *) die "Unsupported distro: ${PRETTY_NAME:-unknown}" ;;
  esac
}

# Sets SUDO to "" (root) or "sudo".
setup_sudo() {
  if [[ $EUID -eq 0 ]]; then
    SUDO=""
  else
    command -v sudo >/dev/null 2>&1 || die "Not root and sudo not found."
    SUDO="sudo"
  fi
}

# Appends `export CC=clang` / `export CXX=clang++` to the END of every existing
# rc file among:
#   ZDOTDIR/.zshrc (if ~/.zshenv sets it), ~/.config/zsh/.zshrc, ~/.zshrc, ~/.bashrc
# and creates ~/.bashrc if none exist. Targets the invoking user (also under
# sudo). Files that already set CXX are left alone.
setup_clang_default_rc() {
  local target_user target_home rc real zd found=0
  target_user="${SUDO_USER:-$(id -un)}"
  target_home="$(getent passwd "$target_user" | cut -d: -f6)"
  if [[ -z "$target_home" || ! -d "$target_home" ]]; then
    warn "Could not find home for $target_user; skipping rc file update."
    return 0
  fi

  add_rc_block() {
    local f="$1"
    if grep -qsE '^[[:space:]]*(export[[:space:]]+)?CXX=' "$f"; then
      log "CXX already set in $f (left unchanged)"
      return 0
    fi
    mkdir -p "$(dirname "$f")"
    # Make sure the last line ends with a newline before appending
    if [[ -s "$f" && -n "$(tail -c1 "$f")" ]]; then
      printf '\n' >> "$f"
    fi
    printf '\n# C/C++ compilers\nexport CC=clang\nexport CXX=clang++\n' >> "$f"
    chown "$target_user": "$f" 2>/dev/null || true
    ok "Added CC/CXX (clang) to the end of $f"
  }

  local candidates=(
    "$target_home/.config/zsh/.zshrc"
    "$target_home/.zshrc"
    "$target_home/.bashrc"
  )
  # Honor a custom ZDOTDIR if the user's zsh sets one (e.g. in ~/.zshenv)
  if [[ -r "$target_home/.zshenv" ]]; then
    zd="$(sed -n 's/^[[:space:]]*\(export[[:space:]]\+\)\{0,1\}ZDOTDIR=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}.*/\2/p' \
      "$target_home/.zshenv" | tail -n1)"
    zd="${zd//\$HOME/$target_home}"
    zd="${zd//\~/$target_home}"
    if [[ -n "$zd" ]]; then candidates=("$zd/.zshrc" "${candidates[@]}"); fi
  fi

  declare -A seen=()
  for rc in "${candidates[@]}"; do
    [[ -f "$rc" ]] || continue
    real="$(readlink -f "$rc" 2>/dev/null || echo "$rc")"
    if [[ -n "${seen[$real]:-}" ]]; then continue; fi
    seen[$real]=1
    found=1
    add_rc_block "$rc"
  done

  if [[ $found -eq 0 ]]; then
    warn "No zshrc/bashrc found; creating $target_home/.bashrc"
    add_rc_block "$target_home/.bashrc"
  fi
  log "Run 'source ~/.bashrc' (or open a new terminal) to pick up CC/CXX."
}

install_cpp() {
  local pm pkgs=()
  pm="$(detect_pm)"
  setup_sudo

  case "$pm" in
    apt)
      pkgs=(build-essential)                       # gcc, g++, make, libc-dev
      (( MINIMAL )) || pkgs+=(cmake gdb)
      (( CLANG ))   && pkgs+=(clang)
      log "Package manager: apt | Installing: ${pkgs[*]}"
      # Minimal Debian/containers may lack this dir and break some post-installs.
      $SUDO mkdir -p /usr/share/man/man1
      $SUDO dpkg --configure -a || true
      $SUDO apt-get update -y
      if ! $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"; then
        warn "Install failed; attempting repair..."
        $SUDO dpkg --configure -a || true
        $SUDO env DEBIAN_FRONTEND=noninteractive apt-get -f install -y
        $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" \
          || die "Could not install ${pkgs[*]}. Run 'sudo dpkg --configure -a' and read the FIRST error."
      fi ;;
    dnf)
      pkgs=(gcc gcc-c++ make)
      (( MINIMAL )) || pkgs+=(cmake gdb)
      (( CLANG ))   && pkgs+=(clang)
      log "Package manager: dnf | Installing: ${pkgs[*]}"
      $SUDO dnf install -y "${pkgs[@]}" || die "dnf install failed." ;;
    pacman)
      pkgs=(gcc make)                              # gcc includes g++ on Arch
      (( MINIMAL )) || pkgs+=(cmake gdb)
      (( CLANG ))   && pkgs+=(clang)
      log "Package manager: pacman | Installing: ${pkgs[*]}"
      $SUDO pacman -Sy --needed --noconfirm "${pkgs[@]}" || die "pacman install failed." ;;
  esac

  ok "Installed: ${pkgs[*]}"
  local tool
  for tool in gcc g++ make cmake gdb clang; do
    if command -v "$tool" >/dev/null 2>&1; then
      printf '    %-6s %s\n' "$tool" "$("$tool" --version 2>&1 | head -n1)"
    fi
  done

  if (( CLANG_DEFAULT )); then
    setup_clang_default_rc
  else
    log "The toolchain is installed system-wide, so no PATH changes are needed."
  fi
}

for arg in "$@"; do
  case "$arg" in
    -h|--help)       usage; exit 0 ;;
    --clang)         CLANG=1 ;;
    --clang-default) CLANG=1; CLANG_DEFAULT=1 ;;
    --minimal)       MINIMAL=1 ;;
    *) die "Unknown argument: $arg (see --help)" ;;
  esac
done

install_cpp
