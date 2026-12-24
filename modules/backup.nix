{
  config,
  pkgs,
  lib,
  secrets,
  ...
}:

let
  # Only paths enter the Nix store. Keep the shared password outside Nix evaluation.
  passwordFile = "/etc/secrets/restic/password";
  passwordTool = "${pkgs.python3}/bin/python3 -I ${../packages/restic-password.py}";
  passwordCheck = "${passwordTool} ${passwordFile}";
  withPassword =
    _: service:
    service
    // {
      environment = (service.environment or { }) // {
        RESTIC_PASSWORD_FILE = passwordFile;
      };
      serviceConfig = (service.serviceConfig or { }) // {
        ExecStartPre = [ passwordCheck ] ++ lib.toList (service.serviceConfig.ExecStartPre or [ ]);
      };
    };

  storage = import ./backup-storage.nix { inherit pkgs lib secrets; };
  protect =
    mounts: paths: service:
    let
      check = storage.guard mounts paths;
    in
    service
    // {
      bindsTo = (service.bindsTo or [ ]) ++ check.bindsTo;
      after = (service.after or [ ]) ++ check.bindsTo;
      serviceConfig = service.serviceConfig // {
        ExecStartPre = check.preflight;
      };
    };
  healthDir = "${backupConfig.cacheDir}/health";
  localStamp = "${healthDir}/server-local.ok";
  serverCopyStamp = "${healthDir}/server-hetzner.ok";
  mediaStamp = "${healthDir}/media-hetzner.ok";
  appdata = "/containers/homelab/appdata";
  dumpDir = "${appdata}/database-dumps";

  storageBox = {
    sshUser = secrets.storageBoxUser;
    sshHost = "${secrets.storageBoxUser}.your-storagebox.de";
    sshPort = 23;
  };
  remoteRepository = repository: "sftp:${storageBox.sshUser}@${storageBox.sshHost}:./${repository}";
  clientRetention = {
    keepDaily = 7;
    keepWeekly = 4;
    keepMonthly = 6;
  };

  #############################################################################
  # RESTIC BACKUP CONFIGURATION
  #
  # Customize these settings for your backup needs:
  # - backupPaths: What directories to backup
  # - excludePatterns: What files/patterns to skip
  # - Retention policy: How long to keep snapshots
  # - Logging and integrity check preferences
  #############################################################################

  backupConfig = {
    # Repository location
    repositoryPath = "/bulk/backup/nixos-server"; # Where to store backups

    # What to backup (add/remove paths as needed)
    backupPaths = [
      "/home/${secrets.username}/.ssh"
      "/home/${secrets.username}/nixosconfig"
      "/etc/secrets"
      "/containers/homelab"
      "/bulk/mikrotik"
      "/var/lib/AdGuardHome"
      "/var/lib/samba"
    ];

    # What to exclude from backups
    excludePatterns = [
      # General temp/dev files
      "*.tmp"
      "*.temp"
      "*/cache/*"
      "*/.cache/*"
      "*/node_modules/*"
      "*/.git/*"

      # Temporary working directories and SQLite sidecars. Restore SQLite
      # from the validated copies, not a live database without its WAL.
      "*/.db-dump-*"
      "*-shm"
      "*-wal"

      # Prometheus TSDB (time-series data; large, restorable from scrape)
      "*/prometheus/data/*"

      # Grafana plugins (re-installable; large) and rendered image cache
      "*/grafana/plugins/*"
      "*/grafana/png/*"

      # Application logs (not useful for restore)
      "*/logs/*"
      "*/log/*"
      "*/logs.db"
      "*.pid"

      # Prowlarr bundled indexer definitions (regenerated on update)
      "*/prowlarr/Definitions/*"

      # Profilarr TRaSH Guide data (synced/regenerated, not user config)
      "*/profilarr/db/*"

      # Crash telemetry
      "*/Sentry/*"

      # Cached media artwork (re-fetched from metadata providers)
      "*/MediaCover/*"

      # Vaultwarden favicon cache (regenerated automatically)
      "*/icon_cache/*"

      # GeoIP databases (re-downloaded)
      "*/GeoDB/*"

      # Jellyfin cached metadata/artwork (re-fetched from TMDB/TVDB)
      "*/jellyfin/config/metadata/*"

      # AdGuard Home downloaded filter lists (refreshed automatically)
      "*/AdGuardHome/data/filters/*"
      "*/AdGuardHome/data/querylog.json"
    ];

    # Backup identification and retention
    backupTag = "nixos-scheduled";
    keepDaily = 10;
    keepWeekly = 10;
    keepMonthly = 24;

    # System preferences
    logDir = "/var/log/restic"; # Where to store backup logs
    cacheDir = "/var/lib/restic"; # Where to store Restic cache

    #############################################################################
    # OFFSITE BACKUP TO HETZNER STORAGE BOX
    #
    # After the local backup succeeds, snapshots are copied to a remote Restic
    # repo on a Hetzner Storage Box via SFTP. Same password as local repo.
    #############################################################################

    offsite = {
      repositoryPath = remoteRepository "nixos-server";
      keepDaily = 7;
      keepWeekly = 4;
      keepMonthly = 12;
    };

    #############################################################################
    # PRE-BACKUP DATABASE DUMPS
    #
    # Keep the existing Vaultwarden/Vikunja restore paths. Put new copies in
    # a private directory already covered by Restic, outside application mounts.
    sqliteDumps =
      lib.mapAttrsToList
        (name: path: {
          inherit name path;
          outputPath =
            if
              builtins.elem name [
                "vaultwarden"
                "vikunja"
              ]
            then
              "${path}.backup"
            else
              "${dumpDir}/${name}.sqlite";
        })
        {
          vaultwarden = "${appdata}/vaultwarden/data/db.sqlite3";
          vikunja = "${appdata}/vikunja/vikunja.db";
          grafana = "${appdata}/monitoring/grafana/grafana.db";
          jellyfin = "${appdata}/jellyfin/config/data/jellyfin.db";
          streamyfin = "${appdata}/jellyfin/config/data/streamyfin_plugin.db";
          jellyseerr = "${appdata}/jellyseerr/db/db.sqlite3";
          rustdesk = "${appdata}/rustdesk/db_v2.sqlite3";
          nodecast-tv = "${appdata}/arr/nodecast-tv/content.db";
          cleanuparr = "${appdata}/cleanuparr/cleanuparr.db";
          cleanuparr-users = "${appdata}/cleanuparr/users.db";
          cleanuparr-events = "${appdata}/cleanuparr/events.db";
          sonarr = "${appdata}/sonarr/sonarr.db";
          radarr = "${appdata}/radarr/radarr.db";
          prowlarr = "${appdata}/prowlarr/prowlarr.db";
          bazarr = "${appdata}/bazarr/db/bazarr.db";
          profilarr = "${appdata}/profilarr/profilarr.db";
          open-webui = "${appdata}/llm/open-webui/webui.db";
          chroma = "${appdata}/llm/open-webui/vector_db/chroma.sqlite3";
          audiobookshelf = "${appdata}/books/audiobookshelf/config/absdatabase.sqlite";
          shelfmark = "${appdata}/books/shelfmark/users.db";
          calibre-web = "${appdata}/books/calibre-web/app.db";
          calibre-web-automated = "${appdata}/books/calibre-web/cwa.db";
          calibre-gdrive = "${appdata}/books/calibre-web/gdrive.db";
          calibre-library = "/bulk/media/calibre-web/library/metadata.db";
          calibre-notes = "/bulk/media/calibre-web/library/.calnotes/notes.db";
          storyteller = "/bulk/media/storyteller/storyteller.db";
        };

    # Only live clusters with validated dumps can be excluded. Immich is
    # disabled, so its original data and application backups remain in scope.
    postgresDumps = [
      {
        name = "linkwarden";
        container = "linkwarden-postgres";
        database = "postgres";
        outputPath = "${dumpDir}/linkwarden.dump";
        dataDir = "${appdata}/productivity/linkwarden/pgdata";
      }
      {
        name = "dispatcharr";
        container = "dispatcharr";
        database = "dispatcharr";
        outputPath = "${dumpDir}/dispatcharr.dump";
        dataDir = "${appdata}/dispatcharr/db";
      }
    ];
  };

  #############################################################################
  # MEDIA BACKUP CONFIGURATION
  #
  # Backs up media files directly to a separate Restic repo on Hetzner.
  # No local repo — uploads directly over SFTP.
  #############################################################################

  mediaBackupConfig = {
    repositoryPath = remoteRepository "restic-media";

    # What to backup (add/remove paths as needed)
    backupPaths = [
      "/bulk/Elements"
    ];

    excludePatterns = [
      "*.tmp"
      "*.temp"
    ];

    backupTag = "media-scheduled";
    keepDaily = 7;
    keepWeekly = 4;
    keepMonthly = 6;
  };

  resticMediaBackupPackage = pkgs.callPackage ../packages/restic-media-backup.nix (
    storageBox
    // {
      remoteRepositoryPath = mediaBackupConfig.repositoryPath;
      successStamp = mediaStamp;
      inherit (mediaBackupConfig)
        backupPaths
        excludePatterns
        backupTag
        ;
      inherit (backupConfig) logDir cacheDir;
    }
  );

  preBackupDumpsPackage = pkgs.callPackage ../packages/pre-backup-dumps.nix {
    podmanUser = secrets.username;
    sqliteDumps = backupConfig.sqliteDumps;
    postgresDumps = backupConfig.postgresDumps;
  };

  offsiteCopy =
    args:
    pkgs.callPackage ../packages/restic-offsite-copy.nix (
      storageBox
      // {
        inherit (backupConfig) logDir cacheDir;
      }
      // args
    );

  resticOffsiteCopyPackage = offsiteCopy {
    localRepositoryPath = backupConfig.repositoryPath;
    remoteRepositoryPath = backupConfig.offsite.repositoryPath;
    inherit (backupConfig) backupTag;
    successStamp = serverCopyStamp;
  };

  # Keep flock as the visible lock holder. Start the execution timeout only
  # once the job owns the lock, including verification and retention.
  hetznerLock = "/run/lock/restic-hetzner.lock";
  withHetznerLock =
    command:
    lib.concatStringsSep " " [
      "${pkgs.util-linux}/bin/flock --exclusive --verbose"
      "--timeout ${toString (6 * 3600)} --conflict-exit-code 75"
      hetznerLock
      "${pkgs.coreutils}/bin/timeout --verbose --kill-after=2m 16h"
      command
    ];

  clients = lib.mapAttrs (
    name: client:
    client
    // {
      mountUnit = "${client.mountName}.service";
      mirrorName = "restic-sftp-${name}-offsite-copy";
      remoteRepositoryPath = remoteRepository client.repository;
      successStamp = "${backupConfig.cacheDir}/${client.repository}.ok";
    }
  ) config.services.resticSftp.clients;

  mirrors = lib.filterAttrs (_: client: client.offsite) clients;
  # Revoking a key must not stop an enabled mirror or its freshness checks.
  monitored = lib.filterAttrs (_: client: client.offsite || client.publicKey != null) clients;

  clientSource = client: {
    inherit (client)
      localRepositoryPath
      sourceMount
      remoteRepositoryPath
      backupTag
      successStamp
      ;
  };

  hetznerService = description: command: writableRepos: {
    inherit description;
    after = [
      "local-fs.target"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = withHetznerLock command;
      User = "root";
      Group = "root";
      PrivateTmp = true;
      ProtectHome = "read-only";
      ProtectSystem = "strict";
      ReadWritePaths = writableRepos ++ [
        backupConfig.logDir
        backupConfig.cacheDir
        "/root/.ssh"
      ];
    };
  };

  mirrorServices = lib.mapAttrs' (
    _: client:
    let
      copy = offsiteCopy (clientSource client);
      service =
        hetznerService "Copy ${client.repository} Restic repo to Hetzner Storage Box"
          "${copy}/bin/restic-offsite-copy"
          [ client.sourceMount ];
    in
    lib.nameValuePair client.mirrorName (
      service
      // {
        bindsTo = [ client.mountUnit ];
        after = service.after ++ [ client.mountUnit ];
        serviceConfig = service.serviceConfig // {
          ExecStartPre = (storage.guard storage.bulk [ client.localRepositoryPath ]).preflight;
        };
      }
    )
  ) mirrors;

  calendarTimer = time: description: {
    inherit description;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = time;
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };

  mirrorTimers = lib.mapAttrs (_: service: calendarTimer "05:00" service.description) mirrorServices;

  policy = cfg: { inherit (cfg) keepDaily keepWeekly keepMonthly; };
  # Stagger the larger reads. Every data check also runs the metadata check.
  repositories = {
    server-local = {
      path = backupConfig.repositoryPath;
      tag = backupConfig.backupTag;
      schedule = "Mon 10:00";
      retention = policy backupConfig;
      # Protect the local snapshot until its remote copy was verified.
      successStamp = serverCopyStamp;
      parts = 1;
    };
    server-hetzner = {
      path = backupConfig.offsite.repositoryPath;
      tag = backupConfig.backupTag;
      schedule = "Tue 10:00";
      retention = policy backupConfig.offsite;
      successStamp = serverCopyStamp;
      parts = 1;
      ssh = sshCommand;
    };
    media-hetzner = {
      path = mediaBackupConfig.repositoryPath;
      tag = mediaBackupConfig.backupTag;
      schedule = "Wed 10:00";
      retention = policy mediaBackupConfig;
      successStamp = mediaStamp;
      parts = 52;
      ssh = sshCommand;
    };
  }
  // lib.mapAttrs' (
    name: client:
    lib.nameValuePair "client-${name}-local" {
      path = client.sourceMount;
      bindSource = client.localRepositoryPath;
      inherit (client) mountUnit;
      schedule = "Thu 10:00";
      parts = 12;
    }
  ) monitored
  // lib.mapAttrs' (
    name: client:
    lib.nameValuePair "client-${name}-hetzner" {
      path = client.remoteRepositoryPath;
      tag = client.backupTag;
      schedule = "Fri 10:00";
      retention = clientRetention;
      inherit (client) successStamp;
      parts = 12;
      ssh = sshCommand;
    }
  ) mirrors;

  maintenance = lib.mapAttrs (
    name: repo:
    repo
    // {
      state = "${healthDir}/${name}";
      dataDays = if repo.parts == 52 then 0 else 26;
    }
  ) repositories;

  maintenanceServices = lib.mapAttrs' (
    name: job:
    let
      remote = job ? ssh;
      description =
        "Check Restic repository ${name}" + lib.optionalString (job ? retention) " and apply retention";
      spec = pkgs.writeText "restic-${name}.json" (builtins.toJSON job);
      command = "${pkgs.python3}/bin/python3 -I -u ${../packages/restic-maintenance.py} ${spec}";
      local = protect storage.bulk [ (job.bindSource or job.path) ] {
        inherit description;
        bindsTo = lib.optional (job ? mountUnit) job.mountUnit;
        after = lib.optional (job ? mountUnit) job.mountUnit;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = command;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ReadWritePaths = [
            job.path
            backupConfig.cacheDir
          ];
        };
      };
      service = if remote then hetznerService description command [ ] else local;
    in
    lib.nameValuePair "restic-maintenance-${name}" (
      service
      // {
        path = [
          pkgs.restic
          pkgs.openssh
        ];
        environment.RESTIC_CACHE_DIR = backupConfig.cacheDir;
        serviceConfig = service.serviceConfig // {
          TimeoutStartSec = if remote then "22h 5min" else "12h";
        };
      }
    )
  ) maintenance;
  maintenanceTimers = lib.mapAttrs' (
    name: job:
    lib.nameValuePair "restic-maintenance-${name}" (
      calendarTimer job.schedule maintenanceServices."restic-maintenance-${name}".description
    )
  ) maintenance;

  # All stamps live on persistent storage. Allow a new job one full interval
  # to run before reporting a missing result. A missing snapshot has no grace.
  ageChecks = {
    server-local = {
      path = localStamp;
      hours = 30;
    };
    server-hetzner = {
      path = serverCopyStamp;
      hours = 36;
    };
    media-hetzner = {
      path = mediaStamp;
      hours = 36;
    };
  }
  // lib.optionalAttrs (secrets.diskIds ? bulkParity) {
    snapraid-sync = {
      path = "${healthDir}/snapraid-sync.ok";
      hours = 36;
    };
    snapraid-scrub = {
      path = "${healthDir}/snapraid-scrub.ok";
      hours = 216;
    };
  }
  // lib.listToAttrs (
    map (
      db:
      lib.nameValuePair "dump-${db.name}" {
        path = db.outputPath;
        hours = 30;
        grace = false;
      }
    ) (backupConfig.sqliteDumps ++ backupConfig.postgresDumps)
  )
  // lib.concatMapAttrs (
    name: job:
    {
      "check-${name}" = {
        path = "${job.state}.check";
        hours = 216;
      };
      "data-${name}" = {
        path = "${job.state}.data";
        hours = if job.dataDays == 0 then 216 else 36 * 24;
      };
    }
    // lib.optionalAttrs (job ? retention) {
      "prune-${name}" = {
        path = "${job.state}.prune";
        hours = 216;
      };
    }
  ) maintenance;

  sshCommand = "ssh ${storageBox.sshUser}@${storageBox.sshHost} -p ${toString storageBox.sshPort} -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=15 -s sftp";
  freshnessConfig = pkgs.writeText "restic-clients.json" (
    builtins.toJSON {
      inherit sshCommand healthDir ageChecks;
      sftp = [
        "sftp"
        "-b"
        "-"
        "-P"
        (toString storageBox.sshPort)
        "-oStrictHostKeyChecking=yes"
        "-oConnectTimeout=15"
        "${storageBox.sshUser}@${storageBox.sshHost}"
      ];
      snapshots =
        lib.mapAttrs
          (name: hours: {
            inherit hours;
            inherit (repositories.${name}) path tag;
            remote = repositories.${name} ? ssh;
          })
          {
            server-local = 30;
            server-hetzner = 36;
            media-hetzner = 36;
          };
      routers = builtins.attrNames (secrets.mikrotikRouterIP or { });
      expectedUnits = [
        "restic-backup.timer"
        "restic-media-backup.timer"
        "restic-freshness.timer"
      ]
      ++ map (name: "${name}.timer") (builtins.attrNames maintenanceTimers)
      ++ map (name: "mikrotik-backup-${name}.timer") (
        builtins.attrNames (secrets.mikrotikRouterIP or { })
      )
      ++ lib.optionals (secrets.diskIds ? bulkParity) [
        "snapraid-sync.timer"
        "snapraid-scrub.timer"
      ];
      storageProbe = [
        "${pkgs.python3}/bin/python3"
        "-I"
        "${../packages/backup-storage.py}"
        "${pkgs.writeText "backup-inventory.json" (builtins.toJSON storage.inventory)}"
      ];
      clients = lib.mapAttrsToList (
        _: client:
        clientSource client
        // {
          inherit (client) repository offsite maxSnapshotAgeHours;
          expectedUnits = [ client.mountUnit ] ++ lib.optional client.offsite "${client.mirrorName}.timer";
        }
      ) monitored;
    }
  );

  resticBackupPackage = pkgs.callPackage ../packages/restic-backup.nix {
    repositoryPath = backupConfig.repositoryPath;
    backupPaths = backupConfig.backupPaths;
    excludePatterns = backupConfig.excludePatterns;
    postgresDataDirs = map (db: db.dataDir) backupConfig.postgresDumps;
    backupTag = backupConfig.backupTag;
    successStamp = localStamp;
    logDir = backupConfig.logDir;
    cacheDir = backupConfig.cacheDir;
  };
