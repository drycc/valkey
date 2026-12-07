#!/usr/bin/env bash
# Rendered-chart regression tests. These tests require only Helm and Python 3;
# they do not contact a Kubernetes cluster.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CHART_DIR="$REPO_ROOT/charts/valkey"
VALUES="$SCRIPT_DIR/values.yaml"
VALUES_PERSISTENCE="$SCRIPT_DIR/values-persistence.yaml"
PV_FIXTURE="$SCRIPT_DIR/persistent-volumes.yaml"

for command_name in helm python3; do
  command -v "$command_name" > /dev/null 2>&1 \
    || { printf 'not ok - required command not found: %s\n' "$command_name" >&2; exit 1; }
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/valkey-chart-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

for file in "$VALUES" "$VALUES_PERSISTENCE" "$PV_FIXTURE"; do
  [ -f "$file" ] || { printf 'not ok - missing fixture: %s\n' "$file" >&2; exit 1; }
done

helm dependency build "$CHART_DIR" > /dev/null
helm template valkey "$CHART_DIR" -n drycc-valkey -f "$VALUES" > "$tmp/base.yaml"
helm template valkey "$CHART_DIR" -n drycc-valkey -f "$VALUES_PERSISTENCE" > "$tmp/persistence.yaml"
helm template valkey "$CHART_DIR" -n drycc-valkey -f "$VALUES" --set replicas=5 > "$tmp/replicas5.yaml"

python3 - "$tmp/base.yaml" "$tmp/persistence.yaml" "$tmp/replicas5.yaml" \
  "$VALUES" "$VALUES_PERSISTENCE" "$PV_FIXTURE" <<'PY'
from base64 import b64decode
from pathlib import Path
import difflib
import re
import sys

base_path, persistence_path, replicas5_path, values_path, values_persistence_path, pv_path = sys.argv[1:]


def documents(path):
    return [d for d in re.split(r"(?m)^---\s*$", Path(path).read_text()) if d.strip()]


base_docs = documents(base_path)
persistence_docs = documents(persistence_path)
replicas5_docs = documents(replicas5_path)


def field(document, key):
    prefix = key + ":"
    for line in document.splitlines():
        if line.startswith(prefix):
            return line[len(prefix):].strip()
    return None


def metadata_name(document):
    lines = document.splitlines()
    for index, line in enumerate(lines):
        if line != "metadata:":
            continue
        for child in lines[index + 1:]:
            if child and not child.startswith((" ", "\t")):
                break
            match = re.match(r"^  name:\s*[\"']?([^\"'\s]+)", child)
            if match:
                return match.group(1)
    return None


def find(docs, kind, name):
    for document in docs:
        if field(document, "kind") == kind and metadata_name(document) == name:
            return document
    raise SystemExit(f"not ok - missing {kind}/{name}")


def want(document, text, label):
    if text not in document:
        raise SystemExit(f"not ok - {label} lacks: {text}")


sts = find(base_docs, "StatefulSet", "drycc-valkey")
want(sts, "replicas: 3", "StatefulSet")
want(sts, "serviceName: drycc-valkey", "StatefulSet")
for container in (
    "drycc-valkey-proxy",
    "drycc-valkey-server",
    "drycc-valkey-sentinel",
    "drycc-valkey-metrics",
):
    want(sts, f"- name: {container}", "StatefulSet")
for port in ("16379", "8404", "6379", "26379", "9121"):
    want(sts, f"containerPort: {port}", "StatefulSet")
want(sts, "path: /healthz", "StatefulSet")
want(sts, "ping_liveness_local.sh 5", "StatefulSet")
want(sts, "ping_readiness_local.sh 1", "StatefulSet")
want(sts, "ping_sentinel.sh 5", "StatefulSet")
want(sts, 'value: "3"', "StatefulSet")
want(sts, "fieldPath: metadata.namespace", "StatefulSet")
want(sts, 'value: "cluster.local"', "StatefulSet")

svc = find(base_docs, "Service", "drycc-valkey")
want(svc, "clusterIP: None", "Service")
want(svc, "publishNotReadyAddresses: true", "Service")
for port in ("16379", "6379", "9121", "26379"):
    want(svc, f"port: {port}", "Service")

secret = find(base_docs, "Secret", "valkey-creds")
match = re.search(r"^\s+username:\s*(\S+)\s*$", secret, re.MULTILINE)
if not match:
    raise SystemExit("not ok - Secret/valkey-creds has no username")
if b64decode(match.group(1)).decode() != "e2e-admin":
    raise SystemExit("not ok - Secret/valkey-creds username is not e2e-admin")
match = re.search(r"^\s+password:\s*(\S+)\s*$", secret, re.MULTILINE)
if not match or not match.group(1):
    raise SystemExit("not ok - Secret/valkey-creds has no password")

find(base_docs, "NetworkPolicy", "drycc-valkey")

sts5 = find(replicas5_docs, "StatefulSet", "drycc-valkey")
want(sts5, "replicas: 5", "replicas=5 render")

sts_persistence = find(persistence_docs, "StatefulSet", "drycc-valkey")
want(sts_persistence, "volumeClaimTemplates:", "persistence render")
want(sts_persistence, 'storage: "1Gi"', "persistence render")
want(sts_persistence, 'storageClassName: "valkey-e2e-local"', "persistence render")
want(sts_persistence, "terminationGracePeriodSeconds: 20", "persistence render")

values_lines = Path(values_path).read_text().splitlines()
values_persistence_lines = Path(values_persistence_path).read_text().splitlines()
added = [
    line[1:]
    for line in difflib.unified_diff(
        values_lines, values_persistence_lines, lineterm="", n=0
    )
    if line.startswith("+") and not line.startswith("+++")
]
expected_added = {
    "  enabled: true",
    "  size: 1Gi",
    '  storageClass: "valkey-e2e-local"',
    "terminationGracePeriodSeconds: 20",
}
if set(added) != expected_added:
    raise SystemExit(
        "not ok - values-persistence.yaml differs unexpectedly: " + repr(sorted(added))
    )

pv_fixture = Path(pv_path).read_text()
for index in range(3):
    if f"name: valkey-e2e-data-{index}" not in pv_fixture:
        raise SystemExit(f"not ok - missing PV valkey-e2e-data-{index}")
    if f"path: /tmp/valkey-e2e-data/{index}" not in pv_fixture:
        raise SystemExit(f"not ok - missing hostPath for PV {index}")
for text in (
    "kind: PersistentVolume",
    "kind: Job",
    "persistentVolumeReclaimPolicy: Retain",
    "storageClassName: valkey-e2e-local",
    "image: __VALKEY_IMAGE__",
    "runAsUser: 0",
    "mountPath: /tmp/valkey-e2e-data",
):
    if text not in pv_fixture:
        raise SystemExit(f"not ok - PV fixture lacks: {text}")

print("ok - valkey chart renders the expected base, persistence and replica shapes")
PY