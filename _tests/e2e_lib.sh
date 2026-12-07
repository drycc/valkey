#!/usr/bin/env bash
# Shared helpers for the Valkey E2E suite.
#
# This file is sourced by valkey-e2e.sh. It intentionally does not enable
# `set -e`; the orchestrator owns shell options.
# shellcheck disable=SC2034  # fixed names are consumed by later helpers and scenarios

if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drycc-valkey-e2e.XXXXXX")
  # shellcheck disable=SC2034  # read by valkey-e2e.sh --list
  E2E_TMP_OWNED=1
fi
mkdir -p "$E2E_TMP/bin"

log() { printf '\033[32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN: %s\033[0m\n' "$*" >&2; }
fail() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  dump_diagnostics
  exit 1
}

require_cmd() {
  local name
  for name in "$@"; do
    if ! command -v "$name" > /dev/null 2>&1; then
      fail "required command not found: $name"
    fi
  done
}

# wait_for <timeout-seconds> <command...>
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

# redact: replace every literal VALKEY_PASSWORD occurrence on stdin. Using awk
# `index`/`substr` keeps password characters such as & * $ out of regex parsing.
redact() {
  awk -v pw="${VALKEY_PASSWORD:-}" '{
    if (pw == "") { print; next }
    line=$0; out="";
    while ((i = index(line, pw)) > 0) {
      out = out substr(line, 1, i - 1) "***REDACTED***";
      line = substr(line, i + length(pw));
    }
    print out line;
  }'
}

# ----------------------------------------------------------- fixed names

VALKEY_NAMESPACE=${VALKEY_NAMESPACE:-drycc-valkey}
VALKEY_PERSISTENCE_NAMESPACE=drycc-valkey-persistence
VALKEY_RELEASE=valkey
VALKEY_IMAGE_REPO=registry.drycc.cc/drycc/valkey
VALKEY_CLIENT_POD=drycc-valkey-e2e-client
METRICS_LOCAL_PORT=19121
METRICS_PORT_FORWARD_PID=
VALKEY_USERNAME=${VALKEY_USERNAME:-}
VALKEY_PASSWORD=${VALKEY_PASSWORD:-}

# e2e_cluster_name: fixed name for reuse runs, unique per-invocation otherwise.
e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-valkey-e2e-dev\n'
  else
    printf 'drycc-valkey-e2e-%s-%s\n' "$$" "$(date +%s)"
  fi
}

# ------------------------------------------------------------- preflight

# Rootless podman needs cgroup v2 (with user delegation) for kind nodes;
# fail loudly here instead of deep inside `kind create cluster`.
check_podman_prerequisites() {
  local rootless cgroup_version
  rootless=$(podman info --format '{{.Host.Security.Rootless}}' 2> /dev/null) \
    || fail "podman info failed; check that podman is usable for this user (rootless socket/service)"
  cgroup_version=$(podman info --format '{{.Host.CgroupsVersion}}' 2> /dev/null) || cgroup_version=
  if [ -z "$cgroup_version" ]; then
    # Older podman releases spell the template field without the "s".
    cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2> /dev/null) || cgroup_version=
  fi
  [ -n "$cgroup_version" ] || fail "could not determine the podman cgroup version"
  log "podman: rootless=$rootless cgroup=$cgroup_version"
  if [ "$rootless" = "true" ] && [ "$cgroup_version" != "v2" ]; then
    fail "rootless podman requires cgroup v2 for kind (found $cgroup_version); enable the unified cgroup hierarchy and user delegation"
  fi
}

setup_kind() {
  require_cmd podman kind kubectl helm curl python3
  # This harness always runs kind on podman, even on hosts that have the
  # docker CLI; never override an inherited provider choice.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  # Preflight: record tool versions. The host kind is authoritative
  # (Controller/Database convention): any valid version is used as-is and
  # recorded, not pinned. Helm v3 and v4 both run this chart's commands.
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  case "$helm_actual" in
    v3.* | v4.*) ;;
    *) fail "helm v3 or v4 required, found ${helm_actual:-unknown}" ;;
  esac
  check_podman_prerequisites
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
}

# prepare_environment: cluster preflight only. Image build, fixtures and the
# chart install live in the scenarios so single scenarios stay self-contained.
prepare_environment() {
  setup_kind
}

# --------------------------------------------------------- install helpers

# kind_load_retry <archive>: kind load image-archive with bounded retries.
kind_load_retry() {
  local archive=$1
  local attempt
  for attempt in 1 2 3; do
    if kind load image-archive "$archive" --name "$CLUSTER"; then
      return 0
    fi
    warn "kind load failed, retry $attempt/3"
    sleep 3
  done
  return 1
}

