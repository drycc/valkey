#!/usr/bin/env bash

set -euo pipefail

is_dns_label() {
    local value="$1"
    (( ${#value} >= 1 && ${#value} <= 63 )) || return 1
    [[ "$value" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
}

is_dns_subdomain() {
    local value="$1"
    local label
    local -a labels
    (( ${#value} >= 1 && ${#value} <= 253 )) || return 1
    [[ "$value" != .* && "$value" != *. && "$value" != *..* ]] || return 1
    IFS='.' read -r -a labels <<<"$value"
    for label in "${labels[@]}"; do
        is_dns_label "$label" || return 1
    done
}

is_port() {
    local value="$1"
    [[ "$value" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$value >= 1 && 10#$value <= 65535 ))
}

output_file="${1:-}"
replicas="${DRYCC_VALKEY_REPLICAS:-}"
namespace="${POD_NAMESPACE:-}"
cluster_domain="${DRYCC_VALKEY_CLUSTER_DOMAIN:-cluster.local}"
server_port="${SERVER_PORT:-6379}"
sentinel_port="${SENTINEL_PORT:-26379}"

if [[ -z "$output_file" ]]; then
    echo "Usage: haproxy-config.sh <output-file>" >&2
    exit 1
fi
if ! [[ "$replicas" =~ ^[1-9][0-9]*$ ]]; then
    echo "DRYCC_VALKEY_REPLICAS must be a positive integer" >&2
    exit 1
fi
if [[ -z "${DRYCC_VALKEY_PASSWORD:-}" ]]; then
    echo "DRYCC_VALKEY_PASSWORD cannot be empty" >&2
    exit 1
fi
if [[ -z "$namespace" ]]; then
    echo "POD_NAMESPACE cannot be empty" >&2
    exit 1
fi
if [[ -z "$cluster_domain" ]]; then
    echo "DRYCC_VALKEY_CLUSTER_DOMAIN cannot be empty" >&2
    exit 1
fi
if ! is_dns_label "$namespace"; then
    echo "POD_NAMESPACE must be a valid Kubernetes DNS label" >&2
    exit 1
fi
if ! is_dns_subdomain "$cluster_domain"; then
    echo "DRYCC_VALKEY_CLUSTER_DOMAIN must be a valid DNS subdomain" >&2
    exit 1
fi
if ! is_port "$server_port"; then
    echo "SERVER_PORT must be a decimal port between 1 and 65535" >&2
    exit 1
fi
if ! is_port "$sentinel_port"; then
    echo "SENTINEL_PORT must be a decimal port between 1 and 65535" >&2
    exit 1
fi

majority=$((replicas / 2 + 1))
mkdir -p "$(dirname "$output_file")"
umask 077
: >"$output_file"

cat >>"$output_file" <<'EOF'
global
  log stdout format raw local0
  maxconn 4096

resolvers kubernetes
  parse-resolv-conf
  hold valid 1s
  hold nx 1s
  hold other 1s
  hold refused 1s
  hold timeout 1s

defaults
  log global
  mode tcp
  option tcplog
  retries 3
  timeout connect 5s
  timeout client 1m
  timeout server 1m
  timeout tunnel 24d
  option clitcpka
  option srvtcpka

frontend valkey_write
  bind *:16379
  default_backend valkey_master

frontend health
  bind *:8404
  mode http
  monitor-uri /healthz
  option dontlog-normal

backend valkey_master
EOF

for ((i = 0; i < replicas; i += 1)); do
    server_name="drycc-valkey-${i}"
    node="${server_name}.drycc-valkey"
    printf '  use-server %s if { srv_is_up(valkey_master/%s) } { nbsrv(sentinel_master_%d) ge %d }' \
        "$server_name" "$server_name" "$i" "$majority" >>"$output_file"
    for ((j = 0; j < replicas; j += 1)); do
        if [[ "$j" -ne "$i" ]]; then
            printf ' { nbsrv(sentinel_master_%d) lt %d }' "$j" "$majority" >>"$output_file"
        fi
    done
    printf '\n' >>"$output_file"
done

cat >>"$output_file" <<'EOF'
  option tcp-check
  tcp-check connect
  tcp-check send AUTH\ "${DRYCC_VALKEY_USERNAME}"\ "${DRYCC_VALKEY_PASSWORD}"\r\n
  tcp-check expect string +OK
  tcp-check send info\ replication\r\n
  tcp-check send QUIT\r\n
  tcp-check expect string role:master
  tcp-check expect string +OK
  timeout check 5s
  default-server weight 0 check inter 2s fall 1 rise 1 init-addr last,libc,none init-state down resolvers kubernetes on-marked-down shutdown-sessions
EOF

for ((i = 0; i < replicas; i += 1)); do
    server_name="drycc-valkey-${i}"
    node="${server_name}.drycc-valkey"
    fqdn="${node}.${namespace}.svc.${cluster_domain}"
    printf '  server %s %s:%s\n' "$server_name" "$fqdn" "$server_port" >>"$output_file"
done

for ((i = 0; i < replicas; i += 1)); do
    node="drycc-valkey-${i}.drycc-valkey"
    cat >>"$output_file" <<EOF

backend sentinel_master_${i}
  option tcp-check
  tcp-check connect
  tcp-check send AUTH\\ "\${DRYCC_VALKEY_USERNAME}"\\ "\${DRYCC_VALKEY_PASSWORD}"\\r\\n
  tcp-check expect string +OK
  tcp-check send SENTINEL\\ get-master-addr-by-name\\ drycc\\r\\n
  tcp-check expect rstring (\\r\\n[0-9]+\\r\\n|[*]-1\\r\\n|\\r\\n-)
  tcp-check expect min-recv 1 string ${node}\\r\\n
  timeout check 5s
  default-server check inter 2s fall 1 rise 1 init-addr last,libc,none init-state down resolvers kubernetes
EOF
    for ((j = 0; j < replicas; j += 1)); do
        sentinel_server_name="drycc-valkey-${j}"
        sentinel="${sentinel_server_name}.drycc-valkey"
        fqdn="${sentinel}.${namespace}.svc.${cluster_domain}"
        printf '  server %s %s:%s\n' "$sentinel_server_name" "$fqdn" "$sentinel_port" >>"$output_file"
    done
done
