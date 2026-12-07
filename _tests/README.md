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
`master_pod`, `assert_proxy_ping`, `assert_proxy_set_get`, `assert_key_value`,
`wait_quorum`, `wait_replication`, `assert_proxy_routes_master`,
`wait_master_change`, `assert_aof_enabled`, `port_forward_metrics`,
`assert_metrics_up`).
It builds the current commit's image, loads it into a disposable kind cluster,
installs the real Helm chart and asserts Kubernetes, Sentinel, HAProxy, PVC and
authentication behavior.

The suite is not implemented yet beyond the lifecycle library; see
`docs/superpowers/plans/2026-12-07-valkey-e2e.md` for the scenario plan.

### Prerequisites

- `podman`, `kind`, `kubectl`, `helm`, `python3`, and `curl` on `PATH`.
- `kind` runs on podman (`KIND_EXPERIMENTAL_PROVIDER=podman`) and rootless
  podman needs cgroup v2 with user delegation.
- `make podman-build` can pull `registry.drycc.cc/drycc/base:${CODENAME}`.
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

- `scale`: durably write a key (two replica acknowledgements), scale to 5,
  assert 5 Ready pods, quorum and replication, then scale back to 3 and assert
  the key reads.
- `upgrade`: record the `valkey-creds` password, durably write a key, run an
  idempotent `helm upgrade`, assert the password is unchanged and the release
  is deployed, then `kubectl rollout restart` the StatefulSet and assert
  quorum, replication, proxy routing and the key after the rolling restart.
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

### Verification evidence

- 2026-12-07, kind v0.32.0, helm v4.2.0, podman 5.8.1, kubectl v1.36.1,
  node `kindest/node:v1.36.1`, rootless podman on cgroup v2.
- `E2E_REUSE=1 CODENAME=trixie E2E_ONLY=install _tests/valkey-e2e.sh`:
  `PASS install` on the dev cluster `drycc-valkey-e2e-dev`.
- `E2E_ONLY=auth`: `PASS auth`.
- `E2E_ONLY=failover`: `PASS failover`; Sentinel promoted
  `drycc-valkey-1` after deleting `drycc-valkey-2`.
- `E2E_ONLY=persistence`: `PASS persistence`; AOF size non-zero after the
  write, PVCs stay Bound at `replicas=0`, and the key is recovered after the
  config reset and scale-up.
- `E2E_ONLY=scale`: `PASS scale`; 5/5 then 3/3 with quorum and replication.
- `E2E_ONLY=upgrade`: `PASS upgrade`; password unchanged after an idempotent
  upgrade, and the key survives the rolling restart.
- `E2E_ONLY=force-failover`: `PASS force-failover`; a new master process was
  elected and the proxy accepted new writes.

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
- `CODENAME` — base image codename for `make podman-build` (default:
  `trixie`).