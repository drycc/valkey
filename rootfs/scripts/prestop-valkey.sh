#!/bin/bash

# shellcheck disable=SC1091
. /scripts/init.sh

timeout="${DRYCC_VALKEY_PRESTOP_TIMEOUT:-50}"
deadline=$(prestop_deadline)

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

# Keep waiting until the shared deadline: the Sentinel container runs its own
# preStop hook concurrently and needs time to request and finish the failover.
log "This pod is the master; waiting up to ${timeout}s for Sentinel to finish the failover"
if retry_until_deadline local_role_is_not_master "${deadline}" 1; then
    exit 0
fi
error "Timed out waiting for the local Valkey server to leave the master role"
