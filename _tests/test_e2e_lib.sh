#!/usr/bin/env bash
# Fake-binary unit tests for _tests/e2e_lib.sh. No cluster is created and no
# image is pulled.
# shellcheck disable=SC2016,SC2030,SC2031,SC2034  # literal patterns and subshell env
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
if [ "${FAKE_KUBECTL_HANG:-0}" = "1" ]; then
  sleep 8
fi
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
  printf '%s' "${FAKE_STATEFULSET_IMAGE:-registry.drycc.dev/drycc/valkey:e2e-live}"
  exit 0
fi
if [[ "$*" == *"get pods -l app=drycc-valkey"* && "$*" == *"metadata.name"* ]]; then
  printf '%s' "${FAKE_POD_NAMES:-drycc-valkey-0 drycc-valkey-1 drycc-valkey-2}"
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
if [[ "$*" == *"get pvc"* && "$*" == *jsonpath* ]]; then
  for phase in ${FAKE_PVC_PHASES:-Bound Bound Bound}; do
    printf '%s\n' "$phase"
  done
  exit 0
fi
if [[ "$*" == *"init-stack valkey-cli"* ]]; then
  ordinal=99
  if [[ "$*" =~ pod/drycc-valkey-([0-9]+) ]]; then
    ordinal=${BASH_REMATCH[1]}
  fi
  case "$*" in
    *" sentinel get-master-addr-by-name"*)
      printf '\n%s\n6379\n' "${FAKE_SENTINEL_MASTER:-drycc-valkey-0.drycc-valkey}"
      exit 0
      ;;
    *" sentinel ckquorum"*)
      printf 'OK 3 usable Sentinels. Quorum is 2.\n'
      exit 0
      ;;
    *" info persistence"*)
      printf 'aof_enabled:%s\naof_current_size:%s\n' \
        "${FAKE_AOF_ENABLED:-1}" "${FAKE_AOF_SIZE:-4096}"
      exit 0
      ;;
    *" info server"*)
      run_id=${FAKE_RUN_ID:-abc}
      if [[ "$*" == *"-h drycc-valkey -p 16379"* ]]; then
        run_id=${FAKE_PROXY_RUN_ID:-$run_id}
      fi
      printf 'run_id:%s\n' "$run_id"
      exit 0
      ;;
    *" info replication"*)
      if [ "$ordinal" = "${FAKE_MASTER_ORDINAL:-0}" ] \
        || { [ "${FAKE_EXTRA_MASTER:-0}" = 1 ] && [ "$ordinal" = 1 ]; }; then
        printf 'role:master\n'
      else
        printf 'role:slave\nmaster_host:drycc-valkey-%s.drycc-valkey\nmaster_link_status:%s\n' \
          "${FAKE_MASTER_ORDINAL:-0}" "${FAKE_LINK_STATUS:-up}"
      fi
      exit 0
      ;;
    *" role")
      if [ "$ordinal" = "${FAKE_MASTER_ORDINAL:-0}" ] \
        || { [ "${FAKE_EXTRA_MASTER:-0}" = 1 ] && [ "$ordinal" = 1 ]; }; then
        printf '\nmaster\n'
      else
        printf '\nslave\n'
      fi
      exit 0
      ;;
    *" wait "*) printf '%s\n' "${FAKE_WAIT_ACKS:-1}"; exit 0 ;;
    *" ping") printf '%s\n' "${FAKE_PING:-PONG}"; exit 0 ;;
    *" set "*) printf 'OK\n'; exit 0 ;;
    *" get "*) printf '%s\n' "${FAKE_VALUE:-value}"; exit 0 ;;
  esac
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
        printf '%s %s abc123\n' "${FAKE_IMAGE_REPO:-registry.drycc.dev/drycc/valkey}" "$VERSION"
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
if [[ "$*" == *"/metrics"* ]]; then
  printf 'redis_up %s\n' "${FAKE_METRICS_UP:-1}"
fi
exit 0
EOF

chmod +x "$E2E_TMP/bin/"*
# shellcheck source=/dev/null
source "$TEST_DIR/e2e_lib.sh"
# Test fixture only: the harness itself requires Woodpecker to inject
# DEV_REGISTRY and has no default.
export DEV_REGISTRY=registry.drycc.dev
VALKEY_USERNAME="e2e-admin"
# shellcheck disable=SC2016  # the test password deliberately contains $
VALKEY_PASSWORD='p&*$s'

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

test_cleanup_refuses_unowned_cluster() {
  local tmpdir="$E2E_TMP/cleanup-unowned"
  mkdir -p "$tmpdir"
  : > "$FAKE_CALLS"
  (
    E2E_TMP=$tmpdir
    CLUSTER="existing-cluster"
    CLUSTER_OWNED=0
    KUBECONFIG=/dev/null
    E2E_KEEP=0
    E2E_REUSE=0
    cleanup
  )
  refute_called "kind delete cluster --name existing-cluster"
}

test_setup_kind_refuses_preexisting_cluster() {
  : > "$FAKE_CALLS"
  if FAKE_KIND_HAS_CLUSTER=1 E2E_REUSE=0 bash -c '
    source "$1"
    CLUSTER="existing-cluster"
    export CLUSTER
    KUBECONFIG=/dev/null
    setup_kind
  ' _ "$TEST_DIR/e2e_lib.sh" > /dev/null 2>&1; then
    bad "setup_kind accepted a pre-existing cluster name"
  else
    ok
  fi
  refute_called "kind create cluster"
  refute_called "kind delete cluster"
}

