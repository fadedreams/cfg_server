#!/usr/bin/env bash
# Install Elasticsearch, Logstash and Kibana 8.x from Elastic's official package repo.
# Usage:
#   bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg_server/main/elk8.sh?$(date +%s)")
# Optional env vars:
#   ELK_MAJOR=8        major version line to track (installs the newest release in it)
#   ELK_VERSION=8.19.0 pin an exact version instead of "newest in ELK_MAJOR"
#   ES_HEAP=2g         JVM heap for Elasticsearch (default: auto-sized by Elasticsearch)
#   LS_HEAP=1g         JVM heap for Logstash (default: 1g)
#   ES_MEMLOCK=1       lock ES heap in RAM (bootstrap.memory_lock) to avoid swapping
#   KIBANA_PUBLIC=1    make Kibana listen on 0.0.0.0 instead of localhost only
#   SKIP_LOGSTASH=1    install only Elasticsearch + Kibana
#   SAVE_CREDS=0       do not write the elastic password to /root/elk-credentials.txt
set -Eeuo pipefail
trap 'printf "\033[1;31merror:\033[0m line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

ELK_MAJOR="${ELK_MAJOR:-8}"
ELK_VERSION="${ELK_VERSION:-}"
SAVE_CREDS="${SAVE_CREDS:-1}"
CREDS_FILE="/root/elk-credentials.txt"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || err "Run as root or install sudo."
  SUDO="sudo"
fi
command -v systemctl >/dev/null 2>&1 || err "systemd is required."

[[ "$ELK_MAJOR" =~ ^[0-9]+$ ]] || err "ELK_MAJOR must be a number (e.g. 8)."

# --- validate heap sizes early ---
heap_mb() {
  [[ "$1" =~ ^[0-9]+[gGmM]$ ]] || err "Heap must look like 512m or 2g (got '$1')."
  case "$1" in
    *[gG]) echo $(( ${1%[gG]} * 1024 )) ;;
    *)     echo "${1%[mM]}" ;;
  esac
}
if [ -n "${ES_HEAP:-}" ]; then
  mem_mb=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 ))
  heap=$(heap_mb "$ES_HEAP")
  [ "$heap" -le $(( mem_mb / 2 )) ] || warn "ES_HEAP (${ES_HEAP}) is more than 50% of RAM (${mem_mb}m); Elastic recommends <= 50%."
  [ "$heap" -le 31744 ] || warn "ES_HEAP above ~31g loses compressed object pointers; keep it at or below 31g."
fi
[ -z "${LS_HEAP:-}" ] || heap_mb "$LS_HEAP" >/dev/null

# --- package list (array, so versions and spacing stay safe) ---
PKGS=(elasticsearch kibana)
[ -z "${SKIP_LOGSTASH:-}" ] && PKGS=(elasticsearch logstash kibana)

# Logstash packages carry an epoch ("1:8.x.y-1"), so a plain pin would not match.
pin_apt() { if [ "$1" = logstash ]; then echo "logstash=1:${ELK_VERSION}-1"; else echo "$1=${ELK_VERSION}"; fi; }
pin_rpm() { if [ "$1" = logstash ]; then echo "logstash-1:${ELK_VERSION}-1"; else echo "$1-${ELK_VERSION}"; fi; }

# --- kernel tuning ---
log "Applying kernel settings"
$SUDO tee /etc/sysctl.d/99-elasticsearch.conf >/dev/null <<'EOF'
vm.max_map_count=262144
vm.swappiness=1
net.ipv4.tcp_retries2=5
EOF
$SUDO sysctl -q -p /etc/sysctl.d/99-elasticsearch.conf || warn "Could not apply all sysctl settings (container?)."

