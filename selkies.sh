#!/usr/bin/env bash
# =============================================================================
# Selkies remote desktop setup (FAST edition) - works on most systemd + glibc
# x86_64 Linux distros (run as root).
#
# Supported package managers / families:
#   apt     Debian, Ubuntu, Mint, Pop!_OS, Kali, Raspberry Pi OS (x86_64) ...
#   dnf/yum Fedora, RHEL, Rocky, AlmaLinux, CentOS Stream, Oracle Linux, Amazon Linux
#   pacman  Arch, Manjaro, EndeavourOS ...
#   zypper  openSUSE Leap / Tumbleweed, SLES
# NOT supported: Alpine (musl), non-systemd distros, ARM (the Selkies build is x86_64).
#
# Usage:  bash selkies.sh [[SERVER_IP]:PORT]
#         bash selkies.sh                 -> auto-detected public IP, default port
#         bash selkies.sh :8088           -> auto-detected public IP, port 8088
#         bash selkies.sh 8088            -> same as :8088
#         bash selkies.sh 7.7.7.7         -> your IP, default port
#         bash selkies.sh 7.7.7.7:8088    -> your IP, your port
# Result: https://<SERVER_IP>:<PORT>  (login with the user/password below)
#
# What makes this version faster than the original:
#   * ONE package-manager transaction instead of ~20 (one-by-one installs were
#     the biggest time sink); falls back to one-by-one only if the batch fails
#   * Selkies tarball download + public-IP detection run in the background
#     while packages install
#   * apt: --no-install-recommends, no translation downloads, unsafe-io for dpkg,
#     a single "apt-get update" (Mozilla repo is added before it, not after)
#   * dnf: no redundant makecache, 10 parallel downloads, no weak deps
#   * pacman: ParallelDownloads enabled; zypper: --no-recommends
#   * No forced rebuild of every icon-theme cache
#   * Fixed sleeps replaced by readiness checks (X socket / window manager / port)
# =============================================================================
set -euo pipefail

# ----------------------------- CONFIG (edit me) ------------------------------
SELKIES_URL="https://github.com/selkies-project/selkies/releases/download/9232d04/selkies-0.0.0.dev0-x86_64-linux-gnu.tar.gz"
DEFAULT_SERVER_IP="185.179.152.192"
DEFAULT_PORT="8080"
AUTH_USER="admin"
AUTH_PASS="admin"
RESOLUTION="1920x1080x24"
DISPLAY_NUM=":1"
INSTALL_DIR="/opt/selkies"
CERT_DIR="/etc/selkies"

GTK_THEME_NAME="Arc-Dark"
ICON_THEME_NAME="Papirus-Dark"
FIREFOX_DARK_PAGES="1"
THUNAR_ZOOM="75"

# 1 = skip "recommended" packages (much smaller/faster install). Set 0 if you
# notice something missing from the desktop.
NO_RECOMMENDS="1"
# -----------------------------------------------------------------------------

die() { echo "ERROR: $*" >&2; exit 1; }

if [[ $EUID -ne 0 ]]; then
  die "Please run as root (e.g. sudo -i, then re-run the command)."
fi

# ------------------------- environment sanity checks -------------------------
[[ "$(uname -m)" == "x86_64" ]] || die "This Selkies build is x86_64 only (you have $(uname -m))."
if ldd --version 2>&1 | grep -qi musl; then
  die "musl-based distro (e.g. Alpine) detected. The Selkies build needs glibc."
fi
if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
  die "systemd is required (services are installed as systemd units)."
fi

# ----------------------------- distro detection ------------------------------
OS_ID="unknown"; OS_LIKE=""; OS_VERSION_ID=""
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"; OS_LIKE="${ID_LIKE:-}"; OS_VERSION_ID="${VERSION_ID:-}"
fi

