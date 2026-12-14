#!/usr/bin/env bash

# Test-only Sentinel replica readiness helpers. No production image file sources
# this library; the container integration test sources it explicitly.

# sentinel-replicas-ready <master-host> <master-port> <node-host...> reads the
# JSON array emitted by `valkey-cli --json SENTINEL REPLICAS` on stdin. At least
# one expected non-master replica must satisfy Sentinel's promotion boundary.
sentinel-replicas-ready() {
    local master_host=$1 master_port=$2
    shift 2
    python3 -c '
import json
import sys

master_host, master_port = sys.argv[1], sys.argv[2]
expected = set(sys.argv[3:])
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


eligible = False
for fields in records:
    if not isinstance(fields, dict):
        continue
    name = fields.get("name", "")
    name_host = name.rsplit(":", 1)[0] if isinstance(name, str) else ""
    identities = {fields.get("ip", ""), name_host}
    if master_host in identities:
        continue
    if not identities.intersection(expected):
        continue
    if str(fields.get("port", "")) != master_port:
        continue
    if fields.get("master-host") != master_host:
        continue
    if str(fields.get("master-port", "")) != master_port:
        continue
    if not fields.get("runid"):
        continue
    flags = fields.get("flags", "")
    if "slave" not in flags.split(","):
        continue
    if any(flag in flags.split(",") for flag in ("s_down", "o_down", "disconnected")):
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
    eligible = True

sys.exit(0 if eligible else 1)
' "$master_host" "$master_port" "$@"
}

# wait-for-sentinel-replicas <source-container> <expected-master-host>: wait at
# most 120 seconds for a promotable replica without allowing the expected master
# identity to change. The data port identifies replicas; Sentinel queries always
# use port 26379 and JSON output. Preserve the latest raw response for diagnostics.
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
