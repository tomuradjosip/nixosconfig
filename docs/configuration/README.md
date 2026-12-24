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

### Restic backups over SFTP

Add a client in `/etc/secrets/config/secrets.nix` using the [template](../../secrets.nix.template).
The `office` example creates `restic-office` and exposes `/bulk/backup/desktop-office`
as `/repo`. Backup clients must use separate directories and keys. One client
can reuse an administrator key. Changing `repository` does not move existing backups.

Run `rbt`, check that `ls /` over SFTP shows only `repo`, then run `rb`.
Use `sftp:restic-office@192.168.10.7:/repo` with the shared Restic password.
Initialize only new repositories. An existing repository must belong to the
client account and group, with mode `0700` on its top-level directory.

Tag snapshots with the repository name or set `backupTag` to match the client.
Set `offsite = true;` to copy the latest tagged snapshot to Hetzner each day.
Retention is 7 daily, 4 weekly and 6 monthly.

To rotate the key, replace it and rebuild. Set it to `null` and rebuild to block
new logins. Use `sudo loginctl terminate-user restic-office` to close active sessions.

### Hetzner uploads

The server copy follows its successful local backup. Media starts between 04:30
and 05:00. Client timers fire between 05:00 and 05:30. Each job waits up to 6 hours
for the shared lock, then has up to 16 hours to finish. For manual runs, use
`sudo systemctl start <unit>` so the same lock applies. To identify the holder,
find the PID with `sudo lslocks | grep restic-hetzner` and run `systemctl status <PID>`.

Grafana alerts via Telegram on failures, snapshots older than `maxSnapshotAgeHours`
(default 72), a missed copy (30 hours) or a mirror lagging by 36 hours.
Check `journalctl -u restic-freshness -u 'restic-sftp-office-*'` for details.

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
