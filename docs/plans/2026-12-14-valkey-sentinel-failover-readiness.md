# Valkey Sentinel Failover Readiness Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prevent the container integration test from requesting failover before Sentinel has a promotable replica.

**Architecture:** Add a test-only parser/predicate for `SENTINEL REPLICAS drycc`, then gate the existing controlled failover on a bounded readiness wait. Preserve the raw Sentinel response as a log artifact on timeout.

**Tech Stack:** Bash, Python 3 stdlib, Valkey Sentinel CLI, Podman, ShellCheck, Woodpecker.

**Spec:** `docs/specs/2026-12-14-valkey-sentinel-failover-readiness-design.md`

## Global Constraints

- Change test code and its documentation only; do not change HAProxy weights, production chart values, or Sentinel election behavior.
- Parse replicas by identity, not array position; require no `s_down`/`o_down`/`disconnected`, a nonempty run ID, `master-link-status=ok`, positive `slave-priority`, fresh Ping/INFO fields, and bounded master-link downtime for at least one non-master replica. Sentinel queries use JSON on port `26379`.
- Use a bounded 120-second wait; no fixed sleep or blind failover retry.
- Do not invent `DEV_REGISTRY` or `CODENAME` defaults.

## Review Focus

- Reordered or incomplete Sentinel output must not select the wrong replica.
- `+reboot`/down/offline/zero-priority states must fail readiness.
- Recovery after an initially ineligible response must succeed without changing the master identity.
- A readiness timeout must leave the raw replica response in `LOG_DIR` for diagnostics.
- The readiness wait must occur before `trigger-sentinel-failover`.

---

### Task 1: Gate controlled failover on Sentinel replica eligibility

**Files:**
- Create: `_test/sentinel-replicas.sh` (parser/predicate and bounded wait)
- Create: `_test/sentinel-replicas-test.sh` (host-only fixtures)
- Modify: `_test/test.sh` (source helper and gate failover)
- Modify: `Makefile` (`test-config` runs the host regression)
- Modify: `docs/specs/2026-12-14-valkey-sentinel-failover-readiness-design.md`

**Interfaces:**
- `sentinel-replicas-ready <master-host> <master-port> <node-host...>` reads raw `SENTINEL REPLICAS drycc` output on stdin and returns success only when at least one expected non-master replica is eligible.
- `wait-for-sentinel-replicas <source-container> <expected-master-host>` polls for at most 120 seconds, rejects a changed master identity, and writes each response to `$LOG_DIR/sentinel-replicas-before-failover.log`.

- [x] **Step 1: Write failing host fixtures.** Use the real JSON object-array shape to cover healthy output, reordered fields/replicas, `s_down`, `o_down`, `disconnected`, offline state, non-ok link state, zero priority, stale Ping/INFO, excessive link downtime, wrong-only replicas, wrong master, empty/malformed output, recovery, and changed master identity. Assert the integration script calls the wait with the expected master before `trigger-sentinel-failover` and the Makefile registers the regression.
- [x] **Step 2: Verify RED.** Run `./_test/sentinel-replicas-test.sh`; expect failure because the helper and integration gate are absent.
- [x] **Step 3: Implement the parser and bounded wait.** Parse the JSON object array, identify replicas by `name` or `ip` plus `port`, require the eligibility fields in the spec, query Sentinel with `--json -p 26379`, reject a changed expected master, and preserve the latest raw response in `LOG_DIR`.
- [x] **Step 4: Verify GREEN.** Run the new regression, `./_test/haproxy-config-test.sh`, `make test-chart`, and ShellCheck over `_test/*.sh _tests/*.sh`; expect all to pass.
- [x] **Step 5: Commit.** Commit as `test(valkey): wait for promotable sentinel replicas`.
- [x] **Step 6: Verify both architectures.** Push the test branch, confirm both `test-linux` workflows and all dependent publication gates pass, then update the design status to `implemented`.
