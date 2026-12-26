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
#
# Each attempt is bounded so a hung kubectl/exec stream cannot outlive the
# advertised deadline.
run_bounded() {
  local limit=$1
  shift
  local pid deadline
  "$@" > /dev/null 2>&1 &
  pid=$!
  deadline=$((SECONDS + limit))
  while kill -0 "$pid" 2> /dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      kill -TERM "$pid" 2> /dev/null || true
      sleep 1
      kill -KILL "$pid" 2> /dev/null || true
      wait "$pid" 2> /dev/null || true
      return 124
    fi
    sleep 1
  done
  wait "$pid"
}

wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout)) remaining attempt
  while :; do
    remaining=$((deadline - SECONDS))
    [ "$remaining" -ge 1 ] || return 1
    attempt=$remaining
    [ "$attempt" -gt 30 ] && attempt=30
    if run_bounded "$attempt" "$@"; then
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

# kube: bound short-lived kubectl calls so a stuck API/exec stream fails
# instead of hanging the run. Long-running commands (port-forward, rollout
# status with its own --timeout) call kubectl directly.
kube() {
  timeout --foreground "${KUBECTL_TIMEOUT:-30}" kubectl "$@"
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
VALKEY_CLIENT_POD=drycc-valkey-e2e-client
METRICS_LOCAL_PORT=19121
METRICS_PORT_FORWARD_PID=
VALKEY_USERNAME=${VALKEY_USERNAME:-}
VALKEY_PASSWORD=${VALKEY_PASSWORD:-}

# Woodpecker injects DEV_REGISTRY; it is required with no default, and is used
# for both the built image tag and the chart's imageRegistry so preloaded
# images always match the rendered pod.
require_dev_registry() {
  if [ -z "${DEV_REGISTRY:-}" ]; then
    fail "DEV_REGISTRY must be set (Woodpecker injects it); there is no default"
  fi
}

valkey_registry() {
  printf '%s' "$DEV_REGISTRY"
}

valkey_image_repo() {
  printf '%s/drycc/valkey' "$(valkey_registry)"
}
# Set to 1 only when this invocation created the cluster, so cleanup never
# deletes a pre-existing cluster supplied through CLUSTER=.
CLUSTER_OWNED=${CLUSTER_OWNED:-0}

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
    CLUSTER_OWNED=0
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  if kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    fail "kind cluster $CLUSTER already exists; use E2E_REUSE=1 to reuse it or choose another name"
  fi
  # Mark ownership before creation so a partially created cluster is removed,
  # while a pre-existing name is never touched.
  CLUSTER_OWNED=1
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
  if [ -z "${CODENAME:-}" ]; then
    fail "CODENAME must be set (Woodpecker injects it); there is no default"
  fi
  require_dev_registry
  local registry image
  registry=$(valkey_registry)
  image=$(valkey_image_repo)
  VERSION=${VERSION:-e2e-$(git -C "$REPO_ROOT" rev-parse --short HEAD)-$(date +%s)}
  export VERSION
  log "build valkey image $image:$VERSION (registry $registry)"
  make -C "$REPO_ROOT" podman-build \
    DRYCC_REGISTRY="$registry" VERSION="$VERSION" CODENAME="$CODENAME"
  kind_load_image "$image:$VERSION" \
    || fail "could not preload $image:$VERSION into kind"
  assert_preloaded_images "$image:$VERSION"
}