PM=""
if   command -v apt-get >/dev/null 2>&1; then PM="apt"
elif command -v dnf     >/dev/null 2>&1; then PM="dnf"
elif command -v yum     >/dev/null 2>&1; then PM="yum"
elif command -v pacman  >/dev/null 2>&1; then PM="pacman"
elif command -v zypper  >/dev/null 2>&1; then PM="zypper"
else die "No supported package manager found (apt, dnf, yum, pacman, zypper)."; fi
echo "==> Detected: $OS_ID ${OS_VERSION_ID} (package manager: $PM)"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a            # Ubuntu: don't pause on needrestart prompts
export APT_LISTCHANGES_FRONTEND=none

# ------------------------ package manager abstraction ------------------------
APT_OPTS=(-y -o Dpkg::Options::=--force-unsafe-io -o Acquire::Languages=none -o Dpkg::Use-Pty=0)
[[ "$NO_RECOMMENDS" == "1" ]] && APT_OPTS+=(--no-install-recommends)
DNF_OPTS=(-y --allowerasing --setopt=max_parallel_downloads=10)
[[ "$NO_RECOMMENDS" == "1" && "$PM" == "dnf" ]] && DNF_OPTS+=(--setopt=install_weak_deps=False)
ZYP_OPTS=(--non-interactive)
[[ "$NO_RECOMMENDS" == "1" ]] && ZYP_OPTS+=(install --no-recommends) || ZYP_OPTS+=(install)

pm_update() {
  case "$PM" in
    apt)    apt-get update -o Acquire::Languages=none ;;
    dnf|yum) : ;;   # install refreshes metadata by itself; makecache was wasted time
    pacman)
      # parallel downloads (pacman >= 6); then full upgrade (partial upgrades break Arch)
      if ! grep -q '^ParallelDownloads' /etc/pacman.conf; then
        sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
        grep -q '^ParallelDownloads' /etc/pacman.conf || \
          sed -i '/^\[options\]/a ParallelDownloads = 10' /etc/pacman.conf
      fi
      pacman -Syu --noconfirm ;;
    zypper) zypper --non-interactive --gpg-auto-import-keys refresh ;;
  esac
}
pm_install() {   # one transaction, hard fail
  case "$PM" in
    apt)    apt-get install "${APT_OPTS[@]}" "$@" ;;
    dnf)    dnf install "${DNF_OPTS[@]}" "$@" ;;
    yum)    yum install -y "$@" ;;
    pacman) pacman -S --noconfirm --needed --ask=4 "$@" ;;
    zypper) zypper "${ZYP_OPTS[@]}" "$@" ;;
  esac
}
pm_try() {       # soft install: ONE batch first, one-by-one only if the batch fails
  (( $# )) || return 0
  if pm_install "$@" >/dev/null 2>&1; then
    echo "    installed: $*"; return 0
  fi
  echo "    batch failed, retrying one by one"
  local p
  for p in "$@"; do
    pm_install "$p" >/dev/null 2>&1 && echo "    installed: $p" || echo "    skipped (not available): $p"
  done
}
pm_remove() {    # one package at a time so an unknown/uninstalled name can't abort the rest
  local p
  for p in "$@"; do
    case "$PM" in
      apt)    dpkg -s "$p" >/dev/null 2>&1 && apt-get purge -y "$p" ;;
      dnf)    rpm -q "$p" >/dev/null 2>&1 && dnf remove -y "$p" ;;
      yum)    rpm -q "$p" >/dev/null 2>&1 && yum remove -y "$p" ;;
      pacman) pacman -Qi "$p" >/dev/null 2>&1 && pacman -Rns --noconfirm "$p" ;;
      zypper) rpm -q "$p" >/dev/null 2>&1 && zypper --non-interactive remove "$p" ;;
    esac || true
  done
}
pkg_available() {  # print only the packages the repos actually know (apt / pacman)
  local p out=()
  for p in "$@"; do
    case "$PM" in
      apt)    apt-cache show "$p" >/dev/null 2>&1 && out+=("$p") ;;
      pacman) pacman -Si "$p" >/dev/null 2>&1 && out+=("$p") ;;
      *)      out+=("$p") ;;
    esac
  done
  echo "${out[*]:-}"
}
fetch() {        # fetch URL OUTPUT  (curl or wget, whichever exists)
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 --connect-timeout 10 "$1" -o "$2"
  else wget -q --tries=3 "$1" -O "$2"; fi
}