# --- add Elastic repo and install ---
if command -v apt-get >/dev/null 2>&1; then
  log "Adding Elastic ${ELK_MAJOR}.x apt repository"
  export DEBIAN_FRONTEND=noninteractive
  $SUDO apt-get update -qq
  $SUDO apt-get install -y -qq curl gpg apt-transport-https ca-certificates
  $SUDO mkdir -p /usr/share/keyrings
  curl -fsSL https://artifacts.elastic.co/GPG-KEY-elasticsearch \
    | $SUDO gpg --dearmor --yes -o /usr/share/keyrings/elastic-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/elastic-keyring.gpg] https://artifacts.elastic.co/packages/${ELK_MAJOR}.x/apt stable main" \
    | $SUDO tee "/etc/apt/sources.list.d/elastic-${ELK_MAJOR}.x.list" >/dev/null
  $SUDO apt-get update -qq
  INSTALL=("${PKGS[@]}")
  if [ -n "$ELK_VERSION" ]; then
    INSTALL=(); for p in "${PKGS[@]}"; do INSTALL+=("$(pin_apt "$p")"); done
  fi
  log "Installing: ${INSTALL[*]}"
  $SUDO apt-get install -y "${INSTALL[@]}"
elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
  PM=$(command -v dnf || command -v yum)
  log "Adding Elastic ${ELK_MAJOR}.x yum repository"
  $SUDO rpm --import https://artifacts.elastic.co/GPG-KEY-elasticsearch
  $SUDO tee "/etc/yum.repos.d/elastic-${ELK_MAJOR}.x.repo" >/dev/null <<EOF
[elastic-${ELK_MAJOR}.x]
name=Elastic repository for ${ELK_MAJOR}.x packages
baseurl=https://artifacts.elastic.co/packages/${ELK_MAJOR}.x/yum
gpgcheck=1
gpgkey=https://artifacts.elastic.co/GPG-KEY-elasticsearch
enabled=1
autorefresh=1
type=rpm-md
EOF
  INSTALL=("${PKGS[@]}")
  if [ -n "$ELK_VERSION" ]; then
    INSTALL=(); for p in "${PKGS[@]}"; do INSTALL+=("$(pin_rpm "$p")"); done
  fi
  log "Installing: ${INSTALL[*]}"
  $SUDO "$PM" install -y "${INSTALL[@]}"
else
  err "Unsupported package manager (need apt, dnf or yum)."
fi

# --- optional heap sizes ---
if [ -n "${ES_HEAP:-}" ]; then
  log "Setting Elasticsearch heap to ${ES_HEAP}"
  printf -- "-Xms%s\n-Xmx%s\n" "$ES_HEAP" "$ES_HEAP" \
    | $SUDO tee /etc/elasticsearch/jvm.options.d/heap.options >/dev/null
  $SUDO chown root:elasticsearch /etc/elasticsearch/jvm.options.d/heap.options
  $SUDO chmod 640 /etc/elasticsearch/jvm.options.d/heap.options
fi
if [ -z "${SKIP_LOGSTASH:-}" ] && [ -n "${LS_HEAP:-}" ]; then
  log "Setting Logstash heap to ${LS_HEAP}"
  $SUDO sed -i -E "s/^-Xms.*/-Xms${LS_HEAP}/; s/^-Xmx.*/-Xmx${LS_HEAP}/" /etc/logstash/jvm.options
fi

# --- optional memory lock (no swapping of the heap) ---
if [ -n "${ES_MEMLOCK:-}" ]; then
  log "Enabling bootstrap.memory_lock"
  grep -q '^bootstrap.memory_lock:' /etc/elasticsearch/elasticsearch.yml \
    || echo 'bootstrap.memory_lock: true' | $SUDO tee -a /etc/elasticsearch/elasticsearch.yml >/dev/null
  $SUDO mkdir -p /etc/systemd/system/elasticsearch.service.d
  printf '[Service]\nLimitMEMLOCK=infinity\n' \
    | $SUDO tee /etc/systemd/system/elasticsearch.service.d/override.conf >/dev/null
fi

# --- optional public Kibana ---
if [ -n "${KIBANA_PUBLIC:-}" ]; then
  log "Kibana will listen on 0.0.0.0:5601"
  grep -q '^server.host:' /etc/kibana/kibana.yml \
    || echo 'server.host: "0.0.0.0"' | $SUDO tee -a /etc/kibana/kibana.yml >/dev/null
fi

# --- start Elasticsearch ---
log "Starting Elasticsearch"
$SUDO systemctl daemon-reload
$SUDO systemctl enable --now elasticsearch

