#!/usr/bin/env bash

set -euo pipefail

VERSION="$1"
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

CONTAINER_PROXY_NAME="valkey-benchmark-proxy"
CONTAINER_MASTER_NAME="valkey-benchmark-master"
CONTAINER_SLAVE1_NAME="valkey-benchmark-slave1"
CONTAINER_SLAVE2_NAME="valkey-benchmark-slave2"
NETWORK_NAME="valkey-benchmark-net"
DRYCC_VALKEY_PASSWORD="drycc-\$test-123"
VALKEY_IMAGE="${DEV_REGISTRY:?DEV_REGISTRY must be set by Woodpecker; no default is allowed}/drycc/valkey:${VERSION}"
CONTAINER_NAMES=("$CONTAINER_MASTER_NAME" "$CONTAINER_SLAVE1_NAME" "$CONTAINER_SLAVE2_NAME")
NODE_HOSTS=(drycc-valkey-0.drycc-valkey drycc-valkey-1.drycc-valkey drycc-valkey-2.drycc-valkey)
NODE_FQDNS=()
for node_host in "${NODE_HOSTS[@]}"; do
    NODE_FQDNS+=("${node_host}.testing.svc.cluster.local")
done
LOG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/valkey-haproxy-test.XXXXXX")
# shellcheck source=/dev/null
source "${ROOT_DIR}/_test/sentinel-replicas.sh"
SUBSCRIBE_PID=""

function dump-logs {
    local logfile
    for logfile in "${LOG_DIR}"/*.log; do
        if [[ -f "$logfile" ]]; then
            echo "----- ${logfile} (last 80 lines) -----"
            tail -n 80 "$logfile"
        fi
    done
}

function clean_before_exit {
    if [[ -n "$SUBSCRIBE_PID" ]] && kill -0 "$SUBSCRIBE_PID" >/dev/null 2>&1; then
        kill "$SUBSCRIBE_PID" >/dev/null 2>&1 || true
    fi
    clean-valkey
    rm -rf "$LOG_DIR"
}
trap clean_before_exit EXIT

function fail {
    echo "error: $*" >&2
    dump-logs
    exit 1
}

function ensure-network() {
    # Use a dedicated DNS-enabled bridge network so stable StatefulSet-style
    # names resolve to changing container IPs, as they do in Kubernetes.
    if ! podman network exists "$NETWORK_NAME" >/dev/null 2>&1; then
        podman network create --disable-dns=false "$NETWORK_NAME" >/dev/null
    fi
}

function start-sentinel() {
    local index="$1"
    local name="${CONTAINER_NAMES[$index]}"
    podman exec --env "DRYCC_VALKEY_SENTINEL=drycc-valkey" "$name" \
      init-stack valkey-start sentinel "${NODE_HOSTS[$index]}" >>"${LOG_DIR}/${name}-sentinel.log" 2>&1 &
}

function stop-sentinel() {
    local container="$1"
    # Keep the Valkey server and its replication link alive; only Sentinel
    # quorum is removed so the proxy readiness path is exercised without
    # forcing every replica through a run_id change and Sentinel reboot.
    # The runtime image does not ship pkill/pgrep; find the Sentinel process
    # through /proc. Valkey rewrites its process title to "valkey-server ...
    # [sentinel]", so match the Sentinel port and title, and never match self.
    podman exec "$container" bash -c '
        for proc in /proc/[0-9]*; do
            pid=${proc##*/}
            [[ "$pid" == "$$" ]] && continue
            cmdline=$(tr "\0" " " <"$proc/cmdline" 2>/dev/null) || continue
            case "$cmdline" in
                *valkey-server*26379*|*valkey-sentinel*|*"[sentinel]"*) kill -TERM "$pid" 2>/dev/null || true ;;
            esac
        done
    ' >/dev/null 2>&1 || true
    for ((i = 1; i <= 30; i += 1)); do
        if ! podman exec "$container" init-stack valkey-cli -p 26379 ping >/dev/null 2>&1; then
            return 0
        fi
        sleep 1s
    done
    fail "Sentinel in ${container} did not stop"
}