# ensure_image: reuse an already-loaded tag when possible (a reused cluster or
# a previous scenario), otherwise build the current commit.
ensure_image() {
  require_dev_registry
  local image repo
  repo=$(valkey_image_repo)
  if [ -n "${VERSION:-}" ] && image_present_in_cluster "$repo:$VERSION"; then
    export VERSION
    return 0
  fi
  if [ -z "${VERSION:-}" ]; then
    image=$(kube -n "$VALKEY_NAMESPACE" get statefulset drycc-valkey \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2> /dev/null) || image=
    if [ -n "$image" ]; then
      VERSION=${image##*:}
      export VERSION
    fi
  fi
  if [ -n "${VERSION:-}" ] && image_present_in_cluster "$repo:$VERSION"; then
    return 0
  fi
  build_and_load
}

# install_chart <namespace> <values-file> [helm-args...]: resolve the common
# dependency, then install the chart with the built image (IfNotPresent).
install_chart() {
  local ns=$1 values=$2
  shift 2
  require_dev_registry
  local tag=${VERSION:?VERSION is not set; build_and_load or ensure_image must run first}
  local registry
  registry=$(valkey_registry)
  log "helm dependency build charts/valkey (common from oci://registry.drycc.dev)"
  helm dependency build "$REPO_ROOT/charts/valkey"
  log "install valkey chart into $ns with imageTag=$tag (registry $registry)"
  helm upgrade --install "$VALKEY_RELEASE" "$REPO_ROOT/charts/valkey" \
    -n "$ns" --create-namespace \
    -f "$values" \
    --set imageRegistry="$registry" \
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
  require_dev_registry
  local tag=${VERSION:-} image
  if [ -z "$tag" ]; then
    image=$(kube -n "$ns" get statefulset drycc-valkey \
      -o jsonpath='{.spec.template.spec.containers[0].image}') \
      || fail "could not read the installed valkey image to derive imageTag"
    tag=${image##*:}
  fi
  [ -n "$tag" ] || fail "could not determine an imageTag for the chart upgrade"
  local registry
  registry=$(valkey_registry)
  log "helm dependency build charts/valkey (common from oci://registry.drycc.dev)"
  helm dependency build "$REPO_ROOT/charts/valkey"
  log "helm upgrade valkey with $(basename "$values") (imageTag=$tag, registry $registry)"
  helm upgrade "$VALKEY_RELEASE" "$REPO_ROOT/charts/valkey" \
    -n "$ns" \
    -f "$values" \
    --set imageRegistry="$registry" \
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
  require_dev_registry
  local rendered="$E2E_TMP/persistent-volumes.yaml"
  local tag=${VERSION:?VERSION is not set; ensure_image must run first}
  sed "s|__VALKEY_IMAGE__|$(valkey_image_repo):$tag|g" \
    "$REPO_ROOT/_tests/persistent-volumes.yaml" > "$rendered"
  kube apply -n "$VALKEY_PERSISTENCE_NAMESPACE" -f "$rendered"
  kubectl -n "$VALKEY_PERSISTENCE_NAMESPACE" wait \
    --for=condition=complete job/valkey-e2e-prepare-data --timeout=300s
}

# ensure_persistence_install: the persistence scenario owns its own namespace
# and a fresh release. StatefulSet volumeClaimTemplates are immutable, so a
# non-persistent release can never be upgraded into this shape.
ensure_persistence_install() {
  local index
  # The persistence namespace is owned by this scenario. Deleting it removes
  # the release, pods and PVCs atomically, so a previous broken run cannot
  # leave a PVC stuck behind a finalizer.
  kube delete namespace "$VALKEY_PERSISTENCE_NAMESPACE" \
    --ignore-not-found --wait=true --timeout=180s || true
  kube create namespace "$VALKEY_PERSISTENCE_NAMESPACE" --dry-run=client -o yaml \
    | kube apply -f -
  for index in 0 1 2; do
    kube delete pv "valkey-e2e-data-$index" --ignore-not-found --wait=false
  done
  wait_for 120 pv_absent \
    || fail "previous valkey-e2e-data PVs did not disappear"
  apply_persistence_fixtures
  install_chart "$VALKEY_PERSISTENCE_NAMESPACE" \
    "$REPO_ROOT/_tests/values-persistence.yaml"
  wait_statefulset_ready "$VALKEY_PERSISTENCE_NAMESPACE" 3
}

# pv_absent: the three harness-owned PVs no longer exist.
pv_absent() {
  local index
  for index in 0 1 2; do
    if [ -n "$(kube get pv "valkey-e2e-data-$index" --ignore-not-found \
      -o name 2> /dev/null)" ]; then
      return 1
    fi
  done
}

# reset_persisted_config <namespace>: after a full scale-down, remove only the
# generated server/sentinel config files from the three owned PVCs. The AOF/RDB
# data directories stay intact, so the restart still proves durable recovery.
# A full restart with the persisted Sentinel peer list deadlocks on absent peer
# DNS during ordered StatefulSet startup; that product limitation is documented
# in _tests/README.md and is not masked by keeping stale configs.
reset_persisted_config() {
  local ns=$1
  require_dev_registry
  local job=valkey-e2e-reset-config
  local tag=${VERSION:?VERSION is not set; ensure_image must run first}
  kube -n "$ns" delete job "$job" --ignore-not-found --wait=true
  kube -n "$ns" apply -f - << EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: reset
        image: $(valkey_image_repo):$tag
        imagePullPolicy: IfNotPresent
        command:
        - bash
        - -c
        - rm -f /data0/server/valkey.conf /data0/sentinel/valkey-sentinel.conf /data1/server/valkey.conf /data1/sentinel/valkey-sentinel.conf /data2/server/valkey.conf /data2/sentinel/valkey-sentinel.conf
        volumeMounts:
        - name: data0
          mountPath: /data0
        - name: data1
          mountPath: /data1
        - name: data2
          mountPath: /data2
      volumes:
      - name: data0
        persistentVolumeClaim:
          claimName: valkey-data-drycc-valkey-0
      - name: data1
        persistentVolumeClaim:
          claimName: valkey-data-drycc-valkey-1
      - name: data2
        persistentVolumeClaim:
          claimName: valkey-data-drycc-valkey-2
EOF
  kubectl -n "$ns" wait --for=condition=complete "job/$job" --timeout=180s
  kube -n "$ns" delete job "$job" --ignore-not-found --wait=true
}

# wait_pvc_bound <namespace> <count>: every expected PVC is Bound.
wait_pvc_bound() {
  local ns=$1 want=$2 phases total bound
  phases=$(kube -n "$ns" get pvc \
    -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' 2> /dev/null) || return 1
  total=$(printf '%s\n' "$phases" | grep -c . || true)
  bound=$(printf '%s\n' "$phases" | grep -cx 'Bound' || true)
  [ "$total" -eq "$want" ] && [ "$bound" -eq "$want" ]
}

# no_statefulset_pods <namespace>: the StatefulSet has no running pods.
no_statefulset_pods() {
  local ns=$1
  [ -z "$(pod_names "$ns")" ]
}

# ready_pod_count <namespace> <expected>: count Ready drycc-valkey pods.
ready_pod_count() {
  local ns=$1 want=$2 count
  count=$(kube -n "$ns" get pods -l app=drycc-valkey \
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

# ensure_version_from_statefulset <namespace>: fill VERSION from the installed
# StatefulSet image when this process did not build the image (reuse runs).
ensure_version_from_statefulset() {
  local ns=$1 image
  [ -n "${VERSION:-}" ] && return 0
  image=$(kube -n "$ns" get statefulset drycc-valkey \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2> /dev/null) || image=
  [ -n "$image" ] || fail "could not derive the installed valkey image tag in $ns"
  VERSION=${image##*:}
  export VERSION
}

# ensure_client_pod <namespace>: a disposable in-cluster valkey-cli client
# using the same loaded image, so assertions exercise the real Service DNS.
ensure_client_pod() {
  local ns=$1
  require_dev_registry
  ensure_version_from_statefulset "$ns"
  # A Pod's image is immutable; an apply alone restarts the container in place
  # while the old Ready condition can still satisfy `kubectl wait`. Force-delete
  # the disposable client pod first so the wait covers the replacement.
  kube -n "$ns" delete pod "$VALKEY_CLIENT_POD" --ignore-not-found \
    --grace-period=0 --force
  kube apply -n "$ns" -f - << EOF
apiVersion: v1
kind: Pod
metadata:
  name: $VALKEY_CLIENT_POD
spec:
  restartPolicy: Never
  containers:
  - name: client
    image: $(valkey_image_repo):$VERSION
    imagePullPolicy: IfNotPresent
    command: ["sleep", "infinity"]
EOF
  wait_for 120 kube -n "$ns" wait --for=condition=Ready \
    "pod/$VALKEY_CLIENT_POD" --timeout=10s \
    || fail "client pod $VALKEY_CLIENT_POD did not become Ready in $ns"
}

# valkey_credentials <namespace>: read and decode valkey-creds into
# VALKEY_USERNAME/VALKEY_PASSWORD. Values are never printed.
valkey_credentials() {
  local ns=$1 raw
  raw=$(kube -n "$ns" get secret valkey-creds \
    -o jsonpath='{.data.username}') \
    || fail "could not read username from valkey-creds in $ns"
  VALKEY_USERNAME=$(printf '%s' "$raw" | base64 -d) \
    || fail "could not decode username from valkey-creds in $ns"
  raw=$(kube -n "$ns" get secret valkey-creds \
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
    kube get nodes -o wide 2>&1 | redact > "$dir/nodes.txt"
    kube get events -A --sort-by=.lastTimestamp 2>&1 | redact > "$dir/events.txt"
    local ns pod container
    for ns in "$VALKEY_NAMESPACE" "$VALKEY_PERSISTENCE_NAMESPACE"; do
      kube -n "$ns" get pods,statefulsets,svc,endpoints,pvc -o wide 2>&1 \
        | redact > "$dir/$ns-resources.txt"
      for pod in $(kube -n "$ns" get pods -l app=drycc-valkey \
        -o jsonpath='{.items[*].metadata.name}' 2> /dev/null); do
        for container in drycc-valkey-proxy drycc-valkey-server \
          drycc-valkey-sentinel drycc-valkey-metrics; do
          printf '\n===== %s %s =====\n' "$pod" "$container"
          kube -n "$ns" logs "pod/$pod" -c "$container" --tail=80 2>&1
        done | redact > "$dir/$ns-$pod.log"
      done
    done
    tail -n 20 "$dir/$VALKEY_NAMESPACE-resources.txt" >&2 2> /dev/null || true
    tail -n 20 "$dir/events.txt" >&2 2> /dev/null || true
  fi
}

# ------------------------------------------------ topology / proxy helpers

# pod_names <namespace>: the drycc-valkey pod names in ordinal order.
pod_names() {
  local ns=$1
  kube -n "$ns" get pods -l app=drycc-valkey \
    -o jsonpath='{.items[*].metadata.name}' 2> /dev/null
}

# client_valkey_cli_raw <namespace> <valkey-cli args...>: run valkey-cli in the
# client pod without any implicit credentials (for auth rejection checks).
client_valkey_cli_raw() {
  local ns=$1
  shift
  kube -n "$ns" exec "$VALKEY_CLIENT_POD" -- init-stack valkey-cli "$@"
}

# client_valkey_cli <namespace> <valkey-cli args...>: run valkey-cli in the
# in-cluster client pod with the chart credentials (never printed).
client_valkey_cli() {
  local ns=$1
  shift
  client_valkey_cli_raw "$ns" \
    --user "$VALKEY_USERNAME" -a "$VALKEY_PASSWORD" --no-auth-warning "$@"
}

# pod_valkey_cli <namespace> <pod> <container> <valkey-cli args...>: run
# valkey-cli inside a specific pod/container with the chart credentials.
pod_valkey_cli() {
  local ns=$1 pod=$2 container=$3
  shift 3
  kube -n "$ns" exec "pod/$pod" -c "$container" -- init-stack valkey-cli \
    --user "$VALKEY_USERNAME" -a "$VALKEY_PASSWORD" --no-auth-warning "$@"
}

# proxy_valkey_cli <namespace> <valkey-cli args...>: run valkey-cli in the
# client pod against the headless Service's HAProxy port.
proxy_valkey_cli() {
  local ns=$1
  shift
  client_valkey_cli "$ns" -h drycc-valkey -p 16379 "$@"
}

# sentinel_master <namespace> <pod>: the announce hostname Sentinel reports.
sentinel_master() {
  local ns=$1 pod=$2 host
  host=$(pod_valkey_cli "$ns" "$pod" drycc-valkey-sentinel \
    -p 26379 sentinel get-master-addr-by-name drycc 2> /dev/null \
    | awk 'NF { print; exit }' | tr -d '\r') || return 1
  case "$host" in
    drycc-valkey-*.drycc-valkey) printf '%s' "$host" ;;
    *) return 1 ;;
  esac
}

# sentinel_quorum <namespace> <pod>: Sentinel ckquorum must answer OK.
sentinel_quorum() {
  local ns=$1 pod=$2
  pod_valkey_cli "$ns" "$pod" drycc-valkey-sentinel \
    -p 26379 sentinel ckquorum drycc 2> /dev/null | grep -q '^OK'
}

# server_role <namespace> <pod>: master or slave, from the local server.
server_role() {
  local ns=$1 pod=$2 role
  role=$(pod_valkey_cli "$ns" "$pod" drycc-valkey-server role 2> /dev/null \
    | awk 'NF { print; exit }' | tr -d '\r') || return 1
  case "$role" in
    master | slave) printf '%s' "$role" ;;
    *) return 1 ;;
  esac
}

# server_run_id <namespace> <pod>: the server's run_id.
server_run_id() {
  local ns=$1 pod=$2
  pod_valkey_cli "$ns" "$pod" drycc-valkey-server info server 2> /dev/null \
    | sed -n 's/^run_id:\([0-9a-f]*\).*/\1/p' | tr -d '\r'
}

# proxy_run_id <namespace>: the run_id reached through drycc-valkey:16379.
proxy_run_id() {
  local ns=$1
  proxy_valkey_cli "$ns" info server 2> /dev/null \
    | sed -n 's/^run_id:\([0-9a-f]*\).*/\1/p' | tr -d '\r'
}

# master_pod <namespace>: the single pod whose local server reports master.
master_pod() {
  local ns=$1 pod
  local -a masters=()
  for pod in $(pod_names "$ns"); do
    if [ "$(server_role "$ns" "$pod")" = "master" ]; then
      masters+=("$pod")
    fi
  done
  if [ "${#masters[@]}" -ne 1 ]; then
    printf 'expected exactly one master in %s, found %d\n' \
      "$ns" "${#masters[@]}" >&2
    return 1
  fi
  printf '%s' "${masters[0]}"
}

# assert_proxy_ping <namespace>: PING through the headless Service proxy.
assert_proxy_ping() {
  local ns=$1 out
  out=$(proxy_valkey_cli "$ns" ping 2> /dev/null | tr -d '\r\n') || return 1
  [ "$out" = "PONG" ]
}

# assert_key_value <namespace> <key> <value>: read through the proxy.
assert_key_value() {
  local ns=$1 key=$2 value=$3 out
  out=$(proxy_valkey_cli "$ns" get "$key" 2> /dev/null | tr -d '\r\n') || return 1
  [ "$out" = "$value" ]
}

# assert_proxy_set_get <namespace> <key> <value>: write then read back.
assert_proxy_set_get() {
  local ns=$1 key=$2 value=$3 out
  out=$(proxy_valkey_cli "$ns" set "$key" "$value" 2> /dev/null \
    | tr -d '\r\n') || return 1
  [ "$out" = "OK" ] || return 1
  assert_key_value "$ns" "$key" "$value"
}

# assert_proxy_set_get_acked <namespace> <key> <value> [replicas]: write, read
# back, and require at least <replicas> replica acknowledgements (default 1)
# before a disruptive operation.
assert_proxy_set_get_acked() {
  local ns=$1 key=$2 value=$3 replicas=${4:-1} acked
  assert_proxy_set_get "$ns" "$key" "$value" || return 1
  acked=$(proxy_valkey_cli "$ns" wait "$replicas" 5000 | tr -d '\r\n') || return 1
  case "$acked" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "$acked" -ge "$replicas" ]
}

# quorum_ok <namespace>: every Sentinel reports an OK quorum.
quorum_ok() {
  local ns=$1 pod
  for pod in $(pod_names "$ns"); do
    sentinel_quorum "$ns" "$pod" || return 1
  done
}

# assert_auth_rejected <namespace> <user> <password>: the proxy must reject the
# credential pair with an auth error, never PONG. The password is not printed.
assert_auth_rejected() {
  local ns=$1 user=$2 password=$3 out
  out=$(client_valkey_cli_raw "$ns" -h drycc-valkey -p 16379 \
    --user "$user" -a "$password" --no-auth-warning ping 2>&1) || true
  case "$out" in
    *PONG*) return 1 ;;
  esac
  printf '%s' "$out" | grep -Eq 'WRONGPASS|AUTH failed|NOAUTH|invalid password'
}

# require_base_install: core scenarios after install need an existing release.
require_base_install() {
  helm status "$VALKEY_RELEASE" -n "$VALKEY_NAMESPACE" > /dev/null 2>&1 \
    || fail "valkey release is not installed in $VALKEY_NAMESPACE; run install or use E2E_REUSE=1"
}

# server_is_replica <namespace> <pod>: local server is a slave with link up.
server_is_replica() {
  local ns=$1 pod=$2 replication
  replication=$(pod_valkey_cli "$ns" "$pod" drycc-valkey-server \
    info replication 2> /dev/null) || return 1
  printf '%s\n' "$replication" | grep -q '^role:slave' || return 1
  printf '%s\n' "$replication" | grep -q '^master_link_status:up'
}

# wait_quorum <namespace> <replicas>: bounded wait for the expected pod count
# and an OK quorum on every Sentinel.
wait_quorum() {
  local ns=$1 replicas=$2 count
  count=$(pod_names "$ns" | wc -w | tr -d ' ')
  [ "$count" -eq "$replicas" ] || return 1
  wait_for 180 quorum_ok "$ns"
}

# replication_ok <namespace>: exactly one master; every Sentinel agrees; every
# replica reports role:slave, an up link and the expected master_host.
replication_ok() {
  local ns=$1 master pod host replication
  master=$(master_pod "$ns") || return 1
  for pod in $(pod_names "$ns"); do
    host=$(sentinel_master "$ns" "$pod") || return 1
    [ "$host" = "$master.drycc-valkey" ] || return 1
    [ "$pod" = "$master" ] && continue
    replication=$(pod_valkey_cli "$ns" "$pod" drycc-valkey-server \
      info replication 2> /dev/null) || return 1
    printf '%s\n' "$replication" | grep -q '^role:slave' || return 1
    printf '%s\n' "$replication" | grep -q '^master_link_status:up' || return 1
    printf '%s\n' "$replication" \
      | grep -q "^master_host:${master}\.drycc-valkey" || return 1
  done
}

# wait_replication <namespace> <replicas>: bounded replication/topology wait.
wait_replication() {
  local ns=$1 replicas=$2 count
  count=$(pod_names "$ns" | wc -w | tr -d ' ')
  [ "$count" -eq "$replicas" ] || return 1
  wait_for 300 replication_ok "$ns"
}

# assert_proxy_routes_master <namespace>: the proxy run_id equals the master's.
assert_proxy_routes_master() {
  local ns=$1 master proxy server
  master=$(master_pod "$ns") || return 1
  proxy=$(proxy_run_id "$ns") || return 1
  server=$(server_run_id "$ns" "$master") || return 1
  [ -n "$proxy" ] && [ "$proxy" = "$server" ]
}

# wait_master_change <namespace> <old-pod> <timeout-seconds>: print the new
# master once it differs from <old-pod>, or fail after the bound.
wait_master_change() {
  local ns=$1 old=$2 deadline=$((SECONDS + $3)) new
  while :; do
    new=$(master_pod "$ns" 2> /dev/null) || new=
    if [ -n "$new" ] && [ "$new" != "$old" ]; then
      printf '%s' "$new"
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

# wait_master_run_id_change <namespace> <old-run-id> <timeout-seconds>: print
# the pod whose server reports a different run_id from <old-run-id>. Forced
# failure can re-elect the same ordinal, so the run_id (process identity), not
# the pod name, is the stable signal.
wait_master_run_id_change() {
  local ns=$1 old_run=$2 deadline=$((SECONDS + $3)) master run
  while :; do
    master=$(master_pod "$ns" 2> /dev/null) || master=
    if [ -n "$master" ]; then
      run=$(server_run_id "$ns" "$master") || run=
      if [ -n "$run" ] && [ "$run" != "$old_run" ]; then
        printf '%s' "$master"
        return 0
      fi
    fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

# assert_aof_enabled <namespace> <pod>: AOF is enabled and has non-zero size.
assert_aof_enabled() {
  local ns=$1 pod=$2 info enabled size
  info=$(pod_valkey_cli "$ns" "$pod" drycc-valkey-server \
    info persistence 2> /dev/null) || return 1
  enabled=$(printf '%s\n' "$info" | sed -n 's/^aof_enabled://p' | tr -d '\r')
  size=$(printf '%s\n' "$info" | sed -n 's/^aof_current_size://p' | tr -d '\r')
  [ "$enabled" = "1" ] || return 1
  case "$size" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "$size" -gt 0 ]
}

# port_forward_metrics <namespace>: forward pod 0's redis_exporter to the host.
port_forward_metrics() {
  local ns=$1
  log "port-forward metrics 127.0.0.1:$METRICS_LOCAL_PORT -> pod 0:9121"
  kubectl -n "$ns" port-forward pod/drycc-valkey-0 "$METRICS_LOCAL_PORT:9121" \
    > "$E2E_TMP/port-forward-metrics.log" 2>&1 &
  METRICS_PORT_FORWARD_PID=$!
  wait_for 60 curl -s -o /dev/null --max-time 5 \
    "http://127.0.0.1:$METRICS_LOCAL_PORT/metrics" > /dev/null \
    || fail "metrics port-forward did not become reachable (log: $E2E_TMP/port-forward-metrics.log)"
}

# assert_metrics_up: redis_exporter reports redis_up 1.
assert_metrics_up() {
  curl -sS --max-time 10 "http://127.0.0.1:$METRICS_LOCAL_PORT/metrics" \
    | grep -qx 'redis_up 1'
}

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
    && [ "${CLUSTER_OWNED:-0}" = "1" ] && [ -n "${CLUSTER:-}" ]; then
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