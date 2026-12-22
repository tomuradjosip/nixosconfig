# Included in the scheduled backup and copy scripts. Restic unlock opens the
# repository without taking a lock and removes only locks it considers stale.
prepare_repository() {
  local status
  if restic "$@" unlock; then
    return 0
  else
    status=$?
  fi

  # Only Restic's "repository does not exist" status permits initialization.
  # Preserve authentication, network, and other errors in the service log.
  if [[ "$status" != 10 ]]; then
    return "$status"
  fi
  echo "Repository missing, initializing..."
  restic "$@" init
}
