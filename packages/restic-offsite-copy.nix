# Use systemctl start restic-offsite-copy.service so dependencies and locking apply.

{
  pkgs,
  # All configuration is provided by the calling module
  localRepositoryPath,
  remoteRepositoryPath,
  sshPort,
  sshUser,
  sshHost,
  backupTag,
  logDir,
  cacheDir,
  successStamp,
  sourceMount ? null,
}:

pkgs.writeShellApplication {
  name = "restic-offsite-copy";

  runtimeInputs = with pkgs; [
    restic
    openssh
    coreutils
    jq
    util-linux
  ];

  text = ''
    set -euo pipefail

    LOCAL_REPO="${if sourceMount == null then localRepositoryPath else sourceMount}"
    REMOTE_REPO="${remoteRepositoryPath}"
    export RESTIC_CACHE_DIR="${cacheDir}"

    # Restic uses a separate option for the source side of a copy.
    export RESTIC_FROM_PASSWORD_FILE="$RESTIC_PASSWORD_FILE"

    # Logging setup
    LOG_DIR="${logDir}"
    LOG_FILE="$LOG_DIR/offsite-$(date +%Y%m%d_%H%M%S)-$$.log"

    # Ensure log directory exists
    mkdir -p "$LOG_DIR"

    # Redirect all output to log file and console
    exec > >(tee -a "$LOG_FILE")
    exec 2>&1

    # Full SFTP command for Hetzner Storage Box (port ${toString sshPort})
    # sftp.command replaces restic's default SSH invocation entirely,
    # so it must include the destination and -s sftp subsystem flag
    SFTP_CMD="ssh ${sshUser}@${sshHost} -p ${toString sshPort} -o StrictHostKeyChecking=accept-new -o BatchMode=yes -s sftp"

    echo "Starting offsite copy at $(date)"
    echo "Local repo: $LOCAL_REPO"
    echo "Remote repo: $REMOTE_REPO"
    echo "Log file: $LOG_FILE"
    echo "----------------------------------------"

    ${pkgs.lib.optionalString (sourceMount != null) ''
      # Use the pinned bind mount, never a replacement in the shared parent.
      if ! mountpoint -q "$LOCAL_REPO" || [[ ! "$LOCAL_REPO" -ef "${localRepositoryPath}" ]]; then
        echo "Source mount missing or changed" >&2
        exit 1
      fi
    ''}

    # Check the source before preparing Hetzner. A first backup may still be
    # uploading. An empty selection must never trigger remote retention.
    restic -r "$LOCAL_REPO" unlock
    latest=$(restic -r "$LOCAL_REPO" --retry-lock 30m snapshots --tag "${backupTag}" --json latest)
    snapshot=$(jq -r '.[0].id // empty' <<< "$latest")
    if [[ -z "$snapshot" ]]; then
      echo "No snapshot tagged ${backupTag} is available yet" >&2
      exit 1
    fi

    ${builtins.readFile ./restic-prepare.sh}
    prepare_repository -r "$REMOTE_REPO" -o sftp.command="$SFTP_CMD"

    # Copy only the latest snapshot from local to remote
    echo "Copying latest snapshot to remote repository..."
    restic copy \
      --retry-lock 30m \
      --verbose \
      --from-repo "$LOCAL_REPO" \
      --repo "$REMOTE_REPO" \
      -o sftp.command="$SFTP_CMD" \
      "$snapshot"

    # Restic can skip a snapshot that disappeared during concurrent retention.
    # Verify its persistent ID on the destination before recording success.
    original=$(jq -er '.[0] | .original // .id' <<< "$latest")
    restic -r "$REMOTE_REPO" -o sftp.command="$SFTP_CMD" --retry-lock 30m snapshots --tag "${backupTag}" --json |
      jq -e --arg id "$original" 'any(.[]; .id == $id or .original == $id)' >/dev/null
    printf '%s\n' "$original" > "${successStamp}.tmp"
    mv -f "${successStamp}.tmp" "${successStamp}"
    echo "Snapshot copy verified"

    echo "----------------------------------------"
    echo "Offsite copy completed successfully at $(date)"
  '';
}
