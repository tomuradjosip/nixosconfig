# Use systemctl start restic-backup.service so dependencies and locking apply.

{
  pkgs,
  # All configuration is provided by the calling module
  repositoryPath,
  backupPaths,
  excludePatterns,
  postgresDataDirs,
  backupTag,
  logDir,
  cacheDir,
  successStamp,
}:

pkgs.writeShellApplication {
  name = "restic-backup";

  runtimeInputs = with pkgs; [
    restic
    coreutils
    systemd
  ];

  text = ''
    set -euo pipefail

    export RESTIC_REPOSITORY="${repositoryPath}"
    export RESTIC_CACHE_DIR="${cacheDir}"

    # Logging setup
    LOG_DIR="${logDir}"
    LOG_FILE="$LOG_DIR/backup-$(date +%Y%m%d_%H%M%S).log"

    # Ensure log directory exists
    mkdir -p "$LOG_DIR"

    # Redirect all output to log file and console
    exec > >(tee -a "$LOG_FILE")
    exec 2>&1

    echo "Starting Restic backup at $(date)"
    echo "Repository: $RESTIC_REPOSITORY"
    echo "Backup tag: ${backupTag}"
    echo "Backup paths: ${builtins.concatStringsSep " " backupPaths}"
    echo "Log file: $LOG_FILE"
    echo "----------------------------------------"

    ${builtins.readFile ./restic-prepare.sh}
    prepare_repository -r "$RESTIC_REPOSITORY"

    # A fresh, successful oneshot is the only authority for excluding PGDATA.
    # On failure keep the last good dumps and include the raw directories too.
    pg_excludes=()
    if systemctl start restic-database-dumps.service; then
      pg_excludes=(${pkgs.lib.escapeShellArgs (map (dir: "--exclude=${dir}") postgresDataDirs)})
      echo "Database dumps validated. Excluding live PostgreSQL directories."
    else
      echo "WARNING: Database dump failed. Including live PostgreSQL directories."
      echo "See journalctl -u restic-database-dumps.service"
    fi

    # Perform backup
    echo "Creating backup snapshot..."
    restic --retry-lock 30m backup \
      --verbose \
      --tag "${backupTag}" \
      "''${pg_excludes[@]}" \
      ${
        builtins.concatStringsSep " \\\n      " (map (pattern: ''--exclude="${pattern}"'') excludePatterns)
      } \
      ${builtins.concatStringsSep " \\\n      " (map (path: ''"${path}"'') backupPaths)}

    touch "${successStamp}"
    echo "Backup snapshot created successfully"

    echo "----------------------------------------"
    echo "Restic backup completed successfully at $(date)"
  '';
}
