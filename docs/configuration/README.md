# Configuration Guide

Learn how to customize and configure your NixOS system to meet your specific needs.

## Overview

This NixOS configuration is built with modularity in mind. Each aspect of the system is organized into focused modules that can be easily customized without affecting other components.

## Configuration Structure

```
configuration.nix           # Main system configuration entry point
modules/                    # Modular system configuration
├── storage.nix            # ZFS, boot, and ESP (boot partition) sync setup
├── networking.nix         # Network and SSH configuration
├── users.nix              # User accounts and SSH setup
├── packages.nix           # System and custom packages
├── shell.nix              # Shell configuration and aliases
├── persistence.nix        # Impermanence directory persistence
└── localization.nix       # Timezone and locale settings
```

## Quick Start Guides

- **[Module Overview](modules.md)** - Understand each module's purpose
- **[Customization Guide](customization.md)** - How to modify the configuration
- **[Secrets Management](secrets.md)** - Managing sensitive configuration

## Common Customizations

### Adding Software
When you need to install new software, you'll typically work with [`modules/packages.nix`](../../modules/packages.nix) for system-wide packages. Development tools can either be added there or organized into user-specific modules for better organization. Any services you want to run should be configured in their most appropriate module.

### Modifying Behavior
The beauty of this modular setup is that behavioral changes are straightforward to make. Shell settings and aliases live in [`modules/shell.nix`](../../modules/shell.nix), while network configurations and SSH settings are handled in [`modules/networking.nix`](../../modules/networking.nix). If you need to adjust what files and directories persist across reboots, you'll want to update the rules in [`modules/persistence.nix`](../../modules/persistence.nix). User account settings and permissions are managed through [`modules/users.nix`](../../modules/users.nix).

### System Settings
Core system configuration is spread across a few key files. Boot-related settings, including ZFS and ESP (EFI System Partition) sync configuration, are handled in [`modules/storage.nix`](../../modules/storage.nix). Timezone and locale preferences can be adjusted in [`modules/localization.nix`](../../modules/localization.nix), while hardware-specific settings should be updated in your [`hardware-configuration.nix`](../../hardware-configuration.nix) file.

### Home Assistant VM (libvirt)
To import Home Assistant OS on the LAN bridge **`br0`**, use the commands in **[Home Assistant VM](home-assistant-vm.md)**.

### Ephemeral CI runners (libvirt)
Disposable GitHub Actions runners on an isolated NAT network: **[CI runner platform](ci-runner.md)**.

### Backup review decisions

The owner confirmed these decisions on 2026-12-24 and 2026-12-25. Treat them as settled in future backup reviews.

- **Hetzner automatic Storage Box snapshots are enabled.** The owner manages them in Hetzner Console, outside this repository. Storage Box snapshots and Restic snapshot retention are separate.
- **One shared Restic password is permanent policy.** The server, media, clients, Hetzner copies and Backrest use the same password. Do not propose or implement separate repository passwords (2B).
- **SSH key reuse is intentional.** One SFTP client may share the administrator key. The administrator login retains its full privileges. The SFTP restrictions apply to the backup login only. Do not propose a separate administrator and backup key again.
- **Monitoring stays on the server.** The owner accepts that a complete outage can silence Telegram alerts. An external heartbeat is deliberately out of scope.

### Backup access through file shares

The [Samba bulk share](../../modules/samba.nix) blocks names matching `backup` or `mikrotik` at any depth and refuses to follow symlinks. Deleting a directory over SMB can fail if it contains vetoed files, including hidden macOS metadata.

The homelab Filebrowser and Filestash Quadlets cover the two top-level directories with empty read-only mounts. Keep those masks when changing the container paths. These restrictions apply to the sharing services only. Host access, SFTP jails and backup jobs keep their existing paths and permissions.

### Shared Restic password

All server-side Restic jobs and Backrest use `/etc/secrets/restic/password`. The file contains one line with the existing password, with no variable name or shell quotes. Root owns both the directory (0700) and file (0600). The existing `/etc/secrets` persistence mapping keeps the file under `/persist`. Nix generates only a path reference. Replication uses that same file for source and destination.

For the **first upgrade** from the old configuration, use a live `rbt` or `rb` before rebooting. While the previous `/etc/restic/environment` still exists, activation checks it against the previous Backrest password files and copies the shared value into persistent storage before replacing `/etc`. A mismatch, insecure permissions or a conflicting destination stops activation. The migration never overwrites a password. It leaves client and repository keys unchanged.