function run-valkey-node() {
    local index="$1"
    local name="${CONTAINER_NAMES[$index]}"
    podman run -d \
      --rm \
      --network "$NETWORK_NAME" \
      --network-alias drycc-valkey \
      --network-alias "${NODE_HOSTS[$index]}" \
      --network-alias "${NODE_FQDNS[$index]}" \
      --env "REDISCLI_AUTH=$DRYCC_VALKEY_PASSWORD" \
      --env "DRYCC_VALKEY_PASSWORD=$DRYCC_VALKEY_PASSWORD" \
      --env "DRYCC_VALKEY_REPLICAS=3" \
      --env "POD_NAMESPACE=testing" \
      --env "DRYCC_VALKEY_CLUSTER_DOMAIN=cluster.local" \
      --name "$name" \
      "$VALKEY_IMAGE" \
      sleep infinity >/dev/null

    podman exec --env "DRYCC_VALKEY_SENTINEL=drycc-valkey" "$name" \
      init-stack valkey-start server "${NODE_HOSTS[$index]}" >"${LOG_DIR}/${name}-server.log" 2>&1 &
    start-sentinel "$index"
}

function start-valkey-master() {
    run-valkey-node 0
}

function start-valkey-slave1() {
    run-valkey-node 1
}

function start-valkey-slave2() {
    run-valkey-node 2
}

function start-node-by-index() {
    case "$1" in
        0) start-valkey-master ;;
        1) start-valkey-slave1 ;;
        2) start-valkey-slave2 ;;
        *) fail "invalid node index $1" ;;
    esac
}

function start-valkey-proxy() {
    podman run -d \
      --rm \
      --network "$NETWORK_NAME" \
      --env "REDISCLI_AUTH=$DRYCC_VALKEY_PASSWORD" \
      --env "DRYCC_VALKEY_PASSWORD=$DRYCC_VALKEY_PASSWORD" \
      --env "DRYCC_VALKEY_REPLICAS=3" \
      --env "POD_NAMESPACE=testing" \
      --env "DRYCC_VALKEY_CLUSTER_DOMAIN=cluster.local" \
      --name "$CONTAINER_PROXY_NAME" \
      "$VALKEY_IMAGE" \
      sleep infinity >/dev/null

    podman exec --env "DRYCC_VALKEY_SENTINEL=drycc-valkey" "$CONTAINER_PROXY_NAME" \
      init-stack valkey-start proxy >"${LOG_DIR}/proxy.log" 2>&1 &
}

function clean-valkey() {
    {
        podman rm -f "$CONTAINER_PROXY_NAME"
        podman rm -f "$CONTAINER_SLAVE1_NAME"
        podman rm -f "$CONTAINER_SLAVE2_NAME"
        podman rm -f "$CONTAINER_MASTER_NAME"
        podman network rm -f "$NETWORK_NAME"
    } >>/dev/null 2>&1 || true
}

function normalize-cli-output() {
    sed '/^[[:space:]]*$/d' | tr -d '\r'
}

function get-master-info() {
    local source_container="$1"
    podman exec "$source_container" init-stack valkey-cli -p 26379 sentinel get-master-addr-by-name drycc |
      normalize-cli-output
}

function current-master-host() {
    get-master-info "$1" | sed -n '1p' | tr -d '\r'
}

function wait-for-initial-primary() {
    local sentinel_master=""
    for ((i = 1; i <= 120; i += 1)); do
        sentinel_master=$(current-master-host "$CONTAINER_MASTER_NAME" 2>/dev/null || true)
        if [[ "$sentinel_master" == "${NODE_HOSTS[0]}" ]] &&
          podman exec "$CONTAINER_MASTER_NAME" init-stack valkey-cli -p 6379 info replication 2>/dev/null |
            tr -d '\r' | grep -q '^role:master'; then
            return 0
        fi
        sleep 2s
    done
    return 1
}

function wait-for-proxy() {
    for ((i = 1; i <= 60; i += 1)); do
        if podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 ping 2>/dev/null | grep -q PONG; then
            return 0
        fi
        sleep 2s
    done
    return 1
}

