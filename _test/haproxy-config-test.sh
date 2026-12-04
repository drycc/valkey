#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CONFIG_SCRIPT="${ROOT_DIR}/rootfs/scripts/haproxy-config.sh"
TEST_PASSWORD="drycc-\$test-123"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/haproxy-config-test.XXXXXX")
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local file="$1"
    local expected="$2"
    grep -F -- "$expected" "$file" >/dev/null || fail "${file} does not contain: ${expected}"
}

assert_not_contains() {
    local file="$1"
    local unexpected="$2"
    if grep -F -- "$unexpected" "$file" >/dev/null; then
        fail "${file} unexpectedly contains: ${unexpected}"
    fi
}

assert_count() {
    local file="$1"
    local expected="$2"
    local wanted="$3"
    local actual
    actual=$(grep -F -c -- "$expected" "$file" || true)
    [[ "$actual" == "$wanted" ]] || fail "${file} contains ${actual} occurrences of '${expected}', expected ${wanted}"
}

generate_config_with_overrides() {
    local replicas="$1"
    local namespace="$2"
    local cluster_domain="$3"
    local server_port="$4"
    local sentinel_port="$5"
    local output="$6"
    env \
        DRYCC_VALKEY_REPLICAS="$replicas" \
        DRYCC_VALKEY_PASSWORD="$TEST_PASSWORD" \
        DRYCC_VALKEY_USERNAME=default \
        POD_NAMESPACE="$namespace" \
        DRYCC_VALKEY_CLUSTER_DOMAIN="$cluster_domain" \
        SERVER_PORT="$server_port" \
        SENTINEL_PORT="$sentinel_port" \
        "$CONFIG_SCRIPT" "$output"
}

generate_config() {
    generate_config_with_overrides "$1" testing cluster.local 6379 26379 "$2"
}

[[ -x "$CONFIG_SCRIPT" ]] || fail "configuration generator is missing or not executable: ${CONFIG_SCRIPT}"

config_three="${TMP_DIR}/three/haproxy.cfg"
generate_config 3 "$config_three"
assert_count "$config_three" 'use-server drycc-valkey-' 3
assert_count "$config_three" 'backend sentinel_master_' 3
assert_count "$config_three" '  server drycc-valkey-' 12
for i in 0 1 2; do
    assert_contains "$config_three" "server drycc-valkey-${i} drycc-valkey-${i}.drycc-valkey.testing.svc.cluster.local:6379"
    assert_contains "$config_three" "tcp-check expect min-recv 1 string drycc-valkey-${i}.drycc-valkey\\r\\n"
done
assert_contains "$config_three" 'use-server drycc-valkey-0 if { srv_is_up(valkey_master/drycc-valkey-0) } { nbsrv(sentinel_master_0) ge 2 } { nbsrv(sentinel_master_1) lt 2 } { nbsrv(sentinel_master_2) lt 2 }'
assert_contains "$config_three" 'bind *:16379'
assert_contains "$config_three" 'bind *:8404'
assert_contains "$config_three" 'monitor-uri /healthz'
assert_contains "$config_three" 'role:master'
assert_contains "$config_three" 'init-state down'
assert_contains "$config_three" 'on-marked-down shutdown-sessions'
assert_contains "$config_three" 'timeout tunnel 24d'
assert_contains "$config_three" "\${DRYCC_VALKEY_PASSWORD}"
assert_contains "$config_three" "tcp-check send AUTH\\ \"\${DRYCC_VALKEY_USERNAME}\"\\ \"\${DRYCC_VALKEY_PASSWORD}\"\\r\\n"
assert_count "$config_three" "\${DRYCC_VALKEY_USERNAME}" 4
assert_not_contains "$config_three" "$TEST_PASSWORD"
[[ "$(stat -c '%a' "$config_three")" == '600' ]] || fail "configuration mode is not 0600"
printf 'PASS: three replicas generate unique-majority routing without plaintext credentials\n'

