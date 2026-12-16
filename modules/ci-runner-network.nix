# Dedicated libvirt NAT network + host firewall isolation for CI guests.
{
  config,
  pkgs,
  lib,
  ...
}:

let
  cfg = config.services.ciRunner;
  netName = cfg.networkName;
  bridge = cfg.bridgeName;
  gw = cfg.gatewayAddress;
  netLib = import ../packages/ci-runner-network-lib.nix { inherit lib; };

  networkXml = pkgs.writeText "ci-net.xml" ''
    <network>
      <name>${netName}</name>
      <bridge name='${bridge}' stp='on' delay='0'/>
      <forward mode='nat'>
        <nat>
          <port start='1024' end='65535'/>
        </nat>
      </forward>
    ${netLib.renderDnsXml cfg.internalDnsHosts}  <ip address='${gw}' netmask='255.255.255.0'>
        <dhcp>
    ${netLib.renderDhcpRangeXml {
        start = cfg.dhcpRangeStart;
        end = cfg.dhcpRangeEnd;
        leaseExpiry = cfg.dhcpLeaseExpiry;
        leaseUnit = cfg.dhcpLeaseUnit;
      }}      </dhcp>
      </ip>
    </network>
  '';

  fwdAllowRules = netLib.renderFwdAllowRules cfg.subnetCidr cfg.internalAllowTcp;
  hostAllowRules = netLib.renderHostAllowRules cfg.hostAllowTcp;
  gatewayDnsRules = netLib.renderGatewayDnsAllowRules gw;
in
{
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasSuffix "/24" cfg.subnetCidr;
        message = "services.ciRunner.subnetCidr must be a /24 for v1 network XML generation";
      }
    ];

    boot.kernel.sysctl."net.ipv4.ip_forward" = lib.mkDefault 1;

    environment.etc."libvirt/qemu/networks/${netName}.xml".source = networkXml;

    systemd.services.ci-runner-libvirt-network = {
      description = "Ensure libvirt CI NAT network ${netName} is defined and active";
      after = [
        "libvirtd.service"
        "network-online.target"
      ];
      wants = [
        "libvirtd.service"
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.libvirt
        pkgs.coreutils
        pkgs.gawk
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      # Redefine only when XML content changes (avoid tearing down ci-net every boot).
      script = ''
        set -euo pipefail
        XML=/etc/libvirt/qemu/networks/${netName}.xml
        STAMP=${cfg.dataDir}/state/${netName}.xml.sha256
        mkdir -p ${cfg.dataDir}/state
        HASH=$(sha256sum "$XML" | awk '{print $1}')
        NEED_REDEFINE=0
        if ! virsh net-info ${netName} >/dev/null 2>&1; then
          NEED_REDEFINE=1
        elif [[ ! -f "$STAMP" ]] || [[ "$(cat "$STAMP")" != "$HASH" ]]; then
          NEED_REDEFINE=1
        fi
        if [[ "$NEED_REDEFINE" -eq 1 ]]; then
          if virsh net-info ${netName} >/dev/null 2>&1; then
            virsh net-destroy ${netName} 2>/dev/null || true
            virsh net-undefine ${netName} 2>/dev/null || true
          fi
          virsh net-define "$XML"
          echo "$HASH" >"$STAMP"
        fi
        virsh net-autostart ${netName}
        virsh net-start ${netName} 2>/dev/null || true
      '';
    };

    networking.firewall.extraCommands = ''
      iptables -N ci-runner-fwd 2>/dev/null || iptables -F ci-runner-fwd
      iptables -C FORWARD -j ci-runner-fwd 2>/dev/null || iptables -I FORWARD 1 -j ci-runner-fwd
      iptables -A ci-runner-fwd -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
      ${fwdAllowRules}
      iptables -A ci-runner-fwd -s ${cfg.subnetCidr} -d 10.0.0.0/8 -j REJECT --reject-with icmp-admin-prohibited
      iptables -A ci-runner-fwd -s ${cfg.subnetCidr} -d 172.16.0.0/12 -j REJECT --reject-with icmp-admin-prohibited
      iptables -A ci-runner-fwd -s ${cfg.subnetCidr} -d 192.168.0.0/16 -j REJECT --reject-with icmp-admin-prohibited

      iptables -N ci-runner-in 2>/dev/null || iptables -F ci-runner-in
      iptables -C INPUT -i ${bridge} -j ci-runner-in 2>/dev/null || iptables -I INPUT 1 -i ${bridge} -j ci-runner-in
      iptables -A ci-runner-in -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
      iptables -A ci-runner-in -p udp --dport 67 -j ACCEPT
      ${gatewayDnsRules}
      ${hostAllowRules}
      iptables -A ci-runner-in -j REJECT --reject-with icmp-admin-prohibited
    '';

    networking.firewall.extraStopCommands = ''
      iptables -D FORWARD -j ci-runner-fwd 2>/dev/null || true
      iptables -F ci-runner-fwd 2>/dev/null || true
      iptables -X ci-runner-fwd 2>/dev/null || true
      iptables -D INPUT -i ${bridge} -j ci-runner-in 2>/dev/null || true
      iptables -F ci-runner-in 2>/dev/null || true
      iptables -X ci-runner-in 2>/dev/null || true
    '';
  };
}
