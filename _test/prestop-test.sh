#!/usr/bin/env bash

set -euo pipefail

container_name="${1:?container name is required}"

podman exec -i "$container_name" bash -s <<'INNER_TEST'
set -euo pipefail

mock_dir=/tmp/valkey-prestop-test
rm -rf "$mock_dir"
mkdir -p "$mock_dir/bin"

export MOCK_CALLS="$mock_dir/calls"
export MOCK_STATE_DIR="$mock_dir/state"
mkdir -p "$MOCK_STATE_DIR"

# Small budgets keep the deadline based waits fast without mocking sleep: the
# hooks must really wait and poll, otherwise concurrency is never exercised.
export DRYCC_VALKEY_PRESTOP_TIMEOUT=3
export DRYCC_VALKEY_PRESTOP_FAILOVER_REQUEST_TIMEOUT=2

cat >"$mock_dir/bin/valkey-cli" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MOCK_CALLS"
next_count() {
  local file="$MOCK_STATE_DIR/$1"
  local count
  count=$(cat "$file" 2>/dev/null || echo 0)
  count=$((count + 1))
  printf '%s\n' "$count" >"$file"
  printf '%s\n' "$count"
}
args="$*"
if [[ "$args" == *FAILOVER* ]]; then
  count=$(next_count failover)
  case "${MOCK_FAILOVER_BEHAVIOR:-ok}" in
    error)
      exit 1
      ;;
    refused_once)
      if (( count == 1 )); then
        printf 'NOGOODSLAVE No suitable replica to promote\n'
      else
        printf 'OK\n'
      fi
      ;;
    *)
      printf 'OK\n'
      ;;
  esac
  exit 0
fi
if [[ "$args" == *'SENTINEL MASTER drycc'* ]]; then
  case "${MOCK_SENTINEL_FAILOVER_STATE:-none}" in
    active)
      printf 'name\ndrycc\nfailover-state\nselect_slave\n'
      ;;
    aborted)
      printf 'name\ndrycc\n'
      ;;
    fail)
      exit 1
      ;;
    *)
      printf 'name\ndrycc\nfailover-state\nnone\n'
      ;;
  esac
  exit 0
fi
if [[ "$args" == *get-master-addr-by-name* ]]; then
  case "${MOCK_MASTER_ADDR_BEHAVIOR:-other}" in
    fail)
      exit 1
      ;;
    self_hostname)
      printf 'drycc-valkey-1.drycc-valkey\n6379\n'
      ;;
    *)
      printf 'drycc-valkey-0.drycc-valkey\n6379\n'
      ;;
  esac
  exit 0
fi
if [[ "$args" == *role* ]]; then
  count=$(next_count role)
  case "${MOCK_ROLE_BEHAVIOR:-slave}" in
    fail)
      exit 1
      ;;
    error)
      printf 'ERR simulated error reply\n'
      ;;
    master_forever)
      printf 'master\n'
      ;;
    master_until_failover)
      if [[ -f "$MOCK_STATE_DIR/failover" ]]; then
        printf 'slave\n'
      else
        printf 'master\n'
      fi
      ;;
    master_until_second_failover)
      count=$(cat "$MOCK_STATE_DIR/failover" 2>/dev/null || echo 0)
      if (( count >= 2 )); then
        printf 'slave\n'
      else
        printf 'master\n'
      fi
      ;;
    master_then_slave)
      if (( count == 1 )); then
        printf 'master\n'
      else
        printf 'slave\n'
      fi
      ;;
    *)
      printf 'slave\n'
      ;;
  esac
  exit 0
fi
exit 1
EOF

chmod +x "$mock_dir/bin/"*

export PATH="$mock_dir/bin:$PATH"
export DRYCC_VALKEY_SENTINEL=drycc-valkey
export DRYCC_VALKEY_PASSWORD='test-pass'

reset_case() {
  export MOCK_ROLE_BEHAVIOR="$1"
  export MOCK_FAILOVER_BEHAVIOR="$2"
  export MOCK_MASTER_ADDR_BEHAVIOR="$3"
  export MOCK_SENTINEL_FAILOVER_STATE="${4:-none}"
  rm -rf "$MOCK_STATE_DIR"
  mkdir -p "$MOCK_STATE_DIR"
  : >"$MOCK_CALLS"
}

failover_call_count() {
  grep -c 'FAILOVER' "$MOCK_CALLS" || true
}

case_valkey_not_master_exits_zero() {
  reset_case slave ok other
  /scripts/prestop-valkey.sh
}

case_valkey_master_waits_for_demotion() {
  reset_case master_then_slave ok other
  /scripts/prestop-valkey.sh || return 1
  [[ $(grep -c 'role' "$MOCK_CALLS") -ge 2 ]]
}

case_valkey_query_failure_is_not_success() {
  reset_case fail ok fail
  if /scripts/prestop-valkey.sh; then
    echo 'prestop-valkey reported success although ROLE could not be read' >&2
    return 1
  fi
}

case_valkey_error_reply_is_not_success() {
  reset_case error ok other
  if /scripts/prestop-valkey.sh; then
    echo 'prestop-valkey accepted an error reply as a role' >&2
    return 1
  fi
}

case_valkey_master_without_demotion_times_out() {
  reset_case master_forever ok other
  if /scripts/prestop-valkey.sh; then
    echo 'prestop-valkey reported success while still master' >&2
    return 1
  fi
}