detect_public_ip() {   # asks all IP services in parallel, prints the first valid answer
  local d f url r
  d="$(mktemp -d)"
  for url in ifconfig.me api.ipify.org icanhazip.com; do
    (
      if command -v curl >/dev/null 2>&1; then
        r="$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null || true)"
      else
        r="$(wget -4 -qO- --timeout=6 "$url" 2>/dev/null || true)"
      fi
      r="$(printf '%s' "$r" | tr -d '[:space:]')"
      if [[ "$r" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then echo "$r" > "$d/$url"; fi
    ) &
  done
  for _ in $(seq 1 70); do
    for f in "$d"/*; do
      if [[ -s "$f" ]]; then
        cat "$f"; kill $(jobs -p) 2>/dev/null || true; rm -rf "$d"; return 0
      fi
    done
    sleep 0.1
  done
  rm -rf "$d"; return 0
}

# ------------------------- parse the first argument --------------------------
ARG="${1:-}"
SERVER_IP=""
PORT="$DEFAULT_PORT"
if [[ "$ARG" == *:* ]]; then
  SERVER_IP="${ARG%%:*}"
  PORT="${ARG##*:}"
elif [[ "$ARG" =~ ^[0-9]+$ ]]; then
  PORT="$ARG"
elif [[ -n "$ARG" ]]; then
  SERVER_IP="$ARG"
fi
[[ -z "$PORT" ]] && PORT="$DEFAULT_PORT"

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  die "Invalid port: '$PORT' (must be 1-65535)"
fi
if [[ -n "$SERVER_IP" ]] && ! [[ "$SERVER_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  die "Invalid server IP: '$SERVER_IP'  (usage: bash selkies.sh [[SERVER_IP]:PORT])"
fi

echo "==> [1/9] Installing packages (desktop, terminal, openssl, audio, fonts, themes, Firefox)"

# ---- bootstrap: make sure we have a downloader, openssl and tar --------------
need_tools=()
command -v openssl >/dev/null 2>&1 || need_tools+=(openssl)
command -v tar     >/dev/null 2>&1 || need_tools+=(tar)
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then need_tools+=(curl ca-certificates); fi

APT_UPDATED=0
if [[ "$PM" == "apt" ]]; then
  if (( ${#need_tools[@]} )); then
    pm_update; APT_UPDATED=1
    pm_install "${need_tools[@]}"
  fi
else
  pm_update
  if (( ${#need_tools[@]} )); then pm_install "${need_tools[@]}"; fi
fi

# ---- start background jobs NOW, so they overlap with the package install -----
TMP_TAR="$(mktemp /tmp/selkies.XXXXXX.tar.gz)"
fetch "$SELKIES_URL" "$TMP_TAR" &
DL_PID=$!

IP_FILE="$(mktemp /tmp/selkies-ip.XXXXXX)"
IP_PID=""
if [[ -z "$SERVER_IP" ]]; then
  detect_public_ip > "$IP_FILE" 2>/dev/null &
  IP_PID=$!
fi

# ---- apt only: add Mozilla's repo BEFORE the one and only apt-get update -----
MOZ_OK=0
if [[ "$PM" == "apt" ]]; then
  # On Ubuntu the distro "firefox" is a snap stub that doesn't work as a root
  # systemd service. Mozilla's own .deb repo works on Ubuntu and Debian.
  install -d -m 0755 /etc/apt/keyrings
  if fetch https://packages.mozilla.org/apt/repo-signing-key.gpg /etc/apt/keyrings/packages.mozilla.org.asc; then
    echo "deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main" \
      > /etc/apt/sources.list.d/mozilla.list
    cat > /etc/apt/preferences.d/mozilla <<'EOF'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
EOF
    MOZ_OK=1
  fi
  if ! apt-get update -o Acquire::Languages=none; then
    if (( MOZ_OK )); then
      echo "    Mozilla repo unusable, removing it"
      rm -f /etc/apt/sources.list.d/mozilla.list /etc/apt/preferences.d/mozilla
      MOZ_OK=0
    fi
    apt-get update -o Acquire::Languages=none
  fi
fi

# Falkon / Epiphany are not wanted: remove leftovers of earlier runs
pm_remove falkon qt5-gtk-platformtheme epiphany-browser epiphany >/dev/null 2>&1 || true
rm -rf /root/.config/falkon /root/.local/share/falkon /root/.cache/falkon 2>/dev/null || true

# ---- the big install: one transaction per family -----------------------------
case "$PM" in
  apt)
    SOFT=(pulseaudio fonts-noto fonts-liberation gnome-themes-extra adwaita-icon-theme
          hicolor-icon-theme librsvg2-common gtk-update-icon-cache arc-theme papirus-icon-theme xdg-utils)
    (( MOZ_OK )) && SOFT+=(firefox)
    read -ra AVAIL <<< "$(pkg_available "${SOFT[@]}")"
    if ! pm_install xvfb xfce4 xfce4-terminal dbus-x11 ${AVAIL[@]+"${AVAIL[@]}"}; then
      echo "    combined install failed, falling back to hard/soft split"
      pm_install xvfb xfce4 xfce4-terminal dbus-x11
      pm_try ${AVAIL[@]+"${AVAIL[@]}"}
    fi
    ;;
  dnf|yum)
    # RHEL-family: XFCE lives in EPEL
    if [[ "$OS_ID $OS_LIKE" =~ (rhel|centos|rocky|almalinux|ol|amzn) ]] && ! [[ "$OS_ID" == "fedora" ]]; then
      echo "    Enabling EPEL (needed for XFCE on RHEL-family)"
      pm_try epel-release
      command -v crb >/dev/null 2>&1 && crb enable >/dev/null 2>&1 || true
      command -v dnf >/dev/null 2>&1 && dnf config-manager --set-enabled crb >/dev/null 2>&1 || true
      command -v dnf >/dev/null 2>&1 && dnf config-manager --set-enabled powertools >/dev/null 2>&1 || true
    fi
    pm_install xorg-x11-server-Xvfb xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 \
               xfce4-terminal Thunar
    pm_try dbus-x11 xfce4-appfinder pulseaudio pulseaudio-utils google-noto-sans-fonts \
           liberation-fonts adwaita-icon-theme hicolor-icon-theme librsvg2 gtk-update-icon-cache \
           gnome-themes-extra arc-theme papirus-icon-theme firefox
    ;;
  pacman)
    SOFT=(pulseaudio noto-fonts ttf-liberation gnome-themes-extra adwaita-icon-theme
          hicolor-icon-theme librsvg gtk-update-icon-cache arc-gtk-theme papirus-icon-theme firefox)
    read -ra AVAIL <<< "$(pkg_available "${SOFT[@]}")"
    if ! pm_install xorg-server-xvfb xfce4 xfce4-terminal dbus ${AVAIL[@]+"${AVAIL[@]}"}; then
      pm_install xorg-server-xvfb xfce4 xfce4-terminal dbus
      pm_try ${AVAIL[@]+"${AVAIL[@]}"}
    fi
    ;;
  zypper)
    pm_try xorg-x11-server-Xvfb xorg-x11-server-extra
    pm_install xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 xfce4-terminal Thunar
    pm_try dbus-1-x11 pulseaudio noto-sans-fonts liberation-fonts adwaita-icon-theme \
           hicolor-icon-theme gdk-pixbuf-loader-rsvg gtk3-tools gnome-themes-extra \
           arc-theme papirus-icon-theme MozillaFirefox
    ;;
esac

# Debian without Mozilla repo (or Firefox missing for any reason): try ESR
if ! command -v firefox >/dev/null 2>&1 && ! command -v firefox-esr >/dev/null 2>&1 && [[ "$PM" == "apt" ]]; then
  echo "    Firefox missing, trying firefox-esr from the distro repos"
  pm_try firefox-esr
fi

# Resolve the binaries we need for the systemd units
XVFB_BIN="$(command -v Xvfb || true)"
STARTXFCE_BIN="$(command -v startxfce4 || true)"
[[ -n "$XVFB_BIN"      ]] || die "Xvfb was not installed - install your distro's Xvfb package and re-run."
[[ -n "$STARTXFCE_BIN" ]] || die "startxfce4 was not installed - install XFCE and re-run."
command -v xfce4-terminal >/dev/null 2>&1 || die "xfce4-terminal was not installed."

if command -v dbus-launch >/dev/null 2>&1; then
  DBUS_CMD="$(command -v dbus-launch) --exit-with-session"
elif command -v dbus-run-session >/dev/null 2>&1; then
  DBUS_CMD="$(command -v dbus-run-session) --"
else
  die "Neither dbus-launch nor dbus-run-session found."
fi

PULSE_BIN="$(command -v pulseaudio || true)"
[[ -n "$PULSE_BIN" ]] || echo "    NOTE: pulseaudio not installed - the desktop will have no audio."

echo "==> [2/9] Checking Firefox"
FIREFOX_BIN="$(command -v firefox || command -v firefox-esr || true)"
if [[ -z "$FIREFOX_BIN" ]]; then
  echo "    WARNING: Firefox could not be installed. The desktop will still work;"
  echo "             install a browser manually afterwards."
fi

echo "==> [3/9] Setting default terminal and browser (Firefox) for XFCE"
if [[ -n "$FIREFOX_BIN" ]]; then
  if [[ "$(basename "$FIREFOX_BIN")" == "firefox-esr" && ! -e /usr/local/bin/firefox ]]; then
    ln -s "$FIREFOX_BIN" /usr/local/bin/firefox
  fi
  FIREFOX_DESKTOP=""
  for d in firefox.desktop firefox-esr.desktop org.mozilla.firefox.desktop; do
    if [[ -f "/usr/share/applications/$d" ]]; then FIREFOX_DESKTOP="$d"; break; fi
  done
  [[ -n "$FIREFOX_DESKTOP" ]] || FIREFOX_DESKTOP="firefox.desktop"

  if command -v update-alternatives >/dev/null 2>&1; then
    for alt in x-www-browser gnome-www-browser; do
      update-alternatives --install /usr/bin/$alt $alt "$FIREFOX_BIN" 200 2>/dev/null || true
      update-alternatives --set $alt "$FIREFOX_BIN" 2>/dev/null || true
    done
  fi
  mkdir -p /root/.config
  cat > /root/.config/mimeapps.list <<EOF
[Default Applications]
x-scheme-handler/http=$FIREFOX_DESKTOP
x-scheme-handler/https=$FIREFOX_DESKTOP
x-scheme-handler/about=$FIREFOX_DESKTOP
x-scheme-handler/unknown=$FIREFOX_DESKTOP
text/html=$FIREFOX_DESKTOP
application/xhtml+xml=$FIREFOX_DESKTOP
application/x-extension-htm=$FIREFOX_DESKTOP
application/x-extension-html=$FIREFOX_DESKTOP
application/x-extension-xhtml=$FIREFOX_DESKTOP

[Added Associations]
x-scheme-handler/http=$FIREFOX_DESKTOP;
x-scheme-handler/https=$FIREFOX_DESKTOP;
text/html=$FIREFOX_DESKTOP;
EOF
  if command -v xdg-settings >/dev/null 2>&1; then
    HOME=/root xdg-settings set default-web-browser "$FIREFOX_DESKTOP" 2>/dev/null || true
  fi
  if command -v xdg-mime >/dev/null 2>&1; then
    HOME=/root xdg-mime default "$FIREFOX_DESKTOP" x-scheme-handler/http x-scheme-handler/https text/html 2>/dev/null || true
  fi
fi
if command -v update-alternatives >/dev/null 2>&1; then
  update-alternatives --set x-terminal-emulator /usr/bin/xfce4-terminal.wrapper 2>/dev/null || true
fi
systemctl stop selkies-desktop 2>/dev/null || true
mkdir -p /root/.config/xfce4
cat > /root/.config/xfce4/helpers.rc <<'EOF'
TerminalEmulator=xfce4-terminal
WebBrowser=firefox
EOF

echo "==> [4/9] Applying dark theme everywhere (GTK2/GTK3, XFCE, Thunar, terminal, Firefox)"
if [[ ! -d /usr/share/themes/$GTK_THEME_NAME ]]; then
  echo "    $GTK_THEME_NAME not found, falling back to Adwaita-dark"
  GTK_THEME_NAME="Adwaita-dark"
fi
if [[ ! -d /usr/share/icons/$ICON_THEME_NAME ]]; then
  echo "    $ICON_THEME_NAME not found, falling back to Adwaita"
  ICON_THEME_NAME="Adwaita"
fi

# Package triggers already build icon caches. Only build the chosen theme's
# cache if it is missing (the original rebuilt EVERY theme with -f: slow).
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  icon_dir="/usr/share/icons/$ICON_THEME_NAME"
  if [[ -f "$icon_dir/index.theme" && ! -f "$icon_dir/icon-theme.cache" ]]; then
    gtk-update-icon-cache -q "$icon_dir" 2>/dev/null || true
  fi
fi

mkdir -p /root/.config/gtk-3.0
cat > /root/.config/gtk-3.0/settings.ini <<EOF
[Settings]
gtk-theme-name=$GTK_THEME_NAME
gtk-icon-theme-name=$ICON_THEME_NAME
gtk-application-prefer-dark-theme=1
gtk-font-name=Sans 10
gtk-xft-antialias=1
gtk-xft-hinting=1
gtk-xft-hintstyle=hintslight
gtk-xft-rgba=rgb
gtk-xft-dpi=98304
EOF

cat > /root/.gtkrc-2.0 <<EOF
gtk-theme-name="$GTK_THEME_NAME"
gtk-icon-theme-name="$ICON_THEME_NAME"
gtk-font-name="Sans 10"
EOF

XFCONF_DIR=/root/.config/xfce4/xfconf/xfce-perchannel-xml
mkdir -p "$XFCONF_DIR"
cat > "$XFCONF_DIR/xsettings.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName" type="string" value="$GTK_THEME_NAME"/>
    <property name="IconThemeName" type="string" value="$ICON_THEME_NAME"/>
  </property>
  <property name="Xft" type="empty">
    <property name="DPI" type="int" value="96"/>
    <property name="Antialias" type="int" value="1"/>
    <property name="Hinting" type="int" value="1"/>
    <property name="HintStyle" type="string" value="hintslight"/>
    <property name="RGBA" type="string" value="rgb"/>
  </property>
</channel>
EOF

cat > "$XFCONF_DIR/xfwm4.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="$GTK_THEME_NAME"/>
  </property>
</channel>
EOF

cat > "$XFCONF_DIR/thunar.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="thunar" version="1.0">
  <property name="default-view" type="string" value="ThunarIconView"/>
  <property name="last-icon-view-zoom-level" type="string" value="THUNAR_ZOOM_LEVEL_${THUNAR_ZOOM}_PERCENT"/>
  <property name="last-view" type="string" value="ThunarIconView"/>
</channel>
EOF

mkdir -p /root/.config/xfce4/terminal
cat > /root/.config/xfce4/terminal/terminalrc <<'EOF'
[Configuration]
ColorForeground=#d3dae3
ColorBackground=#1e2028
ColorCursor=#d3dae3
MiscAlwaysShowTabs=FALSE
EOF

if [[ "$FIREFOX_DARK_PAGES" == "1" ]]; then CONTENT_OVERRIDE=0; else CONTENT_OVERRIDE=2; fi
POLICY_JSON="$(cat <<EOF
{
  "policies": {
    "DisableAppUpdate": true,
    "DisableTelemetry": true,
    "DontCheckDefaultBrowser": true,
    "OverrideFirstRunPage": "",
    "OverridePostUpdatePage": "",
    "NoDefaultBookmarks": true,
    "Preferences": {
      "ui.systemUsesDarkTheme": { "Value": 1, "Status": "default" },
      "layout.css.prefers-color-scheme.content-override": { "Value": $CONTENT_OVERRIDE, "Status": "default" },
      "extensions.activeThemeID": { "Value": "firefox-compact-dark@mozilla.org", "Status": "default" },
      "browser.theme.toolbar-theme": { "Value": 0, "Status": "default" },
      "browser.theme.content-theme": { "Value": 0, "Status": "default" }
    }
  }
}
EOF
)"
mkdir -p /etc/firefox/policies
echo "$POLICY_JSON" > /etc/firefox/policies/policies.json
for fdir in /usr/lib/firefox* /usr/lib64/firefox* /opt/firefox*; do
  if [[ -d "$fdir" ]]; then
    mkdir -p "$fdir/distribution"
    echo "$POLICY_JSON" > "$fdir/distribution/policies.json"
  fi
done

echo "==> [5/9] Unpacking Selkies (downloaded in the background)"
wait "$DL_PID" || die "Failed to download Selkies from $SELKIES_URL"
rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
tar -xzf "$TMP_TAR" -C "$INSTALL_DIR" --strip-components=1
rm -f "$TMP_TAR"
chmod +x "$INSTALL_DIR/bin/selkies"

# Collect the auto-detected IP (it has been running since the start)
if [[ -z "$SERVER_IP" ]]; then
  [[ -n "$IP_PID" ]] && { wait "$IP_PID" || true; }
  DETECTED="$(tr -d '[:space:]' < "$IP_FILE" 2>/dev/null || true)"
  if [[ "$DETECTED" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    SERVER_IP="$DETECTED"
    echo "==> Auto-detected public IP: $SERVER_IP"
  else
    SERVER_IP="$DEFAULT_SERVER_IP"
    echo "==> Could not auto-detect public IP, using default: $SERVER_IP"
  fi
fi
rm -f "$IP_FILE"
echo "==> Using server: $SERVER_IP  port: $PORT"

echo "==> [6/9] Generating self-signed HTTPS certificate for $SERVER_IP"
mkdir -p "$CERT_DIR"
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout "$CERT_DIR/selkies.key" -out "$CERT_DIR/selkies.crt" \
  -subj "/CN=$SERVER_IP" \
  -addext "subjectAltName=IP:$SERVER_IP" 2>/dev/null
chmod 600 "$CERT_DIR/selkies.key"

echo "==> [7/9] Writing credentials file"
cat > "$CERT_DIR/selkies.env" <<EOF
DISPLAY=$DISPLAY_NUM
SELKIES_BASIC_AUTH_USER=$AUTH_USER
SELKIES_BASIC_AUTH_PASSWORD=$AUTH_PASS
EOF
chmod 600 "$CERT_DIR/selkies.env"

if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; then
  echo "    SELinux is enforcing - labelling $INSTALL_DIR and $CERT_DIR"
  chcon -R -t bin_t "$INSTALL_DIR" 2>/dev/null || true
  restorecon -R "$CERT_DIR" 2>/dev/null || true
fi

echo "==> [8/9] Creating systemd services (auto-start on boot)"

# Readiness helper: replaces the fixed "sleep 2" / "sleep 4" in the original.
cat > /usr/local/bin/selkies-wait-x <<'EOF'
#!/bin/sh
# usage: selkies-wait-x <display-number> [wm]
# Waits (max ~10 s each) for the X socket and optionally for the window manager.
n="$1"; i=0
while [ ! -S "/tmp/.X11-unix/X$n" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
if [ "${2:-}" = "wm" ] && command -v pgrep >/dev/null 2>&1; then
  i=0
  while ! pgrep -x xfwm4 >/dev/null 2>&1 && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
fi
exit 0
EOF
chmod +x /usr/local/bin/selkies-wait-x
DNUM="${DISPLAY_NUM#:}"

cat > /etc/systemd/system/selkies-xvfb.service <<EOF
[Unit]
Description=Xvfb virtual display for Selkies
After=network.target

[Service]
ExecStart=$XVFB_BIN $DISPLAY_NUM -screen 0 $RESOLUTION
Restart=always

[Install]
WantedBy=multi-user.target
EOF

PULSE_LINE=""
[[ -n "$PULSE_BIN" ]] && PULSE_LINE="ExecStartPre=-$PULSE_BIN --start --exit-idle-time=-1"

cat > /etc/systemd/system/selkies-desktop.service <<EOF
[Unit]
Description=XFCE desktop session for Selkies
After=selkies-xvfb.service
Requires=selkies-xvfb.service

[Service]
Environment=DISPLAY=$DISPLAY_NUM
Environment=HOME=/root
Environment=GTK_THEME=$GTK_THEME_NAME
# Firefox: software rendering (no GPU in Xvfb)
Environment=MOZ_WEBRENDER=0
Environment=LIBGL_ALWAYS_SOFTWARE=1
ExecStartPre=/usr/local/bin/selkies-wait-x $DNUM
$PULSE_LINE
ExecStart=$DBUS_CMD $STARTXFCE_BIN
Restart=always

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/selkies.service <<EOF
[Unit]
Description=Selkies web remote desktop
After=selkies-desktop.service
Requires=selkies-xvfb.service

[Service]
EnvironmentFile=$CERT_DIR/selkies.env
Environment=HOME=/root
WorkingDirectory=$INSTALL_DIR
ExecStartPre=/usr/local/bin/selkies-wait-x $DNUM wm
ExecStart=$INSTALL_DIR/bin/selkies --addr=0.0.0.0 --port=$PORT --enable_https=true --https_cert=$CERT_DIR/selkies.crt --https_key=$CERT_DIR/selkies.key
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable selkies-xvfb selkies-desktop selkies >/dev/null 2>&1
systemctl restart selkies-xvfb selkies-desktop selkies

echo "==> [9/9] Opening firewall port (ufw / firewalld, only if active)"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "$PORT"/tcp
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="$PORT"/tcp
  firewall-cmd --reload
fi

# Wait until the port is really listening (max ~20 s) instead of a fixed sleep 6
for _ in $(seq 1 40); do
  ss -tln 2>/dev/null | grep -q ":$PORT " && break
  sleep 0.5
done

echo
echo "---------------------------------------------------------------"
systemctl --no-pager --lines=0 status selkies-xvfb selkies-desktop selkies | grep -E "●|Active:" || true
echo "---------------------------------------------------------------"
ss -tlnp | grep ":$PORT" || echo "WARNING: nothing is listening on $PORT yet - check: journalctl -u selkies -n 50"
echo
echo "Done. Open:  https://$SERVER_IP:$PORT"
echo "Login:       $AUTH_USER / $AUTH_PASS"
echo "Distro:      $OS_ID $OS_VERSION_ID ($PM)"
echo "Theme:       $GTK_THEME_NAME (icons: $ICON_THEME_NAME, Thunar zoom: ${THUNAR_ZOOM}%)"
echo "Browser:     Firefox (dark UI; dark web pages: $([[ "$FIREFOX_DARK_PAGES" == "1" ]] && echo on || echo off))"
echo "(Accept the self-signed certificate warning: Advanced -> Proceed)"
echo "NOTE: if your cloud provider has its own firewall/security group, open TCP $PORT there too."
echo
echo "Useful commands:"
echo "  systemctl restart selkies selkies-desktop selkies-xvfb"
echo "  journalctl -u selkies -f"
