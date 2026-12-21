#!/usr/bin/env bash

# Test-only Sentinel replica readiness helpers. No production image file sources
# this library; the container integration test sources it explicitly.

# sentinel-replicas-ready <master-host> <master-port> <node-host...> reads the
# JSON array emitted by `valkey-cli --json SENTINEL REPLICAS` on stdin. Every
# expected non-master replica must be present and satisfy Sentinel's promotion
# boundary so a controlled failover cannot race a still-recovering replica.
sentinel-replicas-ready() {
    local master_host=$1 master_port=$2
    shift 2
    python3 -c '
import json
import sys

master_host, master_port = sys.argv[1], sys.argv[2]
expected = set(sys.argv[3:])
expected_replicas = expected - {master_host}
if not expected_replicas:
    sys.exit(1)
try:
    records = json.load(sys.stdin)
except (OSError, ValueError):
    sys.exit(1)
if not isinstance(records, list):
    sys.exit(1)


def number(fields, key):
    try:
        return int(fields.get(key, ""))
    except (TypeError, ValueError):
        return None


eligible = set()
for fields in records:
    if not isinstance(fields, dict):
        continue
    name = fields.get("name", "")
    name_host = name.rsplit(":", 1)[0] if isinstance(name, str) else ""
    identities = {fields.get("ip", ""), name_host}
    if master_host in identities:
        continue
    matched = identities.intersection(expected_replicas)
    if not matched:
        continue
    if str(fields.get("port", "")) != master_port:
        continue
    if fields.get("master-host") != master_host:
        continue
    if str(fields.get("master-port", "")) != master_port:
        continue
    if not fields.get("runid"):
        continue
    flags = set(fields.get("flags", "").split(","))
    if "slave" not in flags:
        continue
    if flags.intersection({"s_down", "o_down", "disconnected", "master_reboot", "promoted"}):
        continue
    last_ok_ping = number(fields, "last-ok-ping-reply")
    info_refresh = number(fields, "info-refresh")
    link_down = number(fields, "master-link-down-time")
    down_after = number(fields, "down-after-milliseconds")
    priority = number(fields, "slave-priority")
    if last_ok_ping is None or not 0 <= last_ok_ping <= 5000:
        continue
    if info_refresh is None or not 0 <= info_refresh <= 30000:
        continue
    if link_down is None or down_after is None or down_after <= 0:
        continue
    if link_down > down_after * 10:
        continue
    if fields.get("master-link-status") != "ok":
        continue
    if priority is None or priority <= 0:
        continue
    if str(fields.get("replica-announced", "")) != "1":
        continue
    eligible.update(matched)

sys.exit(0 if eligible == expected_replicas else 1)
' "$master_host" "$master_port" "$@"
}

# sentinel-replicas-currently-ready <source-container> <expected-master-host>:
# evaluate one fresh SENTINEL REPLICAS response without waiting. The master
# identity must still match the expected master.
sentinel-replicas-currently-ready() {
    local source_container=$1 expected_master=$2
    local -a master_info
    local response
    master_info=()
    mapfile -t master_info < <(get-master-info "$source_container")
    [[ "${#master_info[@]}" -eq 2 ]] || return 1
    [[ "${master_info[0]}" == "$expected_master" ]] || return 1
    response=$(podman exec "$source_container" init-stack valkey-cli \
      --json -p 26379 sentinel replicas drycc 2>/dev/null | tr -d '\r') || return 1
    printf '%s\n' "$response" | sentinel-replicas-ready \
      "$expected_master" "${master_info[1]}" "${NODE_HOSTS[@]}"
}

# sentinel-failover-state <source-container>: print the active failover state.
# Returns 0 when a failover is in progress, 1 when the primary has no active
# failover, and 2 when the Sentinel query or response is unusable.
sentinel-failover-state() {
    local source_container=$1
    local response state
    response=$(podman exec "$source_container" init-stack valkey-cli \
      -p 26379 sentinel master drycc 2>/dev/null | tr -d '\r') || return 2
    state=$(printf '%s\n' "$response" | awk '
        previous == "failover-state" { print; found = 1; exit }
        { previous = $0 }
        END { if (!found) exit 1 }
    ') || state=""
    [[ -n "$state" && "$state" != "none" ]] || return 1
    printf '%s\n' "$state"
}

# wait-for-sentinel-replicas <source-container> <expected-master-host>: wait at
# most 120 seconds for every expected non-master replica to be promotable
# without allowing the expected master identity to change. The data port
# identifies replicas; Sentinel queries always use port 26379 and JSON output.
# Preserve the latest raw response for diagnostics.
wait-for-sentinel-replicas() {
    local source_container=$1 expected_master=$2
    local -a master_info
    local response
    [[ -n "${LOG_DIR:-}" && -n "$expected_master" ]] || return 1
    for ((i = 1; i <= 60; i += 1)); do
        master_info=()
        mapfile -t master_info < <(get-master-info "$source_container")
        if [[ "${#master_info[@]}" -eq 2 ]]; then
            [[ "${master_info[0]}" == "$expected_master" ]] || return 1
            response=$(podman exec "$source_container" init-stack valkey-cli \
              --json -p 26379 sentinel replicas drycc 2>/dev/null | tr -d '\r' || true)
            printf '%s\n' "$response" >"$LOG_DIR/sentinel-replicas-before-failover.log"
            if printf '%s\n' "$response" | sentinel-replicas-ready \
              "$expected_master" "${master_info[1]}" "${NODE_HOSTS[@]}"; then
                return 0
            fi
        fi
        sleep 2s
    done
    return 1
}