function wait-for-proxy-unavailable() {
    for ((i = 1; i <= 30; i += 1)); do
        if ! podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 ping >/dev/null 2>&1; then
            return 0
        fi
        sleep 1s
    done
    return 1
}

function wait-for-quorum() {
    local source_container="$1"
    for ((i = 1; i <= 60; i += 1)); do
        if podman exec "$source_container" init-stack valkey-cli -p 26379 sentinel ckquorum drycc 2>/dev/null | grep -q '^OK'; then
            return 0
        fi
        sleep 2s
    done
    return 1
}

function wait-for-replication() {
    local source_container="$1"
    local master_info=()
    local healthy replication
    local index container
    for ((i = 1; i <= 60; i += 1)); do
        master_info=()
        mapfile -t master_info < <(get-master-info "$source_container")
        if [[ "${#master_info[@]}" -eq 2 ]]; then
            healthy=true
            # Valkey permits chained replication. Check every node's role and
            # link instead of requiring two direct children on the primary.
            for index in "${!CONTAINER_NAMES[@]}"; do
                container="${CONTAINER_NAMES[$index]}"
                replication=$(podman exec "$container" init-stack valkey-cli \
                  -p "${master_info[1]}" info replication 2>/dev/null | tr -d '\r' || true)
                if [[ "${NODE_HOSTS[$index]}" == "${master_info[0]}" ]]; then
                    if ! grep -q '^role:master' <<<"$replication"; then
                        healthy=false
                    fi
                elif ! grep -q '^role:slave' <<<"$replication" ||
                  ! grep -q '^master_link_status:up' <<<"$replication"; then
                    healthy=false
                fi
            done
            if [[ "$healthy" == true ]]; then
                return 0
            fi
        fi
        sleep 2s
    done
    return 1
}

function wait-for-node-topology() {
    local index="$1"
    local expected_master="$2"
    local container="${CONTAINER_NAMES[$index]}"
    local sentinel_master=""
    local replication=""
    for ((i = 1; i <= 60; i += 1)); do
        sentinel_master=$(current-master-host "$container" 2>/dev/null || true)
        replication=$(podman exec "$container" init-stack valkey-cli -p 6379 info replication 2>/dev/null | tr -d '\r' || true)
        if [[ -n "$sentinel_master" && "$sentinel_master" != "$expected_master" ]]; then
            echo "node ${index} created an independent monitor for ${sentinel_master}; expected ${expected_master}" >&2
            return 1
        fi
        if grep -q '^role:master' <<<"$replication"; then
            echo "node ${index} started as an un-replicated writable primary" >&2
            return 1
        fi
        if [[ "$sentinel_master" == "$expected_master" ]] &&
          grep -q '^role:slave' <<<"$replication" &&
          grep -q "^master_host:${expected_master}" <<<"$replication" &&
          grep -q '^master_link_status:up' <<<"$replication"; then
            return 0
        fi
        sleep 2s
    done
    echo "node ${index} did not rejoin primary ${expected_master}; Sentinel reports '${sentinel_master}'" >&2
    echo "$replication" >&2
    return 1
}

function assert-proxy-read-write() {
    local value="$1"
    local response
    response=$(podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 set haproxy-integration-key "$value" |
      normalize-cli-output)
    [[ "$response" == 'OK' ]] || fail "proxy SET returned '${response}'"
    response=$(podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 get haproxy-integration-key |
      normalize-cli-output)
    [[ "$response" == "$value" ]] || fail "proxy GET returned '${response}', expected '${value}'"
}

function proxy-run-id() {
    podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 info server |
      sed -n 's/^run_id:\([0-9a-f]*\).*/\1/p' | tr -d '\r'
}

function current-master-run-id() {
    local source_container="$1"
    local master_info=()
    mapfile -t master_info < <(get-master-info "$source_container")
    [[ "${#master_info[@]}" -eq 2 ]] || return 1
    podman exec "$source_container" init-stack valkey-cli \
      -h "${master_info[0]}" -p "${master_info[1]}" info server |
      sed -n 's/^run_id:\([0-9a-f]*\).*/\1/p' | tr -d '\r'
}

