{
  pkgs,
  user,
  localRepositoryPath,
  sourceMount,
  disks,
}:

let
  backupDir = builtins.dirOf localRepositoryPath;
  repository = builtins.baseNameOf localRepositoryPath;
  jail = builtins.dirOf sourceMount;
in
pkgs.writeShellApplication {
  name = "restic-sftp-mount";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.util-linux
  ];

  text = ''
    fail() { echo "$*" >&2; exit 1; }
    check_dir() {
      [[ -d "$1" && ! -L "$1" && $(stat -c '%u:%g:%a' "$1") == "$2" ]] ||
        fail "Expected directory $1 with UID:GID:mode $2"
    }
    check_mount() {
      # Match the entire result. Filtering by type can hide an overmount.
      [[ $(findmnt -rn -M "$1" -o TARGET,FSTYPE,VFS-OPTIONS | cut -d, -f1) == "$1 $2 rw" ]] ||
        fail "Expected one writable $2 mount at $1"
    }

    # MergerFS can start with an ordinary directory on the ephemeral root.
    check_mount /bulk fuse.mergerfs
    for disk in ${pkgs.lib.escapeShellArgs disks}; do
      check_mount "/mnt/$disk" ext4
    done
    cd -P ${backupDir}
    pool=$(stat -c %d .)
    [[ $(pwd -P) == ${backupDir} && $(stat -c %d /bulk) == "$pool" ]] ||
      fail "Expected ${backupDir} on the pool"

    if [[ ! -e ${jail} ]]; then mkdir -m 0755 ${jail}; fi
    check_dir ${jail} 0:0:755
    if [[ ! -e ${sourceMount} ]]; then mkdir -m 0000 ${sourceMount}; fi
    check_dir ${sourceMount} 0:0:0

    repo=${repository}
    if [[ ! -e $repo && ! -L $repo ]]; then
      new=$(mktemp -d .${repository}.XXXXXXXX)
      chown --no-dereference --from=0:0 ${user}:${user} "$new"
      mv -T --no-copy --update=none-fail "$new" "$repo"
    fi

    [[ ! -L $repo ]] || fail "Refusing symlink $repo"
    cd -P "$repo"
    check_dir . "$(id -u ${user}):$(id -g ${user}):700"

    [[ $(pwd -P) == ${localRepositoryPath} && $(stat -c %d .) == "$pool" ]] ||
      fail "Expected repository on the pool"
    # Bind the checked directory without traversing the writable parent again.
    mount --no-canonicalize -o bind,nosuid,nodev,noexec . ${sourceMount}
  '';
}
