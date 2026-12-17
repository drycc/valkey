# Drycc Valkey — Agent Instructions

> Component of the Drycc Workflow platform. `../workflow/AGENTS.md` defines
> the platform-wide rules — Language, commit format, design and test
> discipline, the Controller API contract, CI-injected build variables
> (DEV_REGISTRY/CODENAME), and the integration architecture — and they
> apply in full here. This file adds only the rules specific to this
> repository; update it in the same commit that changes them.

## Project

A container image and chart for running standalone (not clustered) Valkey
on a Kubernetes cluster. Each pod runs an HAProxy sidecar so clients
without Sentinel support can reach the current primary at
`drycc-valkey:16379`; the README covers authentication, failover, and
persistence behavior.

## Build and Test

- `make all` — build and push the container image.
- `make test` — HAProxy config test, image build, style checks, and the
  `_test/test.sh` smoke test.
- `make test-chart` / `make test-e2e` / `make test-e2e-extended` — chart
  regression and kind e2e suites.