function assert-proxy-routes-current-master() {
    local proxy_id
    local master_id
    proxy_id=$(proxy-run-id)
    master_id=$(current-master-run-id "$CONTAINER_MASTER_NAME")
    [[ -n "$proxy_id" && -n "$master_id" && "$proxy_id" == "$master_id" ]] ||
      fail "proxy run_id '${proxy_id}' does not match Sentinel master run_id '${master_id}'"
}

# trigger-sentinel-failover <source-container> <expected-master>: request a
# controlled failover and wait for the master address to change. A successful
# SENTINEL FAILOVER reply only means the request was accepted; Sentinel can
# still abort during replica selection. If it aborts, re-check replica
# eligibility before requesting again within the bounded deadline.
function trigger-sentinel-failover() {
    local source_container="$1"
    local expected_master="$2"
    local deadline=$((SECONDS + 120))
    local response current_master state_rc
    while (( SECONDS < deadline )); do
        current_master=$(current-master-host "$source_container" 2>/dev/null || true)
        if [[ -n "$current_master" && "$current_master" != "$expected_master" ]]; then
            return 0
        fi
        state_rc=0
        sentinel-failover-state "$source_container" >/dev/null || state_rc=$?
        if (( state_rc == 0 )); then
            sleep 2s
            continue
        fi
        if (( state_rc == 2 )); then
            sleep 2s
            continue
        fi
        if ! sentinel-replicas-currently-ready "$source_container" "$expected_master"; then
            sleep 2s
            continue
        fi
        response=$(podman exec "$source_container" init-stack valkey-cli -p 26379 \
          SENTINEL FAILOVER drycc 2>&1 | normalize-cli-output)
        if [[ "$response" != 'OK' && "$response" != *NOGOODSLAVE* ]]; then
            printf 'unexpected SENTINEL FAILOVER reply: %s\n' "$response" >&2
            return 1
        fi
        sleep 2s
    done
    printf 'Sentinel failover did not complete for %s\n' "$expected_master" >&2
    return 1
}

function wait-for-subscriber() {
    local subscribers
    for ((i = 1; i <= 30; i += 1)); do
        if ! kill -0 "$SUBSCRIBE_PID" >/dev/null 2>&1; then
            return 1
        fi
        subscribers=$(podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 \
          PUBLISH haproxy-failover-test before-failover 2>/dev/null | normalize-cli-output || true)
        if [[ "$subscribers" == '1' ]]; then
            return 0
        fi
        sleep 1s
    done
    return 1
}

function wait-for-subscriber-exit() {
    for ((i = 1; i <= 30; i += 1)); do
        if ! kill -0 "$SUBSCRIBE_PID" >/dev/null 2>&1; then
            wait "$SUBSCRIBE_PID" || true
            SUBSCRIBE_PID=""
            return 0
        fi
        sleep 1s
    done
    return 1
}

clean-valkey
ensure-network
start-valkey-master

# Start the proxy before both replicas. It must remain alive with no initial
# majority and recover through health checks without a restart.
start-valkey-proxy
if ! haproxy_version=$(podman exec "$CONTAINER_PROXY_NAME" init-stack haproxy -vv 2>/dev/null); then
    fail "HAProxy is not installed in the image"
fi
grep -q 'HAProxy version 3.4.0' <<<"$haproxy_version" || fail "unexpected HAProxy version: ${haproxy_version}"
if podman exec "$CONTAINER_PROXY_NAME" init-stack bash -c 'command -v valkey-sentinel-proxy' >/dev/null 2>&1; then
    fail "valkey-sentinel-proxy is still installed"
fi
"${ROOT_DIR}/_test/proxy-start-test.sh" "$CONTAINER_PROXY_NAME" || fail "proxy startup error propagation checks failed"
"${ROOT_DIR}/_test/valkey-start-test.sh" "$CONTAINER_PROXY_NAME" || fail "valkey-start behavior checks failed"
"${ROOT_DIR}/_test/prestop-test.sh" "$CONTAINER_PROXY_NAME" || fail "preStop behavior checks failed"

