#!/usr/bin/env bash
# Fake-binary unit tests for _tests/e2e_lib.sh. No cluster is created and no
# image is pulled.
# shellcheck disable=SC2030,SC2031,SC2034  # env is deliberately scoped to subshells
set -Eeuo pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$TEST_DIR/.." && pwd)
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
assert_order() {
  local first second first_line second_line
  first_line=$(grep -Fn -- "$1" "$FAKE_CALLS" | head -n 1 | cut -d: -f1 || true)
  second_line=$(grep -Fn -- "$2" "$FAKE_CALLS" | tail -n 1 | cut -d: -f1 || true)
  if [ -n "$first_line" ] && [ -n "$second_line" ] && [ "$first_line" -lt "$second_line" ]; then
    ok
  else
    bad "expected '$1' before '$2' (lines ${first_line:-none}, ${second_line:-none})"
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
  exit 0
fi
if [[ "$*" == *"get secret valkey-creds"* ]]; then
  case "$*" in
    *data.username*) printf '%s' "${FAKE_SECRET_USERNAME_B64:-}" ;;
    *data.password*) printf '%s' "${FAKE_SECRET_PASSWORD_B64:-}" ;;
  esac
  exit 0
fi
if [[ "$*" == *"get statefulset drycc-valkey"* && "$*" == *jsonpath* ]]; then
  printf '%s' "${FAKE_STATEFULSET_IMAGE:-registry.drycc.cc/drycc/valkey:e2e-live}"
  exit 0
fi
if [[ "$*" == *"get pods -l app=drycc-valkey"* && "$*" == *jsonpath* ]]; then
  i=0
  while [ "$i" -lt "${FAKE_READY_PODS:-0}" ]; do
    printf 'True\n'
    i=$((i + 1))
  done
  exit 0
fi
if [[ "$*" == *"apply"* && "$*" == *"-f -"* ]]; then
  cat >> "$FAKE_CALLS.stdin"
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
  exec)
    if [[ "$*" == *"crictl images"* ]]; then
      if [ -n "${FAKE_CRICTL_IMAGES:-}" ]; then
        printf '%s\n' "$FAKE_CRICTL_IMAGES"
      elif [ -n "${VERSION:-}" ]; then
        printf 'registry.drycc.cc/drycc/valkey %s abc123\n' "$VERSION"
      fi
    fi
    ;;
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

test_build_and_load_uses_exact_commit_tag() {
  local saved_version=${VERSION-} saved_codename=${CODENAME-} tag
  unset VERSION CODENAME
  CLUSTER=e2e-test-cluster
  : > "$FAKE_CALLS"
  : > "$FAKE_CALLS.stdin"
  if ! build_and_load > /dev/null 2>&1; then
    bad "build_and_load failed"
  else
    tag=${VERSION:-}
    if [[ "$tag" =~ ^e2e-abc1234-[0-9]+$ ]]; then
      ok
    else
      bad "VERSION was '$tag'"
    fi
    assert_called "make -C $REPO_ROOT podman-build DRYCC_REGISTRY=registry.drycc.cc VERSION=$tag CODENAME=trixie"
    assert_called "podman save --format docker-archive -o $E2E_TMP/registry.drycc.cc_drycc_valkey_$tag.tar"
    assert_called "kind load image-archive $E2E_TMP/registry.drycc.cc_drycc_valkey_$tag.tar --name $CLUSTER"
    assert_called "podman exec $CLUSTER-control-plane crictl images"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
}

test_build_and_load_honors_version_and_codename() {
  local saved_version=${VERSION-} saved_codename=${CODENAME-}
  VERSION=e2e-x
  CODENAME=bookworm
  export VERSION CODENAME
  CLUSTER=e2e-test-cluster
  : > "$FAKE_CALLS"
  if ! build_and_load > /dev/null 2>&1; then
    bad "build_and_load with explicit values failed"
  else
    assert_called "make -C $REPO_ROOT podman-build DRYCC_REGISTRY=registry.drycc.cc VERSION=e2e-x CODENAME=bookworm"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
}

test_install_chart_exact_command() {
  local saved_version=${VERSION-}
  VERSION=e2e-x
  export VERSION
  : > "$FAKE_CALLS"
  if ! install_chart drycc-valkey "$REPO_ROOT/_tests/values.yaml" > /dev/null 2>&1; then
    bad "install_chart failed"
  else
    assert_called "helm dependency build $REPO_ROOT/charts/valkey"
    assert_called "helm upgrade --install valkey $REPO_ROOT/charts/valkey -n drycc-valkey --create-namespace -f $REPO_ROOT/_tests/values.yaml --set imageTag=e2e-x --set imagePullPolicy=IfNotPresent"
    refute_called "storage"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
}

test_install_chart_requires_version() {
  local saved_version=${VERSION-}
  unset VERSION
  : > "$FAKE_CALLS"
  if expect_failure install_chart drycc-valkey "$REPO_ROOT/_tests/values.yaml"; then
    refute_called "helm upgrade --install"
  else
    bad "install_chart accepted a missing VERSION"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; fi
}

test_upgrade_chart_derives_tag_on_reuse() {
  local saved_version=${VERSION-}
  unset VERSION
  : > "$FAKE_CALLS"
  if ! upgrade_chart drycc-valkey "$REPO_ROOT/_tests/values.yaml" > /dev/null 2>&1; then
    bad "upgrade_chart failed"
  else
    assert_called "helm upgrade valkey $REPO_ROOT/charts/valkey -n drycc-valkey -f $REPO_ROOT/_tests/values.yaml --set imageTag=e2e-live --set imagePullPolicy=IfNotPresent"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; fi
}