config_four="${TMP_DIR}/four/haproxy.cfg"
generate_config 4 "$config_four"
assert_count "$config_four" 'use-server drycc-valkey-' 4
assert_count "$config_four" 'backend sentinel_master_' 4
assert_count "$config_four" '  server drycc-valkey-' 20
assert_contains "$config_four" 'nbsrv(sentinel_master_0) ge 3'
assert_count "$config_four" "\${DRYCC_VALKEY_USERNAME}" 5
assert_not_contains "$config_four" 'drycc-valkey-4'
printf 'PASS: four replicas require three Sentinel votes\n'

for invalid in 0 -1 '' abc 1.5; do
    invalid_output="${TMP_DIR}/invalid-${invalid:-empty}.cfg"
    if generate_config "$invalid" "$invalid_output" >/dev/null 2>&1; then
        fail "invalid replica count '${invalid}' was accepted"
    fi
done
printf 'PASS: invalid replica counts are rejected\n'

if env \
    DRYCC_VALKEY_REPLICAS=3 \
    DRYCC_VALKEY_PASSWORD= \
    POD_NAMESPACE=testing \
    DRYCC_VALKEY_CLUSTER_DOMAIN=cluster.local \
    "$CONFIG_SCRIPT" "${TMP_DIR}/missing-password.cfg" >/dev/null 2>&1; then
    fail 'empty password was accepted'
fi
if env \
    DRYCC_VALKEY_REPLICAS=3 \
    DRYCC_VALKEY_PASSWORD="$TEST_PASSWORD" \
    POD_NAMESPACE= \
    DRYCC_VALKEY_CLUSTER_DOMAIN=cluster.local \
    "$CONFIG_SCRIPT" "${TMP_DIR}/missing-namespace.cfg" >/dev/null 2>&1; then
    fail 'empty namespace was accepted'
fi
printf 'PASS: required authentication and namespace inputs are enforced\n'

for invalid_port in 0 -1 65536 abc '6379 weight 100'; do
    if generate_config_with_overrides 3 testing cluster.local "$invalid_port" 26379 \
        "${TMP_DIR}/invalid-server-port.cfg" >/dev/null 2>&1; then
        fail "invalid SERVER_PORT '${invalid_port}' was accepted"
    fi
    if generate_config_with_overrides 3 testing cluster.local 6379 "$invalid_port" \
        "${TMP_DIR}/invalid-sentinel-port.cfg" >/dev/null 2>&1; then
        fail "invalid SENTINEL_PORT '${invalid_port}' was accepted"
    fi
done
printf 'PASS: invalid ports and port-based config injection are rejected\n'

long_namespace=$(printf 'a%.0s' {1..64})
for invalid_namespace in Testing team_name team.name -testing testing- testing/name 'two words' "$long_namespace"; do
    if generate_config_with_overrides 3 "$invalid_namespace" cluster.local 6379 26379 \
        "${TMP_DIR}/invalid-namespace.cfg" >/dev/null 2>&1; then
        fail "invalid namespace '${invalid_namespace}' was accepted"
    fi
done
printf 'PASS: namespaces must be Kubernetes DNS labels\n'

for invalid_domain in Cluster.local cluster..local .cluster.local cluster.local. \
    cluster_local 'cluster.local:6379 weight 100 #' 'two words' cluster/local \
    -cluster.local cluster-.local; do
    if generate_config_with_overrides 3 testing "$invalid_domain" 6379 26379 \
        "${TMP_DIR}/invalid-domain.cfg" >/dev/null 2>&1; then
        fail "invalid cluster domain '${invalid_domain}' was accepted"
    fi
done
printf 'PASS: cluster domains reject invalid DNS and config syntax\n'

generate_config_with_overrides 3 team-1 example.internal 1 65535 "${TMP_DIR}/boundary.cfg"
assert_contains "${TMP_DIR}/boundary.cfg" 'drycc-valkey-0.drycc-valkey.team-1.svc.example.internal:1'
assert_contains "${TMP_DIR}/boundary.cfg" 'drycc-valkey-0.drycc-valkey.team-1.svc.example.internal:65535'
printf 'PASS: valid namespace, domain and port boundaries are accepted\n'
printf 'PASS: all HAProxy configuration tests\n'