# The chart uses ordered StatefulSet startup. Reproduce that guarantee instead
# of letting higher ordinals appear while ordinal zero is still proving that no
# established peers exist.
wait-for-initial-primary || fail "ordinal zero did not complete initial bootstrap"
start-valkey-slave1
start-valkey-slave2
wait-for-proxy || fail "HAProxy did not become ready after the Sentinels started"
wait-for-quorum "$CONTAINER_MASTER_NAME" || fail "Sentinel quorum did not become ready"
wait-for-replication "$CONTAINER_MASTER_NAME" || fail "initial replication did not become ready"
assert-proxy-read-write before-majority-loss
assert-proxy-routes-current-master
echo "HAProxy normal routing and authentication checks passed..."

echo "run valkey proxy benchmark..."
podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-benchmark -p 16379 -a "$DRYCC_VALKEY_PASSWORD"

echo "run valkey master benchmark..."
podman exec "$CONTAINER_MASTER_NAME" init-stack valkey-benchmark -a "$DRYCC_VALKEY_PASSWORD"

echo "check slave all keys..."
KEYS=$(podman exec "$CONTAINER_MASTER_NAME" bash -c 'init-stack valkey-cli KEYS "*"')
if [[ "${KEYS}" == "" ]]; then
    fail "there is no data from the database"
fi

# Stop only the non-master Sentinels. The Valkey master and every replica keep
# running, but two of three Sentinels are gone, so the mixed check must reject
# new proxy connections. Stopping only Sentinel keeps replica run_ids and their
# replication links stable for the controlled failover that follows.
old_master=$(current-master-host "$CONTAINER_MASTER_NAME")
master_index=""
for i in 0 1 2; do
    if [[ "${NODE_HOSTS[$i]}" == "$old_master" ]]; then
        master_index="$i"
    fi
done
[[ -n "$master_index" ]] || fail "cannot locate master ${old_master}"
stopped_indices=()
for i in 0 1 2; do
    if [[ "$i" -ne "$master_index" ]]; then
        stopped_indices+=("$i")
        stop-sentinel "${CONTAINER_NAMES[$i]}"
    fi
done
podman exec "${CONTAINER_NAMES[$master_index]}" init-stack valkey-cli \
  -h "${NODE_HOSTS[$master_index]}" -p 6379 ping | grep -q PONG ||
  fail "master unexpectedly became unavailable during the majority test"
wait-for-proxy-unavailable || fail "proxy still accepts new connections without a Sentinel majority"
echo "HAProxy rejects new connections without a Sentinel majority..."

for i in "${stopped_indices[@]}"; do
    start-sentinel "$i"
done
wait-for-proxy || fail "HAProxy did not recover after the Sentinel majority returned"
wait-for-quorum "$CONTAINER_MASTER_NAME" || fail "Sentinel quorum did not recover"
wait-for-replication "$CONTAINER_MASTER_NAME" || fail "replication did not recover"
assert-proxy-read-write after-majority-recovery
assert-proxy-routes-current-master
echo "HAProxy recovered automatically after the Sentinel majority returned..."

# Keep a real long-lived connection through the proxy. Demoting its backend
# must close it; a fresh client must then reach the new master.
podman exec "$CONTAINER_PROXY_NAME" init-stack valkey-cli -p 16379 \
  SUBSCRIBE haproxy-failover-test >"${LOG_DIR}/subscriber.log" 2>&1 &
SUBSCRIBE_PID=$!
wait-for-subscriber || fail "SUBSCRIBE connection did not become ready"

old_master=$(current-master-host "$CONTAINER_MASTER_NAME")
wait-for-sentinel-replicas "$CONTAINER_MASTER_NAME" "$old_master" \
  || fail "Sentinel did not report every expected replica promotable for $old_master before the controlled failover"
trigger-sentinel-failover "$CONTAINER_MASTER_NAME" "$old_master" \
  || fail "Sentinel master did not change"
