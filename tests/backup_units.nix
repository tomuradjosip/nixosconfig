# Build only the generated units and their dependencies with synthetic settings.
# No flake evaluation, host secrets, activation or service execution.
let
  local = {
    id = "office";
    uri = "/bulk/backup/office";
    guid = builtins.hashString "sha256" "local";
  };
  remote = {
    id = "office-offsite";
    uri = "sftp:test@host:./office";
    guid = builtins.hashString "sha256" "remote";
  };
  catalog = [
    local
    remote
  ];
  system = import <nixpkgs/nixos/lib/eval-config.nix> {
    modules = [
      ../modules/backup.nix
      ../modules/backrest.nix
      ../modules/storage.nix
      ../modules/monitoring.nix
      ../modules/restic-sftp.nix
      ../modules/mikrotik-backup.nix
      {
        system.stateVersion = "25.05";
        _module.args.backrestRepos = catalog;
        services.resticSftp.clients = {
          office = {
            repository = "office";
            offsite = true;
          };
          local = {
            repository = "local";
            publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
          };
          disabled.repository = "disabled";
        };
      }
    ];
    specialArgs.secrets = {
      diskIds = {
        bulkData = [
          "test1"
          "test2"
        ];
        bulkParity = "parity";
        dataPrimary = "ssd1";
        dataSecondary = "ssd2";
      };
      username = "test";
      storageBoxUser = "test";
      sshPrivateKeyFilename = "test-key";
      mikrotikRouterIP.router = "192.0.2.1";
      hostname = "test";
      # Neither legacy field should be evaluated.
      backupPassword = throw "Restic password entered Nix evaluation";
      backrestRepos = throw "Legacy Backrest list entered Nix evaluation";
    };
  };
  inherit (system) pkgs config;
  inherit (pkgs) lib;
  inherit (config.systemd) services timers;
  selected = lib.filterAttrs (
    name: _:
    name == "backrest.service" || builtins.match "(restic|snapraid|mikrotik-backup)-.*" name != null
  ) config.systemd.units;
  credential = "/etc/secrets/restic/password";
  seed = config.environment.etc."backrest/repos-from-nix.json";
  repos = (builtins.fromJSON seed.text).repos;
  rejects =
    backrestRepos:
    let
      module = import ../modules/backrest.nix {
        inherit
          backrestRepos
          lib
          pkgs
          config
          ;
        secrets.hostname = "test";
        resticCredential.passwordFile = credential;
      };
    in
    !(builtins.tryEval module.environment.etc."backrest/repos-from-nix.json".text).success;
  jobs = lib.filterAttrs (
    name: _:
    lib.hasPrefix "restic-" name && !lib.hasSuffix "-mount" name && name != "restic-database-dumps"
  ) services;
  has =
    name: mount:
    builtins.elem mount services.${name}.bindsTo && builtins.elem mount services.${name}.after;
in
assert lib.all (
  name: !(lib.hasPrefix "restic/backrest-password-" name || name == "restic/environment")
) (builtins.attrNames config.environment.etc);
assert (map (repo: removeAttrs repo [ "env" ]) repos) == catalog;
assert lib.all rejects [
  null
  { }
  [ ]
  [ null ]
  [ (removeAttrs local [ "guid" ]) ]
  [ (local // { password = "unexpected"; }) ]
  [ (local // { id = ""; }) ]
  [ (local // { uri = "invalid"; }) ]
  [ (remote // { uri = "sftp:user:password@host:./office"; }) ]
  [ (local // { guid = "wrong"; }) ]
  [
    local
    (remote // { inherit (local) id; })
  ]
  [
    local
    (remote // { inherit (local) uri; })
  ]
  [
    local
    (remote // { inherit (local) guid; })
  ]
];
assert lib.all (repo: repo.env == [ "RESTIC_PASSWORD_FILE=${credential}" ]) repos;
assert builtins.elem seed.source services.backrest.restartTriggers;
assert lib.all (
  job:
  job.environment.RESTIC_PASSWORD_FILE == credential
  && !(job.serviceConfig ? EnvironmentFile)
  && lib.hasInfix credential (builtins.head job.serviceConfig.ExecStartPre)
) (builtins.attrValues jobs);
assert !(services.restic-database-dumps.environment ? RESTIC_PASSWORD_FILE);
assert builtins.elem "resticPassword" config.system.activationScripts.etc.deps;
assert lib.hasInfix "/persist${credential}" config.system.activationScripts.resticPassword.text;
assert lib.hasInfix credential services.backrest.serviceConfig.ExecStartPre;
assert
  config.fileSystems."/bulk".depends == [
    "/mnt/data1"
    "/mnt/data2"
  ];
assert has "restic-backup" "containers.mount";
assert has "restic-database-dumps" "mnt-data1.mount";
assert has "restic-media-backup" "bulk.mount";
assert has "restic-offsite-copy" "mnt-data2.mount";
assert has "mikrotik-backup-router" "mnt-data1.mount";
assert has "snapraid-scrub" "mnt-parity.mount";
assert has "snapraid-sync" "mnt-data2.mount";
assert has "restic-maintenance-client-office-local" "restic-sftp-office-mount.service";
assert services.restic-backup.unitConfig.OnSuccess == "restic-offsite-copy.service";
assert timers ? restic-maintenance-client-office-hetzner;
assert timers ? restic-maintenance-client-local-local;
assert !(timers ? restic-maintenance-client-local-hetzner);
assert !(timers ? restic-maintenance-client-disabled-local);
assert lib.hasInfix "restic-hetzner.lock"
  services.restic-maintenance-media-hetzner.serviceConfig.ExecStart;
pkgs.linkFarm "test-backup-units" (
  lib.mapAttrsToList (name: unit: {
    inherit name;
    path = pkgs.writeText name unit.text;
  }) selected
  ++ [
    {
      name = "backrest-seed.json";
      path = seed.source;
    }
    {
      name = "migration.sh";
      path = pkgs.writeText "migration.sh" config.system.activationScripts.resticPassword.text;
    }
  ]
)
