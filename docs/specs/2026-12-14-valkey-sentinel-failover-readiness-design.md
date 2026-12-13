# Valkey Sentinel Failover Readiness Design

**Date:** 2026-12-14
**Status:** not implemented

## Intent

The container integration test must trigger a controlled failover only after
Sentinel reports at least one replica as eligible for promotion. Server-side
`role=slave` and `master_link_status=up` do not prove that Sentinel has cleared
its own reboot/down or stale-replication conditions.

Pipeline #680 reached `+reboot` for both replicas and then aborted with
`-failover-abort-no-good-slave`. The same configuration passed #679, so the
failure is a readiness race in the test's synchronization, not evidence that
HAProxy's `default-server weight 0` is wrong.

## Goals

- Parse `SENTINEL REPLICAS drycc` into per-replica fields without depending on
  replica output order.
- Require an expected non-master replica with no `s_down` or `o_down` flag,
  `slave-repl-state=online`, `master-link-status=ok`, and positive
  `slave-priority` before triggering the controlled failover.
- Use a bounded wait and preserve the Sentinel replica response when readiness
  does not converge.
- Exercise healthy, rebooting, down, stale/offline, zero-priority, wrong-replica,
  and recovery fixtures in a host-only regression.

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

Add a test-only helper that reads Sentinel's CLI array output and evaluates
replicas by `name`/`ip` and `port`, not by array position. The controlled
failover path first waits for the current master's other replicas to satisfy
the eligibility predicate. A host-only test script covers the parser and
predicate independently of Podman and the image build. The existing integration
path then uses that predicate before `trigger-sentinel-failover` and prints the
current replica response on timeout.

Verification runs the new host regression, existing HAProxy configuration and
chart tests, ShellCheck, and the normal Woodpecker container integration on both
architectures. The design becomes implemented only after those gates pass.