test_setup_kind_marks_owned_cluster() {
  local owned
  owned=$(bash -c '
    source "$1"
    CLUSTER="drycc-valkey-e2e-new"
    KUBECONFIG=/dev/null
    setup_kind > /dev/null 2>&1
    printf "%s" "$CLUSTER_OWNED"
  ' _ "$TEST_DIR/e2e_lib.sh")
  if [ "$owned" = "1" ]; then ok; else bad "a newly created cluster was not marked owned"; fi
}

hang_forever() {
  sleep 8
  return 1
}

test_wait_for_bounds_hung_command() {
  local started=$SECONDS elapsed
  if wait_for 2 hang_forever; then
    bad "wait_for accepted a command that never succeeded"
  fi
  elapsed=$((SECONDS - started))
  if [ "$elapsed" -le 5 ]; then
    ok
  else
    bad "wait_for did not bound a hung command (elapsed ${elapsed}s)"
  fi
}

test_pod_names_bounds_hung_kubectl() {
  local started=$SECONDS elapsed
  export FAKE_KUBECTL_HANG=1
  export KUBECTL_TIMEOUT=2
  pod_names drycc-valkey > /dev/null 2>&1 || true
  elapsed=$((SECONDS - started))
  unset FAKE_KUBECTL_HANG KUBECTL_TIMEOUT
  if [ "$elapsed" -le 5 ]; then
    ok
  else
    bad "pod_names did not bound a hung kubectl (elapsed ${elapsed}s)"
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
    CLUSTER="e2e-test-cluster"
    CLUSTER_OWNED=1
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
    CLUSTER="e2e-test-cluster"
    CLUSTER_OWNED=1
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
    CLUSTER="e2e-test-cluster"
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
    CLUSTER="e2e-test-cluster"
    KUBECONFIG=/dev/null
    unset KIND_EXPERIMENTAL_PROVIDER
    setup_kind > /dev/null 2>&1
    printf "%s" "$KIND_EXPERIMENTAL_PROVIDER"
  ' _ "$TEST_DIR/e2e_lib.sh")
  if [ "$provider" = "podman" ]; then ok; else bad "provider was '$provider'"; fi
  inherited=$(KIND_EXPERIMENTAL_PROVIDER=docker bash -c '
    source "$1"
    CLUSTER="e2e-test-cluster"
    KUBECONFIG=/dev/null
    setup_kind > /dev/null 2>&1
    printf "%s" "$KIND_EXPERIMENTAL_PROVIDER"
  ' _ "$TEST_DIR/e2e_lib.sh")
  if [ "$inherited" = "docker" ]; then ok; else bad "inherited provider became '$inherited'"; fi
}

test_build_and_load_uses_exact_commit_tag() {
  local saved_version=${VERSION-} saved_codename=${CODENAME-} tag
  unset VERSION
  CODENAME="bookworm"
  export CODENAME
  CLUSTER="e2e-test-cluster"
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
    assert_called "make -C $REPO_ROOT podman-build DRYCC_REGISTRY=registry.drycc.dev VERSION=$tag CODENAME=bookworm"
    assert_called "podman save --format docker-archive -o $E2E_TMP/registry.drycc.dev_drycc_valkey_$tag.tar"
    assert_called "kind load image-archive $E2E_TMP/registry.drycc.dev_drycc_valkey_$tag.tar --name $CLUSTER"
    assert_called "podman exec $CLUSTER-control-plane crictl images"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
}

test_build_and_load_requires_codename() {
  local saved_version=${VERSION-} saved_codename=${CODENAME-}
  unset VERSION CODENAME
  CLUSTER="e2e-test-cluster"
  : > "$FAKE_CALLS"
  if expect_failure build_and_load; then
    refute_called "podman-build"
  else
    bad "build_and_load accepted a missing CODENAME"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
}

test_build_and_load_requires_dev_registry() {
  local saved_version=${VERSION-} saved_codename=${CODENAME-} saved_dev=${DEV_REGISTRY-}
  unset VERSION DEV_REGISTRY
  CODENAME="bookworm"
  export CODENAME
  CLUSTER="e2e-test-cluster"
  : > "$FAKE_CALLS"
  if expect_failure build_and_load; then
    refute_called "podman-build"
  else
    bad "build_and_load accepted a missing DEV_REGISTRY"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
  if [ -n "$saved_dev" ]; then export DEV_REGISTRY=$saved_dev; else unset DEV_REGISTRY; fi
}

test_build_and_load_honors_version_and_codename() {
  local saved_version=${VERSION-} saved_codename=${CODENAME-}
  VERSION="e2e-x"
  CODENAME=bookworm
  export VERSION CODENAME
  CLUSTER="e2e-test-cluster"
  : > "$FAKE_CALLS"
  if ! build_and_load > /dev/null 2>&1; then
    bad "build_and_load with explicit values failed"
  else
    assert_called "make -C $REPO_ROOT podman-build DRYCC_REGISTRY=registry.drycc.dev VERSION=e2e-x CODENAME=bookworm"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
}

test_install_chart_exact_command() {
  local saved_version=${VERSION-}
  VERSION="e2e-x"
  export VERSION
  : > "$FAKE_CALLS"
  if ! install_chart drycc-valkey "$REPO_ROOT/_tests/values.yaml" > /dev/null 2>&1; then
    bad "install_chart failed"
  else
    assert_called "helm dependency build $REPO_ROOT/charts/valkey"
    assert_called "helm upgrade --install valkey $REPO_ROOT/charts/valkey -n drycc-valkey --create-namespace -f $REPO_ROOT/_tests/values.yaml --set imageRegistry=registry.drycc.dev --set imageTag=e2e-x --set imagePullPolicy=IfNotPresent"
    refute_called "storage"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
}

test_build_and_load_honors_dev_registry() {
  local saved_version=${VERSION-} saved_dev=${DEV_REGISTRY-} saved_codename=${CODENAME-} tag
  unset VERSION
  CODENAME="bookworm"
  export CODENAME
  export DEV_REGISTRY=registry.example.test
  export FAKE_IMAGE_REPO=registry.example.test/drycc/valkey
  CLUSTER="e2e-test-cluster"
  : > "$FAKE_CALLS"
  if ! build_and_load > /dev/null 2>&1; then
    bad "build_and_load failed with DEV_REGISTRY"
  else
    tag=${VERSION:-}
    assert_called "make -C $REPO_ROOT podman-build DRYCC_REGISTRY=registry.example.test VERSION=$tag CODENAME=bookworm"
    assert_called "podman save --format docker-archive -o $E2E_TMP/registry.example.test_drycc_valkey_$tag.tar"
    assert_called "podman exec $CLUSTER-control-plane crictl images"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_dev" ]; then export DEV_REGISTRY=$saved_dev; else unset DEV_REGISTRY; fi
  if [ -n "$saved_codename" ]; then export CODENAME=$saved_codename; else unset CODENAME; fi
  unset FAKE_IMAGE_REPO
}

test_install_chart_honors_dev_registry() {
  local saved_version=${VERSION-} saved_dev=${DEV_REGISTRY-}
  VERSION="e2e-x"
  export VERSION
  export DEV_REGISTRY=registry.example.test
  : > "$FAKE_CALLS"
  if ! install_chart drycc-valkey "$REPO_ROOT/_tests/values.yaml" > /dev/null 2>&1; then
    bad "install_chart failed with DEV_REGISTRY"
  else
    assert_called "helm upgrade --install valkey $REPO_ROOT/charts/valkey -n drycc-valkey --create-namespace -f $REPO_ROOT/_tests/values.yaml --set imageRegistry=registry.example.test --set imageTag=e2e-x --set imagePullPolicy=IfNotPresent"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
  if [ -n "$saved_dev" ]; then export DEV_REGISTRY=$saved_dev; else unset DEV_REGISTRY; fi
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
    assert_called "helm upgrade valkey $REPO_ROOT/charts/valkey -n drycc-valkey -f $REPO_ROOT/_tests/values.yaml --set imageRegistry=registry.drycc.dev --set imageTag=e2e-live --set imagePullPolicy=IfNotPresent"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; fi
}

test_persistence_fixtures_render_image_and_reset_owned_resources() {
  local saved_version=${VERSION-} saved_ready=${FAKE_READY_PODS:-}
  VERSION="e2e-x"
  export VERSION
  FAKE_READY_PODS=3
  export FAKE_READY_PODS
  : > "$FAKE_CALLS"
  if ! ensure_persistence_install > /dev/null 2>&1; then
    bad "ensure_persistence_install failed"
  else
    assert_order "kubectl delete namespace drycc-valkey-persistence --ignore-not-found --wait=true --timeout=180s" \
      "kubectl create namespace drycc-valkey-persistence"
    assert_order "kubectl create namespace drycc-valkey-persistence" \
      "kubectl delete pv valkey-e2e-data-0 --ignore-not-found --wait=false"
    assert_order "kubectl delete pv valkey-e2e-data-0 --ignore-not-found --wait=false" \
      "kubectl apply -n drycc-valkey-persistence -f $E2E_TMP/persistent-volumes.yaml"
    assert_order "kubectl apply -n drycc-valkey-persistence -f $E2E_TMP/persistent-volumes.yaml" \
      "kubectl -n drycc-valkey-persistence wait --for=condition=complete job/valkey-e2e-prepare-data --timeout=300s"
    assert_order "kubectl -n drycc-valkey-persistence wait --for=condition=complete job/valkey-e2e-prepare-data --timeout=300s" \
      "helm upgrade --install valkey $REPO_ROOT/charts/valkey -n drycc-valkey-persistence --create-namespace -f $REPO_ROOT/_tests/values-persistence.yaml --set imageRegistry=registry.drycc.dev --set imageTag=e2e-x --set imagePullPolicy=IfNotPresent"
    refute_called "helm uninstall valkey -n drycc-valkey-persistence"
    refute_called "delete pvc"
    if grep -Fq "image: registry.drycc.dev/drycc/valkey:e2e-x" "$E2E_TMP/persistent-volumes.yaml"; then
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

test_ensure_client_pod_requires_dev_registry() {
  local tmpdir="$E2E_TMP/client-no-dev"
  mkdir -p "$tmpdir"
  : > "$FAKE_CALLS"
  if (
    E2E_TMP=$tmpdir
    unset DEV_REGISTRY
    ensure_client_pod drycc-valkey
  ) > /dev/null 2>&1; then
    bad "ensure_client_pod accepted a missing DEV_REGISTRY"
  else
    ok
  fi
  refute_called "kubectl apply"
}

test_orchestrator_requires_dev_registry() {
  local child="$E2E_TMP/orchestrator-no-dev"
  mkdir -p "$child"
  : > "$FAKE_CALLS"
  if (
    E2E_TMP=$child
    unset DEV_REGISTRY
    CODENAME="bookworm"
    bash "$TEST_DIR/valkey-e2e.sh" --only auth
  ) > /dev/null 2>&1; then
    bad "the orchestrator accepted a missing DEV_REGISTRY"
  else
    ok
  fi
  refute_called "kind create cluster"
  refute_called "kubectl apply"
}

test_ensure_client_pod_applies_and_waits() {
  local saved_version=${VERSION-}
  VERSION="e2e-x"
  export VERSION
  : > "$FAKE_CALLS"
  : > "$FAKE_CALLS.stdin"
  if ! ensure_client_pod drycc-valkey > /dev/null 2>&1; then
    bad "ensure_client_pod failed"
  else
    assert_called "kubectl -n drycc-valkey delete pod drycc-valkey-e2e-client --ignore-not-found --grace-period=0 --force"
    assert_order "kubectl -n drycc-valkey delete pod drycc-valkey-e2e-client --ignore-not-found --grace-period=0 --force" \
      "kubectl apply -n drycc-valkey -f -"
    assert_called "kubectl -n drycc-valkey wait --for=condition=Ready pod/drycc-valkey-e2e-client --timeout=10s"
    if grep -Fq "image: registry.drycc.dev/drycc/valkey:e2e-x" "$FAKE_CALLS.stdin" \
      && grep -Fq "imagePullPolicy: IfNotPresent" "$FAKE_CALLS.stdin"; then
      ok
    else
      bad "client pod manifest lacks the exact image or pull policy"
    fi
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
}

test_client_valkey_cli_execs_in_client_pod() {
  local out
  : > "$FAKE_CALLS"
  out=$(client_valkey_cli drycc-valkey ping)
  if [ "$out" = "PONG" ]; then ok; else bad "client ping output was '$out'"; fi
  assert_called "kubectl -n drycc-valkey exec drycc-valkey-e2e-client -- init-stack valkey-cli --user e2e-admin -a $VALKEY_PASSWORD --no-auth-warning ping"
}

test_proxy_ping_accepts_pong_rejects_error() {
  export FAKE_PING=PONG
  : > "$FAKE_CALLS"
  if assert_proxy_ping drycc-valkey; then ok; else bad "PONG was rejected"; fi
  assert_called "kubectl -n drycc-valkey exec drycc-valkey-e2e-client -- init-stack valkey-cli --user e2e-admin -a $VALKEY_PASSWORD --no-auth-warning -h drycc-valkey -p 16379 ping"
  export FAKE_PING=WRONGPASS
  if assert_proxy_ping drycc-valkey; then bad "WRONGPASS was accepted"; else ok; fi
  unset FAKE_PING
}

test_proxy_set_get_uses_service_endpoint() {
  export FAKE_VALUE=ok
  : > "$FAKE_CALLS"
  if assert_proxy_set_get drycc-valkey probe ok; then
    ok
  else
    bad "proxy SET/GET failed"
  fi
  assert_called "kubectl -n drycc-valkey exec drycc-valkey-e2e-client -- init-stack valkey-cli --user e2e-admin -a $VALKEY_PASSWORD --no-auth-warning -h drycc-valkey -p 16379 set probe ok"
  assert_called "kubectl -n drycc-valkey exec drycc-valkey-e2e-client -- init-stack valkey-cli --user e2e-admin -a $VALKEY_PASSWORD --no-auth-warning -h drycc-valkey -p 16379 get probe"
  unset FAKE_VALUE
}

test_master_pod_requires_exactly_one_master() {
  export FAKE_MASTER_ORDINAL=0
  if [ "$(master_pod drycc-valkey)" = "drycc-valkey-0" ]; then
    ok
  else
    bad "master_pod did not return ordinal zero"
  fi
  export FAKE_MASTER_ORDINAL=99
  if master_pod drycc-valkey > /dev/null 2>&1; then bad "master_pod accepted no master"; else ok; fi
  export FAKE_MASTER_ORDINAL=0
  export FAKE_EXTRA_MASTER=1
  if master_pod drycc-valkey > /dev/null 2>&1; then bad "master_pod accepted two masters"; else ok; fi
  unset FAKE_EXTRA_MASTER
}

test_sentinel_master_and_quorum_parsing() {
  export FAKE_SENTINEL_MASTER=drycc-valkey-0.drycc-valkey
  if [ "$(sentinel_master drycc-valkey drycc-valkey-1)" = "drycc-valkey-0.drycc-valkey" ]; then
    ok
  else
    bad "sentinel_master did not return the announce hostname"
  fi
  if sentinel_quorum drycc-valkey drycc-valkey-1; then ok; else bad "OK quorum was rejected"; fi
  export FAKE_SENTINEL_MASTER=not-a-valkey-host
  if sentinel_master drycc-valkey drycc-valkey-1 > /dev/null 2>&1; then
    bad "sentinel_master accepted an invalid hostname"
  else
    ok
  fi
  unset FAKE_SENTINEL_MASTER
}

test_wait_replication_requires_link_up() {
  export FAKE_MASTER_ORDINAL=0
  export FAKE_LINK_STATUS=up
  if replication_ok drycc-valkey; then ok; else bad "healthy replication was rejected"; fi
  export FAKE_LINK_STATUS=down
  if replication_ok drycc-valkey; then bad "a down link was accepted"; else ok; fi
  unset FAKE_LINK_STATUS
}

test_wait_master_change_bounded() {
  export FAKE_MASTER_ORDINAL=1
  if [ "$(wait_master_change drycc-valkey drycc-valkey-0 2)" = "drycc-valkey-1" ]; then
    ok
  else
    bad "wait_master_change did not return the new master"
  fi
  export FAKE_MASTER_ORDINAL=0
  if wait_master_change drycc-valkey drycc-valkey-0 2 > /dev/null 2>&1; then
    bad "wait_master_change returned while the master was unchanged"
  else
    ok
  fi
}

test_assert_aof_enabled() {
  export FAKE_AOF_ENABLED=1
  export FAKE_AOF_SIZE=4096
  if assert_aof_enabled drycc-valkey drycc-valkey-0; then ok; else bad "enabled AOF was rejected"; fi
  export FAKE_AOF_ENABLED=0
  if assert_aof_enabled drycc-valkey drycc-valkey-0; then bad "disabled AOF was accepted"; else ok; fi
  export FAKE_AOF_ENABLED=1
  export FAKE_AOF_SIZE=0
  if assert_aof_enabled drycc-valkey drycc-valkey-0; then bad "empty AOF was accepted"; else ok; fi
  unset FAKE_AOF_ENABLED FAKE_AOF_SIZE
}

test_assert_proxy_routes_master() {
  export FAKE_MASTER_ORDINAL=0
  export FAKE_RUN_ID=abc
  export FAKE_PROXY_RUN_ID=abc
  if assert_proxy_routes_master drycc-valkey; then ok; else bad "matching run_ids were rejected"; fi
  export FAKE_PROXY_RUN_ID=other
  if assert_proxy_routes_master drycc-valkey; then bad "a mismatched proxy run_id was accepted"; else ok; fi
  unset FAKE_RUN_ID FAKE_PROXY_RUN_ID
}

test_port_forward_metrics_records_and_cleanup_stops() {
  : > "$FAKE_CALLS"
  port_forward_metrics drycc-valkey
  assert_called "kubectl -n drycc-valkey port-forward pod/drycc-valkey-0 19121:9121"
  if [ -n "$METRICS_PORT_FORWARD_PID" ]; then ok; else bad "metrics port-forward PID was not recorded"; fi
  stop_port_forward_metrics
  if [ -z "$METRICS_PORT_FORWARD_PID" ]; then ok; else bad "metrics port-forward PID was not cleared"; fi
}

test_assert_metrics_up() {
  export FAKE_METRICS_UP=1
  if assert_metrics_up; then ok; else bad "redis_up 1 was rejected"; fi
  export FAKE_METRICS_UP=0
  if assert_metrics_up; then bad "redis_up 0 was accepted"; else ok; fi
  unset FAKE_METRICS_UP
}

test_helpers_never_print_password() {
  local output
  export FAKE_MASTER_ORDINAL=0
  output=$(
    {
      assert_proxy_ping drycc-valkey
      master_pod drycc-valkey
      replication_ok drycc-valkey
    } 2>&1
  ) || true
  if [[ "$output" != *"$VALKEY_PASSWORD"* ]]; then
    ok
  else
    bad "a helper printed the password"
  fi
}

test_orchestrator_list_core_and_extended() {
  local core extended
  core=$(PROFILE=core bash "$TEST_DIR/valkey-e2e.sh" --list || true)
  if [ "$core" = $'install\nauth\nfailover\npersistence' ]; then
    ok
  else
    bad "core --list was: $core"
  fi
  extended=$(PROFILE=extended bash "$TEST_DIR/valkey-e2e.sh" --list || true)
  if [ "$extended" = $'install\nauth\nfailover\npersistence\nscale\nupgrade\nforce-failover' ]; then
    ok
  else
    bad "extended --list was: $extended"
  fi
}

test_orchestrator_unknown_scenario_fails_without_cluster() {
  local child="$E2E_TMP/orchestrator-unknown"
  mkdir -p "$child"
  : > "$FAKE_CALLS"
  if E2E_TMP=$child bash "$TEST_DIR/valkey-e2e.sh" --only missing > /dev/null 2>&1; then
    bad "unknown scenario was accepted"
  else
    ok
  fi
  refute_called "kind create cluster"
  refute_called "kind delete cluster"
}

test_install_scenario_wires_exact_steps() {
  local script="$TEST_DIR/valkey-e2e.sh" needle
  for needle in \
    'build_and_load' \
    'install_chart "$VALKEY_NAMESPACE" "$REPO_ROOT/_tests/values.yaml"' \
    'wait_statefulset_ready "$VALKEY_NAMESPACE" 3' \
    'ensure_client_pod "$VALKEY_NAMESPACE"' \
    'valkey_credentials "$VALKEY_NAMESPACE"' \
    'assert_proxy_ping' \
    'wait_quorum' \
    'wait_replication' \
    'assert_proxy_routes_master' \
    'port_forward_metrics' \
    'assert_metrics_up'; do
    if grep -Fq -- "$needle" "$script"; then
      ok
    else
      bad "install scenario lacks: $needle"
    fi
  done
}

test_install_scenario_retries_transient_proxy_and_metrics() {
  local script="$TEST_DIR/valkey-e2e.sh"
  if grep -Eq 'wait_for [0-9]+ assert_proxy_ping' "$script"; then
    ok
  else
    bad "install scenario does not bound-retry the proxy PING"
  fi
  if grep -Eq 'wait_for [0-9]+ assert_metrics_up' "$script"; then
    ok
  else
    bad "install scenario does not bound-retry the metrics assertion"
  fi
}

test_auth_rejected_helper() {
  export FAKE_PING=WRONGPASS
  if assert_auth_rejected drycc-valkey e2e-admin wrong-password; then
    ok
  else
    bad "WRONGPASS was not recognized as a rejection"
  fi
  export FAKE_PING=PONG
  if assert_auth_rejected drycc-valkey e2e-admin wrong-password; then
    bad "a PONG was accepted as a rejected credential"
  else
    ok
  fi
  unset FAKE_PING
}

test_auth_scenario_wires_acl_and_rejections() {
  local script="$TEST_DIR/valkey-e2e.sh" needle
  for needle in \
    'require_base_install' \
    '"$VALKEY_USERNAME"' \
    '--user default' \
    'assert_auth_rejected'; do
    if grep -Fq -- "$needle" "$script"; then
      ok
    else
      bad "auth scenario lacks: $needle"
    fi
  done
}

test_failover_scenario_wires_master_change_and_run_id() {
  local script="$TEST_DIR/valkey-e2e.sh" needle
  for needle in \
    'master_pod' \
    'delete pod "$old_master"' \
    'wait_master_change' \
    'wait_statefulset_ready' \
    'wait_replication' \
    'assert_proxy_routes_master' \
    'server_is_replica' \
    'assert_proxy_set_get_acked "$VALKEY_NAMESPACE" "$key" "$value" 2'; do
    if grep -Fq -- "$needle" "$script"; then
      ok
    else
      bad "failover scenario lacks: $needle"
    fi
  done
}

test_ensure_client_pod_derives_tag_on_reuse() {
  local saved_version=${VERSION-}
  unset VERSION
  : > "$FAKE_CALLS"
  : > "$FAKE_CALLS.stdin"
  if ( ensure_client_pod drycc-valkey ) > /dev/null 2>&1; then
    if grep -Fq "image: registry.drycc.dev/drycc/valkey:e2e-live" "$FAKE_CALLS.stdin"; then
      ok
    else
      bad "client pod did not use the live StatefulSet image tag"
    fi
  else
    bad "ensure_client_pod failed without VERSION"
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
}

test_persistence_scenario_is_self_contained() {
  local script="$TEST_DIR/valkey-e2e.sh" block
  block=$(awk '/^scenario_persistence\(\)/,/^}/' "$script")
  if printf '%s' "$block" | grep -Fq 'ensure_persistence_install' \
    && printf '%s' "$block" | grep -Fq 'VALKEY_PERSISTENCE_NAMESPACE'; then
    ok
  else
    bad "persistence scenario does not own its namespace/install"
  fi
  if printf '%s' "$block" | grep -Fq 'ensure_base_install'; then
    bad "persistence scenario must not reuse the non-persistent release"
  else
    ok
  fi
}

test_persistence_scenario_asserts_pvc_and_aof() {
  local script="$TEST_DIR/valkey-e2e.sh" block needle
  block=$(awk '/^scenario_persistence\(\)/,/^}/' "$script")
  for needle in \
    'wait_pvc_bound' \
    'assert_aof_enabled' \
    '--set replicas=0' \
    '--set replicas=3' \
    'assert_key_value'; do
    if printf '%s' "$block" | grep -Fq -- "$needle"; then
      ok
    else
      bad "persistence scenario lacks: $needle"
    fi
  done
}

test_wait_pvc_bound_requires_all_three() {
  export FAKE_PVC_PHASES="Bound Bound Pending"
  if wait_pvc_bound drycc-valkey-persistence 3; then
    bad "wait_pvc_bound accepted a Pending PVC"
  else
    ok
  fi
  export FAKE_PVC_PHASES="Bound Bound Bound"
  if wait_pvc_bound drycc-valkey-persistence 3; then ok; else bad "three Bound PVCs were rejected"; fi
  unset FAKE_PVC_PHASES
}

test_persistence_writes_before_aof_size_assert() {
  local script="$TEST_DIR/valkey-e2e.sh" block set_line aof_line
  block=$(awk '/^scenario_persistence\(\)/,/^}/' "$script")
  set_line=$(printf '%s\n' "$block" | grep -n 'assert_proxy_set_get' | head -n 1 | cut -d: -f1)
  aof_line=$(printf '%s\n' "$block" | grep -n 'assert_aof_enabled' | head -n 1 | cut -d: -f1)
  if [ -n "$set_line" ] && [ -n "$aof_line" ] && [ "$set_line" -lt "$aof_line" ]; then
    ok
  else
    bad "AOF size is asserted before the first write (set=${set_line:-none}, aof=${aof_line:-none})"
  fi
}

test_persistence_resets_config_before_restart() {
  local script="$TEST_DIR/valkey-e2e.sh" block zero_line reset_line three_line
  block=$(awk '/^scenario_persistence\(\)/,/^}/' "$script")
  zero_line=$(printf '%s\n' "$block" | grep -n -- '--set replicas=0' | head -n 1 | cut -d: -f1 || true)
  reset_line=$(printf '%s\n' "$block" | grep -n 'reset_persisted_config' | head -n 1 | cut -d: -f1 || true)
  three_line=$(printf '%s\n' "$block" | grep -n -- '--set replicas=3' | head -n 1 | cut -d: -f1 || true)
  if [ -n "$zero_line" ] && [ -n "$reset_line" ] && [ -n "$three_line" ] \
    && [ "$zero_line" -lt "$reset_line" ] && [ "$reset_line" -lt "$three_line" ]; then
    ok
  else
    bad "config reset is not between scale-down and scale-up"
  fi
}

test_reset_persisted_config_keeps_data_dirs() {
  local saved_version=${VERSION-}
  VERSION="e2e-x"
  export VERSION
  : > "$FAKE_CALLS"
  : > "$FAKE_CALLS.stdin"
  if ! reset_persisted_config drycc-valkey-persistence > /dev/null 2>&1; then
    bad "reset_persisted_config failed"
  else
    assert_called "kubectl -n drycc-valkey-persistence wait --for=condition=complete job/valkey-e2e-reset-config --timeout=180s"
    if grep -Fq 'claimName: valkey-data-drycc-valkey-0' "$FAKE_CALLS.stdin" \
      && grep -Fq 'claimName: valkey-data-drycc-valkey-1' "$FAKE_CALLS.stdin" \
      && grep -Fq 'claimName: valkey-data-drycc-valkey-2' "$FAKE_CALLS.stdin" \
      && grep -Fq 'rm -f /data0/server/valkey.conf' "$FAKE_CALLS.stdin" \
      && ! grep -Fq 'appendonlydir' "$FAKE_CALLS.stdin"; then
      ok
    else
      bad "reset job does not target only the generated config files"
    fi
  fi
  if [ -n "$saved_version" ]; then export VERSION=$saved_version; else unset VERSION; fi
}

test_scale_scenario_wires_five_then_three() {
  local script="$TEST_DIR/valkey-e2e.sh" block needle
  block=$(awk '/^scenario_scale\(\)/,/^}/' "$script")
  for needle in \
    'scale statefulset/drycc-valkey --replicas=5' \
    'wait_quorum "$VALKEY_NAMESPACE" 5' \
    'wait_replication "$VALKEY_NAMESPACE" 5' \
    'scale statefulset/drycc-valkey --replicas=3' \
    'assert_key_value'; do
    if printf '%s' "$block" | grep -Fq -- "$needle"; then
      ok
    else
      bad "scale scenario lacks: $needle"
    fi
  done
}

test_upgrade_scenario_preserves_secret_and_restarts() {
  local script="$TEST_DIR/valkey-e2e.sh" block needle
  block=$(awk '/^scenario_upgrade\(\)/,/^}/' "$script")
  for needle in \
    'data.password' \
    'upgrade_chart' \
    'rollout restart statefulset/drycc-valkey' \
    'wait_replication' \
    'assert_proxy_set_get "$VALKEY_NAMESPACE" "$key" "after-upgrade"'; do
    if printf '%s' "$block" | grep -Fq -- "$needle"; then
      ok
    else
      bad "upgrade scenario lacks: $needle"
    fi
  done
  if printf '%s' "$block" | grep -Fq 'assert_key_value "$VALKEY_NAMESPACE" "$key"'; then
    bad "upgrade scenario must not assert ephemeral data across multiple rolls"
  else
    ok
  fi
}

test_force_failover_uses_grace_zero_and_bounded_wait() {
  local script="$TEST_DIR/valkey-e2e.sh" block needle
  block=$(awk '/^scenario_force_failover\(\)/,/^}/' "$script")
  for needle in \
    '--grace-period=0 --force' \
    'server_run_id "$VALKEY_NAMESPACE" "$old_master"' \
    'wait_master_run_id_change "$VALKEY_NAMESPACE" "$old_run_id" 240' \
    'assert_proxy_set_get "$VALKEY_NAMESPACE" "$key" "after-force-failover"'; do
    if printf '%s' "$block" | grep -Fq -- "$needle"; then
      ok
    else
      bad "force-failover scenario lacks: $needle"
    fi
  done
  if printf '%s' "$block" | grep -Fq 'assert_key_value "$VALKEY_NAMESPACE" "$key"'; then
    bad "force-failover must not assert async data survival"
  else
    ok
  fi
}

test_wait_master_run_id_change() {
  export FAKE_MASTER_ORDINAL=0
  export FAKE_RUN_ID=aaaa
  if wait_master_run_id_change drycc-valkey aaaa 2 > /dev/null 2>&1; then
    bad "the unchanged run_id was accepted"
  else
    ok
  fi
  export FAKE_RUN_ID=bbbb
  if [ "$(wait_master_run_id_change drycc-valkey aaaa 2)" = "drycc-valkey-0" ]; then
    ok
  else
    bad "a changed run_id did not return the new master"
  fi
  unset FAKE_RUN_ID FAKE_MASTER_ORDINAL
}

test_scale_scenario_acks_before_scaling() {
  local script="$TEST_DIR/valkey-e2e.sh" block
  block=$(awk '/^scenario_scale\(\)/,/^}/' "$script")
  if printf '%s' "$block" | grep -Fq 'assert_proxy_set_get_acked'; then
    ok
  else
    bad "scale scenario does not wait for a replica acknowledgement before scaling"
  fi
}

test_proxy_acked_requires_configured_count() {
  export FAKE_VALUE=three
  export FAKE_WAIT_ACKS=1
  if assert_proxy_set_get_acked drycc-valkey key three 2; then
    bad "one acknowledgement satisfied a two-replica requirement"
  else
    ok
  fi
  export FAKE_WAIT_ACKS=2
  if assert_proxy_set_get_acked drycc-valkey key three 2; then
    ok
  else
    bad "two acknowledgements were rejected"
  fi
  unset FAKE_VALUE FAKE_WAIT_ACKS
}

test_upgrade_scenario_captures_helm_status_before_grep() {
  local script="$TEST_DIR/valkey-e2e.sh" block
  block=$(awk '/^scenario_upgrade\(\)/,/^}/' "$script")
  if printf '%s' "$block" | grep -Fq 'release_status=$(helm status'; then
    ok
  else
    bad "upgrade scenario pipes helm status directly into grep (SIGPIPE under pipefail)"
  fi
}

yaml_list_after() {
  awk -v key="$2" '$0 == key ":" { found = 1; next } found && /^- / { print $2; next } found { exit }' "$1"
}

test_ci_and_make_contract() {
  local root="$REPO_ROOT" e2e="$REPO_ROOT/.woodpecker/e2e-linux.yml" secrets
  if grep -q '^    - pull_request$' "$root/.woodpecker/test-linux.yml"; then
    ok
  else
    bad "test-linux.yml does not run on pull_request"
  fi
  if [ -f "$e2e" ] && grep -q '^  type: e2e$' "$e2e"; then
    ok
  else
    bad "e2e-linux.yml is missing or not labelled type: e2e"
  fi
  if grep -q 'name: e2e-smoke' "$e2e" 2> /dev/null \
    && grep -q 'name: e2e-extended' "$e2e" 2> /dev/null; then
    ok
  else
    bad "e2e-linux.yml does not define e2e-smoke and e2e-extended"
  fi
  if yaml_list_after "$e2e" depends_on 2> /dev/null | grep -qx 'test-linux'; then
    ok
  else
    bad "e2e-linux.yml does not depend on test-linux"
  fi
  secrets=$(grep -c 'from_secret:' "$e2e" 2> /dev/null || true)
  if [ "$secrets" = "4" ] \
    && [ "$(grep -c 'from_secret: codename' "$e2e" 2> /dev/null || true)" = "2" ] \
    && [ "$(grep -c 'from_secret: dev_registry' "$e2e" 2> /dev/null || true)" = "2" ]; then
    ok
  else
    bad "e2e-linux.yml must pass CODENAME and DEV_REGISTRY to both steps"
  fi
  if yaml_list_after "$root/.woodpecker/build-linux.yml" depends_on 2> /dev/null \
    | grep -qx 'e2e-linux' \
    && yaml_list_after "$root/.woodpecker/build-linux.yml" depends_on 2> /dev/null \
      | grep -qx 'test-linux'; then
    ok
  else
    bad "build-linux.yml does not depend on test-linux and e2e-linux"
  fi
  if yaml_list_after "$root/.woodpecker/chart.yaml" depends_on 2> /dev/null \
    | grep -qx 'e2e-linux' \
    && yaml_list_after "$root/.woodpecker/chart.yaml" depends_on 2> /dev/null \
      | grep -qx 'manifest'; then
    ok
  else
    bad "chart.yaml does not depend on manifest and e2e-linux"
  fi
  if grep -q '^test-e2e:' "$root/Makefile" && grep -q '^test-e2e-extended:' "$root/Makefile"; then
    ok
  else
    bad "Makefile lacks test-e2e / test-e2e-extended"
  fi
  if grep '^test:' "$root/Makefile" | grep -q 'test-e2e'; then
    bad "the multi-arch test target unexpectedly includes e2e"
  else
    ok
  fi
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
  test_build_and_load_requires_codename \
  test_build_and_load_requires_dev_registry \
  test_build_and_load_honors_version_and_codename \
  test_build_and_load_honors_dev_registry \
  test_install_chart_exact_command \
  test_install_chart_honors_dev_registry \
  test_install_chart_requires_version \
  test_upgrade_chart_derives_tag_on_reuse \
  test_persistence_fixtures_render_image_and_reset_owned_resources \
  test_valkey_credentials_reads_secret_without_printing \
  test_ensure_client_pod_applies_and_waits \
  test_ensure_client_pod_requires_dev_registry \
  test_orchestrator_requires_dev_registry \
  test_ensure_client_pod_derives_tag_on_reuse \
  test_client_valkey_cli_execs_in_client_pod \
  test_proxy_ping_accepts_pong_rejects_error \
  test_proxy_set_get_uses_service_endpoint \
  test_master_pod_requires_exactly_one_master \
  test_sentinel_master_and_quorum_parsing \
  test_wait_replication_requires_link_up \
  test_wait_master_change_bounded \
  test_assert_aof_enabled \
  test_assert_proxy_routes_master \
  test_port_forward_metrics_records_and_cleanup_stops \
  test_assert_metrics_up \
  test_helpers_never_print_password \
  test_orchestrator_list_core_and_extended \
  test_orchestrator_unknown_scenario_fails_without_cluster \
  test_install_scenario_wires_exact_steps \
  test_install_scenario_retries_transient_proxy_and_metrics \
  test_auth_rejected_helper \
  test_auth_scenario_wires_acl_and_rejections \
  test_failover_scenario_wires_master_change_and_run_id \
  test_persistence_scenario_is_self_contained \
  test_persistence_scenario_asserts_pvc_and_aof \
  test_wait_pvc_bound_requires_all_three \
  test_persistence_writes_before_aof_size_assert \
  test_persistence_resets_config_before_restart \
  test_reset_persisted_config_keeps_data_dirs \
  test_scale_scenario_wires_five_then_three \
  test_upgrade_scenario_preserves_secret_and_restarts \
  test_force_failover_uses_grace_zero_and_bounded_wait \
  test_scale_scenario_acks_before_scaling \
  test_proxy_acked_requires_configured_count \
  test_upgrade_scenario_captures_helm_status_before_grep \
  test_wait_master_run_id_change \
  test_cleanup_refuses_unowned_cluster \
  test_setup_kind_refuses_preexisting_cluster \
  test_setup_kind_marks_owned_cluster \
  test_wait_for_bounds_hung_command \
  test_pod_names_bounds_hung_kubectl \
  test_ci_and_make_contract; do
  "$test"
done

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]