test_persistence_fixtures_render_image_and_reset_owned_resources() {
  local saved_version=${VERSION-} saved_ready=${FAKE_READY_PODS:-}
  VERSION=e2e-x
  export VERSION
  FAKE_READY_PODS=3
  export FAKE_READY_PODS
  : > "$FAKE_CALLS"
  if ! ensure_persistence_install > /dev/null 2>&1; then
    bad "ensure_persistence_install failed"
  else
    assert_order "kubectl create namespace drycc-valkey-persistence" \
      "helm uninstall valkey -n drycc-valkey-persistence --wait"
    assert_order "helm uninstall valkey -n drycc-valkey-persistence --wait" \
      "kubectl -n drycc-valkey-persistence delete pvc valkey-data-drycc-valkey-0 --ignore-not-found"
    assert_order "kubectl -n drycc-valkey-persistence delete pvc valkey-data-drycc-valkey-0 --ignore-not-found" \
      "kubectl delete pv valkey-e2e-data-0 --ignore-not-found"
    assert_order "kubectl delete pv valkey-e2e-data-0 --ignore-not-found" \
      "kubectl -n drycc-valkey-persistence delete job valkey-e2e-prepare-data --ignore-not-found"
    assert_order "kubectl -n drycc-valkey-persistence delete job valkey-e2e-prepare-data --ignore-not-found" \
      "kubectl apply -n drycc-valkey-persistence -f $E2E_TMP/persistent-volumes.yaml"
    assert_order "kubectl apply -n drycc-valkey-persistence -f $E2E_TMP/persistent-volumes.yaml" \
      "kubectl -n drycc-valkey-persistence wait --for=condition=complete job/valkey-e2e-prepare-data --timeout=300s"
    assert_order "kubectl -n drycc-valkey-persistence wait --for=condition=complete job/valkey-e2e-prepare-data --timeout=300s" \
      "helm upgrade --install valkey $REPO_ROOT/charts/valkey -n drycc-valkey-persistence --create-namespace -f $REPO_ROOT/_tests/values-persistence.yaml --set imageTag=e2e-x --set imagePullPolicy=IfNotPresent"
    if grep -Fq "image: registry.drycc.cc/drycc/valkey:e2e-x" "$E2E_TMP/persistent-volumes.yaml"; then
      ok
    else
      bad "persistence fixture did not render the exact image"
    fi
    refute_called "__VALKEY_IMAGE__"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_ready" ]; then export FAKE_READY_PODS=$saved_ready; else unset FAKE_READY_PODS; fi
}

test_valkey_credentials_reads_secret_without_printing() {
  local output username_b64 password_b64 empty_b64
  # shellcheck disable=SC2016  # the literal password deliberately contains $
  local literal_password='p&*$s'
  username_b64=$(printf 'e2e-admin' | base64 -w 0)
  password_b64=$(printf '%s' "$literal_password" | base64 -w 0)
  empty_b64=$(printf '' | base64 -w 0)
  export FAKE_SECRET_USERNAME_B64=$username_b64
  export FAKE_SECRET_PASSWORD_B64=$password_b64
  # Run in this shell (not a command substitution) so the globals persist;
  # capture output through a file to prove the helper prints nothing.
  valkey_credentials drycc-valkey > "$E2E_TMP/creds.out" 2>&1
  output=$(cat "$E2E_TMP/creds.out")
  if [ "$VALKEY_USERNAME" = "e2e-admin" ] && [ "$VALKEY_PASSWORD" = "$literal_password" ] \
    && [ -z "$output" ]; then
    ok
  else
    bad "valkey_credentials did not decode the secret without output"
  fi
  if ( FAKE_SECRET_USERNAME_B64=$empty_b64 valkey_credentials drycc-valkey ) > /dev/null 2>&1; then
    bad "valkey_credentials accepted an empty username"
  else
    ok
  fi
  unset FAKE_SECRET_USERNAME_B64 FAKE_SECRET_PASSWORD_B64
}

test_ensure_client_pod_applies_and_waits() {
  local saved_version=${VERSION-}
  VERSION=e2e-x
  export VERSION
  : > "$FAKE_CALLS"
  : > "$FAKE_CALLS.stdin"
  if ! ensure_client_pod drycc-valkey > /dev/null 2>&1; then
    bad "ensure_client_pod failed"
  else
    assert_called "kubectl apply -n drycc-valkey -f -"
    assert_called "kubectl -n drycc-valkey wait --for=condition=Ready pod/drycc-valkey-e2e-client --timeout=10s"
    if grep -Fq "image: registry.drycc.cc/drycc/valkey:e2e-x" "$FAKE_CALLS.stdin" \
      && grep -Fq "imagePullPolicy: IfNotPresent" "$FAKE_CALLS.stdin"; then
      ok
    else
      bad "client pod manifest lacks the exact image or pull policy"
    fi
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
}

for test in \
  test_require_cmd_reports_missing \
  test_cluster_name_reuse_and_unique \
  test_cleanup_deletes_only_owned_cluster \
  test_cleanup_preserves_inherited_kubeconfig \
  test_redact_removes_password_literal \
  test_setup_kind_rejects_helm_v2 \
  test_setup_kind_sets_podman_provider \
  test_build_and_load_uses_exact_commit_tag \
  test_build_and_load_honors_version_and_codename \
  test_install_chart_exact_command \
  test_install_chart_requires_version \
  test_upgrade_chart_derives_tag_on_reuse \
  test_persistence_fixtures_render_image_and_reset_owned_resources \
  test_valkey_credentials_reads_secret_without_printing \
  test_ensure_client_pod_applies_and_waits; do
  "$test"
done

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]