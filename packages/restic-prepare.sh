# Scheduled jobs must never replace a missing repository with an empty one.
# Restic removes stale locks only. A missing repo or any other error is fatal.
prepare_repository() {
  restic "$@" unlock
}
