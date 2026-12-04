#!/bin/bash

# Constants
RESET='\033[0m'
RED='\033[38;5;1m'
MAGENTA='\033[38;5;5m'
CYAN='\033[38;5;6m'

log() {
    # 'is_boolean_yes' is defined in libvalidations.sh, but depends on this file so we cannot source it
    local bool="${DRYCC_QUIET:-false}"
    # comparison is performed without regard to the case of alphabetic characters
    shopt -s nocasematch
    if ! [[ "$bool" = 1 || "$bool" =~ ^(yes|true)$ ]]; then
        printf "%b\\n" "${CYAN}${MODULE:-} ${MAGENTA}$(date "+%T.%2N ")${RESET}${*}" >&2
    fi
}

error() {
    log "${RED}ERROR${RESET} ==> ${*}"
    exit 1
}

########################
# Retries a command a given number of times
# Arguments:
#   $1 - cmd (as a string)
#   $2 - max retries. Default: 12
#   $3 - sleep between retries (in seconds). Default: 5
# Returns:
#   Boolean
#########################
retry_while() {
    local cmd="${1:?cmd is missing}"
    local retries="${2:-12}"
    local sleep_time="${3:-5}"
    local return_value=1

    read -r -a command <<<"$cmd"
    for ((i = 1; i <= retries; i += 1)); do
        "${command[@]}" && return_value=0 && break
        sleep "$sleep_time"
    done
    return $return_value
}

init_default_env() {
    if [[ -z "$DRYCC_VALKEY_SENTINEL" ]]; then
        error "DRYCC_VALKEY_SENTINEL cannot be empty"
    fi
    if [[ -z "$DRYCC_VALKEY_PASSWORD" ]]; then
        error "DRYCC_VALKEY_PASSWORD cannot be empty"
    fi
    DRYCC_VALKEY_USERNAME=${DRYCC_VALKEY_USERNAME:-default}
    if [[ -z "$DRYCC_VALKEY_USERNAME" ]]; then
        error "DRYCC_VALKEY_USERNAME cannot be empty"
    fi
    # Both Valkey and HAProxy configuration files have their own quoting rules.
    # Reject characters that would change the parsed credentials instead of
    # silently writing a config that authenticates with a different password.
    if [[ ! "$DRYCC_VALKEY_USERNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
        error "DRYCC_VALKEY_USERNAME must start with a letter or digit and contain only letters, digits, '_', '.' or '-'"
    fi
    # Every Drycc component interpolates the credentials into a redis:// URL
    # without percent-encoding, so restrict the password to characters that are
    # safe both in URL userinfo and in Valkey/HAProxy configuration files.
    local password_pattern='^[a-zA-Z0-9_.~!$&*+=-]+$'
    if [[ ! "$DRYCC_VALKEY_PASSWORD" =~ $password_pattern ]]; then
        error "DRYCC_VALKEY_PASSWORD may only contain letters, digits and '_ . ~ ! \$ & * + = -' (URL userinfo and Valkey/HAProxy config safe characters)"
    fi
    mkdir -p /data/{server,sentinel,proxy}
    SERVER_PORT=${SERVER_PORT:-6379}
    SENTINEL_PORT=${SENTINEL_PORT:-26379}
    REDISCLI_AUTH="$DRYCC_VALKEY_PASSWORD"
    export SERVER_PORT SENTINEL_PORT REDISCLI_AUTH DRYCC_VALKEY_USERNAME
}

########################
# Reads the role of the Valkey server in the same pod
# Returns:
#   The role name on stdout, or non-zero when the role cannot be determined
#########################
read_local_role() {
    local response
    response=$(
        timeout -s 3 5 \
        valkey-cli \
        -h localhost \
        -p "${SERVER_PORT}" \
        --user "${DRYCC_VALKEY_USERNAME}" \
        role 2>/dev/null
    ) || return 1
    local role
    role=$(printf '%s\n' "${response}" | sed -n '1p')
    case "${role}" in
        master | slave)
            printf '%s\n' "${role}"
            ;;
        *)
            return 1
            ;;
    esac
}

########################
# Checks whether the local Valkey server has been demoted
# Returns:
#   Boolean, false when the role is master or cannot be determined
#########################
local_role_is_not_master() {
    local role
    role=$(read_local_role) || return 1
    [[ "${role}" != "master" ]]
}

########################
# Returns the absolute deadline (in SECONDS) shared by both preStop hooks.
# The Valkey hook waits for the same deadline while the Sentinel hook drives
# the failover, so the server is not stopped before the demotion is observed.
# DRYCC_VALKEY_PRESTOP_TIMEOUT is injected by the chart as
# terminationGracePeriodSeconds - 10, leaving room for one last CLI call and
# the container shutdown itself.
#########################
prestop_deadline() {
    local timeout="${DRYCC_VALKEY_PRESTOP_TIMEOUT:-50}"
    printf '%s\n' "$((SECONDS + timeout))"
}

########################
# Retries a function until it succeeds or the absolute deadline is reached
# Arguments:
#   $1 - function name
#   $2 - absolute deadline in SECONDS
#   $3 - sleep between attempts in seconds. Default: 1
# Returns:
#   Boolean. The command is always tried at least once, and there is no
#   trailing sleep after the deadline has been reached.
#########################
retry_until_deadline() {
    local cmd="${1:?command is required}"
    local deadline="${2:?deadline is required}"
    local interval="${3:-1}"
    while :; do
        if "${cmd}"; then
            return 0
        fi
        if (( SECONDS + interval >= deadline )); then
            return 1
        fi
        sleep "${interval}"
    done
}

init_default_env
