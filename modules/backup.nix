{
  config,
  pkgs,
  lib,
  secrets,
  ...
}:

let
  appdata = "/containers/homelab/appdata";
  dumpDir = "${appdata}/database-dumps";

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
    enableWeeklyCheck = true; # Run integrity checks on Mondays
    logDir = "/var/log/restic"; # Where to store backup logs
    cacheDir = "/var/lib/restic"; # Where to store Restic cache

    #############################################################################
    # OFFSITE BACKUP TO HETZNER STORAGE BOX
    #
    # After the local backup succeeds, snapshots are copied to a remote Restic
    # repo on a Hetzner Storage Box via SFTP. Same password as local repo.
    #############################################################################

    offsite = {
      repositoryPath = "sftp:${secrets.storageBoxUser}@${secrets.storageBoxUser}.your-storagebox.de:./nixos-server";
      sshPort = 23; # Hetzner Storage Box uses port 23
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
  # LAPTOP-JOSIP REPO OFFSITE COPY
  #
  # Copies the existing Restic repo at /bulk/backup/laptop-josip to Hetzner
  # Storage Box (same password as other repos).
  #############################################################################

  laptopJosipOffsite = {
    localRepositoryPath = "/bulk/backup/laptop-josip";
    remoteRepositoryPath = "sftp:${secrets.storageBoxUser}@${secrets.storageBoxUser}.your-storagebox.de:./laptop-josip";
    sshPort = 23;
    backupTag = "macos-laptop"; # Tag used in the source repo for snapshots to copy
    keepDaily = 7;
    keepWeekly = 4;
    keepMonthly = 6;
  };

  #############################################################################
  # MEDIA BACKUP CONFIGURATION
  #
  # Backs up media files directly to a separate Restic repo on Hetzner.
  # No local repo — uploads directly over SFTP.
  #############################################################################

  mediaBackupConfig = {
    repositoryPath = "sftp:${secrets.storageBoxUser}@${secrets.storageBoxUser}.your-storagebox.de:./restic-media";
    sshPort = 23;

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

  resticMediaBackupPackage = pkgs.callPackage ../packages/restic-media-backup.nix {
    remoteRepositoryPath = mediaBackupConfig.repositoryPath;
    sshPort = mediaBackupConfig.sshPort;
    sshUser = secrets.storageBoxUser;
    sshHost = "${secrets.storageBoxUser}.your-storagebox.de";
    backupPaths = mediaBackupConfig.backupPaths;
    excludePatterns = mediaBackupConfig.excludePatterns;
    backupTag = mediaBackupConfig.backupTag;
    keepDaily = mediaBackupConfig.keepDaily;
    keepWeekly = mediaBackupConfig.keepWeekly;
    keepMonthly = mediaBackupConfig.keepMonthly;
    logDir = backupConfig.logDir;
    cacheDir = backupConfig.cacheDir;
  };

  preBackupDumpsPackage = pkgs.callPackage ../packages/pre-backup-dumps.nix {
    podmanUser = secrets.username;
    sqliteDumps = backupConfig.sqliteDumps;
    postgresDumps = backupConfig.postgresDumps;
  };

  resticOffsiteCopyPackage = pkgs.callPackage ../packages/restic-offsite-copy.nix {
    localRepositoryPath = backupConfig.repositoryPath;
    remoteRepositoryPath = backupConfig.offsite.repositoryPath;
    sshPort = backupConfig.offsite.sshPort;
    sshUser = secrets.storageBoxUser;
    sshHost = "${secrets.storageBoxUser}.your-storagebox.de";
    backupTag = backupConfig.backupTag;
    keepDaily = backupConfig.offsite.keepDaily;
    keepWeekly = backupConfig.offsite.keepWeekly;
    keepMonthly = backupConfig.offsite.keepMonthly;
    logDir = backupConfig.logDir;
    cacheDir = backupConfig.cacheDir;
  };

  # SFTP clients have independent timers. Revoking a key must not stop an
  # enabled mirror or silently drop its freshness checks.
  clients = lib.mapAttrs (name: client: {
    inherit (client) repository;
    localRepositoryPath = "/bulk/backup/${client.repository}";
    sourceMount = "/run/restic-${name}/repo";
    expectedUnits = [
      "restic-${name}.service"
    ]
    ++ lib.optional (client.offsite or false) "${mirrorName name}.timer";
    remoteRepositoryPath = "sftp:${secrets.storageBoxUser}@${secrets.storageBoxUser}.your-storagebox.de:./${client.repository}";
    backupTag = client.backupTag or client.repository;
    offsite = client.offsite or false;
    maxSnapshotAgeHours = client.maxSnapshotAgeHours or 72;
  }) (lib.optionalAttrs (secrets.diskIds ? bulkData) (secrets.resticSftp or { }));

  mirrors = lib.filterAttrs (_: client: client.offsite) clients;
  monitored = lib.filterAttrs (
    name: client: client.offsite || (secrets.resticSftp.${name}.publicKey or null) != null
  ) clients;

  mac = laptopJosipOffsite // {
    repository = builtins.baseNameOf laptopJosipOffsite.localRepositoryPath;
    offsite = true;
    maxSnapshotAgeHours = 72;
  };

  successStamp = client: "${backupConfig.cacheDir}/${client.repository}.ok";

  clientCopy =
    client:
    pkgs.callPackage ../packages/restic-offsite-copy.nix {
      inherit (client) localRepositoryPath remoteRepositoryPath backupTag;
      inherit (laptopJosipOffsite)
        sshPort
        keepDaily
        keepWeekly
        keepMonthly
        ;
      inherit (backupConfig) logDir cacheDir;
      sshUser = secrets.storageBoxUser;
      sshHost = "${secrets.storageBoxUser}.your-storagebox.de";
      sourceMount = client.sourceMount or null;
      successStamp = successStamp client;
    };

  clientService = client: {
    description = "Copy ${client.repository} Restic repo to Hetzner Storage Box";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${clientCopy client}/bin/restic-offsite-copy";
      EnvironmentFile = "/etc/restic/environment";
      User = "root";
      Group = "root";
      PrivateTmp = true;
      ProtectHome = "read-only";
      ProtectSystem = "strict";
      ReadWritePaths = [
        (client.sourceMount or client.localRepositoryPath)
        backupConfig.logDir
        backupConfig.cacheDir
        "/root/.ssh"
      ];
    };
  };

  mirrorName = name: "restic-sftp-${name}-offsite-copy";
  mirrorServices = lib.mapAttrs' (
    name: client:
    lib.nameValuePair (mirrorName name) (
      (clientService client)
      // {
        bindsTo = [ "restic-${name}.service" ];
        after = [
          "restic-${name}.service"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];
      }
    )
  ) mirrors;

  mirrorTimers = lib.mapAttrs' (
    name: client:
    lib.nameValuePair (mirrorName name) {
      description = "Daily Hetzner copy of ${client.repository}";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "05:00";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    }
  ) mirrors;

  freshnessConfig = pkgs.writeText "restic-clients.json" (
    builtins.toJSON {
      sshCommand = "ssh ${secrets.storageBoxUser}@${secrets.storageBoxUser}.your-storagebox.de -p ${toString laptopJosipOffsite.sshPort} -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=15 -s sftp";
      clients = map (client: client // { successStamp = successStamp client; }) (
        [ mac ] ++ builtins.attrValues monitored
      );
    }
  );

  resticBackupPackage = pkgs.callPackage ../packages/restic-backup.nix {
    repositoryPath = backupConfig.repositoryPath;
    backupPaths = backupConfig.backupPaths;
    excludePatterns = backupConfig.excludePatterns;
    postgresDataDirs = map (db: db.dataDir) backupConfig.postgresDumps;
    backupTag = backupConfig.backupTag;
    keepDaily = backupConfig.keepDaily;
    keepWeekly = backupConfig.keepWeekly;
    keepMonthly = backupConfig.keepMonthly;
    enableWeeklyCheck = backupConfig.enableWeeklyCheck;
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
          laptopJosipOffsite.remoteRepositoryPath
        ])
      ) (builtins.attrValues mirrors);
      message = "An SFTP mirror cannot use an existing Hetzner backup destination.";
    }
    {
      assertion = lib.all (
        client:
        !(builtins.elem "/bulk/backup/${client.repository}" [
          backupConfig.repositoryPath
          laptopJosipOffsite.localRepositoryPath
        ])
      ) (builtins.attrValues (secrets.resticSftp or { }));
      message = "A resticSftp repository conflicts with an existing backup job in backup.nix.";
    }
  ];

  # Create directories for Restic backups
  systemd.tmpfiles.rules = [
    "d ${dumpDir} 0700 root root -"
    "d ${backupConfig.logDir} 0755 root root -"
    "d ${backupConfig.cacheDir} 0700 root root -"
  ];

  # Environment file for Restic password
  environment.etc."restic/environment" = {
    text = ''
      RESTIC_PASSWORD=${secrets.backupPassword}
    '';
    mode = "0600";
  };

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

  systemd.services = mirrorServices // {
    restic-freshness.environment.RESTIC_CLIENTS = toString freshnessConfig;

    # Restic starts this oneshot synchronously. A failed dump is visible to
    # Grafana independently, so it cannot block unrelated offsite backups.
    restic-database-dumps = {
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

    # Systemd service for Restic backup using the package
    restic-backup = {
      description = "Restic scheduled backup service";
      after = [ "local-fs.target" ]; # Wait for /bulk to be mounted
      unitConfig = {
        OnSuccess = "restic-offsite-copy.service"; # Chain offsite copy on success
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${resticBackupPackage}/bin/restic-backup";
        EnvironmentFile = "/etc/restic/environment";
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

    # Systemd service for offsite copy (chained from restic-backup via OnSuccess)
    restic-offsite-copy = {
      description = "Copy Restic snapshots to Hetzner Storage Box";
      unitConfig = {
        OnSuccess = "restic-laptop-josip-offsite-copy.service"; # Chain laptop-josip offsite copy on success
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${resticOffsiteCopyPackage}/bin/restic-offsite-copy";
        EnvironmentFile = "/etc/restic/environment";
        User = "root";
        Group = "root";
        PrivateTmp = true;
        ProtectHome = "read-only";
        ProtectSystem = "strict";
        ReadWritePaths = [
          backupConfig.repositoryPath # Local repo (restic copy needs to write lock files)
          backupConfig.logDir
          backupConfig.cacheDir
          "/root/.ssh" # SSH known_hosts for Hetzner Storage Box
        ];
      };
    };

    restic-laptop-josip-offsite-copy = (clientService mac) // {
      unitConfig.OnSuccess = "restic-media-backup.service";
    };

    # Systemd service for media backup (chained from restic-laptop-josip-offsite-copy)
    restic-media-backup = {
      description = "Restic media backup to Hetzner Storage Box";
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${resticMediaBackupPackage}/bin/restic-media-backup";
        EnvironmentFile = "/etc/restic/environment";
        User = "root";
        Group = "root";
        PrivateTmp = true;
        ProtectHome = "read-only";
        ProtectSystem = "strict";
        ReadWritePaths = [
          backupConfig.logDir
          backupConfig.cacheDir
          "/root/.ssh"
        ];
      };
    };

  };

  systemd.timers = mirrorTimers // {
    # Systemd timer for scheduled Restic backups
    restic-backup = {
      description = "Daily Restic backup";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "04:00";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    };
  };
}