# kind_load_image <image>: pull on the host if absent, then load into this
# run's kind cluster so pods never depend on in-cluster registry egress.
# `kind load docker-image` shells out to the docker CLI for the host-side
# inspect/save even under the podman provider, so save a docker-archive with
# podman and load that instead. A digest-pinned reference is always pulled
# (verifying the pinned content) and re-tagged so the saved archive carries
# the tag the manifests reference.
kind_load_image() {
  local image=$1
  local tagged=${image%%@*}
  local archive
  log "preload image $image into kind cluster $CLUSTER"
  case "$image" in
    *@*)
      podman pull "$image" || return 1
      podman tag "$image" "$tagged" || return 1
      ;;
    *)
      podman image exists "$image" || podman pull "$image" || return 1
      ;;
  esac
  archive="$E2E_TMP/$(printf '%s' "$tagged" | tr '/:@' '___').tar"
  podman save --format docker-archive -o "$archive" "$tagged" > /dev/null || return 1
  kind_load_retry "$archive" || return 1
  rm -f "$archive"
}

# image_present_in_cluster <repository:tag>: exact-reference check in the
# run's control-plane image store.
image_present_in_cluster() {
  local ref=$1 repo tag listing
  repo=${ref%:*}
  tag=${ref##*:}
  listing=$(podman exec "$CLUSTER-control-plane" crictl images) || return 1
  printf '%s\n' "$listing" | awk -v r="$repo" -v t="$tag" \
    '$1 == r && $2 == t { found = 1 } END { exit !found }'
}

# assert_preloaded_images <repository:tag>...: every reference must exist in
# the owned control-plane node's containerd image store.
assert_preloaded_images() {
  local node="$CLUSTER-control-plane"
  local ref repo tag listing
  listing=$(podman exec "$node" crictl images) \
    || fail "crictl images failed in $node"
  for ref in "$@"; do
    repo=${ref%:*}
    tag=${ref##*:}
    if ! printf '%s\n' "$listing" | awk -v r="$repo" -v t="$tag" \
      '$1 == r && $2 == t { found = 1 } END { exit !found }'; then
      fail "preloaded image missing from $node: $ref"
    fi
    log "preloaded image present in $node: $repo:$tag"
  done
}

# build_and_load: build the Valkey image with a unique per-run tag and preload
# it. VERSION defaults to e2e-<git short sha>-<epoch> (unique per run,
# traceable to the commit) and is exported for the chart's --set imageTag.
build_and_load() {
  require_cmd make git
  VERSION=${VERSION:-e2e-$(git -C "$REPO_ROOT" rev-parse --short HEAD)-$(date +%s)}
  export VERSION
  log "build valkey image $VALKEY_IMAGE_REPO:$VERSION"
  make -C "$REPO_ROOT" podman-build \
    DRYCC_REGISTRY=registry.drycc.cc VERSION="$VERSION" CODENAME="${CODENAME:-trixie}"
  kind_load_image "$VALKEY_IMAGE_REPO:$VERSION" \
    || fail "could not preload $VALKEY_IMAGE_REPO:$VERSION into kind"
  assert_preloaded_images "$VALKEY_IMAGE_REPO:$VERSION"
}

# ensure_image: reuse an already-loaded tag when possible (a reused cluster or
# a previous scenario), otherwise build the current commit.
ensure_image() {
  local image
  if [ -n "${VERSION:-}" ] && image_present_in_cluster "$VALKEY_IMAGE_REPO:$VERSION"; then
    export VERSION
    return 0
  fi
  if [ -z "${VERSION:-}" ]; then
    image=$(kubectl -n "$VALKEY_NAMESPACE" get statefulset drycc-valkey \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2> /dev/null) || image=
    if [ -n "$image" ]; then
      VERSION=${image##*:}
      export VERSION
    fi
  fi
  if [ -n "${VERSION:-}" ] && image_present_in_cluster "$VALKEY_IMAGE_REPO:$VERSION"; then
    return 0
  fi
  build_and_load
}

# install_chart <namespace> <values-file> [helm-args...]: resolve the common
# dependency, then install the chart with the built image (IfNotPresent).
install_chart() {
  local ns=$1 values=$2
  shift 2
  local tag=${VERSION:?VERSION is not set; build_and_load or ensure_image must run first}
  log "helm dependency build charts/valkey (common from oci://registry.drycc.cc)"
  helm dependency build "$REPO_ROOT/charts/valkey"
  log "install valkey chart into $ns with imageTag=$tag"
  helm upgrade --install "$VALKEY_RELEASE" "$REPO_ROOT/charts/valkey" \
    -n "$ns" --create-namespace \
    -f "$values" \
    --set imageTag="$tag" \
    --set imagePullPolicy=IfNotPresent \
    "$@"
}

# upgrade_chart <namespace> <values-file> [helm-args...]: helm upgrade the
# existing release, keeping the installed imageTag. On a reused cluster
# (VERSION unset) the tag is derived from the live StatefulSet image.
upgrade_chart() {
  local ns=$1 values=$2
  shift 2
  local tag=${VERSION:-} image
  if [ -z "$tag" ]; then
    image=$(kubectl -n "$ns" get statefulset drycc-valkey \
      -o jsonpath='{.spec.template.spec.containers[0].image}') \
      || fail "could not read the installed valkey image to derive imageTag"
    tag=${image##*:}
  fi
  [ -n "$tag" ] || fail "could not determine an imageTag for the chart upgrade"
  log "helm dependency build charts/valkey (common from oci://registry.drycc.cc)"
  helm dependency build "$REPO_ROOT/charts/valkey"
  log "helm upgrade valkey with $(basename "$values") (imageTag=$tag)"
  helm upgrade "$VALKEY_RELEASE" "$REPO_ROOT/charts/valkey" \
    -n "$ns" \
    -f "$values" \
    --set imageTag="$tag" \
    --set imagePullPolicy=IfNotPresent \
    "$@"
}

# ensure_base_install: make the default chart install exist. A reused release
# is kept as-is; otherwise build the image and install the base values.
ensure_base_install() {
  if helm status "$VALKEY_RELEASE" -n "$VALKEY_NAMESPACE" > /dev/null 2>&1; then
    log "base valkey release already installed in $VALKEY_NAMESPACE; reusing it"
    wait_statefulset_ready "$VALKEY_NAMESPACE" 3
    return 0
  fi
  ensure_image
  install_chart "$VALKEY_NAMESPACE" "$REPO_ROOT/_tests/values.yaml"
  wait_statefulset_ready "$VALKEY_NAMESPACE" 3
}

# apply_persistence_fixtures: render the built image into the PV/prepare Job
# manifest, apply it, and wait for the hostPath ownership prep to finish.
apply_persistence_fixtures() {
  local rendered="$E2E_TMP/persistent-volumes.yaml"
  local tag=${VERSION:?VERSION is not set; ensure_image must run first}
  sed "s|__VALKEY_IMAGE__|$VALKEY_IMAGE_REPO:$tag|g" \
    "$REPO_ROOT/_tests/persistent-volumes.yaml" > "$rendered"
  kubectl apply -n "$VALKEY_PERSISTENCE_NAMESPACE" -f "$rendered"
  kubectl -n "$VALKEY_PERSISTENCE_NAMESPACE" wait \
    --for=condition=complete job/valkey-e2e-prepare-data --timeout=300s
}

# ensure_persistence_install: the persistence scenario owns its own namespace
# and a fresh release. StatefulSet volumeClaimTemplates are immutable, so a
# non-persistent release can never be upgraded into this shape.
ensure_persistence_install() {
  local index
  kubectl create namespace "$VALKEY_PERSISTENCE_NAMESPACE" --dry-run=client -o yaml \
    | kubectl apply -f -
  helm uninstall "$VALKEY_RELEASE" -n "$VALKEY_PERSISTENCE_NAMESPACE" --wait \
    > /dev/null 2>&1 || true
  for index in 0 1 2; do
    kubectl -n "$VALKEY_PERSISTENCE_NAMESPACE" delete pvc \
      "valkey-data-drycc-valkey-$index" --ignore-not-found
    kubectl delete pv "valkey-e2e-data-$index" --ignore-not-found
  done
  kubectl -n "$VALKEY_PERSISTENCE_NAMESPACE" delete job \
    valkey-e2e-prepare-data --ignore-not-found
  apply_persistence_fixtures
  install_chart "$VALKEY_PERSISTENCE_NAMESPACE" \
    "$REPO_ROOT/_tests/values-persistence.yaml"
  wait_statefulset_ready "$VALKEY_PERSISTENCE_NAMESPACE" 3
}

# ready_pod_count <namespace> <expected>: count Ready drycc-valkey pods.
ready_pod_count() {
  local ns=$1 want=$2 count
  count=$(kubectl -n "$ns" get pods -l app=drycc-valkey \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
    2> /dev/null | grep -c '^True$' || true)
  [ "$count" -eq "$want" ]
}

# wait_statefulset_ready <namespace> <replicas>: rollout status plus a bounded
# Ready-pod count re-check (rollout status can briefly report stale state).
wait_statefulset_ready() {
  local ns=$1 replicas=$2
  kubectl -n "$ns" rollout status statefulset/drycc-valkey --timeout=600s \
    || fail "statefulset/drycc-valkey did not roll out in $ns"
  wait_for 300 ready_pod_count "$ns" "$replicas" \
    || fail "expected $replicas Ready drycc-valkey pods in $ns"
}

# ensure_client_pod <namespace>: a disposable in-cluster valkey-cli client
# using the same loaded image, so assertions exercise the real Service DNS.
ensure_client_pod() {
  local ns=$1
  kubectl apply -n "$ns" -f - << EOF
apiVersion: v1
kind: Pod
metadata:
  name: $VALKEY_CLIENT_POD
spec:
  restartPolicy: Never
  containers:
  - name: client
    image: $VALKEY_IMAGE_REPO:$VERSION
    imagePullPolicy: IfNotPresent
    command: ["sleep", "infinity"]
EOF
  wait_for 120 kubectl -n "$ns" wait --for=condition=Ready \
    "pod/$VALKEY_CLIENT_POD" --timeout=10s \
    || fail "client pod $VALKEY_CLIENT_POD did not become Ready in $ns"
}

# valkey_credentials <namespace>: read and decode valkey-creds into
# VALKEY_USERNAME/VALKEY_PASSWORD. Values are never printed.
valkey_credentials() {
  local ns=$1 raw
  raw=$(kubectl -n "$ns" get secret valkey-creds \
    -o jsonpath='{.data.username}') \
    || fail "could not read username from valkey-creds in $ns"
  VALKEY_USERNAME=$(printf '%s' "$raw" | base64 -d) \
    || fail "could not decode username from valkey-creds in $ns"
  raw=$(kubectl -n "$ns" get secret valkey-creds \
    -o jsonpath='{.data.password}') \
    || fail "could not read password from valkey-creds in $ns"
  VALKEY_PASSWORD=$(printf '%s' "$raw" | base64 -d) \
    || fail "could not decode password from valkey-creds in $ns"
  if [ -z "$VALKEY_USERNAME" ] || [ -z "$VALKEY_PASSWORD" ]; then
    fail "valkey-creds in $ns has an empty username or password"
  fi
}

# ------------------------------------------------------- diagnostics

# dump_diagnostics: bounded failure diagnostics. The orchestrator's ERR trap
# (`dump_diagnostics; exit 1`) exits immediately afterwards, so disabling
# errexit here never lets a failing run continue.
dump_diagnostics() {
  trap - ERR
  set +e
  [ -n "${E2E_TMP:-}" ] || return 0
  local dir="$E2E_TMP/diagnostics"
  mkdir -p "$dir"
  printf '\n===== diagnostics (%s) =====\n' "$dir" >&2
  if command -v kubectl > /dev/null 2>&1 && [ -f "${KUBECONFIG:-}" ]; then
    kubectl get nodes -o wide 2>&1 | redact > "$dir/nodes.txt"
    kubectl get events -A --sort-by=.lastTimestamp 2>&1 | redact > "$dir/events.txt"
    local ns pod container
    for ns in "$VALKEY_NAMESPACE" "$VALKEY_PERSISTENCE_NAMESPACE"; do
      kubectl -n "$ns" get pods,statefulsets,svc,endpoints,pvc -o wide 2>&1 \
        | redact > "$dir/$ns-resources.txt"
      for pod in $(kubectl -n "$ns" get pods -l app=drycc-valkey \
        -o jsonpath='{.items[*].metadata.name}' 2> /dev/null); do
        for container in drycc-valkey-proxy drycc-valkey-server \
          drycc-valkey-sentinel drycc-valkey-metrics; do
          printf '\n===== %s %s =====\n' "$pod" "$container"
          kubectl -n "$ns" logs "pod/$pod" -c "$container" --tail=80 2>&1
        done | redact > "$dir/$ns-$pod.log"
      done
    done
    tail -n 20 "$dir/$VALKEY_NAMESPACE-resources.txt" >&2 2> /dev/null || true
    tail -n 20 "$dir/events.txt" >&2 2> /dev/null || true
  fi
}

# --------------------------------------------------------------- cleanup

stop_port_forward_metrics() {
  if [ -n "${METRICS_PORT_FORWARD_PID:-}" ]; then
    kill "$METRICS_PORT_FORWARD_PID" 2> /dev/null || true
    wait "$METRICS_PORT_FORWARD_PID" 2> /dev/null || true
    METRICS_PORT_FORWARD_PID=
  fi
}

cleanup() {
  set +e
  stop_port_forward_metrics
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_REUSE:-0}" != "1" ] \
    && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}