in
{
  assertions = [
    {
      assertion = lib.all (
        client:
        !(builtins.elem client.remoteRepositoryPath [
          backupConfig.offsite.repositoryPath
          mediaBackupConfig.repositoryPath
        ])
      ) (builtins.attrValues mirrors);
      message = "An SFTP mirror cannot use an existing Hetzner backup destination.";
    }
    {
      assertion = lib.all (client: client.localRepositoryPath != backupConfig.repositoryPath) (
        builtins.attrValues clients
      );
      message = "A resticSftp repository conflicts with the server backup.";
    }
  ];

  # Create directories for Restic backups
  systemd.tmpfiles.rules = [
    "f ${hetznerLock} 0600 root root -"
    "d ${healthDir} 0700 root root -"
    "d ${dumpDir} 0700 root root -"
    "d ${backupConfig.logDir} 0755 root root -"
    "d ${backupConfig.cacheDir} 0700 root root -"
  ];

  _module.args.resticCredential = { inherit passwordFile passwordCheck; };

  # On a live upgrade the previous generated files disappear during setup-etc.
  # Preserve the shared value first, directly on the persistent filesystem.
  system.activationScripts.resticPassword = {
    deps = [ "specialfs" ];
    text = ''
      if [ -e /etc/restic/environment ]; then
        ${passwordTool} /persist${passwordFile} /etc/restic || exit 1
      fi
    '';
  };
  system.activationScripts.etc.deps = [ "resticPassword" ];

  # Log rotation for backup logs
  services.logrotate.settings.restic = {
    files = "${backupConfig.logDir}/*.log";
    frequency = "weekly";
    rotate = 8; # Keep 8 weeks of logs
    compress = true;
    delaycompress = true;
    missingok = true;
    notifempty = true;
    create = "644 root root";
  };

  systemd.services =
    lib.mapAttrs withPassword (
      mirrorServices
      // maintenanceServices
      // {
        restic-freshness.environment.RESTIC_CLIENTS = toString freshnessConfig;

        # Systemd service for Restic backup using the package
        restic-backup =
          protect storage.server (backupConfig.backupPaths ++ [ backupConfig.repositoryPath ])
            {
              description = "Restic scheduled backup service";
              after = [ "local-fs.target" ]; # Wait for /bulk to be mounted
              unitConfig = {
                OnSuccess = "restic-offsite-copy.service"; # Chain offsite copy on success
              };
              serviceConfig = {
                Type = "oneshot";
                TimeoutStartSec = "12h";
                ExecStart = "${resticBackupPackage}/bin/restic-backup";
                User = "root";
                Group = "root";
                PrivateTmp = true;
                ProtectHome = "read-only";
                ProtectSystem = "strict";
                ReadWritePaths = [
                  backupConfig.repositoryPath
                  backupConfig.logDir
                  backupConfig.cacheDir
                ];
              };
            };

        restic-offsite-copy = protect storage.bulk [ backupConfig.repositoryPath ] (
          hetznerService "Copy Restic snapshots to Hetzner Storage Box"
            "${resticOffsiteCopyPackage}/bin/restic-offsite-copy"
            [ backupConfig.repositoryPath ]
        );

        restic-media-backup = protect storage.bulk mediaBackupConfig.backupPaths (
          hetznerService "Restic media backup to Hetzner Storage Box"
            "${resticMediaBackupPackage}/bin/restic-media-backup"
            [ ]
        );
      }
    )
    // {
      # Restic starts this oneshot synchronously. A failed dump is visible to
      # Grafana independently, so it cannot block unrelated offsite backups.
      restic-database-dumps = protect storage.server [ appdata ] {
        description = "Create and validate SQLite and PostgreSQL backups";
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${preBackupDumpsPackage}/bin/pre-backup-dumps";
          TimeoutStartSec = "30min";
          UMask = "0077";
          ProtectSystem = "strict";
          ProtectHome = "read-only";
          PrivateTmp = true;
          # SQLite opens sources read-only but may need to create -shm and
          # -wal files. A missing source directory must not block other dumps.
          ReadWritePaths = [
            dumpDir
          ]
          ++ lib.unique (map (db: "-${builtins.dirOf db.path}") backupConfig.sqliteDumps);
        };
      };

    };

  systemd.timers =
    mirrorTimers
    // maintenanceTimers
    // {
      restic-backup = calendarTimer "04:00" "Daily Restic backup";
      restic-media-backup = calendarTimer "04:30" "Daily media backup to Hetzner";
    };
}
