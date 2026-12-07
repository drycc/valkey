# Valkey tests

## E2E harness (kind)

`_tests/valkey-e2e.sh` is the component E2E orchestrator; `_tests/e2e_lib.sh`
holds the shared helpers (`log`, `warn`, `fail`, `require_cmd`, `wait_for`,
`redact`, `e2e_cluster_name`, `setup_kind`, `cleanup`, `dump_diagnostics`,
`kind_load_image`, `build_and_load`, `ensure_image`, `install_chart`,
`upgrade_chart`, `ensure_base_install`, `ensure_persistence_install`,
`apply_persistence_fixtures`, `wait_statefulset_ready`, `ensure_client_pod`,
`valkey_credentials`, `client_valkey_cli`, `pod_valkey_cli`, `sentinel_master`,
`sentinel_quorum`, `server_role`, `server_run_id`, `proxy_run_id`,
`master_pod`, `assert_proxy_ping`, `assert_proxy_set_get`,
`assert_proxy_set_get_acked`, `assert_key_value`, `wait_quorum`,
`wait_replication`, `assert_proxy_routes_master`, `wait_master_change`,
`wait_master_run_id_change`, `assert_aof_enabled`, `wait_pvc_bound`,
`no_statefulset_pods`, `pv_absent`, `reset_persisted_config`,
`port_forward_metrics`, `assert_metrics_up`).
It builds the current commit's image, loads it into a disposable kind cluster,
installs the real Helm chart and asserts Kubernetes, Sentinel, HAProxy, PVC and
authentication behavior.

### Running

```bash
CODENAME=your-codename DEV_REGISTRY=your-registry make test-e2e             # PROFILE=core
CODENAME=your-codename DEV_REGISTRY=your-registry make test-e2e-extended    # PROFILE=extended
_tests/valkey-e2e.sh --list
CODENAME=your-codename DEV_REGISTRY=your-registry _tests/valkey-e2e.sh --only install
CODENAME=your-codename DEV_REGISTRY=your-registry PROFILE=extended _tests/valkey-e2e.sh --only force-failover
```

A fresh run creates its own `drycc-valkey-e2e-<pid>-<epoch>` cluster and
deletes only that cluster on exit. `E2E_REUSE=1` uses the fixed
`drycc-valkey-e2e-dev` cluster and keeps it. `E2E_KEEP=1` keeps the cluster and
the diagnostics under the run's temporary directory even on failure. The
persistence scenario owns `drycc-valkey-persistence`; it deletes and recreates
that namespace and the three `valkey-e2e-data-*` PVs on every run.

### CI

`.woodpecker/e2e-linux.yml` runs on the shared `type: e2e` agent:
`e2e-smoke` (`make test-chart` + core) on `pull_request`, `push`, `tag`, and
`cron`; `e2e-extended` on `push`, `tag`, and `cron`. Both steps receive the
Woodpecker-injected `CODENAME` and `DEV_REGISTRY` secrets: `CODENAME` selects
the base image and `DEV_REGISTRY` is used for the built image tag and the
chart's `imageRegistry`. `build-linux` and `chart.yaml` publish only after
`e2e-linux` succeeds. The agent must provide podman, kind, kubectl, helm,
python3, curl, and nested-container support.

### Prerequisites

- `podman`, `kind`, `kubectl`, `helm`, `python3`, and `curl` on `PATH`.
- `kind` runs on podman (`KIND_EXPERIMENTAL_PROVIDER=podman`) and rootless
  podman needs cgroup v2 with user delegation.
- `make podman-build` can pull `registry.drycc.cc/drycc/base:${CODENAME}`.
- `DEV_REGISTRY` and `CODENAME` are injected by Woodpecker and are required;
  there are no defaults. The harness uses them for the built image tag and the
  chart's `imageRegistry`.
- `helm dependency build` can pull the `common` chart from
  `oci://registry.drycc.cc/drycc/charts`.

