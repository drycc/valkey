# Valkey Controlled Failover Completion Design

**Date:** 2026-12-21
**Status:** implemented

## Intent

The integration test and the production preStop hook must treat a controlled
failover as an asynchronous state transition, not as a single command reply.
`SENTINEL FAILOVER` returning `OK` only means Sentinel accepted the request;
Sentinel can still abort during replica selection.

Simulating Sentinel quorum loss must not destroy the Valkey replica servers
that the controlled failover later depends on. Removing whole replica
containers changes every replica `run_id` and forces Sentinel through reboot
and link recovery at the exact moment the test requests failover.

## Rules

- The majority-loss scenario stops and restarts only the non-primary Sentinel
  processes. Valkey server processes and replication links remain running.
- Before requesting a controlled failover, every expected non-primary replica
  must be present and eligible in a fresh `SENTINEL REPLICAS drycc` response.
- The failover requester observes `SENTINEL MASTER drycc` failover state and
  the master address. It waits while failover is in progress; after an abort
  it re-checks replica eligibility before requesting again within the bounded
  deadline.
- Production `prestop-sentinel.sh` re-requests failover when an accepted
  failover is no longer in progress while the local server is still primary,
  within the existing preStop deadline. It does not re-request while failover
  is active.
- Failure diagnostics retain the raw Sentinel replica response and report the
  actual failover state instead of only a master-change timeout.

## Non-goals

- Do not change HAProxy weights, Sentinel election, or production chart
  values.
- Do not add a fixed sleep or retry failover without first observing that the
  previous attempt aborted and the replica set is eligible again.
- Do not weaken proxy, replication, or demotion assertions.
