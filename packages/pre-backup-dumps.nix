# The dump service has access to the rootless Podman socket, but does not
# receive the Restic password or need write access to the repository.
{
  pkgs,
  sqliteDumps,
  postgresDumps,
  podmanUser,
}:

let
  configFile = pkgs.writeText "database-dumps.json" (
    builtins.toJSON { inherit sqliteDumps postgresDumps podmanUser; }
  );
in
pkgs.writeShellApplication {
  name = "pre-backup-dumps";
  # pg_restore must understand the newest pg_dump format (Dispatcharr 17).
  runtimeInputs = [
    pkgs.podman
    pkgs.postgresql_17
  ];
  text = ''
    exec ${pkgs.python3}/bin/python3 -I -u ${./pre-backup-dumps.py} ${configFile}
  '';
}
