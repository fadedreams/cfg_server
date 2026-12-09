#!/usr/bin/env bash
# Install Elasticsearch, Logstash and Kibana from Elastic's official package repo.
# Usage:
#   bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg_server/main/elk.sh?$(date +%s)")
# Optional env vars:
#   ELK_MAJOR=9        major version line to track (installs the newest release in it)
#   ES_HEAP=2g         JVM heap for Elasticsearch (default: auto-sized by Elasticsearch)
#   KIBANA_PUBLIC=1    make Kibana listen on 0.0.0.0 instead of localhost only
#   SKIP_LOGSTASH=1    install only Elasticsearch + Kibana
set -euo pipefail

ELK_MAJOR="${ELK_MAJOR:-9}"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"

PKGS="elasticsearch kibana"
[ -z "${SKIP_LOGSTASH:-}" ] && PKGS="elasticsearch logstash kibana"

# --- kernel setting required by Elasticsearch ---
log "Setting vm.max_map_count"
echo 'vm.max_map_count=262144' | $SUDO tee /etc/sysctl.d/99-elasticsearch.conf >/dev/null
$SUDO sysctl -q -p /etc/sysctl.d/99-elasticsearch.conf || true

# --- add Elastic repo and install ---
if command -v apt-get >/dev/null 2>&1; then
  log "Adding Elastic ${ELK_MAJOR}.x apt repository"
  $SUDO apt-get update -y
  $SUDO apt-get install -y curl gpg apt-transport-https ca-certificates
  curl -fsSL https://artifacts.elastic.co/GPG-KEY-elasticsearch \
    | $SUDO gpg --dearmor --yes -o /usr/share/keyrings/elastic-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/elastic-keyring.gpg] https://artifacts.elastic.co/packages/${ELK_MAJOR}.x/apt stable main" \
    | $SUDO tee /etc/apt/sources.list.d/elastic-${ELK_MAJOR}.x.list >/dev/null
  $SUDO apt-get update -y
  log "Installing: $PKGS"
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y $PKGS
elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
  PM=$(command -v dnf || command -v yum)
  log "Adding Elastic ${ELK_MAJOR}.x yum repository"
  $SUDO rpm --import https://artifacts.elastic.co/GPG-KEY-elasticsearch
  $SUDO tee /etc/yum.repos.d/elastic-${ELK_MAJOR}.x.repo >/dev/null <<EOF
[elastic-${ELK_MAJOR}.x]
name=Elastic repository for ${ELK_MAJOR}.x packages
baseurl=https://artifacts.elastic.co/packages/${ELK_MAJOR}.x/yum
gpgcheck=1
gpgkey=https://artifacts.elastic.co/GPG-KEY-elasticsearch
enabled=1
autorefresh=1
type=rpm-md
EOF
  log "Installing: $PKGS"
  $SUDO "$PM" install -y $PKGS
else
  err "Unsupported package manager (need apt, dnf or yum)."
fi

# --- optional heap size ---
if [ -n "${ES_HEAP:-}" ]; then
  log "Setting Elasticsearch heap to ${ES_HEAP}"
  printf -- "-Xms%s\n-Xmx%s\n" "$ES_HEAP" "$ES_HEAP" \
    | $SUDO tee /etc/elasticsearch/jvm.options.d/heap.options >/dev/null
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
for _ in $(seq 1 60); do
  code=$(curl -sk -o /dev/null -w '%{http_code}' https://localhost:9200 || true)
  [ "$code" = "401" ] || [ "$code" = "200" ] && break
  sleep 2
done
[ "$code" = "401" ] || [ "$code" = "200" ] || err "Elasticsearch did not start; check: journalctl -u elasticsearch"

# --- credentials + Kibana enrollment ---
ELASTIC_PW=$($SUDO /usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic -a -b -s)
KB_TOKEN=$($SUDO /usr/share/elasticsearch/bin/elasticsearch-create-enrollment-token -s kibana)

log "Enrolling and starting Kibana"
$SUDO /usr/share/kibana/bin/kibana-setup --enrollment-token "$KB_TOKEN"
$SUDO systemctl enable --now kibana

# --- Logstash ---
if [ -z "${SKIP_LOGSTASH:-}" ]; then
  $SUDO systemctl enable logstash
  warn "Logstash is enabled but not started: add a pipeline in /etc/logstash/conf.d/*.conf first, then: sudo systemctl start logstash"
fi

log "Done."
cat <<EOF

Elasticsearch : https://localhost:9200   (user: elastic)
Password      : ${ELASTIC_PW}
Kibana        : http://localhost:5601    (log in with the elastic user)

Save the password now; it isn't stored anywhere.
Test: curl -k -u elastic:'<password>' https://localhost:9200

Remote access to Kibana: re-run with KIBANA_PUBLIC=1, or put a reverse proxy in front.
Open ports 5601 (and 9200 only if you really need it) in your firewall.
EOF