wait-for-subscriber-exit || fail "existing proxy connection remained open after its master was demoted"
wait-for-proxy || fail "HAProxy did not recover after Sentinel failover"
assert-proxy-read-write after-failover
assert-proxy-routes-current-master
echo "HAProxy closed stale sessions and routed new clients to the new master..."

# Replace ordinal zero with empty /data after failover. Its own Sentinel cannot
# answer yet, so it must learn the promoted primary from the surviving peers.
failover_master=$(current-master-host "$CONTAINER_MASTER_NAME")
failover_master_index=""
for i in 1 2; do
    if [[ "${NODE_HOSTS[$i]}" == "$failover_master" ]]; then
        failover_master_index="$i"
    fi
done
[[ -n "$failover_master_index" ]] || fail "controlled failover did not promote a non-zero node: ${failover_master}"
podman rm -f "$CONTAINER_MASTER_NAME" >/dev/null
start-valkey-master
wait-for-node-topology 0 "$failover_master" ||
  fail "config-less ordinal-zero replacement did not recover the failover topology"
wait-for-quorum "$CONTAINER_MASTER_NAME" || fail "ordinal-zero Sentinel did not rejoin the existing quorum"
# Reproduce the chained topology observed on the amd64 CI runner: the other
# replica follows the replacement, which itself follows the promoted primary.
# Replication health must not require every replica to be a direct child.
other_replica_index=$((3 - failover_master_index))
podman exec "${CONTAINER_NAMES[$other_replica_index]}" init-stack valkey-cli \
  -p 6379 REPLICAOF "${NODE_HOSTS[0]}" 6379 | grep -q OK
wait-for-replication "$CONTAINER_MASTER_NAME" || fail "replication did not recover after ordinal-zero replacement"
assert-proxy-read-write after-ordinal-zero-replacement
assert-proxy-routes-current-master
echo "Config-less ordinal-zero replacement recovered the promoted primary..."

# Keep ordinal zero down and replace the other non-primary node. The remaining
# primary's Sentinel is an established peer, so the replacement must not create
# an independent self-monitor merely because ordinal zero is unavailable.
podman rm -f "$CONTAINER_MASTER_NAME" >/dev/null
podman rm -f "${CONTAINER_NAMES[$other_replica_index]}" >/dev/null
start-node-by-index "$other_replica_index"
wait-for-node-topology "$other_replica_index" "$failover_master" ||
  fail "config-less non-zero replacement self-monitored while ordinal zero was unavailable"
wait-for-quorum "${CONTAINER_NAMES[$failover_master_index]}" ||
  fail "non-zero replacement did not rejoin the surviving Sentinel"
start-valkey-master
wait-for-node-topology 0 "$failover_master" || fail "ordinal zero did not recover after the non-zero replacement"
wait-for-proxy || fail "HAProxy did not recover after config-less replacements"
wait-for-quorum "$CONTAINER_MASTER_NAME" || fail "Sentinel quorum did not recover after config-less replacements"
wait-for-replication "$CONTAINER_MASTER_NAME" || fail "replication did not recover after config-less replacements"
assert-proxy-read-write after-configless-replacements
assert-proxy-routes-current-master
echo "Config-less non-zero replacement joined an established peer without ordinal zero..."

for container in "$CONTAINER_MASTER_NAME" "$CONTAINER_SLAVE1_NAME" "$CONTAINER_SLAVE2_NAME"; do
    echo "check sentinel $container get master..."
    MASTER=$(get-master-info "$container")
    if [[ "${MASTER}" == "" ]]; then
        fail "unable to obtain master information from ${container}"
    fi
    echo "check sentinel $container get slaves..."
    SLAVES=$(podman exec "$container" init-stack valkey-cli -p 26379 sentinel replicas drycc)
    if [[ "${SLAVES}" == "" ]]; then
        fail "unable to obtain slaves information from ${container}"
    fi
done

"${ROOT_DIR}/_test/custom-auth-test.sh" "$VALKEY_IMAGE" || fail "custom username authentication checks failed"

echo "all test ok..."
