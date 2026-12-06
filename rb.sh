#!/usr/bin/env bash
# Detects the Linux distro and installs Ruby, either:
#   - with rbenv + ruby-build (any Ruby version, built from source, per-user), or
#   - from your distro's own package (system Ruby, simplest).
# Supported: Ubuntu, Debian, Fedora, Rocky/Alma/RHEL/CentOS, Arch (and derivatives)
#
# Usage:
#   ./ruby.sh                # interactive: choose method, then pick a version
#   ./ruby.sh latest         # rbenv + newest stable Ruby
#   ./ruby.sh 3.4            # rbenv + newest 3.4.x
#   ./ruby.sh 3.4.7          # rbenv + exact version
#   ./ruby.sh system         # distro Ruby (ruby-full / ruby + dev headers)
#   ./ruby.sh --list         # show the newest release of each Ruby line
#
# Run as a normal user (not with sudo). The script calls sudo only to install
# system packages. Running as root installs rbenv for root only.
#
# Env:
#   RBENV_ROOT=$HOME/.rbenv  # where rbenv and the Rubies live
#
# Shell setup: for rbenv, the PATH + `rbenv init` lines are appended to the end
# of every existing ZDOTDIR/.zshrc, ~/.config/zsh/.zshrc, ~/.zshrc and
# ~/.bashrc (zsh files get the zsh init, ~/.bashrc the bash init). For system
# Ruby, the user gem bin dir is added to PATH instead. If none of these files
# exist, ~/.bashrc is created.

set -euo pipefail

log()  { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
Usage: ruby.sh [latest | MINOR | VERSION | system] [--list] [-h]

  (no args)   interactive: choose rbenv or system Ruby, then a version
  latest      rbenv + newest stable Ruby
  3.4         rbenv + newest 3.4.x
  3.4.7       rbenv + that exact version
  system      distro Ruby package (no rbenv)
  --list      show the newest release of each Ruby line and exit
  -h, --help  show this help

Env: RBENV_ROOT (default ~/.rbenv)
EOF
}

RBENV_ROOT="${RBENV_ROOT:-$HOME/.rbenv}"
REQUESTED=""
LIST_ONLY=0

for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
    --list)    LIST_ONLY=1 ;;
    -*)        usage; die "Unknown option: $arg" ;;
    *)         [ -z "$REQUESTED" ] || die "Only one version argument is allowed."
               REQUESTED="$arg" ;;
  esac
done

TMP_DIR=""
trap 'rm -rf "${TMP_DIR:-}"' EXIT

# ------------------------------------------------------------ privileges ----
SUDO=""
if [ "$(id -u)" -eq 0 ]; then
  warn "Running as root: Ruby will be set up for root only (${HOME})."
elif have sudo; then
  SUDO="sudo"
fi

need_root() {
  if [ -z "$SUDO" ] && [ "$(id -u)" -ne 0 ]; then
    die "Root privileges are required to install packages and sudo is not available."
  fi
}

# ----------------------------------------------------------- interactivity --
TTY_IN=""
if [ -t 0 ]; then
  TTY_IN="/dev/stdin"
elif { : </dev/tty; } 2>/dev/null; then
  TTY_IN="/dev/tty"
fi

ask() {
  local a=""
  if [ -n "$TTY_IN" ]; then
    printf '%s' "$1" >&2
    read -r a <"$TTY_IN" || true
  fi
  printf '%s' "$a"
}

# ---------------------------------------------------------------- distro ----
PKG=""
detect_distro() {
  [ -r /etc/os-release ] || die "Cannot detect distro: /etc/os-release not found"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-unknown} ${ID_LIKE:-}" in
    *ubuntu*|*debian*)                    PKG="apt" ;;
    *fedora*)                             PKG="dnf" ;;
    *rhel*|*centos*|*rocky*|*almalinux*)  PKG="dnf" ;;
    *arch*)                               PKG="pacman" ;;
    *) die "Unsupported distro: ${ID:-unknown}" ;;
  esac
  log "Detected distro: ${PRETTY_NAME:-${ID:-unknown}} (package manager: $PKG)"
}

pkg_install() {
  need_root
  case "$PKG" in
    apt)    $SUDO apt-get update -qq && $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    dnf)    $SUDO dnf install -y -q "$@" ;;
    pacman) $SUDO pacman -Sy --noconfirm --needed "$@" ;;
  esac
}

ensure_git_curl() {
  local missing=()
  have git  || missing+=(git)
  have curl || missing+=(curl)
  if [ "${#missing[@]}" -eq 0 ]; then return 0; fi
  log "Installing missing tools: ${missing[*]}"
  pkg_install "${missing[@]}"
}

