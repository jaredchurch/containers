# Isolated Development GitHub Runner — Design

**Status:** Remediated design draft — pending host/runtime feasibility checks and Worf re-review  
**Owner:** Ace  
**Repository:** `jaredchurch/containers`  
**Target host:** `userver4`  
**Decision:** No VM. Use a dedicated rootless container runtime and disposable, one-job runner containers.

## 1. Purpose and security objective

Provide a self-hosted GitHub Actions runner for development CI that may execute untrusted pull-request code, without granting that code access to:

- the userver4 host or its filesystem;
- the existing general or DWH runners;
- home-LAN services or other internal infrastructure;
- the privileged Docker daemon used by existing infrastructure;
- persistent GitHub registration credentials or unrelated repository secrets.

This is container isolation, not VM isolation. Containers share the host kernel. A kernel or runtime escape remains a material residual risk and is explicitly accepted in exchange for avoiding VM overhead.

## 2. Decisions

1. **No VM.** The design remains container-based.
2. **Dedicated rootless runtime.** Do not use the existing privileged Docker daemon as the execution boundary for development jobs. Run a separate rootless Docker daemon under a dedicated unprivileged host service account (provisionally `devrunner`).
3. **No runtime socket in the job container.** The runner receives no Docker socket, controller socket, host socket or other management interface.
4. **One job per runner container.** Each runner is registered as ephemeral/JIT, accepts one job, exits, and is destroyed. The next job receives a new container and writable layer.
5. **No host bind mounts.** No host paths, source directories, caches, credentials or shared workspaces are mounted into the runner.
6. **Controller and runner are separate trust domains.** A host-side controller owns the rootless runtime socket and GitHub App credential. Neither is exposed to workflow code.
7. **Separate GitHub runner group.** Create an organisation runner group such as `dev-isolated`, explicitly allowlisted to selected development repositories only. Do not grant access to `general-private` or `dwh-host-access`.
8. **No privileged Docker-in-Docker.** Initial scope is native builds and tests. Container builds and service containers are excluded until a separately isolated build mechanism is designed and reviewed.

## 3. Components and trust boundaries

### 3.1 Host-side controller

A small host service, running as the dedicated `devrunner` account, is responsible for:

- starting and supervising the separate rootless Docker daemon;
- maintaining the configured number of available ephemeral runners (initially one);
- requesting a fresh GitHub JIT runner configuration for each container;
- starting a runner container with that configuration;
- detecting runner completion or failure;
- removing the stopped container and its writable layer;
- replacing it with a fresh runner;
- enforcing startup, job-duration and cleanup timeouts;
- recording lifecycle events outside the runner container.

The controller is trusted infrastructure. It must not execute repository scripts, workflow expressions or other content supplied by the job. Container names, labels, image references and runtime arguments must come from controller configuration, not job-controlled input.

### 3.2 GitHub identity and JIT configuration

Use a dedicated GitHub App identity with only the organisation permissions needed to generate JIT runner configuration and inspect/manage the runner lifecycle. Confirm the exact permission set against the GitHub API before implementation.

The controller obtains a short-lived installation token and calls the organisation JIT configuration endpoint for each runner. The generated JIT configuration is passed to the container as a short-lived, read-only file or equivalent protected one-time input. It must not appear in command-line arguments, logs, environment dumps or persistent storage.

Do not reuse the existing long-lived organisation PAT used by the current runner containers. Do not place the GitHub App private key or installation token in the runner container.

The workflow's own `GITHUB_TOKEN` is still available to workflow code. Treat it as compromised by design: use minimal workflow/job permissions (normally `contents: read`) and do not supply unrelated secrets.

### 3.3 Rootless runtime

Run a separate rootless Docker daemon under `devrunner`. Its data root, socket and configuration must be separate from the existing system Docker daemon.

- The daemon socket is accessible only to the controller account.
- Do not mount the socket into runner containers.
- Do not add `devrunner` to the host `docker` group.
- The account must have no sudo rights and no access to existing runner credentials or data.
- Verify cgroup v2/resource-limit support and rootless networking on the actual Ubuntu host before finalising the implementation.
- The controller and daemon should be managed by systemd user services or an appropriately constrained system service. Do not run the controller as root merely for convenience.

