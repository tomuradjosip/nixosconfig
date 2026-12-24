{
  lib,
  pkgs,
  secrets,
  ...
}:

let
  clients = lib.mapAttrs' (
    name:
    {
      repository,
      publicKey ? null,
      offsite ? false,
      backupTag ? repository,
      maxSnapshotAgeHours ? 72,
    }:
    let
      user = "restic-${name}";
    in
    if builtins.match "[a-z0-9][a-z0-9-]{0,24}" name == null then
      throw "resticSftp names must be 1–25 lowercase letters, digits or hyphens and cannot start with a hyphen."
    # Leave room for the temporary directory's leading dot and .XXXXXXXX suffix.
    else if builtins.match "[A-Za-z0-9][A-Za-z0-9._-]{0,244}" repository == null then
      throw "resticSftp.${name}.repository must be a single directory name of up to 245 characters, starting with a letter or digit and containing only letters, digits, dots, underscores or hyphens."
    else if !builtins.isBool offsite then
      throw "resticSftp.${name}.offsite must be true or false."
    else if !builtins.isInt maxSnapshotAgeHours || maxSnapshotAgeHours < 1 then
      throw "resticSftp.${name}.maxSnapshotAgeHours must be a positive integer."
    else if builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" backupTag == null then
      throw "resticSftp.${name}.backupTag must be a single tag using letters, digits, dots, underscores or hyphens."
    else
      lib.nameValuePair user {
        inherit publicKey;
        jail = "/run/${user}";
        repo = repository;
      }
  ) (secrets.resticSftp or { });

  # Compare key material only. Comments can differ for the same key.
  keyIds = lib.mapAttrsToList (
    user:
    { publicKey, ... }:
    let
      match = builtins.match "ssh-ed25519 (AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43})( [^\n\r]*)?" publicKey;
    in
    if match == null then
      throw "Expected a single Ed25519 public key for ${user}."
    else
      builtins.head match
  ) (lib.filterAttrs (_: client: client.publicKey != null) clients);

  disks = lib.imap (i: _: "data${toString i}") secrets.diskIds.bulkData;
  storage = [ "bulk.mount" ] ++ map (disk: "mnt-${disk}.mount") disks;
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

  # MergerFS can start even when a branch is an ordinary directory on the
  # ephemeral root. Require every data disk as well as the pool itself.
  mkService =
    user:
    { jail, repo, ... }:
    {
      description = "Bind ${repo} into the SFTP jail for ${user}";
      wantedBy = [ "multi-user.target" ];
      bindsTo = storage;
      after = storage;
      path = [ pkgs.util-linux ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
        ExecStop = "${pkgs.util-linux}/bin/umount ${jail}/repo";
      };

      # Bind the checked working directory, avoiding a second lookup through
      # the administrator-writable /bulk/backup parent.
      script = ''
        set -euo pipefail
        fail() { echo "$*" >&2; exit 1; }
        check_dir() {
          [[ -d "$1" && ! -L "$1" && $(stat -c '%u:%g:%a' "$1") == "$2" ]] ||
            fail "Expected directory $1 with UID:GID:mode $2"
        }
        check_mount() {
          # Match the entire result. Filtering by type can hide an overmount.
          [[ $(findmnt -rn -M "$1" -o TARGET,FSTYPE,VFS-OPTIONS | cut -d, -f1) == "$1 $2 rw" ]] ||
            fail "Expected one writable $2 mount at $1"
        }

        check_mount /bulk fuse.mergerfs
        for disk in ${lib.concatStringsSep " " disks}; do
          check_mount "/mnt/$disk" ext4
        done
        cd -P /bulk/backup
        pool=$(stat -c %d .)
        [[ $(pwd -P) == /bulk/backup && $(stat -c %d /bulk) == "$pool" ]] ||
          fail "Expected /bulk/backup on the pool"

        jail=${jail}
        if [[ ! -e $jail ]]; then mkdir -m 0755 "$jail"; fi
        check_dir "$jail" 0:0:755
        if [[ ! -e $jail/repo ]]; then mkdir -m 0000 "$jail/repo"; fi
        check_dir "$jail/repo" 0:0:0

        repo=${repo}
        if [[ ! -e $repo && ! -L $repo ]]; then
          new=$(mktemp -d .${repo}.XXXXXXXX)
          chown --no-dereference --from=0:0 ${user}:${user} "$new"
          mv -T --no-copy --update=none-fail "$new" "$repo"
        fi
        [[ ! -L $repo ]] || fail "Refusing symlink $repo"
        cd -P "$repo"
        check_dir . "$(id -u ${user}):$(id -g ${user}):700"
        [[ $(pwd -P) == /bulk/backup/$repo && $(stat -c %d .) == "$pool" ]] ||
          fail "Expected repository on the pool"
        mount --no-canonicalize -o bind,nosuid,nodev,noexec . "$jail/repo"
      '';
    };

in
lib.mkIf (secrets.diskIds ? bulkData && clients != { }) {
  assertions = [
    {
      assertion = lib.allUnique (lib.mapAttrsToList (_: client: client.repo) clients);
      message = "Each resticSftp client needs a separate repository under /bulk/backup.";
    }
    {
      assertion =
        lib.allUnique keyIds && lib.all (key: !(lib.any (lib.hasInfix key) secrets.sshKeys)) keyIds;
      message = "Each resticSftp client needs a dedicated key distinct from the administrator's keys.";
    }
  ];

  users.groups = lib.mapAttrs (_: _: { }) clients;
  users.users = lib.mapAttrs mkUser clients;
  systemd.services = lib.mapAttrs mkService clients;

  # Keep all Match blocks after the global directives in networking.nix.
  services.openssh.extraConfig = lib.mkAfter (
    lib.concatStringsSep "\n" (lib.mapAttrsToList mkMatch clients)
  );
}
