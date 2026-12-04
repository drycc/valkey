#!/usr/bin/env bash

set -euo pipefail

VALKEY_IMAGE="${1:?valkey image is required}"
NETWORK_NAME="valkey-custom-auth-net"
NODE_NAME="valkey-custom-auth-node"
PROXY_NAME="valkey-custom-auth-proxy"
NODE_HOST="drycc-valkey-0.drycc-valkey"
NODE_FQDN="${NODE_HOST}.testing.svc.cluster.local"
USERNAME="alice"
PASSWORD="custom-\$pass-123"
LOG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/valkey-custom-auth-test.XXXXXX")
BACKGROUND_PIDS=()

function dump-logs {
  local logfile
  for logfile in "${LOG_DIR}"/*.log; do
    if [[ -f "$logfile" ]]; then
      echo "----- ${logfile} (last 60 lines) -----"
      tail -n 60 "$logfile"
    fi
  done
}

function clean-custom-auth {
  local pid
  for pid in "${BACKGROUND_PIDS[@]}"; do
    kill "$pid" >/dev/null 2>&1 || true
  done
  podman kill "$PROXY_NAME" "$NODE_NAME" >/dev/null 2>&1 || true
  podman network rm -f "$NETWORK_NAME" >/dev/null 2>&1 || true
  rm -rf "$LOG_DIR"
}
trap clean-custom-auth EXIT

function fail {
  echo "error: $*" >&2
  dump-logs
  exit 1
}

function node-cli {
  podman exec "$NODE_NAME" init-stack valkey-cli \
    --user "$USERNAME" --pass "$PASSWORD" --no-auth-warning "$@"
}

function proxy-cli {
  podman exec "$PROXY_NAME" init-stack valkey-cli \
    --user "$USERNAME" --pass "$PASSWORD" --no-auth-warning "$@"
}

function normalize-cli-output {
  sed '/^[[:space:]]*$/d' | tr -d '\r'
}

clean-custom-auth
mkdir -p "$LOG_DIR"
podman network create --disable-dns=false "$NETWORK_NAME" >/dev/null

podman run -d \
  --rm \
  --network "$NETWORK_NAME" \
  --network-alias "$NODE_HOST" \
  --network-alias "$NODE_FQDN" \
  --env "DRYCC_VALKEY_PASSWORD=$PASSWORD" \
  --env "DRYCC_VALKEY_USERNAME=$USERNAME" \
  --name "$NODE_NAME" \
  "$VALKEY_IMAGE" \
  sleep infinity >/dev/null

podman exec --env "DRYCC_VALKEY_SENTINEL=$NODE_HOST" "$NODE_NAME" \
  init-stack valkey-start server "$NODE_HOST" >"${LOG_DIR}/server.log" 2>&1 &
BACKGROUND_PIDS+=("$!")
podman exec --env "DRYCC_VALKEY_SENTINEL=$NODE_HOST" "$NODE_NAME" \
  init-stack valkey-start sentinel "$NODE_HOST" >"${LOG_DIR}/sentinel.log" 2>&1 &
BACKGROUND_PIDS+=("$!")

# The custom ACL user is appended after the first master answer, so wait for the
# line itself instead of the config file existing.
for ((i = 1; i <= 45; i += 1)); do
  if podman exec "$NODE_NAME" grep -q "^user ${USERNAME} on >" /data/server/valkey.conf 2>/dev/null; then
    break
  fi
  if [[ "$i" -eq 45 ]]; then
    fail "custom ACL user was not written to valkey.conf"
  fi
  sleep 2s
done
echo "custom ACL user is written to the server config..."

for ((i = 1; i <= 45; i += 1)); do
  if node-cli -p 6379 ping 2>/dev/null | grep -q PONG; then
    break
  fi
  if [[ "$i" -eq 45 ]]; then
    fail "custom user could not authenticate to the Valkey server"
  fi
  sleep 2s
done
echo "custom user authenticates to the Valkey server..."

# The default user keeps working with the same password (existing clients).
podman exec "$NODE_NAME" init-stack valkey-cli -a "$PASSWORD" --no-auth-warning -p 6379 ping |
  grep -q PONG || fail "default user no longer authenticates"
echo "default user remains backward compatible..."

response=$(podman exec "$NODE_NAME" init-stack valkey-cli -p 6379 ping 2>&1 || true)
[[ "$response" == *NOAUTH* ]] || fail "unauthenticated access was not rejected: ${response}"
echo "unauthenticated access is still rejected..."

master_info=$(node-cli -p 26379 sentinel get-master-addr-by-name drycc | normalize-cli-output)
[[ "$(sed -n '1p' <<<"$master_info")" == "$NODE_HOST" ]] ||
  fail "Sentinel did not answer the custom user with the expected master: ${master_info}"
echo "custom user authenticates to Sentinel and reads the master address..."

# Sentinel rewrites its config at runtime and quotes the username.
podman exec "$NODE_NAME" grep -qE "^sentinel auth-user drycc \"?${USERNAME}\"?" /data/sentinel/valkey-sentinel.conf ||
  fail "sentinel auth-user was not written to the Sentinel config"
echo "Sentinel uses the custom user to monitor the master..."

podman run -d \
  --rm \
  --network "$NETWORK_NAME" \
  --env "DRYCC_VALKEY_PASSWORD=$PASSWORD" \
  --env "DRYCC_VALKEY_USERNAME=$USERNAME" \
  --env "DRYCC_VALKEY_REPLICAS=1" \
  --env "POD_NAMESPACE=testing" \
  --env "DRYCC_VALKEY_CLUSTER_DOMAIN=cluster.local" \
  --name "$PROXY_NAME" \
  "$VALKEY_IMAGE" \
  sleep infinity >/dev/null

podman exec --env "DRYCC_VALKEY_SENTINEL=$NODE_HOST" "$PROXY_NAME" \
  init-stack valkey-start proxy >"${LOG_DIR}/proxy.log" 2>&1 &
BACKGROUND_PIDS+=("$!")

for ((i = 1; i <= 45; i += 1)); do
  if proxy-cli -p 16379 ping 2>/dev/null | grep -q PONG; then
    break
  fi
  if [[ "$i" -eq 45 ]]; then
    fail "HAProxy did not become available with the custom user"
  fi
  sleep 2s
done

[[ "$(proxy-cli -p 16379 set custom-auth-key custom-value | normalize-cli-output)" == 'OK' ]] ||
  fail "proxy SET with custom user failed"
[[ "$(proxy-cli -p 16379 get custom-auth-key | normalize-cli-output)" == 'custom-value' ]] ||
  fail "proxy GET with custom user failed"
echo "HAProxy health checks and client traffic work with the custom user..."

podman exec -d \
  --env "REDIS_USER=$USERNAME" \
  --env "REDIS_PASSWORD=$PASSWORD" \
  "$NODE_NAME" init-stack redis_exporter

metrics=""
for ((i = 1; i <= 30; i += 1)); do
  metrics=$(podman exec "$NODE_NAME" bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/9121 && printf "GET /metrics HTTP/1.0\r\n\r\n" >&3 && timeout 10 cat <&3' 2>/dev/null || true)
  if grep -q 'redis_up 1' <<<"$metrics"; then
    break
  fi
  if [[ "$i" -eq 30 ]]; then
    fail "redis_exporter did not scrape the server with the custom user"
  fi
  sleep 2s
done
echo "redis_exporter scrapes the server with the custom user..."

echo "all custom auth tests ok..."
