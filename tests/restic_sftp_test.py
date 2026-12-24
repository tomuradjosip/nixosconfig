"""Evaluate the backup modules with synthetic clients and no live secrets."""

import json
import subprocess
import unittest
from pathlib import Path


def evaluate(clients, query):
    expr = """
      let
        adminKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
        cfg = (import <nixpkgs/nixos/lib/eval-config.nix> {
          modules = [
            ./modules/restic-sftp.nix ./modules/backup.nix ./modules/monitoring.nix
            {
              system.stateVersion = "25.05";
              services.resticSftp.clients = """ + clients + """;
            }
          ];
          specialArgs.secrets = {
            diskIds.bulkData = [ "test" ];
            sshKeys = [ (adminKey + " admin") ];
            storageBoxUser = "test";
            username = "test";
            backupPassword = "test";
          };
        }).config;
      in """ + query
    result = subprocess.check_output(
        ["nix-instantiate", "--eval", "--strict", "--json", "--expr", expr],
        cwd=Path(__file__).resolve().parents[1], text=True,
    )
    return json.loads(result)


class ResticSftpTest(unittest.TestCase):
    def test_admin_key_can_be_used_by_one_backup_client(self):
        office = 'office = { repository = "office"; publicKey = adminKey; };'
        home = 'home = { repository = "home"; publicKey = adminKey + " home"; };'
        query = """
          map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions)
        """
        failures = evaluate("{ " + office + " }", query)
        self.assertFalse(any("resticSftp" in message for message in failures), failures)
        failures = evaluate("{ " + office + home + " }", query)
        self.assertTrue(any("unique among resticSftp clients" in message for message in failures))

    def test_disabled_login_keeps_mirror_enabled(self):
        result = evaluate("""
          { office = { repository = "office"; publicKey = null; offsite = true; }; }
        """, """{
          ssh = cfg.services.openssh.extraConfig;
          mirror = cfg.systemd.timers ? restic-sftp-office-offsite-copy;
        }""")
        self.assertIn("AuthorizedKeysFile none", result["ssh"])
        self.assertTrue(result["mirror"])

    def test_invalid_key_and_reserved_repositories_are_rejected(self):
        failures = evaluate("""
          {
            a = { repository = "nixos-server"; publicKey = "invalid"; };
            b = { repository = "restic-media"; offsite = true; };
          }
        """, """
          map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions)
        """)
        for expected in ["Ed25519", "server backup", "Hetzner backup destination"]:
            self.assertTrue(any(expected in message for message in failures))

    def test_client_names_do_not_collide_with_backup_services(self):
        names = ["backup", "freshness", "media-backup", "offsite-copy", "database-dumps"]
        clients = "{ " + "".join(
            f'{name} = {{ repository = "repo-{name}"; offsite = true; }}; '
            for name in names
        ) + "}"
        result = evaluate(clients, """
          builtins.mapAttrs (name: client: {
            description = cfg.systemd.services."restic-${name}".description;
            mount = cfg.systemd.services."${client.mountName}".description;
            dependencies = cfg.systemd.services."restic-sftp-${name}-offsite-copy".bindsTo;
            keys = cfg.users.users."${client.user}".openssh.authorizedKeys.keys;
          }) cfg.services.resticSftp.clients
        """)
        for name in names:
            self.assertNotEqual(result[name]["description"], result[name]["mount"])
            self.assertEqual(result[name]["dependencies"], [f"restic-sftp-{name}-mount.service"])
            self.assertEqual(result[name]["keys"], [])

    def test_local_client_defaults(self):
        result = evaluate('{ office.repository = "desktop-office"; }', """
          let c = cfg.services.resticSftp.clients.office; in {
            inherit (c) backupTag maxSnapshotAgeHours localRepositoryPath sourceMount;
            mirror = cfg.systemd.timers ? restic-sftp-office-offsite-copy;
          }
        """)
        self.assertEqual(result, {
            "backupTag": "desktop-office",
            "maxSnapshotAgeHours": 72,
            "localRepositoryPath": "/bulk/backup/desktop-office",
            "sourceMount": "/run/restic-office/repo",
            "mirror": False,
        })


if __name__ == "__main__":
    unittest.main()