### Scenarios

Core (`PROFILE=core`): `install`, `auth`, `failover`, `persistence`.
Extended (`PROFILE=extended`): appends `scale`, `upgrade`, `force-failover`.

`install`: build and preload the current commit's image, install the chart in
`drycc-valkey`, wait for 3 Ready pods, create the in-cluster client Pod, then
assert the proxy `PING`/`SET`/`GET`, Sentinel quorum, one replicated master,
proxy `run_id` routing and `redis_up 1`.

`auth`: the chart ACL user and the `default` user both PING through
`drycc-valkey:16379`; a wrong password and an unknown user are rejected with an
auth error (never `PONG`). Credentials are never printed.

`failover`: write a key, gracefully delete the current master (preStop
controlled failover), wait for Sentinel to promote a different pod, then assert
StatefulSet readiness, quorum, replication, proxy `run_id` routing, the key
still reads, new writes succeed and the old master rejoins as a replica.

`persistence`: owns `drycc-valkey-persistence`. It recreates the namespace,
applies three static hostPath PVs and a prepare Job, installs the chart with
PVCs, writes a key with `WAIT` acknowledgement, asserts `aof_enabled:1` and a
non-zero `aof_current_size`, scales to `replicas=0`, asserts the PVCs stay
`Bound`, resets only the generated `server/valkey.conf` and
`sentinel/valkey-sentinel.conf` on the PVCs, scales back to 3, and asserts the
key is recovered through the proxy and on pod 0's AOF.

Extended scenarios (each starts with the base install):

- `scale`: durably write a key (two replica acknowledgements), scale the
  StatefulSet directly to 5 (`kubectl scale`), assert 5 Ready pods, quorum and
  replication, then scale back to 3 and assert the key reads. The chart's
  `replicas` rendering is covered by `make test-chart`; a Helm-driven replica
  change currently exposes the startup deadlock below.
- `upgrade`: record the `valkey-creds` password, run an idempotent
  `helm upgrade`, assert the password is unchanged and the release is deployed,
  assert the proxy is writable, then `kubectl rollout restart` the StatefulSet
  and assert quorum, replication, proxy routing and new writes. It does not
  assert that pre-upgrade data survives: an unchanged-values upgrade currently
  still rolls the pods (observed in the full extended run), and the default
  chart has no persistence; AOF/PVC durability is covered by the persistence
  scenario.
- `force-failover`: record the master's `run_id`, force-delete the master pod
  (`--grace-period=0 --force`), wait for a master process with a different
  `run_id` (the same ordinal can be re-elected), then assert readiness,
  quorum, replication, proxy routing and that new writes work. It deliberately
  does not assert that a pre-kill write survives: async replication may lose
  it, which is a documented Valkey property, not a test failure.

## Product findings

- **Persisted Sentinel peer list deadlocks a full restart.** With
  `persistence.enabled=true`, each Sentinel rewrites its config with the peer
  DNS names. After scaling to zero and back, ordered StatefulSet startup has
  pod 0's Sentinel resolving absent `drycc-valkey-N.drycc-valkey` peers; the
  synchronous DNS waits block its probe handling (`ping_sentinel.sh` times out)
  and the StatefulSet never reaches 3/3. The E2E resets the generated config
  files before scaling back so it can still prove AOF/PVC durability. This is
  a product-side startup limitation, not a test artifact; it is not fixed in
  this delivery.
- **A Helm replica change can deadlock Sentinel startup.** The chart injects
  `DRYCC_VALKEY_REPLICAS` into every proxy, so `helm upgrade --set replicas=N`
  changes the pod template and rolls all pods. With no persisted Sentinel
  config, a restarted Sentinel that sees peer Service endpoints but no
  answering peer refuses to create an independent monitor
  (`Cannot confirm the master through an established Sentinel`); its liveness
  probe then restarts it in a loop and the StatefulSet stalls. The `scale`
  scenario therefore scales the StatefulSet directly and leaves Helm-driven
  replica changes to the chart render test. Product-side startup hardening is
  a follow-up.
