#!/usr/bin/env bash
# Fake-binary unit tests for _tests/e2e_lib.sh. No cluster is created and no
# image is pulled.
# shellcheck disable=SC2030,SC2031,SC2034  # env is deliberately scoped to subshells
set -Eeuo pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/valkey-e2e-lib-test.XXXXXX")
FAKE_CALLS="$E2E_TMP/calls"
trap 'rm -rf "$E2E_TMP"' EXIT
mkdir -p "$E2E_TMP/bin"
: > "$FAKE_CALLS"
export E2E_TMP FAKE_CALLS
export PATH="$E2E_TMP/bin:$PATH"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'not ok - %s\n' "$*" >&2; }
assert_called() {
  if grep -Fq -- "$1" "$FAKE_CALLS"; then
    ok
  else
    bad "expected call: $1"
  fi
}
refute_called() {
  if grep -Fq -- "$1" "$FAKE_CALLS"; then
    bad "unexpected call: $1"
  else
    ok
  fi
}

cat > "$E2E_TMP/bin/kind" <<'EOF'
#!/usr/bin/env bash
printf 'kind %s\n' "$*" >> "$FAKE_CALLS"
case "${1:-}" in
  version) printf 'kind v0.33.0 go1.26 linux/amd64\n' ;;
  get)
    if [ "${2:-}" = clusters ] && [ "${FAKE_KIND_HAS_CLUSTER:-0}" = 1 ]; then
      printf '%s\n' "$CLUSTER"
    fi
    ;;
esac
exit 0
EOF

cat > "$E2E_TMP/bin/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "$FAKE_CALLS"
if [ "${1:-}" = version ]; then
  printf '%s\n' "${FAKE_HELM_VERSION:-v4.2.0}"
fi
exit 0
EOF

cat > "$E2E_TMP/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$FAKE_CALLS"
if [ "${1:-}" = version ]; then
  printf 'Client Version: v1.36.1\n'
fi
exit 0
EOF

cat > "$E2E_TMP/bin/podman" <<'EOF'
#!/usr/bin/env bash
printf 'podman %s\n' "$*" >> "$FAKE_CALLS"
case "${1:-}" in
  info)
    case "${*: -1}" in
      *Rootless*) printf '%s\n' "${FAKE_PODMAN_ROOTLESS:-true}" ;;
      *CgroupsVersion*|*CgroupVersion*) printf '%s\n' "${FAKE_PODMAN_CGROUP:-v2}" ;;
    esac
    ;;
  --version) printf 'podman version 5.8.1\n' ;;
  exec) printf '%s\n' "${FAKE_CRICTL_IMAGES:-}" ;;
esac
exit 0
EOF

cat > "$E2E_TMP/bin/make" <<'EOF'
#!/usr/bin/env bash
printf 'make %s\n' "$*" >> "$FAKE_CALLS"
exit 0
EOF

cat > "$E2E_TMP/bin/git" <<'EOF'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$FAKE_CALLS"
case "$*" in
  *rev-parse*) printf 'abc1234\n' ;;
esac
exit 0
EOF

cat > "$E2E_TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$FAKE_CALLS"
exit 0
EOF

chmod +x "$E2E_TMP/bin/"*
# shellcheck source=/dev/null
source "$TEST_DIR/e2e_lib.sh"

LAST_OUTPUT=

expect_failure() {
  local status
  set +e
  LAST_OUTPUT=$("$@" 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ]
}

test_require_cmd_reports_missing() {
  if expect_failure require_cmd definitely-missing-command; then
    if [[ "$LAST_OUTPUT" == *definitely-missing-command* ]]; then
      ok
    else
      bad "missing-command failure did not name the command"
    fi
  else
    bad "require_cmd accepted a missing command"
  fi
}

test_cluster_name_reuse_and_unique() {
  local reuse first second pattern
  reuse=$(E2E_REUSE=1 bash -c 'source "$1"; e2e_cluster_name' _ "$TEST_DIR/e2e_lib.sh")
  if [ "$reuse" = "drycc-valkey-e2e-dev" ]; then
    ok
  else
    bad "reuse cluster name was '$reuse'"
  fi
  first=$(E2E_REUSE=0 bash -c 'source "$1"; e2e_cluster_name' _ "$TEST_DIR/e2e_lib.sh")
  second=$(E2E_REUSE=0 bash -c 'source "$1"; e2e_cluster_name' _ "$TEST_DIR/e2e_lib.sh")
  pattern='^drycc-valkey-e2e-[0-9]+-[0-9]+$'
  if [[ "$first" =~ $pattern && "$second" =~ $pattern && "$first" != "$second" ]]; then
    ok
  else
    bad "unique cluster names were '$first' and '$second'"
  fi
}