A boot-only upgrade on the ephemeral root may lack the old files. In that case provision the existing shared value in the persistent path before booting the new generation. A fresh install also requires [manual provisioning](../installation/step-by-step.md#shared-restic-password). The jobs fail if their credential file is missing or has unsafe ownership or permissions.

The private Nix configuration no longer needs `backupPassword` or `backrestRepos`. Earlier Nix generations may still contain the original generated password files. Migration does not purge historical copies.

### Restic backups over SFTP

Add a client in `/etc/secrets/config/secrets.nix` using the [template](../../secrets.nix.template).
The `office` example creates `restic-office` and exposes `/bulk/backup/desktop-office`
as `/repo`. Backup clients must use separate directories and keys. One client
can reuse an administrator key. Changing `repository` does not move existing backups.

Run `rbt`, check that `ls /` over SFTP shows only `repo`, then run `rb`.
Use `sftp:restic-office@192.168.10.7:/repo` with the shared Restic password.
Manually initialize new local repositories and any new Hetzner destination before enabling replication. Scheduled jobs fail when a repository is missing. An existing local repository must belong to the
client account and group, with mode `0700` on its top-level directory.

Tag snapshots with the repository name or set `backupTag` to match the client.
Set `offsite = true;` to copy the latest tagged snapshot to Hetzner each day.
Hetzner retention is 7 daily, 4 weekly and 6 monthly. Each client owns local retention.

To rotate the key, replace it and rebuild. Set it to `null` and rebuild to block
new logins. Use `sudo loginctl terminate-user restic-office` to close active sessions.

### Backrest repository list

Edit `/etc/secrets/config/backrest-repos.json` (root:root, 0600) to change the
repository list. This file is persisted and included in the server backup.
The rebuild requires a nonempty JSON array. Each object must have exactly three
fields, each unique across the list. Replace the example GUIDs with the actual
repository IDs before rebuilding.

```json
[
  {
    "id": "desktop-office",
    "uri": "/bulk/backup/desktop-office",
    "guid": "<local repository ID>"
  },
  {
    "id": "desktop-office-offsite",
    "uri": "sftp:user@host.example.com:./desktop-office",
    "guid": "<offsite repository ID>"
  }
]
```

Look up the 64-character hexadecimal ID separately for each local and SFTP URI.

```bash
sudo restic --no-lock --no-cache --password-file /etc/secrets/restic/password \
  -r '<uri>' cat config --json | jq -r .id
```

Nix includes repository metadata in the Nix store. Keep credentials out of the
JSON and URIs. Backrest uses the shared password file automatically. Run `rb`
to apply list changes. NixOS preserves the existing Backrest users and restarts
Backrest when the generated list changes. Listing a repository schedules no jobs.

### Hetzner uploads

The server copy follows its successful local backup. Media starts between 04:30
and 05:00. Client timers fire between 05:00 and 05:30. Each job waits up to 6 hours
for the shared lock, then has up to 16 hours to finish. For manual runs, use
`sudo systemctl start <unit>` so the same lock applies. To identify the holder,
find the PID with `sudo lslocks | grep restic-hetzner` and run `systemctl status <PID>`.

Grafana alerts via Telegram on failures, snapshots older than `maxSnapshotAgeHours`
(default 72), a missed copy (30 hours) or a mirror lagging by 36 hours.
Check `journalctl -u restic-freshness -u 'restic-sftp-office-*'` for details.

### Storage checks and weekly maintenance

MergerFS depends on every configured data disk. Before backup work, the relevant service checks the host mount table against expected filesystem types, disk identities, ZFS datasets and write access. SnapRAID also requires the parity disk. A missing, redirected or wrongly mounted required directory stops the job. Inspect the failed unit and its mount dependencies before retrying. Do not initialize a replacement repository to clear a failure.

Daily backups and copies do no pruning. The server copy starts on local backup success. Each repository has its own persistent `restic-maintenance-*.timer` with a 10:00–10:30 local start window. Remote maintenance shares the upload lock. All jobs check repository structure weekly, including on weeks when they also read data.

| Day | Repository | Data read | Retention (daily / weekly / monthly) |
| --- | --- | --- | --- |
| Monday | Server local | Full about every four weeks | 10 / 10 / 24 |
| Tuesday | Server Hetzner | Full about every four weeks | 7 / 4 / 12 |
| Wednesday | Media Hetzner | Next 1/52 each week | 7 / 4 / 6 |
| Thursday | Monitored clients local | Next 1/12 about every four weeks | Client-managed |
| Friday | Mirrored clients Hetzner | Next 1/12 about every four weeks | 7 / 4 / 6 |

The first run reads the full server repository or first subset. The cursor advances only after a successful check. Changing pack sets mean rotating subsets approximate a yearly pass. The server runs retention only after a successful check and a matching snapshot ID recorded within 36 hours. Both server repositories use the verified remote copy ID. A skipped or failed prune leaves its success timestamp unchanged. On initial deployment the first daily jobs must populate the new ID files before retention can proceed.

### Backup alerts

`restic-freshness` publishes textfile metrics for Prometheus every 15 minutes. Grafana in the homelab repository routes alerts through the existing Telegram policy. Deploy the host metrics before loading the updated rules. Check `journalctl -u restic-freshness` and the affected unit if a probe fails.

- Server local snapshots and individual database dumps have a 30-hour limit. Server and media Hetzner snapshots have a 36-hour limit. Job completion and actual tagged snapshot age are checked separately.
- A MikroTik backup needs matching nonempty text and binary files within 8 days. SnapRAID sync and scrub need success within 36 hours and 9 days respectively.
- Weekly checks and pruning are overdue after 9 days. Data reads are overdue after 36 days, or 9 days for media. New job timestamps have one interval of grace. Existing snapshots and dump files are checked immediately.
- Monitor missing timers, unhealthy mounts, ZFS pools and capacity at 85% and 95%. Hetzner capacity uses [SFTP df](https://docs.hetzner.com/storage/storage-box/available-disk-space/) with the existing connection. A failed capacity query produces its own alert.
- Job timestamps and rotation state live under `/var/lib/restic/health`. Client copy state stays under `/var/lib/restic`. Both persist across reboots.

### Database backups

The daily Restic service starts `restic-database-dumps.service` and waits for it to finish. Edit the SQLite and PostgreSQL lists in [backup.nix](../../modules/backup.nix) when adding, moving or retiring a database.

- Vaultwarden and Vikunja keep their `.backup` copies alongside their databases. All other configured copies go under `/containers/homelab/appdata/database-dumps/` as `<name>.sqlite` or `<name>.dump`. These files are readable only by root.
- Use the validated SQLite copies for recovery. Restic excludes the live WAL files. The Calibre library and Storyteller copies cover database contents only.
- PostgreSQL dumps use the container owner's Podman socket and the container's `pg_dump`. The host checks the archive catalog and decodes all data offline. Keep the host reader compatible with the newest container database version. Each dump covers the named database, with cluster roles managed separately.
- A failed dump leaves its previous copy in place and triggers the Grafana backup alert. Restic still runs and includes both live PostgreSQL directories as a fallback. Treat the last validated dumps as the recovery source. A successful file snapshot alone does not establish database freshness.

Check the dump journal for the affected database. After fixing the cause, run the full backup to refresh the local and offsite snapshots.

```bash
journalctl -u restic-database-dumps.service --since today
sudo systemctl start restic-backup.service
```

## Configuration Workflow

1. **Edit** relevant module files
2. **Test** changes with `rbt`
3. **Apply** changes with `rb`
4. **Commit** changes to git

## Key Concepts

### Flakes
This configuration leverages Nix flakes to ensure your system builds are completely reproducible, no matter when or where you rebuild them. Flakes also handle dependency management automatically and provide proper system versioning, making it easy to track changes and roll back if needed.

### Impermanence
One of the most interesting aspects of this setup is that the root filesystem is completely temporary and gets reset on every boot. This means only the `/persist` and `/nix` directories survive reboots, with everything else starting fresh each time. Your configuration files determine exactly what data persists, enabling easier maintenance by limiting the accumulation of custom files and settings and forcing you to make changes through the configuration.

### Modularity
The entire system is designed around separation of concerns, with each aspect of your NixOS setup living in its own focused module. This approach makes the configuration much easier to understand and modify, since changes to one area won't unexpectedly affect others. It also means you can reuse components or share specific modules with other systems.
