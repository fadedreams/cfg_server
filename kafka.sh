#!/usr/bin/env bash
# Install the latest Apache Kafka (KRaft mode) into ~/kafka_<scala>-<version>
# Works on Debian/Ubuntu (apt), Fedora/RHEL (dnf/yum), Arch (pacman), openSUSE (zypper).
# Usage:
#   bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg_server/main/kafka.sh?$(date +%s)")
# Optional env vars:
#   KAFKA_VERSION=4.3.1   pin a version instead of auto-detecting the latest
#   SCALA_VERSION=2.13    Scala build to download
set -euo pipefail

SCALA_VERSION="${SCALA_VERSION:-2.13}"
BASE_URL="https://downloads.apache.org/kafka"
ARCHIVE_URL="https://archive.apache.org/dist/kafka"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
err() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || err "Run as root or install sudo."
  SUDO="sudo"
fi

# --- dependencies (Kafka 4.x needs Java 17+) ---
java_ok() {
  command -v java >/dev/null 2>&1 || return 1
  local v
  v=$(java -version 2>&1 | awk -F\" '/version/ {print $2}' | cut -d. -f1)
  [ "${v:-0}" -ge 17 ]
}

install_deps() {
  if command -v apt-get >/dev/null 2>&1; then
    $SUDO apt-get update -y
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y wget curl tar
    java_ok || $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-21-jre-headless \
      || $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-17-jre-headless
  elif command -v dnf >/dev/null 2>&1; then
    $SUDO dnf install -y wget curl tar
    java_ok || $SUDO dnf install -y java-21-openjdk-headless || $SUDO dnf install -y java-17-openjdk-headless
  elif command -v yum >/dev/null 2>&1; then
    $SUDO yum install -y wget curl tar
    java_ok || $SUDO yum install -y java-21-openjdk-headless || $SUDO yum install -y java-17-openjdk-headless
  elif command -v pacman >/dev/null 2>&1; then
    $SUDO pacman -Sy --noconfirm --needed wget curl tar
    java_ok || $SUDO pacman -S --noconfirm --needed jre21-openjdk-headless \
      || $SUDO pacman -S --noconfirm --needed jre17-openjdk-headless
  elif command -v zypper >/dev/null 2>&1; then
    $SUDO zypper --non-interactive install wget curl tar
    java_ok || $SUDO zypper --non-interactive install java-21-openjdk-headless \
      || $SUDO zypper --non-interactive install java-17-openjdk-headless
  else
    err "Unsupported distro. Install wget, curl, tar and Java 17+ manually, then re-run."
  fi
}

log "Checking dependencies"
install_deps
java_ok || err "Java 17+ is required but was not found after install."

# --- detect latest version ---
if [ -z "${KAFKA_VERSION:-}" ]; then
  log "Detecting latest Kafka version"
  KAFKA_VERSION=$(curl -fsSL "$BASE_URL/" \
    | grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+/"' \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' \
    | sort -V | tail -1)
  [ -n "$KAFKA_VERSION" ] || err "Could not detect latest version; set KAFKA_VERSION=x.y.z"
fi

NAME="kafka_${SCALA_VERSION}-${KAFKA_VERSION}"
TGZ="${NAME}.tgz"
log "Installing Kafka ${KAFKA_VERSION}"

# --- download & extract ---
cd ~
if [ ! -f "$TGZ" ]; then
  wget -q --show-progress "$BASE_URL/${KAFKA_VERSION}/${TGZ}" \
    || wget -q --show-progress "$ARCHIVE_URL/${KAFKA_VERSION}/${TGZ}" \
    || err "Download failed for ${TGZ}"
fi
tar -xzf "$TGZ"

# stable symlink so paths don't change between upgrades
ln -sfn "$HOME/$NAME" "$HOME/kafka"
cd "$HOME/$NAME"

# --- format KRaft storage (first run only) ---
LOG_DIR="$HOME/kafka-logs"
CONF="config/server.properties"
sed -i "s|^log.dirs=.*|log.dirs=${LOG_DIR}|" "$CONF"

if [ ! -f "${LOG_DIR}/meta.properties" ]; then
  log "Formatting KRaft storage"
  CLUSTER_ID=$(bin/kafka-storage.sh random-uuid)
  bin/kafka-storage.sh format --standalone -t "$CLUSTER_ID" -c "$CONF"
fi

# --- PATH ---
RC="$HOME/.bashrc"
[ -n "${ZSH_VERSION:-}" ] || [ "$(basename "${SHELL:-bash}")" = "zsh" ] && RC="$HOME/.zshrc"
grep -qs 'kafka/bin' "$RC" || echo 'export PATH="$HOME/kafka/bin:$PATH"' >> "$RC"

log "Done. Kafka ${KAFKA_VERSION} is in ~/${NAME} (symlink: ~/kafka)"
cat <<EOF

Start the broker:
  ~/kafka/bin/kafka-server-start.sh ~/kafka/config/server.properties
  (or in background: ~/kafka/bin/kafka-server-start.sh -daemon ~/kafka/config/server.properties)

Quick test:
  ~/kafka/bin/kafka-topics.sh --create --topic test --bootstrap-server localhost:9092
EOF
