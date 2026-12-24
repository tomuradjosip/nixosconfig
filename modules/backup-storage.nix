# The same inventory drives unit ordering, runtime checks and monitoring.
{
  pkgs,
  lib,
  secrets,
}:
let
  ids = secrets.diskIds;
  dualPool = ids ? dataPrimary && ids ? dataSecondary;
  zfs = path: source: {
    inherit path source;
    type = "zfs";
  };
  disk = path: id: {
    inherit path;
    type = "ext4";
    source = "/dev/disk/by-id/${id}-part1";
  };
  data = lib.imap (i: id: disk "/mnt/data${toString i}" id) (ids.bulkData or [ ]);
  bulk = data ++ [
    {
      path = "/bulk";
      type = "fuse.mergerfs";
    }
  ];
  persist = zfs "/persist" "rpool/persist";
  containers = zfs "/containers" (if dualPool then "dpool/containers" else "rpool/containers");
  parity = lib.optional (ids ? bulkParity) (disk "/mnt/parity" ids.bulkParity);
  server = bulk ++ [
    persist
    containers
  ];
  # Verify the host mount table. ProtectSystem=strict remounts paths read-only
  # inside the service even when the underlying storage is writable.
  guard = mounts: paths: {
    bindsTo = map (
      m: "${lib.replaceStrings [ "/" ] [ "-" ] (lib.removePrefix "/" m.path)}.mount"
    ) mounts;
    preflight = "${pkgs.python3}/bin/python3 -I ${../packages/backup-storage.py} ${
      pkgs.writeText "backup-mounts.json" (builtins.toJSON { inherit mounts paths; })
    }";
  };
in
{
  inherit
    data
    bulk
    server
    guard
    ;
  snapraid = data ++ parity ++ [ persist ];
  inventory = {
    mounts = server ++ parity;
    pools = [ "rpool" ] ++ lib.optional dualPool "dpool";
  };
}
