# Drycc Valkey
[![Build Status](https://woodpecker.drycc.dev/api/badges/drycc/valkey/status.svg)](https://woodpecker.drycc.dev/drycc/valkey)

Drycc (pronounced DAY-iss) Workflow is an open source Platform as a Service (PaaS) that adds a developer-friendly layer to any [Kubernetes](http://kubernetes.io) cluster, making it easy to deploy and manage applications on your own servers.

## Usage

Different components use different db, as follows:

* `controller` use db 0
* `passport` use db 1
* `grafana` use db 2
* `builder` use db 3
* `manager` use db 10
* `helmbroker` use db 11

The above are the default configurations for each component.

## Description
A Container image for running standalone (not clustered) Valkey on a Kubernetes cluster.

## Testing

The component E2E suite builds the current image, installs the real chart in a
disposable kind cluster, and verifies authentication, Sentinel/HAProxy
failover, AOF/PVC persistence, scaling, upgrades and forced failover. See
`_tests/README.md` for prerequisites, profiles and failure artifacts.

```bash
make test-chart          # rendered chart regression (Helm + Python only)
make test-e2e            # core kind suite
make test-e2e-extended   # core + scale/upgrade/forced failover
```

## Proxy and high availability

Each Valkey pod includes an HAProxy 3.4.0 sidecar. Clients that do not support
Sentinel can connect to `drycc-valkey:16379` instead of discovering the current
primary themselves.

HAProxy routes traffic only to a node that reports `role:master` and is also
named as the primary by a majority of Sentinels. The winning node must be the
only node with a majority. Sentinel remains responsible for monitoring and
failover. If no unique primary qualifies, including when a majority of
Sentinels is unreachable, HAProxy rejects new connections rather than risking
writes to a stale primary. When a backend is marked down, its existing
sessions are closed so clients can reconnect to the new primary.

Port `8404` exposes HAProxy's own `/healthz` endpoint for Kubernetes probes. It
is internal to the pod and is not published through the Valkey Service.

### Existing connections during network partitions

The Sentinel majority and uniqueness rules are evaluated when HAProxy selects a
backend for a **new** connection. An established connection is closed only when
its backend is marked down because the Valkey role check fails
(`on-marked-down shutdown-sessions`). If a partition removes the Sentinel
majority while the old primary is still reachable and still reports
`role:master`, existing connections keep writing to that old primary, and those
writes can be lost when the node resynchronizes after the partition heals.
Clients must use command timeouts, reconnect on errors and retry operations.
The proxy is not a linearizable write path.

## Authentication

The chart creates the `valkey-creds` Secret with two keys:

* `username`: Valkey ACL user, defaults to `default`.
* `password`: generated with `randAlphaNum 32` when left empty.

A non-default `username` is created as an ACL user with full permissions and is
used for replication (`masteruser`), Sentinel (`sentinel auth-user`), Sentinel
client authentication, HAProxy health checks, redis_exporter (`REDIS_USER`) and
the helper scripts. The `default` user keeps the same password, so existing
clients and upgrades keep working.

Choose `username` when installing the chart. **Changing the username of an
existing release is not supported**: pods that still run the old configuration
do not have the new ACL user, so a rolling update would break replication and
Sentinel authentication. Create a new release instead, or plan a full migration
with downtime.

Set `username` and `password` explicitly in values when rendering without access
to the cluster (for example `helm template` in a GitOps pipeline). The Secret
lookup can only reuse an existing password when it can query the cluster;
offline renders otherwise generate a new random password on every render.

Password rotation depends on how the chart is rendered:

* With cluster access, the Secret lookup keeps the existing value, so editing
  `password` in values does not rotate an existing installation. Update the
  `password` key of the `valkey-creds` Secret directly (base64 encoded).
* With offline/GitOps rendering, the rendered Secret carries the values you set,
  so applying the new render updates the Secret.

After the Secret contains the new password, restart the StatefulSet (for example
`kubectl rollout restart statefulset drycc-valkey`) so that every pod reads the
same values. Secret updates alone do not restart pods, and a partially restarted
cluster would otherwise use mixed credentials.

Usernames may only contain letters, digits, `_`, `.` and `-`; passwords may only
contain letters, digits and `_ . ~ ! $ & * + = -`. The startup scripts reject
other characters because credentials are written into Valkey/HAProxy
configuration files and interpolated into `redis://` URLs by the Drycc
components without percent-encoding.

[v2.18]: https://github.com/drycc/workflow/releases/tag/v2.18.0
