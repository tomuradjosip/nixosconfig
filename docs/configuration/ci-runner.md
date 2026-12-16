# Ephemeral GitHub Actions runners

Repository-scoped, one-job runners in disposable NixOS VMs on isolated libvirt NAT
(`ci-net`). Job code never runs on the trusted host.

| Pool | Label |
|------|-------|
| CI | `nixos-ephemeral-ci` |
| Agent | `nixos-ephemeral-agent` |

Behaviour and capacity rules live in `packages/ci-runner-pool.py` and
`tests/ci_runner_*.py`. Guest capabilities live in `modules/ci-runner-guest.nix` and
`fixtures/ci-runner-e2e/`. Ops: `ci-runnerctl` (see its usage / `build-hint`).

## Secrets

| Secret | Location |
|--------|----------|
| GitHub App private key | `/persist/etc/secrets/ci-runner/github-app.pem` (host-only, mode 0600) |
| App id / installation / owner / repo | `secrets.ciRunner` (optional `secrets.agentRunner` override) |
| `CURSOR_API_KEY`, write tokens, app secrets | GitHub Actions **job** secrets only |

Never bake App keys, registration tokens, or app secrets into the guest image or this repo.
See `secrets.nix.template`.

## GitHub App setup

Needs `githubOwner`, `githubRepo`, `githubAppId`, `githubAppInstallationId`, plus the `.pem`.

1. Create an App on the account that owns the repo
   ([personal](https://github.com/settings/apps/new) /
   [org](https://github.com/organizations/<ORG>/settings/apps/new)).
2. Uncheck webhook **Active**. Repository permission: **Administration → Read and write**
   only. Install on **Only select repositories** → the target repo.
3. Note App ID and installation ID (from the install URL). Generate a private key:

```bash
sudo install -o root -g root -m 0600 -D ~/Downloads/<app-name>.*.pem \
  /persist/etc/secrets/ci-runner/github-app.pem
```

4. Put non-secret values in `/etc/secrets/config/secrets.nix` (see template).
5. Rebuild with `services.ciRunner.github.enable = false`, then:

```bash
sudo ci-runnerctl github-check   # PASS: credentials valid (registers nothing)
```

6. Set `github.enable = true` and rebuild. Provisioner registers ephemeral runners for the
   configured pools.

Gotchas: App, installation, and repo must share the same `githubOwner`; `githubRepo` is the
bare name (no `owner/` prefix).

## Ops

```bash
sudo ci-runnerctl status
sudo ci-runnerctl github-check
sudo ci-runnerctl build-hint          # flake update → build → validate → install-base → recycle
sudo ci-runnerctl validate-candidate result/ci-runner-base.qcow2
sudo ci-runnerctl install-base result/ci-runner-base.qcow2
sudo ci-runnerctl recycle-idle
```

Workflow labels:

```yaml
runs-on: [self-hosted, Linux, X64, nixos-ephemeral-ci]
runs-on: [self-hosted, Linux, X64, nixos-ephemeral-agent]
```