test_cleanup_deletes_only_owned_cluster() {
  local tmpdir="$E2E_TMP/cleanup-owned"
  mkdir -p "$tmpdir"
  : > "$FAKE_CALLS"
  (
    E2E_TMP=$tmpdir
    CLUSTER=e2e-test-cluster
    KUBECONFIG=$tmpdir/kubeconfig
    E2E_KEEP=0
    E2E_REUSE=0
    cleanup
  )
  assert_called "kind delete cluster --name e2e-test-cluster"
  refute_called "kind delete clusters"
  if [ -e "$tmpdir" ]; then bad "cleanup kept an owned temp directory"; else ok; fi
}

test_cleanup_preserves_inherited_kubeconfig() {
  local inherited="$E2E_TMP/inherited-kubeconfig"
  local tmpdir="$E2E_TMP/cleanup-inherited"
  mkdir -p "$tmpdir"
  : > "$inherited"
  (
    E2E_TMP=$tmpdir
    CLUSTER=e2e-test-cluster
    KUBECONFIG=$inherited
    E2E_KEEP=0
    E2E_REUSE=0
    cleanup
  )
  if [ -f "$inherited" ]; then ok; else bad "cleanup deleted an inherited KUBECONFIG"; fi
}

test_redact_removes_password_literal() {
  # shellcheck disable=SC2016  # the literal password deliberately contains $
  local output count literal='p&*$s'
  output=$(bash -c '
    source "$1"
    VALKEY_PASSWORD=$2
    printf "alpha %s beta %s\n" "$VALKEY_PASSWORD" "$VALKEY_PASSWORD" | redact
  ' _ "$TEST_DIR/e2e_lib.sh" "$literal")
  count=$(printf '%s\n' "$output" | grep -o 'REDACTED' | wc -l | tr -d ' ' || true)
  if [[ "$output" != *"$literal"* && "$count" = "2" ]]; then
    ok
  else
    bad "redact did not replace both literal occurrences: $output"
  fi
}

test_setup_kind_rejects_helm_v2() {
  : > "$FAKE_CALLS"
  if FAKE_HELM_VERSION=v2.17.0 bash -c '
    source "$1"
    CLUSTER=e2e-test-cluster
    KUBECONFIG=/dev/null
    setup_kind
  ' _ "$TEST_DIR/e2e_lib.sh" > /dev/null 2>&1; then
    bad "setup_kind accepted helm v2"
  else
    ok
  fi
  refute_called "kind create cluster"
}

test_setup_kind_sets_podman_provider() {
  local provider inherited
  provider=$(bash -c '
    source "$1"
    CLUSTER=e2e-test-cluster
    KUBECONFIG=/dev/null
    unset KIND_EXPERIMENTAL_PROVIDER
    setup_kind > /dev/null 2>&1
    printf "%s" "$KIND_EXPERIMENTAL_PROVIDER"
  ' _ "$TEST_DIR/e2e_lib.sh")
  if [ "$provider" = "podman" ]; then ok; else bad "provider was '$provider'"; fi
  inherited=$(KIND_EXPERIMENTAL_PROVIDER=docker bash -c '
    source "$1"
    CLUSTER=e2e-test-cluster
    KUBECONFIG=/dev/null
    setup_kind > /dev/null 2>&1
    printf "%s" "$KIND_EXPERIMENTAL_PROVIDER"
  ' _ "$TEST_DIR/e2e_lib.sh")
  if [ "$inherited" = "docker" ]; then ok; else bad "inherited provider became '$inherited'"; fi
}

for test in \
  test_require_cmd_reports_missing \
  test_cluster_name_reuse_and_unique \
  test_cleanup_deletes_only_owned_cluster \
  test_cleanup_preserves_inherited_kubeconfig \
  test_redact_removes_password_literal \
  test_setup_kind_rejects_helm_v2 \
  test_setup_kind_sets_podman_provider; do
  "$test"
done

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]