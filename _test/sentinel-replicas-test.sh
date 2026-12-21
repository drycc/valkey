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

write_fixture() {
    python3 - "$1" "$2" <<'PY'
import json
import sys

path, scenario = sys.argv[1:3]


def replica(index):
    host = f"drycc-valkey-{index}.drycc-valkey"
    return {
        "name": f"{host}:6379",
        "ip": host,
        "port": "6379",
        "runid": f"runid-{index}",
        "flags": "slave",
        "last-ok-ping-reply": "100",
        "info-refresh": "100",
        "down-after-milliseconds": "30000",
        "master-link-down-time": "-1000",
        "master-link-status": "ok",
        "master-host": "drycc-valkey-0.drycc-valkey",
        "master-port": "6379",
        "slave-priority": "100",
        "slave-repl-offset": "1",
        "replica-announced": "1",
    }


records = [replica(1), replica(2)]
if scenario == "one_ready":
    records[0].update(flags="slave,s_down", **{"master-link-status": "err"})
elif scenario == "one_missing":
    records = [replica(1)]
elif scenario == "master_reboot":
    for record in records:
        record["flags"] = "slave,master_reboot"
elif scenario == "not_announced":
    for record in records:
        record["replica-announced"] = "0"
elif scenario in ("s_down", "o_down"):
    for record in records:
        record["flags"] = "slave," + scenario
elif scenario == "disconnected":
    for record in records:
        record["flags"] = "slave,disconnected"
elif scenario == "offline":
    for record in records:
        record["master-link-status"] = "err"
elif scenario == "zero_priority":
    for record in records:
        record["slave-priority"] = "0"
elif scenario == "stale_ping":
    for record in records:
        record["last-ok-ping-reply"] = "5001"
elif scenario == "stale_info":
    for record in records:
        record["info-refresh"] = "30001"
elif scenario == "stale_master_link":
    for record in records:
        record["master-link-down-time"] = "300001"
elif scenario == "empty_runid":
    for record in records:
        record["runid"] = ""
elif scenario == "wrong_only":
    records = [replica(0)]
elif scenario == "wrong_master":
    for record in records:
        record["master-host"] = "drycc-valkey-9.drycc-valkey"
elif scenario == "reordered":
    records = [dict(reversed(list(record.items()))) for record in reversed(records)]

with open(path, "w", encoding="utf-8") as stream:
    json.dump(records, stream, separators=(",", ":"))
    stream.write("\n")
PY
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

for scenario in healthy reordered; do
    fixture="${TMP_DIR}/${scenario}.json"
    write_fixture "$fixture" "$scenario"
    assert_ready "$fixture" 0
done

for scenario in one_ready one_missing master_reboot not_announced s_down o_down disconnected offline zero_priority stale_ping stale_info stale_master_link empty_runid wrong_only wrong_master; do
    fixture="${TMP_DIR}/${scenario}.json"
    write_fixture "$fixture" "$scenario"
    assert_ready "$fixture" 1
done

: >"${TMP_DIR}/empty.json"
assert_ready "${TMP_DIR}/empty.json" 1
printf 'not json\n' >"${TMP_DIR}/malformed.json"
assert_ready "${TMP_DIR}/malformed.json" 1

export LOG_DIR="${TMP_DIR}/recovery-log"
mkdir -p "$LOG_DIR"
# shellcheck disable=SC2034  # consumed indirectly by the sourced readiness wait
NODE_HOSTS=(
  drycc-valkey-0.drycc-valkey
  drycc-valkey-1.drycc-valkey
  drycc-valkey-2.drycc-valkey
)
response_file="${TMP_DIR}/response.json"
call_file="${TMP_DIR}/calls"
call_args="${TMP_DIR}/args"
: >"$call_file"
: >"$call_args"
master_response="drycc-valkey-0.drycc-valkey"
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
get-master-info() {
    printf '%s\n6379\n' "$master_response"
}
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
podman() {
    local calls
    printf '%s\n' "$*" >>"$call_args"
    [[ "$*" == *'--json -p 26379 sentinel replicas drycc'* ]] || return 1
    calls=$(cat "$call_file")
    if [[ "$calls" -eq 0 ]]; then
        write_fixture "$response_file" offline
    else
        write_fixture "$response_file" healthy
    fi
    printf '%s\n' "$((calls + 1))" >"$call_file"
    cat "$response_file"
}
sleep() { :; }
wait-for-sentinel-replicas source-container drycc-valkey-0.drycc-valkey \
    || fail "eligible recovery did not converge"
cmp -s <(write_fixture "${TMP_DIR}/expected.json" healthy; cat "${TMP_DIR}/expected.json") \
    "$LOG_DIR/sentinel-replicas-before-failover.log" \
    || fail "recovery did not retain the healthy response"
grep -q -- '--json -p 26379 sentinel replicas drycc' "$call_args" \
    || fail "the readiness query did not use JSON on the Sentinel port"

# A master change during the wait is not a successful controlled failover.
master_response="drycc-valkey-0.drycc-valkey"
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
get-master-info() {
    if [[ ! -s "$call_file" ]]; then
        printf 'drycc-valkey-0.drycc-valkey\n6379\n'
    else
        printf 'drycc-valkey-1.drycc-valkey\n6379\n'
    fi
}
: >"$call_file"
if wait-for-sentinel-replicas source-container drycc-valkey-0.drycc-valkey; then
    fail "a changed master identity unexpectedly satisfied readiness"
fi

# A persistent ineligible response times out and leaves that exact evidence.
master_response="drycc-valkey-0.drycc-valkey"
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
get-master-info() {
    printf '%s\n' "$master_response"
    printf '6379\n'
}
: >"$call_file"
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
podman() {
    local calls
    calls=$(cat "$call_file")
    printf '%s\n' "$((calls + 1))" >"$call_file"
    write_fixture "$response_file" offline
    cat "$response_file"
}
if wait-for-sentinel-replicas source-container drycc-valkey-0.drycc-valkey; then
    fail "persistent ineligible replicas unexpectedly became ready"
fi
cmp -s "$response_file" "$LOG_DIR/sentinel-replicas-before-failover.log" \
    || fail "timeout did not preserve the ineligible response"

# sentinel-replicas-currently-ready rejects a changed master identity.
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
get-master-info() {
    printf 'drycc-valkey-0.drycc-valkey\n6379\n'
}
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
podman() {
    write_fixture "$response_file" healthy
    cat "$response_file"
}
sentinel-replicas-currently-ready source-container drycc-valkey-0.drycc-valkey \
    || fail "one-shot readiness rejected every eligible replica"
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
get-master-info() {
    printf 'drycc-valkey-1.drycc-valkey\n6379\n'
}
if sentinel-replicas-currently-ready source-container drycc-valkey-0.drycc-valkey; then
    fail "one-shot readiness accepted a changed master identity"
fi

# sentinel-failover-state distinguishes active failover, an idle primary, and query failure.
PODMAN_SENTINEL_MASTER_FAIL=0
PODMAN_SENTINEL_MASTER_OUTPUT=$'name\ndrycc\nfailover-state\nselect_slave'
# shellcheck disable=SC2329,SC2317  # indirect test double called by the sourced readiness wait
podman() {
    if [[ "$PODMAN_SENTINEL_MASTER_FAIL" == 1 ]]; then
        return 1
    fi
    printf '%s\n' "$PODMAN_SENTINEL_MASTER_OUTPUT"
}
state=$(sentinel-failover-state source-container) || fail "active failover state was not reported"
[[ "$state" == "select_slave" ]] || fail "unexpected failover state: ${state}"
PODMAN_SENTINEL_MASTER_OUTPUT=$'name\ndrycc'
if sentinel-failover-state source-container >/dev/null; then
    fail "idle primary was reported as a failover in progress"
fi
PODMAN_SENTINEL_MASTER_FAIL=1
state_rc=0
sentinel-failover-state source-container >/dev/null || state_rc=$?
[[ "$state_rc" -eq 2 ]] || fail "unusable Sentinel response did not return status 2"

# shellcheck disable=SC2016  # literal patterns in the integration source
wait_line=$(grep -n 'wait-for-sentinel-replicas "$CONTAINER_MASTER_NAME" "$old_master"' "${ROOT_DIR}/_test/test.sh" | cut -d: -f1)
# shellcheck disable=SC2016  # literal patterns in the integration source
trigger_line=$(grep -n 'trigger-sentinel-failover "$CONTAINER_MASTER_NAME" "$old_master"' "${ROOT_DIR}/_test/test.sh" | cut -d: -f1)
[[ -n "$wait_line" && -n "$trigger_line" && "$wait_line" -lt "$trigger_line" ]] \
    || fail "the readiness wait is not before the controlled failover with a stable master"
# shellcheck disable=SC2016  # literal patterns in the integration source
grep -F -- 'stop-sentinel "${CONTAINER_NAMES[$i]}"' "${ROOT_DIR}/_test/test.sh" >/dev/null \
    || fail "the majority-loss scenario does not stop only Sentinel"
# shellcheck disable=SC2016  # literal patterns in the integration source
grep -F -- 'start-sentinel "$i"' "${ROOT_DIR}/_test/test.sh" >/dev/null \
    || fail "the majority-loss scenario does not restart only Sentinel"
# shellcheck disable=SC2016  # literal patterns in the integration source
if grep -F -- 'podman kill "${CONTAINER_NAMES[$i]}"' "${ROOT_DIR}/_test/test.sh" >/dev/null; then
    fail "the majority-loss scenario still destroys whole Valkey replicas"
fi
if grep -F -- 'wait-for-master-change' "${ROOT_DIR}/_test/test.sh" >/dev/null; then
    fail "the test still waits for a master change without observing failover state"
fi
grep -Eq '^[[:space:]]+\./_test/sentinel-replicas-test\.sh' "${ROOT_DIR}/Makefile" \
    || fail "the host regression is not registered in test-config"
grep -q 'default-server weight 0' "${ROOT_DIR}/rootfs/scripts/haproxy-config.sh" \
    || fail "the HAProxy weight workaround is not allowed"

printf 'PASS: all Sentinel replica readiness tests\n'
