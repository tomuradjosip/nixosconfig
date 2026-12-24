{
  config,
  lib,
  pkgs,
  secrets,
  ...
}:

let
  clients = config.services.resticSftp.clients;
  accounts = lib.mapAttrs' (_: client: lib.nameValuePair client.user client) clients;
  derived =
    default:
    lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      inherit default;
    };

  clientType = lib.types.submodule (
    { name, config, ... }:
    {
      options = {
        repository = lib.mkOption {
          # Reserve space for the temporary directory's leading dot and .XXXXXXXX suffix.
          type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,244}";
        };
        publicKey = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Ed25519 public key. Null disables new logins.";
        };
        offsite = lib.mkEnableOption "daily replication to Hetzner";
        backupTag = lib.mkOption {
          type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
          default = config.repository;
        };
        maxSnapshotAgeHours = lib.mkOption {
          type = lib.types.ints.positive;
          default = 72;
        };

        user = derived "restic-${name}";
        localRepositoryPath = derived "/bulk/backup/${config.repository}";
        jail = derived "/run/${config.user}";
        sourceMount = derived "${config.jail}/repo";
        mountName = derived "restic-sftp-${name}-mount";
      };
    }
  );

  # Compare key material only. Comments can differ for the same key.
  keyIds = lib.mapAttrsToList (
    _:
    { publicKey, ... }:
    let
      match = builtins.match "ssh-ed25519 (AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43})( [^\n\r]*)?" publicKey;
    in
    if match == null then null else builtins.head match
  ) (lib.filterAttrs (_: client: client.publicKey != null) accounts);

  storage = import ./backup-storage.nix { inherit pkgs lib secrets; };
  check = storage.guard storage.bulk [ "/bulk/backup" ];
  mkUser =
    user:
    { publicKey, ... }:
    {
      isSystemUser = true;
      group = user;
      home = "/repo";
      createHome = false;
      shell = "${pkgs.shadow}/bin/nologin";
      hashedPassword = "!";
      openssh.authorizedKeys.keys = lib.optional (
        publicKey != null
      ) ''restrict,from="192.168.10.0/24" ${publicKey}'';
    };

  mkMatch =
    user:
    { jail, publicKey, ... }:
    ''
      Match User ${user}
          AuthorizedKeysFile ${if publicKey == null then "none" else "/etc/ssh/authorized_keys.d/%u"}
          AuthenticationMethods publickey
          PubkeyAcceptedAlgorithms ssh-ed25519
          PasswordAuthentication no
          KbdInteractiveAuthentication no
          ChrootDirectory ${jail}
          ForceCommand internal-sftp -d /repo -u 0077 -P symlink,hardlink
          DisableForwarding yes
          AllowTcpForwarding no
          AllowStreamLocalForwarding no
          AllowAgentForwarding no
          X11Forwarding no
          PermitTunnel no
          PermitTTY no
          PermitUserRC no
      Match all
    '';

  mkService =
    _: client:
    let
      mount = pkgs.callPackage ../packages/restic-sftp-mount.nix {
        inherit (client) user localRepositoryPath sourceMount;
      };
    in
    lib.nameValuePair client.mountName {
      description = "Bind ${client.repository} into the SFTP jail for ${client.user}";
      wantedBy = [ "multi-user.target" ];
      inherit (check) bindsTo;
      after = check.bindsTo;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
        ExecStartPre = check.preflight;
        ExecStart = "${mount}/bin/restic-sftp-mount";
        ExecStop = "${pkgs.util-linux}/bin/umount ${client.sourceMount}";
      };
    };
in
{
  options.services.resticSftp.clients = lib.mkOption {
    type = lib.types.attrsOf clientType;
    default = { };
    description = "Isolated Restic repositories served over SFTP.";
    apply =
      entries:
      if !(secrets.diskIds ? bulkData) then
        { }
      else if
        lib.all (name: builtins.match "[a-z0-9][a-z0-9-]{0,24}" name != null) (builtins.attrNames entries)
      then
        entries
      else
        throw "resticSftp names must be 1–25 lowercase letters, digits or hyphens and cannot start with a hyphen.";
  };

  config = lib.mkIf (clients != { }) {
    assertions = [
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: client: client.repository) clients);
        message = "Each resticSftp client needs a separate repository under /bulk/backup.";
      }
      {
        assertion = lib.all (key: key != null) keyIds && lib.allUnique keyIds;
        message = "Ed25519 public keys must be valid and unique among resticSftp clients.";
      }
    ];

    users.groups = lib.mapAttrs (_: _: { }) accounts;
    users.users = lib.mapAttrs mkUser accounts;
    systemd.services = lib.mapAttrs' mkService clients;

    # Keep all Match blocks after the global directives in networking.nix.
    services.openssh.extraConfig = lib.mkAfter (
      lib.concatStringsSep "\n" (lib.mapAttrsToList mkMatch accounts)
    );
  };
}