install_build_deps() {
  log "Installing build dependencies for compiling Ruby"
  case "$PKG" in
    apt)
      pkg_install build-essential autoconf bison patch rustc \
        libssl-dev libyaml-dev libreadline-dev zlib1g-dev libncurses-dev \
        libffi-dev libgdbm-dev libgmp-dev ;;
    dnf)
      pkg_install gcc make autoconf bison patch bzip2 \
        openssl-devel libyaml-devel libffi-devel readline-devel zlib-devel \
        gdbm-devel ncurses-devel gmp-devel ;;
    pacman)
      pkg_install base-devel openssl libyaml zlib readline libffi gdbm ncurses gmp ;;
  esac
}

# -------------------------------------------------------------- versions ----
RB_BIN=""
locate_ruby_build() {
  # Always use a fresh shallow clone so the version list is current
  TMP_DIR="$(mktemp -d)"
  log "Fetching the current Ruby version list (ruby-build) ..."
  git clone --depth 1 -q https://github.com/rbenv/ruby-build.git "$TMP_DIR/ruby-build" \
    || die "Could not clone ruby-build (network problem?)"
  RB_BIN="$TMP_DIR/ruby-build/bin/ruby-build"
}

# Stable MRI versions only (x.y.z), newest first
stable_versions() {
  "$RB_BIN" --definitions | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V -r
}

# Newest release of each major.minor line, newest first (max 8)
latest_per_line() {
  stable_versions | awk -F. '!seen[$1 "." $2]++' | head -n 8
}

LINES=()
print_lines() {
  mapfile -t LINES < <(latest_per_line)
  [ "${#LINES[@]}" -gt 0 ] || die "Could not parse the Ruby version list."
  echo
  echo "Newest release of each Ruby line:"
  local i=1 v tag
  for v in "${LINES[@]}"; do
    tag=""
    if [ "$i" -eq 1 ]; then tag="  (latest)"; fi
    printf '  %2d) %s%s\n' "$i" "$v" "$tag"
    i=$((i + 1))
  done
  echo
}

# resolve_version <spec> -> prints x.y.z (empty if none)
resolve_version() {
  local spec="${1#ruby-}"
  spec="${spec#v}"
  if [ "${spec,,}" = "latest" ]; then
    stable_versions | head -n1
  elif [[ "$spec" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    stable_versions | grep -E "^${spec//./\\.}\." | head -n1 || true
  else
    stable_versions | grep -Fx -- "$spec" || true
  fi
}

# -------------------------------------------------------------- rc files ----
# Appends a block to the END of every existing rc file among:
#   ZDOTDIR/.zshrc (env var or ~/.zshenv), ~/.config/zsh/.zshrc, ~/.zshrc, ~/.bashrc
# and creates ~/.bashrc if none exist. $1 = rbenv | system.
setup_rc() {
  local mode="$1" rc real zd found=0

  add_block() {
    local f="$1" shell block marker
    case "$mode" in
      rbenv)
        marker="rbenv init"
        case "$(basename "$f")" in .zshrc) shell="zsh" ;; *) shell="bash" ;; esac
        # shellcheck disable=SC2016
        block="$(printf '# rbenv\nexport PATH="$HOME/.rbenv/bin:$PATH"\neval "$(rbenv init - %s)"' "$shell")"
        if [ "$RBENV_ROOT" != "$HOME/.rbenv" ]; then
          block="$(printf '# rbenv\nexport RBENV_ROOT="%s"\nexport PATH="$RBENV_ROOT/bin:$PATH"\neval "$(rbenv init - %s)"' "$RBENV_ROOT" "$shell")"
        fi
        ;;
      system)
        marker="Gem.user_dir"
        # shellcheck disable=SC2016
        block="$(printf '# Ruby user gems\ncommand -v ruby >/dev/null 2>&1 && export PATH="$(ruby -e '"'"'puts Gem.user_dir'"'"')/bin:$PATH"')"
        ;;
    esac
    if grep -qs "$marker" "$f"; then
      log "Ruby already configured in $f"
      return 0
    fi
    mkdir -p "$(dirname "$f")"
    # Make sure the last line ends with a newline before appending
    if [ -s "$f" ] && [ -n "$(tail -c1 "$f")" ]; then
      printf '\n' >> "$f"
    fi
    printf '\n%s\n' "$block" >> "$f"
    ok "Added Ruby setup to the end of $f"
  }

  local candidates=(
    "$HOME/.config/zsh/.zshrc"
    "$HOME/.zshrc"
    "$HOME/.bashrc"
  )
  zd="${ZDOTDIR:-}"
  if [ -z "$zd" ] && [ -r "$HOME/.zshenv" ]; then
    zd="$(sed -n 's/^[[:space:]]*\(export[[:space:]]\+\)\{0,1\}ZDOTDIR=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}.*/\2/p' \
      "$HOME/.zshenv" | tail -n1)"
    zd="${zd//\$HOME/$HOME}"
    zd="${zd//\~/$HOME}"
  fi
  if [ -n "$zd" ]; then candidates=("$zd/.zshrc" "${candidates[@]}"); fi

  declare -A seen=()
  for rc in "${candidates[@]}"; do
    [ -f "$rc" ] || continue
    real="$(readlink -f "$rc" 2>/dev/null || echo "$rc")"
    if [ -n "${seen[$real]:-}" ]; then continue; fi
    seen[$real]=1
    found=1
    add_block "$rc"
  done

  if [ "$found" -eq 0 ]; then
    warn "No zshrc/bashrc found; creating $HOME/.bashrc"
    add_block "$HOME/.bashrc"
  fi
}

