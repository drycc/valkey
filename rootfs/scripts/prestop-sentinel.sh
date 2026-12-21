#!/bin/bash

# shellcheck disable=SC1091
. /scripts/init.sh

request_failover() {
    local response
    response=$(
        timeout -s 3 5 \
        valkey-cli \
        -h localhost \
        -p "${SENTINEL_PORT}" \
        --user "${DRYCC_VALKEY_USERNAME}" \
        SENTINEL FAILOVER drycc 2>/dev/null
    ) || return 1
    if [[ "${response}" == "OK" ]]; then
        return 0
    fi
    log "SENTINEL FAILOVER was not accepted: ${response}"
    return 1
}

sentinel_failover_aborted() {
    local response state
    response=$(
        timeout -s 3 5 \
        valkey-cli \
        -h localhost \
        -p "${SENTINEL_PORT}" \
        --user "${DRYCC_VALKEY_USERNAME}" \
        SENTINEL MASTER drycc 2>/dev/null
    ) || return 1
    state=$(printf '%s\n' "${response}" | awk '
        previous == "failover-state" { print; found = 1; exit }
        { previous = $0 }
        END { if (!found) exit 1 }
    ') || state=""
    [[ -z "${state}" || "${state}" == "none" ]]
}

request_timeout="${DRYCC_VALKEY_PRESTOP_FAILOVER_REQUEST_TIMEOUT:-15}"
deadline=$(prestop_deadline)
# Bound the request phase separately so that most of the budget remains
# available for waiting on the actual demotion.
request_deadline=$((SECONDS + request_timeout))
if (( request_deadline > deadline )); then
    request_deadline=$deadline
fi

role=""
read_deadline=$((SECONDS + 10))
if (( read_deadline > deadline )); then
    read_deadline=$deadline
fi
while (( SECONDS < read_deadline )); do
    if role=$(read_local_role); then
        break
    fi
    sleep 1
done

if [[ -z "${role}" ]]; then
    error "Unable to read the local Valkey role; refusing to report a successful failover"
fi

if [[ "${role}" != "master" ]]; then
    exit 0
fi

log "This pod is the master; asking the local Sentinel to start a controlled failover"
if ! retry_until_deadline request_failover "${request_deadline}" 1; then
    error "SENTINEL FAILOVER was not accepted within ${request_timeout}s"
fi

while (( SECONDS < deadline )); do
    if local_role_is_not_master; then
        log "Master has been successfully failed over to a different pod."
        exit 0
    fi
    # SENTINEL FAILOVER returning OK only means the request was accepted. If
    # the failover aborts during replica selection, request it again while the
    # preStop budget remains instead of waiting for the deadline to expire.
    if sentinel_failover_aborted; then
        log "The accepted Sentinel failover aborted before demotion; requesting again"
        request_failover || true
    fi
    if (( SECONDS + 1 >= deadline )); then
        break
    fi
    sleep 1
done
error "Timed out waiting for the local Valkey server to leave the master role"
