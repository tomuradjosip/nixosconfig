# Restic Offsite Copy Script
#
# Purpose: Copy local Restic snapshots to a remote Hetzner Storage Box
#
# Features:
# - Copies new snapshots from local to remote repo via SFTP
# - Stale-lock cleanup and initialization of missing repositories
# - Configurable retention policy for remote repo
# - Comprehensive logging with timestamps
# - Proper error handling
#
# Usage:
# - Scheduled via OnSuccess or independent client timers
# - Manual execution: sudo restic-offsite-copy
# - Logs: journalctl -u restic-offsite-copy

{
  pkgs,
  # All configuration is provided by the calling module
  localRepositoryPath,
  remoteRepositoryPath,
  sshPort,
  sshUser,
  sshHost,
  backupTag,
  keepDaily,
  keepWeekly,
  keepMonthly,
  logDir,
  cacheDir,
  # Client mirrors record completion only after a successful copy and prune.
  successStamp ? null,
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

    # restic copy needs the password for both repos
    # RESTIC_PASSWORD is set via EnvironmentFile for the destination repo
    # RESTIC_FROM_PASSWORD is needed for the source (local) repo — same password
    export RESTIC_FROM_PASSWORD="$RESTIC_PASSWORD"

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
    # Verify its persistent ID on the destination before allowing prune.
    original=$(jq -er '.[0] | .original // .id' <<< "$latest")
    restic -r "$REMOTE_REPO" -o sftp.command="$SFTP_CMD" --retry-lock 30m snapshots --tag "${backupTag}" --json |
      jq -e --arg id "$original" 'any(.[]; .id == $id or .original == $id)' >/dev/null
    echo "Snapshot copy verified"

    # Cleanup old snapshots on remote
    echo "Cleaning up old remote snapshots..."
    restic -r "$REMOTE_REPO" -o sftp.command="$SFTP_CMD" forget \
      --retry-lock 30m \
      --verbose \
      --tag "${backupTag}" \
      --keep-daily ${toString keepDaily} \
      --keep-weekly ${toString keepWeekly} \
      --keep-monthly ${toString keepMonthly} \
      --prune

    ${pkgs.lib.optionalString (successStamp != null) ''touch "${successStamp}"''}

    echo "Remote snapshot cleanup completed"

    echo "----------------------------------------"
    echo "Offsite copy completed successfully at $(date)"
  '';
}
