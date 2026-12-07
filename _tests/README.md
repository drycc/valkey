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