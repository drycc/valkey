# Valkey Controlled Failover Completion Implementation Plan

**Goal:** Remove the Sentinel reboot race from the majority-loss integration
scenario and make failover requests confirm completion instead of trusting an
`OK` reply.

**Spec:** `docs/specs/2026-12-21-valkey-failover-completion-design.md`

## Tasks

- [x] Stop and restart only non-primary Sentinel processes during the
      majority-loss scenario, preserving Valkey server `run_id` and
      replication links.
- [x] Require every expected non-primary replica to be eligible in the
      pre-failover readiness gate.
- [x] Replace the one-shot failover request plus blind master-change wait with
      a bounded observer that re-checks eligibility and re-requests after an
      aborted failover.
- [x] Make production `prestop-sentinel.sh` re-request an aborted failover
      while the local server remains primary, without re-requesting during an
      active failover.
- [x] Extend host regressions for all-replica readiness, failover-state
      parsing, aborted failover retry, and active failover wait.
- [x] Verify HAProxy configuration, host regressions, ShellCheck, preStop
      behavior in the runtime image, and the container integration suite.

## Verification evidence

- `_test/haproxy-config-test.sh` and `_test/sentinel-replicas-test.sh` pass.
- ShellCheck passes over `_test/*.sh _tests/*.sh rootfs/bin/valkey-start
  rootfs/scripts/*`.
- `_test/prestop-test.sh` passes in the runtime image with the updated
  scripts.
- `_test/test.sh` passes end to end against the runtime image, including the
  majority-loss, controlled-failover, and config-less replacement scenarios.
