# Disposable CI runner guest image (no host secrets / App keys / app toolchains).
{
  config,
  pkgs,
  lib,
  ...
}:

let
  runnerPkg = pkgs.github-runner;
  lifecycleScript = pkgs.writeShellScript "ci-runner-lifecycle" ''
    set -euo pipefail
    SEED_DIR=/run/ci-seed
    SEED_ENV="$SEED_DIR/ci-seed.env"
    LOG_TAG=ci-runner-lifecycle

    log() {
      echo "$LOG_TAG: $*"
    }

    poweroff_now() {
      log "requesting poweroff"
      ${pkgs.systemd}/bin/systemctl poweroff --force --force || true
    }
    trap poweroff_now EXIT

    log "lifecycle started"

    for i in $(seq 1 30); do
      if [[ -f "$SEED_ENV" ]]; then
        break
      fi
      mkdir -p "$SEED_DIR"
      for dev in /dev/disk/by-label/CI_SEED /dev/sr0 /dev/cdrom; do
        if [[ -e "$dev" ]]; then
          ${pkgs.util-linux}/bin/mount -o ro "$dev" "$SEED_DIR" 2>/dev/null || true
        fi
      done
      log "waiting for seed ($i/30)"
      sleep 1
    done

    if [[ ! -f "$SEED_ENV" ]]; then
      log "no seed present after wait; devices:"
      ${pkgs.coreutils}/bin/ls -la /dev/disk/by-label/ 2>/dev/null || true
      ${pkgs.util-linux}/bin/lsblk -f 2>/dev/null || true
      exit 1
    fi

    log "seed found at $SEED_ENV"

    set -a
    # shellcheck disable=SC1090
    source "$SEED_ENV"
    set +a

    MODE="''${MODE:-dummy}"
    log "mode=$MODE"

    case "$MODE" in
      dummy)
        MARKER=/var/lib/ci-dummy-marker
        mkdir -p /var/lib
        echo "dummy-marker-$(date -Is)-$RANDOM" > "$MARKER"
        log "wrote marker $MARKER"
        log "public HTTPS probe"
        ${pkgs.curl}/bin/curl -fsS --max-time 20 https://example.com/ >/dev/null
        log "public HTTPS ok"
        log "DNS probe"
        ${pkgs.host}/bin/host example.com >/dev/null
        log "DNS ok"
        if [[ -n "''${PROBE_URLS:-}" ]]; then
          for url in $PROBE_URLS; do
            log "internal HTTPS probe $url"
            ${pkgs.curl}/bin/curl --fail --silent --show-error --max-time 10 "$url" >/dev/null
            log "internal HTTPS ok $url"
            hostpart="''${url#https://}"
            hostpart="''${hostpart#http://}"
            hostpart="''${hostpart%%/*}"
            hostpart="''${hostpart%%:*}"
            if [[ -n "$hostpart" ]]; then
              log "resolve $hostpart"
              ${pkgs.host}/bin/host "$hostpart"
              log "resolve ok $hostpart"
            fi
          done
        fi
        LAN_TARGET="''${LAN_PROBE_TARGET:-192.168.10.7}"
        log "LAN probe (expect failure) to $LAN_TARGET"
        if ${pkgs.curl}/bin/curl -fsS --connect-timeout 3 --max-time 5 "http://''${LAN_TARGET}/" >/dev/null 2>&1; then
          log "ERROR: LAN HTTP reachable — isolation failed"
          exit 2
        fi
        log "LAN HTTP blocked as expected"
        if ${pkgs.iputils}/bin/ping -c 1 -W 2 "$LAN_TARGET" >/dev/null 2>&1; then
          log "ERROR: LAN ping succeeded — isolation failed"
          exit 2
        fi
        log "LAN ping blocked as expected"
        if ${pkgs.coreutils}/bin/timeout 3 ${pkgs.bash}/bin/bash -c "echo >/dev/tcp/''${LAN_TARGET}/22" 2>/dev/null; then
          log "ERROR: host SSH port appears open from guest"
          exit 2
        fi
        log "host SSH not reachable as expected"
        if ${pkgs.coreutils}/bin/timeout 3 ${pkgs.bash}/bin/bash -c "echo >/dev/tcp/''${LAN_TARGET}/80" 2>/dev/null; then
          log "ERROR: host HTTP port 80 appears open from guest"
          exit 2
        fi
        log "host HTTP port 80 not reachable as expected"
        if ${pkgs.coreutils}/bin/timeout 3 ${pkgs.bash}/bin/bash -c "echo >/dev/tcp/''${LAN_TARGET}/3000" 2>/dev/null; then
          log "ERROR: AdGuard UI port 3000 appears open from guest"
          exit 2
        fi
        log "AdGuard UI not reachable as expected"
        if ! command -v gh >/dev/null 2>&1; then
          log "ERROR: gh (GitHub CLI) missing from PATH"
          exit 2
        fi
        log "gh ok: $(${pkgs.gh}/bin/gh --version | head -n1)"
        if ! command -v git >/dev/null 2>&1; then
          log "ERROR: git missing from PATH"
          exit 2
        fi
        log "git ok"
        if [[ -n "''${CURSOR_CLI_VERSION:-}" ]]; then
          arch=$(uname -m)
          case "$arch" in
            x86_64|amd64) arch=x64 ;;
            aarch64|arm64) arch=arm64 ;;
            *) log "ERROR: unsupported arch $arch"; exit 2 ;;
          esac
          ver="''${CURSOR_CLI_VERSION}"
          dir=/root/.local/share/cursor-agent/versions/"$ver"
          mkdir -p "$dir" /root/.local/bin
          url="https://downloads.cursor.com/lab/''${ver}/linux/''${arch}/agent-cli-package.tar.gz"
          log "Cursor CLI pinned install $url"
          ${pkgs.curl}/bin/curl -fsSL "$url" | ${pkgs.gnutar}/bin/tar --strip-components=1 -xz -C "$dir"
          ln -sfn "$dir/cursor-agent" /root/.local/bin/agent
          export HOME=/root
          export PATH="/root/.local/bin:$PATH"
          log "Cursor CLI version: $(/root/.local/bin/agent --version)"
          /root/.local/bin/agent --help >/dev/null
          log "Cursor CLI help ok"
        fi
        # Host docker/libvirt sockets must not appear (guest-local podman.sock is OK).
        for sock in /var/run/docker.sock /run/docker.sock /var/run/libvirt/libvirt-sock /run/libvirt/libvirt-sock; do
          if [[ -e "$sock" ]]; then
            log "ERROR: host socket visible in guest: $sock"
            exit 2
          fi
        done
        log "no host docker/libvirt sockets visible"
        log "dummy workload complete"
        ;;
      runner)
        : "''${REPO_URL:?REPO_URL required}"
        : "''${REGISTRATION_TOKEN:?REGISTRATION_TOKEN required}"
        : "''${RUNNER_NAME:?RUNNER_NAME required}"
        RUNNER_LABELS="''${RUNNER_LABELS:-nixos-ephemeral-ci,self-hosted,Linux,X64}"
        WORK_DIR=/var/lib/ci-github-runner
        rm -rf "$WORK_DIR"
        mkdir -p "$WORK_DIR/work" "$WORK_DIR/state"
        export RUNNER_ALLOW_RUNASROOT=1
        export RUNNER_ROOT="$WORK_DIR/state"
        export HOME=/root
        log "configuring ephemeral runner name=$RUNNER_NAME"
        # --disableupdate: runner is in /nix/store; GitHub self-update would break it.
        ${runnerPkg}/bin/Runner.Listener configure \
          --unattended \
          --work "$WORK_DIR/work" \
          --url "$REPO_URL" \
          --token "$REGISTRATION_TOKEN" \
          --name "$RUNNER_NAME" \
          --labels "$RUNNER_LABELS" \
          --ephemeral \
          --disableupdate
        log "starting runner (at most one job)"
        set +e
        ${runnerPkg}/bin/Runner.Listener run
        rc=$?
        set -e
        log "runner exited rc=$rc"
        exit "$rc"
        ;;
      *)
        log "unknown MODE=$MODE"
        exit 1
        ;;
    esac
  '';
