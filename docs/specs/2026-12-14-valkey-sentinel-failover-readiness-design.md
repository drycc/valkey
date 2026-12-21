# Valkey Sentinel Failover Readiness Design

**Date:** 2026-12-14
**Status:** implemented

## Intent

The container integration test must trigger a controlled failover only after
Sentinel reports every expected non-master replica as eligible for promotion.
Server-side `role=slave` and `master_link_status=up` do not prove that Sentinel
has cleared its own reboot/down or stale-replication conditions.

The readiness check must cover Sentinel's replica flags, freshness, and link
state. It must not infer eligibility from a healthy HAProxy route or change
HAProxy's `default-server weight 0` to bypass a missing Sentinel condition.

## Goals

- Parse the JSON object array from `valkey-cli --json SENTINEL REPLICAS drycc`
  into per-replica fields without depending on replica output order.
- Require every expected non-master replica with no `s_down`, `o_down`,
  `disconnected`, `master_reboot`, or `promoted` flag, a nonempty run ID,
  `master-link-status=ok`, positive `slave-priority`, `replica-announced=1`,
  `last-ok-ping-reply <= 5000` ms, `info-refresh <= 30000` ms, and
  `master-link-down-time <= down-after-milliseconds * 10` before triggering
  the controlled failover.
- Use a bounded wait and preserve the Sentinel replica response when readiness
  does not converge. The expected master identity must remain unchanged.
- Exercise healthy, reordered, disconnected, down, stale, offline, zero-priority,
  wrong-replica, wrong-master, malformed, recovery, and changed-master fixtures
  in a host-only regression.

## Non-goals and anti-goals

- Do not change HAProxy weights, Sentinel election, or production chart values.
- Do not add a fixed sleep or blindly retry `SENTINEL FAILOVER`.
- Do not weaken the existing proxy, replication, or failover assertions.
- Do not invent `DEV_REGISTRY` or `CODENAME` defaults for local verification.

## Approaches

| Approach | Trade-offs | Decision |
| --- | --- | --- |
| **A. Wait for Sentinel replica eligibility** | Verifies the actual readiness boundary; requires a small parser and fixtures | **Selected** |
| B. Set HAProxy weight to 1 | Can mask missing Sentinel readiness and weakens unique-master routing | Rejected |
| C. Retry the failover command | May hide a persistent eligibility defect without proving why readiness was absent | Rejected |

## Design

Add a test-only helper that reads Sentinel's JSON object array and evaluates
replicas by `name`/`ip` and `port`, not by array position. Sentinel commands use
port `26379`; the data port returned in the master address is used only to check
replica identity and reported master topology. The controlled failover path
first waits for the expected master's other replicas to satisfy the eligibility
predicate and rejects a changed master identity. A host-only test script covers
the parser and predicate independently of Podman and the image build. The
existing integration path then uses that predicate before
`trigger-sentinel-failover` and retains the current replica response on timeout.

## Verification evidence

- The host regression covers real JSON shapes, reordered output, disconnected,
  down, stale and offline states, zero priority, wrong identities, recovery,
  changed master identity, and exact timeout evidence.
- HAProxy configuration tests, chart rendering tests, Bash syntax checks, and
  ShellCheck pass.
- Woodpecker pipeline #682 at `2ea2cb5b95a052317af1aa062aecc7a6cc52f385`
  passed both `test-linux` architectures, kind E2E, and all image, chart, and
  manifest publication gates. Its extended log records PASS for `install`,
  `auth`, `failover`, `persistence`, `scale`, `upgrade`, and `force-failover`.