- **An unchanged-values upgrade can still roll every pod.** In the full
  extended run, `helm upgrade` with the same values reported a new StatefulSet
  revision and rolled all three pods. With the chart's default ephemeral
  storage, writes are not guaranteed across that roll; the upgrade scenario
  asserts the service is writable after the upgrade and after an explicit
  rollout restart. PVC/AOF durability is covered by the persistence scenario.
  Whether the reconciliation should be a no-op is a product follow-up.

### Verification evidence

- 2026-12-07, kind v0.32.0, helm v4.2.0, podman 5.8.1, kubectl v1.36.1,
  node `kindest/node:v1.36.1`, rootless podman on cgroup v2. All real runs
  received both `CODENAME` and `DEV_REGISTRY` (Woodpecker-style injection).
- `E2E_REUSE=1 DEV_REGISTRY=<registry> CODENAME=<codename> E2E_ONLY=install _tests/valkey-e2e.sh`:
  `PASS install` on the dev cluster `drycc-valkey-e2e-dev`.
- `E2E_ONLY=auth`: `PASS auth`.
- `E2E_ONLY=failover`: `PASS failover`; Sentinel promoted
  `drycc-valkey-1` after deleting `drycc-valkey-2`.
- `E2E_ONLY=persistence`: `PASS persistence`; AOF size non-zero after the
  write, PVCs stay Bound at `replicas=0`, and the key is recovered after the
  config reset and scale-up.
- `E2E_ONLY=scale`: `PASS scale`; 5/5 then 3/3 with quorum and replication.
- `E2E_ONLY=upgrade`: `PASS upgrade`; password unchanged after an idempotent
  upgrade and the proxy remained writable after the upgrade and rolling
  restart.
- `E2E_ONLY=force-failover`: `PASS force-failover`; a new master process was
  elected and the proxy accepted new writes.
- `make test-e2e` on a fresh disposable cluster: 4/4 core scenarios `PASS`.
- `make test-e2e-extended` on a fresh disposable cluster: 7/7 scenarios
  `PASS` (`install`, `auth`, `failover`, `persistence`, `scale`, `upgrade`,
  `force-failover`). Each run deleted only the cluster it created.
- Post-review fixes (cluster ownership, replication-confirmed graceful
  failover, bounded polling): `bash _tests/test_e2e_lib.sh` 151 passed,
  `make test-e2e` 4/4 on a fresh cluster, and `scale`, `upgrade`,
  `force-failover` each `PASS` on the reused dev cluster.
- `CODENAME`/`DEV_REGISTRY` self-check: `E2E_REUSE=1
  DEV_REGISTRY=<registry> CODENAME=<codename> E2E_ONLY=install` → `PASS
  install` with the chart using the injected registry.

### Harness unit tests

```bash
bash _tests/test_e2e_lib.sh
```

Runs with host bash only: fake `kind`/`kubectl`/`helm`/`podman`/`make`/`git`/
`curl` executables record their arguments, so no cluster is created and no
image is pulled.

### Environment

- `E2E_REUSE=1` — reuse the fixed `drycc-valkey-e2e-dev` cluster; its
  kubeconfig lives under `~/.cache/drycc-valkey-e2e/`.
- `E2E_KEEP=1` — keep the cluster and diagnostics after the run.
- `E2E_ONLY=<scenario>` — run one scenario.
- `VERSION` — image tag built and installed (default:
  `e2e-<git short sha>-<epoch>`).
- `CODENAME` — base image codename for `make podman-build` (**required**;
  Woodpecker injects it). There is no default; `build_and_load` fails without
  it.
- `DEV_REGISTRY` — image registry for the built tag and the chart's
  `imageRegistry` (**required**; Woodpecker injects it). There is no default;
  `build_and_load` fails without it.