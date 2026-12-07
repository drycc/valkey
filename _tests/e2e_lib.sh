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