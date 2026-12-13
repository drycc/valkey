#!/usr/bin/env bash

# Test-only Sentinel replica readiness helpers. No production image file sources
# this library; the container integration test sources it explicitly.

# sentinel-replicas-ready <master-host> <master-port> <node-host...> reads raw
# SENTINEL REPLICAS output on stdin. At least one expected non-master replica
# must be online, linked, promotable, and free of down flags.
sentinel-replicas-ready() {
    local master_host=$1 master_port=$2
    shift 2
    python3 -c '
import json
import re
import sys

master_host, master_port = sys.argv[1], sys.argv[2]
expected = set(sys.argv[3:])


def cli_value(line):
    match = re.match(r"^\s*\d+\)\s+(.*)$", line)
    if not match:
        return None
    token = match.group(1).strip()
    if token.startswith("\"") and token.endswith("\""):
        try:
            return json.loads(token)
        except ValueError:
            return None
    return token


records = []
values = []
for raw in sys.stdin:
    if not raw.strip():
        if values:
            records.append(values)
            values = []
        continue
    value = cli_value(raw.rstrip("\r\n"))
    if value is not None:
        values.append(value)
if values:
    records.append(values)

eligible = False
for values in records:
    if len(values) < 2 or len(values) % 2:
        continue
    fields = dict(zip(values[::2], values[1::2]))
    name = fields.get("name", "")
    name_host = name.rsplit(":", 1)[0] if name else ""
    identities = {fields.get("ip", ""), name_host}
    port = str(fields.get("port", ""))
    if port != master_port:
        continue
    if master_host in identities:
        continue
    if not identities.intersection(expected):
        continue
    flags = fields.get("flags", "")
    if "s_down" in flags or "o_down" in flags:
        continue
    if fields.get("slave-repl-state") != "online":
        continue
    if fields.get("master-link-status") != "ok":
        continue
    try:
        priority = int(fields.get("slave-priority", "0"))
    except (TypeError, ValueError):
        continue
    if priority <= 0:
        continue
    eligible = True

sys.exit(0 if eligible else 1)
' "$master_host" "$master_port" "$@"
}

# wait-for-sentinel-replicas <source-container>: wait at most 120 seconds for
# Sentinel to expose a promotable replica. Keep the latest raw response so the
# integration test's existing log dump includes the failed readiness boundary.
wait-for-sentinel-replicas() {
    local source_container=$1
    local -a master_info
    local response
    [[ -n "${LOG_DIR:-}" ]] || return 1
    for ((i = 1; i <= 60; i += 1)); do
        master_info=()
        mapfile -t master_info < <(get-master-info "$source_container")
        if [[ "${#master_info[@]}" -eq 2 ]]; then
            response=$(podman exec "$source_container" init-stack valkey-cli \
              -p "${master_info[1]}" sentinel replicas drycc 2>/dev/null | tr -d '\r' || true)
            printf '%s\n' "$response" >"$LOG_DIR/sentinel-replicas-before-failover.log"
            if printf '%s\n' "$response" | sentinel-replicas-ready \
              "${master_info[0]}" "${master_info[1]}" "${NODE_HOSTS[@]}"; then
                return 0
            fi
        fi
        sleep 2s
    done
    return 1
}