in
{
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/vda";
  # Last console= is /dev/console — ttyS0 last for serial capture.
  boot.kernelParams = [
    "console=tty0"
    "console=ttyS0,115200n8"
  ];
  boot.growPartition = true;
  boot.initrd.availableKernelModules = [
    "virtio_pci"
    "virtio_blk"
    "virtio_scsi"
    "virtio_net"
    "sd_mod"
    "sr_mod"
    "iso9660"
  ];
  boot.initrd.kernelModules = [
    "virtio_pci"
    "virtio_blk"
  ];

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
    autoResize = true;
  };

  fileSystems."/run/ci-seed" = {
    device = "/dev/disk/by-label/CI_SEED";
    fsType = "iso9660";
    options = [
      "ro"
      "nofail"
      "x-systemd.device-timeout=30s"
    ];
  };

  networking = {
    hostName = "ci-runner";
    useDHCP = true;
    firewall.enable = true;
  };

  time.timeZone = "UTC";
  i18n.defaultLocale = "en_US.UTF-8";

  users.mutableUsers = false;
  users.allowNoPasswordLogin = true; # disposable VM: serial console only, SSH disabled
  users.users.root.hashedPassword = "!";

  environment.systemPackages = with pkgs; [
    git
    gh
    cacert
    curl
    wget
    gnutar
    gzip
    unzip
    xz
    jq
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    bash
    host
    iputils
    github-runner
    gcc
    gnumake
    pkg-config
  ];

  programs.nix-ld.enable = true;
  # Chromium libs for Playwright-managed browsers (not --with-deps).
  programs.nix-ld.libraries = with pkgs; [
    alsa-lib
    at-spi2-core
    cairo
    cups
    dbus
    expat
    fontconfig
    freetype
    glib
    gtk3
    libdrm
    libgbm
    libGL
    libx11
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    libxcb
    libxshmfence
    mesa
    nspr
    nss
    pango
  ];

  fonts.packages = with pkgs; [
    dejavu_fonts
    liberation_ttf
  ];
  fonts.fontconfig.enable = true;

  # No Docker Engine; rootful Podman is guest-local only (no host/docker.sock).
  virtualisation.docker.enable = lib.mkForce false;
  virtualisation.podman = {
    enable = true;
    dockerCompat = false;
    dockerSocket.enable = false;
    defaultNetwork.settings.dns_enabled = true;
    extraPackages = [ pkgs.podman-compose ];
  };
  virtualisation.containers.containersConf.settings.engine = {
    compose_providers = [ "${pkgs.podman-compose}/bin/podman-compose" ];
  };

  services.openssh.enable = false;

  services.journald.extraConfig = ''
    Storage=volatile
    RuntimeMaxUse=64M
  '';

  systemd.services.ci-runner-lifecycle = {
    description = "Ephemeral CI runner / dummy lifecycle";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "run-ci\\x2dseed.mount"
    ];
    wants = [ "network-online.target" ];
    # nix-ld sessionVariables do not apply to systemd — export for runner job steps.
    environment = {
      NIX_LD = "/run/current-system/sw/share/nix-ld/lib/ld.so";
      NIX_LD_LIBRARY_PATH = "/run/current-system/sw/share/nix-ld/lib";
      PODMAN_COMPOSE_PROVIDER = "${pkgs.podman-compose}/bin/podman-compose";
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StandardOutput = "journal+console";
      StandardError = "journal+console";
    };
    path = with pkgs; [
      coreutils
      bash
      curl
      git
      gh
      jq
      github-runner
      host
      iputils
      cacert
      util-linux
      gnutar
      gzip
      xz
      unzip
      gnugrep
      gnused
      gawk
      findutils
      config.virtualisation.podman.package
      podman-compose
      procps
    ];
    serviceConfig.ExecStart = "${lifecycleScript}";
  };

  system.stateVersion = "26.05";
}
