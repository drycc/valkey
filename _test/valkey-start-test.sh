#!/usr/bin/env bash

set -euo pipefail

container_name="${1:?container name is required}"

podman exec -i "$container_name" bash -s <<'INNER_TEST'
set -euo pipefail

mock_dir=/tmp/valkey-start-test
rm -rf "$mock_dir"
mkdir -p "$mock_dir/bin"

export MOCK_CALLS="$mock_dir/calls"
export MOCK_CONFIG_COPY="$mock_dir/config-copy"
export MOCK_STATE_DIR="$mock_dir/state"
mkdir -p "$MOCK_STATE_DIR"

cat >"$mock_dir/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat >"$mock_dir/bin/valkey-cli" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MOCK_CALLS"
count_file="$MOCK_STATE_DIR/cli-count"
count=$(cat "$count_file" 2>/dev/null || echo 0)
count=$((count + 1))
printf '%s\n' "$count" >"$count_file"
case "${MOCK_SCENARIO:-fail}" in
  fail)
    exit 1
    ;;
  empty)
    exit 0
    ;;
  other)
    printf 'drycc-valkey-0.drycc-valkey\n6379\n'
    ;;
  self)
    printf 'drycc-valkey-1.drycc-valkey\n6379\n'
    ;;
  other_after_retry)
    if (( count < 3 )); then
      exit 1
    fi
    printf 'drycc-valkey-0.drycc-valkey\n6379\n'
    ;;
  *)
    exit 1
    ;;
esac
EOF

cat >"$mock_dir/bin/valkey-server" <<'EOF'
#!/usr/bin/env bash
printf 'valkey-server %s\n' "$*" >>"$MOCK_CALLS"
cp "$1" "$MOCK_CONFIG_COPY"
exit 0
EOF

chmod +x "$mock_dir/bin/"*

export PATH="$mock_dir/bin:$PATH"
export DRYCC_VALKEY_SENTINEL=drycc-valkey
export DRYCC_VALKEY_PASSWORD='test-pass'

reset_case() {
  export MOCK_SCENARIO="$1"
  rm -rf /data/server /data/sentinel
  mkdir -p /data/server /data/sentinel
  rm -rf "$MOCK_STATE_DIR"
  mkdir -p "$MOCK_STATE_DIR"
  : >"$MOCK_CALLS"
  rm -f "$MOCK_CONFIG_COPY"
}