log "Waiting for Elasticsearch to come up (up to ~2 min)"
code=""
for _ in $(seq 1 60); do
  code=$(curl -sk --max-time 3 -o /dev/null -w '%{http_code}' https://localhost:9200 || true)
  if [ "$code" = "401" ] || [ "$code" = "200" ]; then break; fi
  sleep 2
done
if [ "$code" != "401" ] && [ "$code" != "200" ]; then
  err "Elasticsearch did not start; check: journalctl -u elasticsearch"
fi

# --- credentials + Kibana enrollment (skipped on re-run so the password is not reset) ---
ELASTIC_PW=""
if grep -q '^elasticsearch.hosts:' /etc/kibana/kibana.yml 2>/dev/null; then
  warn "Kibana is already enrolled; keeping the existing elastic password."
else
  ELASTIC_PW=$($SUDO /usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic -a -b -s)
  KB_TOKEN=$($SUDO /usr/share/elasticsearch/bin/elasticsearch-create-enrollment-token -s kibana)
  log "Enrolling Kibana"
  $SUDO /usr/share/kibana/bin/kibana-setup --enrollment-token "$KB_TOKEN"
  $SUDO chown root:kibana /etc/kibana/kibana.yml
  $SUDO chmod 660 /etc/kibana/kibana.yml
fi

# --- Kibana encryption keys (silences startup warnings, keeps saved objects/alerts stable) ---
if ! grep -q '^xpack.encryptedSavedObjects.encryptionKey' /etc/kibana/kibana.yml; then
  log "Generating Kibana encryption keys"
  $SUDO /usr/share/kibana/bin/kibana-encryption-keys generate -q --force \
    | $SUDO tee -a /etc/kibana/kibana.yml >/dev/null \
    || warn "Could not generate Kibana encryption keys."
fi

log "Starting Kibana"
$SUDO systemctl enable --now kibana

# --- Logstash ---
if [ -z "${SKIP_LOGSTASH:-}" ]; then
  # Give Logstash the cluster CA so pipelines can use ssl_certificate_authorities.
  $SUDO install -d -o logstash -g logstash -m 755 /etc/logstash/certs
  $SUDO install -o logstash -g logstash -m 644 /etc/elasticsearch/certs/http_ca.crt /etc/logstash/certs/http_ca.crt
  $SUDO systemctl enable logstash
  warn "Logstash is enabled but not started: add a pipeline in /etc/logstash/conf.d/*.conf first (CA: /etc/logstash/certs/http_ca.crt), then: sudo systemctl start logstash"
fi

# --- wait for Kibana (best effort) ---
log "Waiting for Kibana (up to ~90s)"
kb=""
for _ in $(seq 1 45); do
  kb=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' http://localhost:5601/api/status || true)
  [ -n "$kb" ] && [ "$kb" != "000" ] && break
  sleep 2
done
{ [ -n "$kb" ] && [ "$kb" != "000" ]; } || warn "Kibana not answering yet; check: journalctl -u kibana"

log "Done."
if [ -n "$ELASTIC_PW" ]; then
  if [ "$SAVE_CREDS" != "0" ]; then
    ( umask 077; printf 'user: elastic\npassword: %s\n' "$ELASTIC_PW" | $SUDO tee "$CREDS_FILE" >/dev/null )
    $SUDO chmod 600 "$CREDS_FILE"
    PW_NOTE="Saved (root only) to ${CREDS_FILE}"
  else
    PW_NOTE="Save the password now; it isn't stored anywhere."
  fi
else
  ELASTIC_PW="(unchanged - already set up)"
  PW_NOTE="Reset with: sudo /usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic -i"
fi

cat <<EOF

Elasticsearch : https://localhost:9200   (user: elastic)
Password      : ${ELASTIC_PW}
                ${PW_NOTE}
Kibana        : http://localhost:5601    (log in with the elastic user)

Test: curl --cacert /etc/elasticsearch/certs/http_ca.crt -u elastic:'<password>' https://localhost:9200

Remote access to Kibana: re-run with KIBANA_PUBLIC=1, or put a reverse proxy (TLS) in front.
Open ports 5601 (and 9200 only if you really need it) in your firewall.
EOF
