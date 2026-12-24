# Backrest: Web UI for browsing and restoring restic repositories.
# Repos come from /etc/secrets/config/backrest-repos.json (id, uri, guid).
# Use the "id" from `restic -r <uri> cat config --json` for each repository's guid.
# /etc/backrest is persisted so UI auth (users) is preserved across reboot; an activation
# script merges instance and repos from Nix into existing config without wiping auth.

{
  config,
  backrestRepos,
  resticCredential,
  pkgs,
  lib,
  secrets,
  ...
}:

let
  # Reject empty lists and accidental credential fields before generating the seed.
  matches = pattern: value: builtins.isString value && builtins.match pattern value != null;
  validRepo =
    repo:
    builtins.isAttrs repo
    &&
      builtins.attrNames repo == [
        "guid"
        "id"
        "uri"
      ]
    && matches "[A-Za-z0-9][A-Za-z0-9._-]*" repo.id
    && matches "(/[^[:space:]]+|sftp:([A-Za-z0-9._-]+@)?[A-Za-z0-9._-]+:[^@[:space:]]+)" repo.uri
    && matches "[0-9a-f]{64}" repo.guid;
  repos =
    if !builtins.isList backrestRepos || backrestRepos == [ ] || !lib.all validRepo backrestRepos then
      throw "backrest-repos.json must be a nonempty array of entries with only id, local or SFTP uri and 64-character hexadecimal guid."
    else if
      !lib.all (key: lib.allUnique (map (repo: repo.${key}) backrestRepos)) [
        "id"
        "uri"
        "guid"
      ]
    then
      throw "Each Backrest id, uri and guid must be unique in backrest-repos.json."
    else
      backrestRepos;
  instance = secrets.hostname;

  repoToJson = repo: {
    id = repo.id;
    uri = repo.uri;
    guid = repo.guid;
    env = [ "RESTIC_PASSWORD_FILE=${resticCredential.passwordFile}" ];
  };

  # Seed file: instance + repos from Nix. Activation script merges this into
  # existing config.json (if any) so we never wipe auth/users.
  reposFromNix = builtins.toJSON {
    modno = 0;
    version = 6;
    inherit instance;
    repos = map repoToJson repos;
  };

  mergeScript = pkgs.writeShellScript "backrest-merge-config" ''
    set -euo pipefail
    SEED="/etc/backrest/repos-from-nix.json"
    CONFIG="/etc/backrest/config.json"
    export PATH="${lib.makeBinPath [ pkgs.jq ]}:$PATH"

    if [ -f "$CONFIG" ]; then
      # Merge: keep existing auth etc., overwrite only modno, version, instance, repos
      # (.[0] | . + ...) would make . = config so .[1] fails; keep . as array
      jq -s '(.[0]) + {modno: 0, version: 6, instance: .[1].instance, repos: .[1].repos}' "$CONFIG" "$SEED" > "$CONFIG.tmp"
      chmod 600 "$CONFIG.tmp"
      mv "$CONFIG.tmp" "$CONFIG"
    else
      # First run: copy seed as initial config (no auth yet)
      cp "$SEED" "$CONFIG"
      chmod 600 "$CONFIG"
    fi
  '';
in
{
  environment.etc."backrest/repos-from-nix.json" = {
    text = reposFromNix;
    mode = "0600";
  };

  system.activationScripts.backrestConfig = {
    deps = [ "etc" ];
    text = ''
      ${mergeScript}
    '';
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/backrest 0755 root root -"
    "d /var/lib/backrest/cache 0755 root root -"
  ];

  systemd.services.backrest = {
    description = "Backrest – Web UI for restic repositories";
    restartTriggers = [ config.environment.etc."backrest/repos-from-nix.json".source ];
    after = [
      "network.target"
      "local-fs.target"
    ];
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      Type = "simple";
      ExecStartPre = resticCredential.passwordCheck;
      Restart = "on-failure";
      Environment = [
        "BACKREST_CONFIG=/etc/backrest/config.json"
        "BACKREST_DATA=/var/lib/backrest"
        "BACKREST_PORT=0.0.0.0:9898"
        "HOME=/var/lib/backrest"
        "XDG_CACHE_HOME=/var/lib/backrest/cache"
        "PATH=${
          lib.makeBinPath [
            pkgs.restic
            pkgs.openssh
          ]
        }:/usr/bin:/bin"
      ];
    };

    path = [
      pkgs.restic
      pkgs.openssh
    ];

    script = ''
      exec ${lib.getExe pkgs.backrest}
    '';
  };
}