case_valkey_wait_uses_the_configured_budget() {
  reset_case master_forever ok other
  local start=$SECONDS
  if /scripts/prestop-valkey.sh; then
    echo 'prestop-valkey unexpectedly succeeded' >&2
    return 1
  fi
  local elapsed=$((SECONDS - start))
  if (( elapsed > 10 )); then
    echo "prestop-valkey waited ${elapsed}s although DRYCC_VALKEY_PRESTOP_TIMEOUT=3" >&2
    return 1
  fi
}

case_sentinel_not_master_never_issues_failover() {
  reset_case slave ok other
  /scripts/prestop-sentinel.sh || return 1
  [[ $(failover_call_count) -eq 0 ]]
}

case_sentinel_master_by_hostname_issues_failover() {
  reset_case master_then_slave ok self_hostname
  /scripts/prestop-sentinel.sh || return 1
  [[ $(failover_call_count) -eq 1 ]]
}

case_sentinel_query_failure_is_not_success() {
  reset_case fail ok fail
  if /scripts/prestop-sentinel.sh; then
    echo 'prestop-sentinel reported success although the topology could not be read' >&2
    return 1
  fi
}

case_sentinel_retries_refused_failover() {
  reset_case master_then_slave refused_once self_hostname
  /scripts/prestop-sentinel.sh || return 1
  [[ $(failover_call_count) -eq 2 ]]
}

case_sentinel_failover_error_is_not_success() {
  reset_case master_then_slave error self_hostname
  if /scripts/prestop-sentinel.sh; then
    echo 'prestop-sentinel reported success although SENTINEL FAILOVER failed' >&2
    return 1
  fi
}

case_sentinel_request_phase_is_capped_separately() {
  reset_case master_forever error self_hostname
  export DRYCC_VALKEY_PRESTOP_TIMEOUT=30
  local start=$SECONDS
  if /scripts/prestop-sentinel.sh; then
    echo 'prestop-sentinel unexpectedly succeeded' >&2
    return 1
  fi
  local elapsed=$((SECONDS - start))
  if (( elapsed > 12 )); then
    echo "failover request phase lasted ${elapsed}s although its budget is 2s" >&2
    return 1
  fi
}

case_sentinel_master_without_demotion_times_out() {
  reset_case master_forever ok self_hostname active
  if /scripts/prestop-sentinel.sh; then
    echo 'prestop-sentinel reported success while still master' >&2
    return 1
  fi
}

case_sentinel_retries_aborted_failover() {
  reset_case master_until_second_failover ok self_hostname aborted
  /scripts/prestop-sentinel.sh || return 1
  [[ $(failover_call_count) -eq 2 ]]
}

case_sentinel_waits_for_in_progress_failover() {
  reset_case master_forever ok self_hostname active
  export DRYCC_VALKEY_PRESTOP_TIMEOUT=3
  if /scripts/prestop-sentinel.sh; then
    echo 'prestop-sentinel reported success while failover was still running' >&2
    return 1
  fi
  [[ $(failover_call_count) -eq 1 ]]
}

case_prestop_hooks_coordinate_concurrently() {
  reset_case master_until_failover ok self_hostname
  export DRYCC_VALKEY_PRESTOP_TIMEOUT=15
  /scripts/prestop-valkey.sh &
  local valkey_pid=$!
  /scripts/prestop-sentinel.sh &
  local sentinel_pid=$!
  wait "$sentinel_pid" || {
    echo 'prestop-sentinel failed while both hooks were running' >&2
    return 1
  }
  wait "$valkey_pid" || {
    echo 'prestop-valkey failed while both hooks were running' >&2
    return 1
  }
  [[ $(failover_call_count) -eq 1 ]]
}

case_prestop_uses_custom_username() {
  export DRYCC_VALKEY_USERNAME=alice
  reset_case master_then_slave ok self_hostname
  /scripts/prestop-sentinel.sh || return 1
  grep -F -- '--user alice' "$MOCK_CALLS" >/dev/null
}

failures=0
for test_case in \
  case_valkey_not_master_exits_zero \
  case_valkey_master_waits_for_demotion \
  case_valkey_query_failure_is_not_success \
  case_valkey_error_reply_is_not_success \
  case_valkey_master_without_demotion_times_out \
  case_valkey_wait_uses_the_configured_budget \
  case_sentinel_not_master_never_issues_failover \
  case_sentinel_master_by_hostname_issues_failover \
  case_sentinel_query_failure_is_not_success \
  case_sentinel_retries_refused_failover \
  case_sentinel_failover_error_is_not_success \
  case_sentinel_request_phase_is_capped_separately \
  case_sentinel_master_without_demotion_times_out \
  case_sentinel_retries_aborted_failover \
  case_sentinel_waits_for_in_progress_failover \
  case_prestop_hooks_coordinate_concurrently \
  case_prestop_uses_custom_username; do
  if ("$test_case"); then
    printf 'PASS: %s\n' "$test_case"
  else
    printf 'FAIL: %s\n' "$test_case" >&2
    failures=$((failures + 1))
  fi
done

if (( failures > 0 )); then
  printf '%d preStop test case(s) failed\n' "$failures" >&2
  exit 1
fi
printf 'PASS: all preStop behavior tests\n'
INNER_TEST
