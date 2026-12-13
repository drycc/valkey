#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LIB="${ROOT_DIR}/_test/sentinel-replicas.sh"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sentinel-replicas-test.XXXXXX")
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# shellcheck source=/dev/null
source "$LIB"

make_fixture() {
    local file=$1 flags1=$2 state1=$3 link1=$4 priority1=$5
    local flags2=$6 state2=$7 link2=$8 priority2=$9
    cat >"$file" <<EOF
1) "name"
2) "drycc-valkey-1.drycc-valkey:6379"
3) "ip"
4) "drycc-valkey-1.drycc-valkey"
5) "port"
6) "6379"
7) "flags"
8) "${flags1}"
9) "slave-repl-state"
10) "${state1}"
11) "master-link-status"
12) "${link1}"
13) "slave-priority"
14) "${priority1}"

1) "slave-priority"
2) "${priority2}"
3) "master-link-status"
4) "${link2}"
5) "slave-repl-state"
6) "${state2}"
7) "flags"
8) "${flags2}"
9) "port"
10) "6379"
11) "ip"
12) "drycc-valkey-2.drycc-valkey"
13) "name"
14) "drycc-valkey-2.drycc-valkey:6379"
EOF
}

assert_ready() {
    local file=$1 wanted=$2 actual=0
    if sentinel-replicas-ready \
      drycc-valkey-0.drycc-valkey 6379 \
      drycc-valkey-0.drycc-valkey \
      drycc-valkey-1.drycc-valkey \
      drycc-valkey-2.drycc-valkey <"$file"; then
        actual=0
    else
        actual=1
    fi
    [[ "$actual" -eq "$wanted" ]] || fail "unexpected readiness result for $file: $actual, wanted $wanted"
}

healthy="${TMP_DIR}/healthy.txt"
make_fixture "$healthy" slave online ok 100 slave online ok 100
assert_ready "$healthy" 0

# One eligible replica is enough; unrelated ordering does not change identity.
one_ready="${TMP_DIR}/one-ready.txt"
make_fixture "$one_ready" 'slave,s_down' wait_bgsave down 0 slave online ok 100
assert_ready "$one_ready" 0

for state in s_down o_down; do
    fixture="${TMP_DIR}/${state}.txt"
    make_fixture "$fixture" "slave,${state}" online ok 100 "slave,${state}" online ok 100
    assert_ready "$fixture" 1
done

offline="${TMP_DIR}/offline.txt"
make_fixture "$offline" slave wait_bgsave ok 100 slave wait_bgsave ok 100
assert_ready "$offline" 1

bad_link="${TMP_DIR}/bad-link.txt"
make_fixture "$bad_link" slave online down 100 slave online down 100
assert_ready "$bad_link" 1

zero_priority="${TMP_DIR}/zero-priority.txt"
make_fixture "$zero_priority" slave online ok 0 slave online ok 0
assert_ready "$zero_priority" 1

cat >"${TMP_DIR}/wrong-only.txt" <<'EOF'
1) "name"
2) "drycc-valkey-0.drycc-valkey:6379"
3) "ip"
4) "drycc-valkey-0.drycc-valkey"
5) "port"
6) "6379"
7) "flags"
8) "slave"
9) "slave-repl-state"
10) "online"
11) "master-link-status"
12) "ok"
13) "slave-priority"
14) "100"
EOF
assert_ready "${TMP_DIR}/wrong-only.txt" 1

: >"${TMP_DIR}/empty.txt"
assert_ready "${TMP_DIR}/empty.txt" 1
printf 'not sentinel output\n' >"${TMP_DIR}/malformed.txt"
assert_ready "${TMP_DIR}/malformed.txt" 1

# The bounded wait recovers only after Sentinel reports an eligible replica and
# retains the latest response for diagnostics.
export LOG_DIR="${TMP_DIR}/recovery-log"
mkdir -p "$LOG_DIR"
# shellcheck disable=SC2034  # consumed indirectly by the sourced readiness wait
NODE_HOSTS=(
  drycc-valkey-0.drycc-valkey
  drycc-valkey-1.drycc-valkey
  drycc-valkey-2.drycc-valkey
)
response_file="${TMP_DIR}/response.txt"
call_file="${TMP_DIR}/calls"
: >"$call_file"
get-master-info() {
    printf 'drycc-valkey-0.drycc-valkey\n6379\n'
}
# shellcheck disable=SC2329  # invoked indirectly by the sourced readiness wait
podman() {
    local calls
    calls=$(cat "$call_file")
    if [[ "$calls" -eq 0 ]]; then
        cp "$offline" "$response_file"
    else
        cp "$healthy" "$response_file"
    fi
    printf '%s\n' "$((calls + 1))" >"$call_file"
    cat "$response_file"
}
sleep() { :; }
wait-for-sentinel-replicas source-container || fail "eligible recovery did not converge"
grep -q 'drycc-valkey-2.drycc-valkey' "$LOG_DIR/sentinel-replicas-before-failover.log" \
    || fail "recovery response was not retained"

# A persistent ineligible response times out and leaves that exact evidence.
: >"$call_file"
podman() {
    local calls
    calls=$(cat "$call_file")
    printf '%s\n' "$((calls + 1))" >"$call_file"
    cat "$offline"
}
if wait-for-sentinel-replicas source-container; then
    fail "persistent ineligible replicas unexpectedly became ready"
fi
cmp -s "$offline" "$LOG_DIR/sentinel-replicas-before-failover.log" \
    || fail "timeout did not preserve the ineligible response"

# shellcheck disable=SC2016  # literal patterns in the integration source
wait_line=$(grep -n 'wait-for-sentinel-replicas "$CONTAINER_MASTER_NAME"' "${ROOT_DIR}/_test/test.sh" | cut -d: -f1)
# shellcheck disable=SC2016  # literal command substitution in the integration source
trigger_line=$(grep -n 'failover_response=$(trigger-sentinel-failover' "${ROOT_DIR}/_test/test.sh" | cut -d: -f1)
[[ -n "$wait_line" && -n "$trigger_line" && "$wait_line" -lt "$trigger_line" ]] \
    || fail "the readiness wait is not before the controlled failover"
grep -Eq '^[[:space:]]+\./_test/sentinel-replicas-test\.sh' "${ROOT_DIR}/Makefile" \
    || fail "the host regression is not registered in test-config"
grep -q 'default-server weight 0' "${ROOT_DIR}/rootfs/scripts/haproxy-config.sh" \
    || fail "the HAProxy weight workaround is not allowed"

printf 'PASS: all Sentinel replica readiness tests\n'