seed_server_config() {
  cp /etc/valkey/valkey-default.conf /data/server/valkey.conf
  if [[ $# -gt 0 ]]; then
    printf '\nreplicaof %s 6379\n' "$1" >>/data/server/valkey.conf
  fi
}

seed_sentinel_config() {
  cp /etc/valkey/valkey-sentinel-default.conf /data/sentinel/valkey-sentinel.conf
  if [[ $# -gt 0 ]]; then
    printf '\nsentinel monitor drycc %s 6379 2\n' "$1" >>/data/sentinel/valkey-sentinel.conf
  fi
}

assert_config_contains() {
  grep -F -- "$1" "$MOCK_CONFIG_COPY" >/dev/null || {
    echo "config does not contain: $1" >&2
    cat "$MOCK_CONFIG_COPY" >&2
    return 1
  }
}

assert_config_not_contains() {
  if grep -E -- "$1" "$MOCK_CONFIG_COPY" >/dev/null; then
    echo "config unexpectedly matches: $1" >&2
    cat "$MOCK_CONFIG_COPY" >&2
    return 1
  fi
}

case_restart_replica_keeps_old_replicaof() {
  reset_case fail
  seed_server_config drycc-valkey-0.drycc-valkey
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'replicaof drycc-valkey-0.drycc-valkey 6379'
}

case_unknown_topology_refuses_master_start() {
  reset_case fail
  seed_server_config
  if valkey-start server drycc-valkey-1.drycc-valkey; then
    echo 'server started although the topology could not be confirmed' >&2
    return 1
  fi
  if grep -q '^valkey-server' "$MOCK_CALLS"; then
    echo 'valkey-server was invoked without confirmed topology' >&2
    return 1
  fi
}

case_valid_master_response_rewrites_replicaof() {
  reset_case other
  seed_server_config stale.example.internal
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'replicaof drycc-valkey-0.drycc-valkey 6379' || return 1
  assert_config_not_contains 'stale\.example\.internal' || return 1
  [[ $(grep -c '^replicaof ' "$MOCK_CONFIG_COPY") -eq 1 ]]
}

case_empty_response_keeps_old_replicaof() {
  reset_case empty
  seed_server_config drycc-valkey-0.drycc-valkey
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'replicaof drycc-valkey-0.drycc-valkey 6379' || return 1
  assert_config_not_contains '^replicaof[[:space:]]*$'
}

case_transient_failure_uses_eventual_master_answer() {
  reset_case other_after_retry
  seed_server_config
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'replicaof drycc-valkey-0.drycc-valkey 6379' || return 1
  [[ $(cat "$MOCK_STATE_DIR/cli-count") -ge 3 ]]
}

case_bootstrap_self_master_has_no_replicaof() {
  reset_case self
  seed_server_config
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_not_contains '^replicaof[[:space:]]'
}

case_sentinel_restart_keeps_old_monitor() {
  reset_case fail
  seed_sentinel_config drycc-valkey-0.drycc-valkey
  valkey-start sentinel drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'sentinel monitor drycc drycc-valkey-0.drycc-valkey 6379 2'
}

case_sentinel_bootstrap_monitors_itself() {
  reset_case fail
  seed_sentinel_config
  valkey-start sentinel drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'sentinel monitor drycc drycc-valkey-1.drycc-valkey 6379 2'
}

case_sentinel_valid_response_rewrites_monitor() {
  reset_case other
  seed_sentinel_config drycc-valkey-1.drycc-valkey
  valkey-start sentinel drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'sentinel monitor drycc drycc-valkey-0.drycc-valkey 6379 2'
}

case_custom_username_server_config() {
  reset_case other
  seed_server_config
  export DRYCC_VALKEY_USERNAME=alice
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'user alice on >test-pass' || return 1
  assert_config_contains 'masteruser alice' || return 1
  grep -F -- '--user alice' "$MOCK_CALLS" >/dev/null
}

case_custom_username_sentinel_config() {
  reset_case other
  seed_sentinel_config
  export DRYCC_VALKEY_USERNAME=alice
  valkey-start sentinel drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'sentinel auth-user drycc alice' || return 1
  assert_config_contains 'user alice on >test-pass' || return 1
  grep -F -- '--user alice' "$MOCK_CALLS" >/dev/null
}

case_default_username_has_no_acl_overrides() {
  reset_case other
  seed_server_config
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_not_contains '^masteruser[[:space:]]' || return 1
  assert_config_not_contains '^user[[:space:]]'
}

case_invalid_username_is_rejected() {
  reset_case other
  seed_server_config
  export DRYCC_VALKEY_USERNAME='ali ce'
  if valkey-start server drycc-valkey-1.drycc-valkey; then
    echo 'a username with whitespace was accepted' >&2
    return 1
  fi
  if grep -q '^valkey-server' "$MOCK_CALLS"; then
    echo 'valkey-server was invoked with an invalid username' >&2
    return 1
  fi
}

case_password_with_whitespace_is_rejected() {
  reset_case other
  seed_server_config
  export DRYCC_VALKEY_PASSWORD='two words'
  if valkey-start server drycc-valkey-1.drycc-valkey; then
    echo 'a password with whitespace was accepted' >&2
    return 1
  fi
  if grep -q '^valkey-server' "$MOCK_CALLS"; then
    echo 'valkey-server was invoked with an invalid password' >&2
    return 1
  fi
}

case_password_with_quote_is_rejected() {
  reset_case other
  seed_server_config
  export DRYCC_VALKEY_PASSWORD='bad"pass'
  if valkey-start server drycc-valkey-1.drycc-valkey; then
    echo 'a password with a double quote was accepted' >&2
    return 1
  fi
  if grep -q '^valkey-server' "$MOCK_CALLS"; then
    echo 'valkey-server was invoked with an invalid password' >&2
    return 1
  fi
}

case_password_with_backslash_is_rejected() {
  reset_case other
  seed_server_config
  export DRYCC_VALKEY_PASSWORD='bad\pass'
  if valkey-start server drycc-valkey-1.drycc-valkey; then
    echo 'a password with a backslash was accepted' >&2
    return 1
  fi
  if grep -q '^valkey-server' "$MOCK_CALLS"; then
    echo 'valkey-server was invoked with an invalid password' >&2
    return 1
  fi
}

case_password_with_url_reserved_chars_is_rejected() {
  local candidate
  for candidate in 'bad@pass' 'bad#pass' 'bad%pass' 'bad:pass' 'bad/pass' 'bad?pass'; do
    reset_case other
    seed_server_config
    export DRYCC_VALKEY_PASSWORD="$candidate"
    if valkey-start server drycc-valkey-1.drycc-valkey; then
      echo "password with URL reserved characters was accepted: $candidate" >&2
      return 1
    fi
  done
  # Every Drycc component interpolates these credentials into a redis:// URL
  # without percent-encoding, so reserved characters must be rejected up front.
  if grep -q '^valkey-server' "$MOCK_CALLS"; then
    echo 'valkey-server was invoked with a URL-unsafe password' >&2
    return 1
  fi
}

case_url_safe_password_is_accepted() {
  reset_case other
  seed_server_config
  export DRYCC_VALKEY_PASSWORD='aA0-._~!$&*+='
  valkey-start server drycc-valkey-1.drycc-valkey || return 1
  assert_config_contains 'requirepass aA0-._~!$&*+='
}

failures=0
for test_case in \
  case_restart_replica_keeps_old_replicaof \
  case_unknown_topology_refuses_master_start \
  case_valid_master_response_rewrites_replicaof \
  case_empty_response_keeps_old_replicaof \
  case_transient_failure_uses_eventual_master_answer \
  case_bootstrap_self_master_has_no_replicaof \
  case_sentinel_restart_keeps_old_monitor \
  case_sentinel_bootstrap_monitors_itself \
  case_sentinel_valid_response_rewrites_monitor \
  case_custom_username_server_config \
  case_custom_username_sentinel_config \
  case_default_username_has_no_acl_overrides \
  case_invalid_username_is_rejected \
  case_password_with_whitespace_is_rejected \
  case_password_with_quote_is_rejected \
  case_password_with_backslash_is_rejected \
  case_password_with_url_reserved_chars_is_rejected \
  case_url_safe_password_is_accepted; do
  if ("$test_case"); then
    printf 'PASS: %s\n' "$test_case"
  else
    printf 'FAIL: %s\n' "$test_case" >&2
    failures=$((failures + 1))
  fi
done

if (( failures > 0 )); then
  printf '%d valkey-start test case(s) failed\n' "$failures" >&2
  exit 1
fi
printf 'PASS: all valkey-start behavior tests\n'
INNER_TEST