Rootless Docker is an additional boundary, not a substitute for container hardening or network policy.

### 3.4 Disposable runner container

The runner container:

- uses a dedicated image, separate from the general and DWH runner images where practical;
- runs the Actions listener and workflow processes as a non-root user;
- receives one JIT configuration and is configured as ephemeral;
- has no host bind mounts and no persistent volumes;
- has no Docker socket, controller socket or host credentials;
- has no privileged mode, no host PID/IPC/network namespace, and no added Linux capabilities;
- uses `no-new-privileges` and the default Docker seccomp profile;
- has explicit CPU, memory, PID and storage limits;
- is removed after the job, including its writable layer.

A read-only root filesystem with narrowly scoped tmpfs mounts is a desirable hardening target, but must be tested against the Actions runner's writable paths before being made mandatory. Do not claim it is enabled until verified. Container destruction and fresh writable storage are mandatory from the first release.

## 4. Network policy

A separate Docker network alone is not an adequate security control.

The development runner must be unable to reach:

- RFC1918 home-LAN ranges;
- userver4 host management services and host-published container ports;
- existing general and DWH runner networks;
- Docker daemon APIs or controller management endpoints;
- internal DNS, databases, Home Assistant, NAS, backup and other infrastructure services.

Permit outbound connectivity needed for GitHub Actions, GitHub-hosted artefacts and ordinary build dependencies. Domain-level allowlisting is likely to be brittle because GitHub and package registries use changing CDN and storage endpoints; the initial control should prioritise blocking internal destinations, not pretend to have a complete stable list of public endpoints.

Enforce and test egress restrictions at the host/runtime network boundary. Rootless Docker networking can alter the packet path; the exact nftables/firewall implementation must be validated on userver4. Do not rely on UFW assumptions or a Docker bridge name without packet-path testing.

Required negative tests include attempts to reach the host gateway, representative LAN addresses, existing runner addresses and known internal service ports. All must fail from inside a real runner job.

## 5. Runner lifecycle

Initial capacity: **one available runner**. This avoids an inbound webhook service and keeps the controller simple.

1. Controller starts the rootless runtime.
2. Controller requests a fresh JIT configuration from GitHub.
3. Controller creates one new ephemeral runner container.
4. Runner registers with the `dev-isolated` runner group and waits for a matching job.
5. GitHub assigns one job.
6. Runner executes the job and exits after the one-job lifecycle.
7. Controller observes exit, records status, removes the container and its writable layer.
8. Controller creates a replacement with a new JIT configuration.

The idle runner is already a disposable container. It is not reused after a job. If startup fails, registration expires, the container becomes unhealthy, or a job exceeds its configured maximum duration, the controller removes it and creates a fresh one. Cleanup must also run after controller restart and host reboot.

GitHub's ephemeral/JIT behaviour alone is not considered cleanup. Controller-side removal is mandatory. Preserve useful diagnostics by collecting runner logs outside the container through a controlled mechanism before destruction; never preserve the job workspace or writable layer.

## 6. GitHub configuration

Create a dedicated organisation runner group:

- Name: `dev-isolated`
- Repository access: explicit allowlist only
- Labels: `self-hosted`, `linux`, `x64`, `dev-isolated`
- No overlap with existing general or DWH runner groups.

Workflows opt in explicitly:

```yaml
runs-on: [self-hosted, linux, x64, dev-isolated]
permissions:
  contents: read
```

Repository allowlisting is not a substitute for workflow review. Pay particular attention to `pull_request_target`, privileged workflow triggers, write permissions, deployment environments and secrets. Untrusted PR code must never be checked out and executed in a privileged workflow context.

## 7. Initial capability boundary

Supported initially:

- native compilation;
- unit and integration tests that do not require privileged host access;
- Node/Python/.NET and similar toolchains baked into the runner image;
- downloads from public package registries.

Not supported initially:

- Docker socket access;
- privileged Docker-in-Docker;
- host networking;
- host filesystem mounts;
- access to internal databases or services;
- production deployment;
- persistent secrets;
- shared caches or workspaces across jobs;
- service containers or container actions unless their runtime requirements are proven compatible with the isolated rootless runtime.

If container image building becomes necessary, assess rootless BuildKit as a separate capability and threat-model it before enabling it.

## 8. Resource and denial-of-service controls

Set explicit per-runner limits for memory, CPU, PIDs and writable storage. Set a maximum job duration and a controller-level cap on concurrent runners. Leave sufficient capacity for userver4's normal services.

Exact values must be chosen after inspecting host load and current workload. The initial concurrency is one. A runaway job must not be able to exhaust host memory, fill the host filesystem or spawn unbounded processes.

## 9. Logging and recovery

Keep controller logs on the host, outside the runner's writable layer. Record at minimum:

- runner container creation and removal;
- runner name and repository/group assignment where available;
- image digest;
- job start/end and outcome where available;
- timeout, startup and cleanup failures;
- runtime and controller restarts.

Do not log JIT configuration, installation tokens, private keys, workflow secrets or full environment dumps.

On controller restart, reconcile actual containers against controller state. Remove orphaned dev-runner containers and expired registrations; then restore the configured pool. Cleanup must be idempotent.

## 10. Acceptance criteria

The design is not ready for production use until these tests pass on userver4:

| Control | Required evidence |
|---|---|
| Separate runtime | Rootless daemon runs under dedicated account; existing system Docker is unchanged |
| No Docker control from job | No socket mounted; job cannot reach runtime API |
| No host filesystem access | No bind mounts; negative read tests for representative host paths |
| No LAN access | In-job connection tests to host/LAN/internal services fail |
| No runner cross-access | In-job tests to general/DWH runner endpoints fail |
| Credential isolation | JIT input is one-use and inaccessible after configuration; controller credential absent from container |
| Ephemeral execution | One job only; runner deregisters/exits |
| Fresh job state | A marker created by one job is absent in the next |
| Cleanup | Normal exit, failed job, timeout and controller restart all remove abandoned containers |
| Resource controls | CPU, memory, PID and storage limits are observable and enforced |
| Workflow scoping | Only allowlisted repositories can schedule on `dev-isolated` |
| Logging | Lifecycle events retained without secrets or job workspace |

## 11. Known residual risks and limitations

- Container escape or host-kernel compromise remains possible because the host kernel is shared.
- Rootless Docker reduces daemon privilege but does not eliminate kernel/runtime vulnerabilities.
- Public dependency endpoints can serve malicious packages; supply-chain risk remains.
- A compromised workflow can exfiltrate its own job token and any data intentionally made available to that job.
- A malicious job can consume its permitted CPU, memory, storage and network resources until limits/timeouts intervene.
- The controller is a high-value host component. Its code, configuration and GitHub App credential require protection and logging.
- Network isolation is not proven until tested against the actual rootless network path and host firewall.

These are explicit residual risks, not claims of VM-equivalent isolation.

## 12. Pre-implementation checks still required

The current repository contains a general runner image and a DWH derivative. The current entrypoint starts as root to read a mounted organisation PAT, configures an ephemeral runner, then runs workflow code as the `ubuntu` user. That model must not simply be copied for the development runner: the new design removes the PAT from the runner entirely and moves JIT generation to the host controller.

Before implementation, inspect the live userver4 deployment and confirm:

1. Current Compose service names, runner groups, labels, mounts, networks and environment variables.
2. Docker Engine version, cgroup mode, rootless prerequisites and available storage.
3. Host firewall implementation and actual packet path for rootless container egress.
4. GitHub App capability and exact organisation permission required for JIT runner configuration.
5. Required Actions runner writable paths and feasibility of read-only root filesystem/tmpfs.
6. Practical CPU, memory, PID, storage and job-time limits.

Do not change the existing general or DWH runners as part of this work.

## 13. Review status

Worf's findings have been incorporated into the architecture. This document is a design remediation, not an implementation or a claim that the controls have been tested.

**Next gate:** complete the host feasibility inspection, resolve any design changes it requires, then return this design and evidence to Worf for independent review before implementation.