# --------------------------------------------------------------- install ----
sync_repo() { # sync_repo <url> <dir>
  if [ -d "$2/.git" ]; then
    git -C "$2" pull --ff-only -q || warn "Could not update $2; using the existing copy."
  else
    mkdir -p "$(dirname "$2")"
    git clone --depth 1 -q "$1" "$2" || die "Could not clone $1"
  fi
}

install_system_ruby() {
  log "Installing distro Ruby"
  case "$PKG" in
    apt)    pkg_install ruby-full build-essential ;;
    dnf)    pkg_install ruby ruby-devel redhat-rpm-config gcc make ;;
    pacman) pkg_install ruby base-devel ;;
  esac
  have ruby || die "Ruby was installed but 'ruby' is not on PATH."
  ok "$(ruby -v)"
  setup_rc system
  echo
  log "Gems: use 'gem install --user-install NAME' (no sudo), or bundler per project."
}

install_rbenv_ruby() {
  local version="$1"
  install_build_deps

  log "Installing/updating rbenv and ruby-build in $RBENV_ROOT"
  sync_repo https://github.com/rbenv/rbenv.git "$RBENV_ROOT"
  sync_repo https://github.com/rbenv/ruby-build.git "$RBENV_ROOT/plugins/ruby-build"

  export RBENV_ROOT
  export PATH="$RBENV_ROOT/shims:$RBENV_ROOT/bin:$PATH"

  log "Building Ruby $version (this can take several minutes) ..."
  rbenv install -s "$version"
  rbenv global "$version"
  rbenv rehash

  ok "$(ruby -v)"
  ok "gem $(gem -v)"
  if have bundle; then ok "bundler $(bundle -v | sed 's/^Bundler version //')"; fi

  setup_rc rbenv
  echo
  log "Per project:  rbenv local $version   |  list installed: rbenv versions"
}

# ------------------------------------------------------------------ main ----
main() {
  detect_distro
  ensure_git_curl

  if [ "$LIST_ONLY" -eq 1 ]; then
    locate_ruby_build
    print_lines
    exit 0
  fi

  local method="" version="" ans
  if [ "$REQUESTED" = "system" ]; then
    method="system"
  elif [ -n "$REQUESTED" ]; then
    method="rbenv"
    locate_ruby_build
    version="$(resolve_version "$REQUESTED")"
    [ -n "$version" ] || die "No stable Ruby release matches '$REQUESTED' (try --list)."
  elif [ -z "$TTY_IN" ]; then
    method="rbenv"
    locate_ruby_build
    version="$(resolve_version latest)"
    log "Non-interactive shell: defaulting to rbenv + newest Ruby ($version)."
  else
    echo
    echo "  1) rbenv + a Ruby version of your choice   (recommended)"
    echo "  2) distro Ruby (system package)"
    echo
    ans="$(ask "Pick 1 or 2 [1]: ")"
    case "${ans:-1}" in
      2) method="system" ;;
      *) method="rbenv" ;;
    esac
    if [ "$method" = "rbenv" ]; then
      locate_ruby_build
      print_lines
      while [ -z "$version" ]; do
        ans="$(ask "Pick 1-${#LINES[@]}, type a version (3.4, 3.4.7), or Enter for latest [${LINES[0]}]: ")"
        ans="${ans//[[:space:]]/}"
        if [ -z "$ans" ]; then
          version="${LINES[0]}"
        elif [[ "$ans" =~ ^[0-9]+$ ]] && [ "$ans" -ge 1 ] && [ "$ans" -le "${#LINES[@]}" ]; then
          version="${LINES[$((ans - 1))]}"
        else
          version="$(resolve_version "$ans")"
          if [ -z "$version" ]; then warn "No stable Ruby release matches '$ans'. Try again."; fi
        fi
      done
    fi
  fi

  if [ "$method" = "system" ]; then
    install_system_ruby
  else
    log "Selected: Ruby $version via rbenv"
    install_rbenv_ruby "$version"
  fi

  echo
  warn "Your current terminal is not updated (a script can't change its parent shell)."
  warn "Run 'source ~/.bashrc' (or open a new terminal) to use Ruby."
  ok "Done."
}

main
