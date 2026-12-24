# Use systemctl start restic-media-backup.service so dependencies and locking apply.

{
  pkgs,
  # All configuration is provided by the calling module
  remoteRepositoryPath,
  sshPort,
  sshUser,
  sshHost,
  backupPaths,
  excludePatterns,
  backupTag,
  logDir,
  cacheDir,
  successStamp,
}:

pkgs.writeShellApplication {
  name = "restic-media-backup";

  runtimeInputs = with pkgs; [
    restic
    openssh
    coreutils
    jq
  ];

  text = ''
    set -euo pipefail

    REMOTE_REPO="${remoteRepositoryPath}"
    export RESTIC_CACHE_DIR="${cacheDir}"

    # Full SFTP command for Hetzner Storage Box (port ${toString sshPort})
    SFTP_CMD="ssh ${sshUser}@${sshHost} -p ${toString sshPort} -o StrictHostKeyChecking=accept-new -o BatchMode=yes -s sftp"

    # Logging setup
    LOG_DIR="${logDir}"
    LOG_FILE="$LOG_DIR/media-$(date +%Y%m%d_%H%M%S).log"

    # Ensure log directory exists
    mkdir -p "$LOG_DIR"

    # Redirect all output to log file and console
    exec > >(tee -a "$LOG_FILE")
    exec 2>&1

    echo "Starting media backup at $(date)"
    echo "Remote repo: $REMOTE_REPO"
    echo "Backup tag: ${backupTag}"
    echo "Backup paths: ${builtins.concatStringsSep " " backupPaths}"
    echo "Log file: $LOG_FILE"
    echo "----------------------------------------"

    ${builtins.readFile ./restic-prepare.sh}
    prepare_repository -r "$REMOTE_REPO" -o sftp.command="$SFTP_CMD"

    # Perform backup directly to remote repo
    echo "Creating backup snapshot..."
    snapshot=$(restic --retry-lock 30m backup --json \
      --repo "$REMOTE_REPO" \
      -o sftp.command="$SFTP_CMD" \
      --tag "${backupTag}" \
      ${
        builtins.concatStringsSep " \\\n      " (map (pattern: ''--exclude="${pattern}"'') excludePatterns)
      } \
      ${builtins.concatStringsSep " \\\n      " (map (path: ''"${path}"'') backupPaths)} |
        jq -er 'select(.message_type=="summary") | .snapshot_id // empty')
    [[ $snapshot =~ ^[0-9a-f]{64}$ ]] || { echo "Missing media snapshot ID" >&2; exit 1; }
    printf '%s\n' "$snapshot" > "${successStamp}.tmp"
    mv -f "${successStamp}.tmp" "${successStamp}"
    echo "Media snapshot $snapshot"
    echo "Backup snapshot created successfully"

    echo "----------------------------------------"
    echo "Media backup completed successfully at $(date)"
  '';
}
