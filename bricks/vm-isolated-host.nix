# bricks/vm-isolated-host.nix
/**
  Standalone Kikko utility brick: privilege-separated QEMU/KVM Host containment
  primitives — static per-VM locked UIDs, namespace-sandboxed `virtiofsd`
  (`--sandbox=namespace --seccomp=kill`), hardened systemd QEMU units
  (`PrivatePIDs=true`, `ProtectKernelTunables=true`, `ProtectProc=invisible`,
  `~io_uring_*`, offline `IPAddressDeny=any` + `AF_UNIX`/`AF_VSOCK` cage), and
  an independent `table inet kikko_vm_egress` nftables RFC1918/loopback/CGNAT
  egress filter.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.vm-isolated-host` or copy this single file
  straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.vm-isolated-host ];
  kikko.bricks.vmIsolatedHost.vms.sandbox = {
    uid       = 10100;
    diskImage = "/var/lib/kikko-vms/sandbox/root.qcow2";
    sharedDir = "/home/admin/workspaces/sandbox";
    offline   = true;
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  cfg = config.kikko.bricks.vmIsolatedHost;

  vmSubmodule = lib.types.submodule ({ name, ... }: {
    options = {
      uid = lib.mkOption {
        type        = lib.types.int;
        description = "Dedicated static Host UID/GID (e.g. `10100`) isolating this VM from other VMs and Host users.";
      };
      memoryMiB = lib.mkOption {
        type        = lib.types.int;
        default     = 4096;
        description = "Guest RAM in MiB.";
      };
      vcpus = lib.mkOption {
        type        = lib.types.int;
        default     = 2;
        description = "Guest vCPU count.";
      };
      diskImage = lib.mkOption {
        type        = lib.types.str;
        default     = "${cfg.stateDir}/${name}/disk.qcow2";
        description = "Path to the VM's root disk image.";
      };
      sharedDir = lib.mkOption {
        type        = lib.types.nullOr lib.types.str;
        default     = null;
        description = "Optional Host directory exported to the Guest over a namespace-sandboxed `virtiofsd` unit (ensure this VM's static UID has directory access/ACL).";
      };
      guestUid = lib.mkOption {
        type        = lib.types.int;
        default     = 1000;
        description = "Guest UID mapped onto the unprivileged Host `virtiofsd` userns via `--translate-uid`.";
      };
      guestGid = lib.mkOption {
        type        = lib.types.int;
        default     = 100;
        description = "Guest GID mapped onto the unprivileged Host `virtiofsd` userns via `--translate-gid`.";
      };
      offline = lib.mkOption {
        type        = lib.types.bool;
        default     = true;
        description = "Cage the VMM with `IPAddressDeny=any`, `RestrictAddressFamilies=[AF_UNIX AF_VSOCK]`, and `~@mount`.";
      };
      cid = lib.mkOption {
        type        = lib.types.nullOr lib.types.int;
        default     = null;
        description = "Optional Guest `AF_VSOCK` CID (`>= 3`) attached via `vhost-vsock-pci`.";
      };
      enablePasst = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Spawn an unprivileged `passt` network bridge (`--no-map-gw --map-host-loopback none`) when `offline = false`.";
      };
      execStart = lib.mkOption {
        type        = lib.types.nullOr (lib.types.either lib.types.str lib.types.path);
        default     = null;
        description = "Optional custom VMM launcher script overriding the default QEMU command line.";
      };
      extraQemuArgs = lib.mkOption {
        type        = lib.types.listOf lib.types.str;
        default     = [];
        description = "Additional QEMU CLI flags (kernel, initrd, append, extra devices).";
      };
    };
  });

  vmUserOf  = _name: vm: "${cfg.userPrefix}${toString vm.uid}";
  vmNames   = builtins.attrNames cfg.vms;
  vmUids    = lib.mapAttrsToList (_: vm: toString vm.uid) cfg.vms;
  vmUidInts = lib.mapAttrsToList (_: vm: vm.uid) cfg.vms;

  mkWaitSock = label: sock:
    pkgs.writeShellScript "kikko-wait-sock-${label}" ''
      set -euo pipefail
      for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
        [ -S ${lib.escapeShellArg sock} ] && exit 0
        if [ -n "''${MAINPID:-}" ] && ! kill -0 "$MAINPID" 2>/dev/null; then
          echo "kikko-wait-sock-${label}: daemon exited before creating ${sock}" >&2
          exit 1
        fi
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      echo "kikko-wait-sock-${label}: timed out waiting for ${sock}" >&2
      exit 1
    '';
in
{
  options.kikko.bricks.vmIsolatedHost = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Provision privilege-separated Host KVM/virtiofsd units and UID-scoped egress containment.";
    };
    cpuVendor = lib.mkOption {
      type        = lib.types.enum [ "intel" "amd" "auto" ];
      default     = "auto";
      description = "Host CPU vendor for loading `kvm-intel` / `kvm-amd`.";
    };
    stateDir = lib.mkOption {
      type        = lib.types.str;
      default     = "/var/lib/kikko-vms";
      description = "Base Host directory holding per-VM disk images and state.";
    };
    userPrefix = lib.mkOption {
      type        = lib.types.str;
      default     = "kikko-vm-";
      description = "POSIX account prefix for static per-VM hypervisor accounts (`<prefix><uid>`).";
    };
    blockVmLanEgress = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Install an independent `table inet kikko_vm_egress` nftables rule dropping VM UID egress to RFC1918, loopback, link-local, CGNAT, and IPv6 multicast.";
    };
    disableIpv6 = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Pass `-4` to `passt` bridges when `enablePasst = true`.";
    };
    vms = lib.mkOption {
      type        = lib.types.attrsOf vmSubmodule;
      default     = {};
      description = "Named privilege-separated QEMU/KVM VM units to generate.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.all (n: builtins.match "[A-Za-z0-9._-]+" n != null) vmNames;
        message   = "kikko.bricks.vmIsolatedHost.vms: VM names must match [A-Za-z0-9._-]+.";
      }
      {
        assertion = builtins.length (lib.unique vmUidInts) == builtins.length vmUidInts;
        message   = "kikko.bricks.vmIsolatedHost.vms: duplicate static Host UID across VMs.";
      }
    ];

    boot.kernelModules =
      [ "vhost-vsock" ]
      ++ lib.optional (cfg.cpuVendor == "intel") "kvm-intel"
      ++ lib.optional (cfg.cpuVendor == "amd") "kvm-amd";

    services.udev.extraRules = ''
      ACTION=="add|change", KERNEL=="vhost-vsock", GROUP="kvm", MODE="0660"
    '';

    systemd.slices."kikko-vm" = {
      description = "Kikko Isolated VM Resource Slice";
      sliceConfig = {
        CPUAccounting    = true;
        MemoryAccounting = true;
        TasksAccounting  = true;
        IOAccounting     = true;
      };
    };

    users.groups = lib.mapAttrs' (name: vm:
      let u = vmUserOf name vm; in
      lib.nameValuePair u { gid = vm.uid; }
    ) cfg.vms;

    users.users = lib.mapAttrs' (name: vm:
      let u = vmUserOf name vm; in
      lib.nameValuePair u {
        isSystemUser = true;
        uid          = vm.uid;
        group        = u;
        extraGroups  = [ "kvm" ];
        description  = "Isolated QEMU/KVM account for VM ${name}";
      }
    ) cfg.vms;

    systemd.tmpfiles.rules =
      [ "d ${cfg.stateDir} 0711 root kvm -" ]
      ++ lib.concatLists (lib.mapAttrsToList (name: vm:
        let u = vmUserOf name vm; in
        [ "d ${cfg.stateDir}/${name} 0750 ${u} ${u} -" ]
        ++ lib.optional (vm.sharedDir != null) "d /run/kikko-vfs-${name} 0750 ${u} ${u} -"
        ++ lib.optional (vm.enablePasst && !vm.offline) "d /run/kikko-net-${name} 0750 ${u} ${u} -"
      ) cfg.vms);

    systemd.services =
      (lib.mapAttrs' (name: vm:
        let
          u         = vmUserOf name vm;
          hasVfs    = vm.sharedDir != null;
          hasPasst  = vm.enablePasst && !vm.offline;
          vfsSock   = "/run/kikko-vfs-${name}/workspace.sock";
          netSock   = "/run/kikko-net-${name}/passt.sock";
          deps      = lib.optional hasVfs "kikko-virtiofs-${name}.service"
                   ++ lib.optional hasPasst "kikko-passt-${name}.service";
          qemuArgs  = [
            "${pkgs.qemu_kvm}/bin/qemu-system-x86_64"
            "-machine" (if hasVfs then "q35,accel=kvm,memory-backend=mem" else "q35,accel=kvm")
            "-cpu" "host"
            "-m" (toString vm.memoryMiB)
            "-smp" (toString vm.vcpus)
            "-nographic"
            "-drive" "file=${vm.diskImage},if=virtio,cache=none,aio=threads"
          ]
          ++ lib.optionals (vm.cid != null) [
            "-device" "vhost-vsock-pci,guest-cid=${toString vm.cid}"
          ]
          ++ lib.optionals hasVfs [
            "-object" "memory-backend-memfd,id=mem,size=${toString vm.memoryMiB}M,share=on"
            "-chardev" "socket,id=vfs0,path=${vfsSock}"
            "-device" "vhost-user-fs-pci,chardev=vfs0,tag=workspace"
          ]
          ++ lib.optionals hasPasst [
            "-netdev" "stream,id=net0,server=off,addr.type=unix,addr.path=${netSock}"
            "-device" "virtio-net-pci,netdev=net0"
          ]
          ++ vm.extraQemuArgs;
        in
        lib.nameValuePair "kikko-vm-${name}" {
          description = "Isolated QEMU/KVM Guest (${name})";
          requires    = deps;
          after       = [ "network.target" ] ++ deps;
          serviceConfig = {
            Slice                   = "kikko-vm.slice";
            User                    = u;
            Group                   = u;
            SupplementaryGroups     = [ "kvm" ];
            ExecStart               = if vm.execStart != null then "${vm.execStart}" else lib.escapeShellArgs qemuArgs;
            NoNewPrivileges         = true;
            PrivateTmp              = true;
            PrivatePIDs             = true;
            ProtectSystem           = "strict";
            ProtectHome             = "tmpfs";
            ProtectKernelTunables   = true;
            ProtectKernelModules    = true;
            ProtectKernelLogs       = true;
            ProtectControlGroups    = true;
            ProtectProc             = "invisible";
            LockPersonality         = true;
            RestrictRealtime        = true;
            RestrictSUIDSGID        = true;
            SystemCallArchitectures = "native";
            SystemCallFilter =
              [ "~io_uring_setup" "~io_uring_enter" "~io_uring_register" ]
              ++ lib.optional vm.offline "~@mount";
            ReadWritePaths = [ "${cfg.stateDir}/${name}" ]
              ++ lib.optional hasVfs "/run/kikko-vfs-${name}"
              ++ lib.optional hasPasst "/run/kikko-net-${name}";
            DevicePolicy   = "closed";
            DeviceAllow    = [ "/dev/kvm rw" "/dev/vhost-vsock rw" ];
          } // lib.optionalAttrs vm.offline {
            IPAddressDeny           = "any";
            RestrictAddressFamilies = [ "AF_UNIX" "AF_VSOCK" ];
          };
        }
      ) cfg.vms)
      // (lib.concatMapAttrs (name: vm:
        lib.optionalAttrs (vm.sharedDir != null) {
          "kikko-virtiofs-${name}" =
            let
              u       = vmUserOf name vm;
              vfsSock = "/run/kikko-vfs-${name}/workspace.sock";
            in {
              description = "Namespace-Sandboxed virtiofsd for VM (${name})";
              partOf      = [ "kikko-vm-${name}.service" ];
              serviceConfig = {
                Slice                    = "kikko-vm.slice";
                User                     = u;
                Group                    = u;
                RuntimeDirectory         = "kikko-vfs-${name}";
                RuntimeDirectoryMode     = "0750";
                RuntimeDirectoryPreserve = "yes";
                ExecStartPre             = "${pkgs.coreutils}/bin/rm -f ${vfsSock}";
                ExecStart                = lib.escapeShellArgs [
                  "${pkgs.virtiofsd}/bin/virtiofsd"
                  "--socket-path=${vfsSock}"
                  "--shared-dir=${vm.sharedDir}"
                  "--sandbox=namespace"
                  "--seccomp=kill"
                  "--cache=auto"
                  "--uid-map=:0:${toString vm.uid}:1:"
                  "--gid-map=:0:${toString vm.uid}:1:"
                  "--translate-uid=squash-host:0:${toString vm.guestUid}:4294967295"
                  "--translate-gid=squash-host:0:${toString vm.guestGid}:4294967295"
                  "--translate-uid=squash-guest:0:0:4294967295"
                  "--translate-gid=squash-guest:0:0:4294967295"
                ];
                ExecStartPost           = "${mkWaitSock "vfs-${name}" vfsSock}";
                NoNewPrivileges         = true;
                PrivateTmp              = true;
                PrivatePIDs             = true;
                PrivateNetwork          = true;
                DevicePolicy            = "closed";
                ProtectSystem           = "strict";
                ProtectHome             = "tmpfs";
                BindPaths               = [ vm.sharedDir ];
                LockPersonality         = true;
                RestrictRealtime        = true;
                RestrictSUIDSGID        = true;
                SystemCallArchitectures = "native";
                SystemCallFilter        = [ "~io_uring_setup" "~io_uring_enter" "~io_uring_register" ];
              };
            };
        }
      ) cfg.vms)
      // (lib.concatMapAttrs (name: vm:
        lib.optionalAttrs (vm.enablePasst && !vm.offline) {
          "kikko-passt-${name}" =
            let
              u       = vmUserOf name vm;
              netSock = "/run/kikko-net-${name}/passt.sock";
            in {
              description = "Unprivileged passt Network Bridge for VM (${name})";
              partOf      = [ "kikko-vm-${name}.service" ];
              serviceConfig = {
                Slice                    = "kikko-vm.slice";
                User                     = u;
                Group                    = u;
                RuntimeDirectory         = "kikko-net-${name}";
                RuntimeDirectoryMode     = "0750";
                RuntimeDirectoryPreserve = "yes";
                ExecStartPre             = "${pkgs.coreutils}/bin/rm -f ${netSock}";
                ExecStart                = lib.escapeShellArgs (
                  [
                    "${pkgs.passt}/bin/passt" "-f" "-q"
                    "--no-map-gw" "--map-host-loopback" "none"
                    "--dns-forward" "169.254.0.53"
                  ]
                  ++ lib.optional cfg.disableIpv6 "-4"
                  ++ [ "--socket" netSock ]
                );
                ExecStartPost           = "${mkWaitSock "net-${name}" netSock}";
                NoNewPrivileges         = true;
                PrivateTmp              = true;
                ProtectSystem           = "strict";
                ProtectHome             = "tmpfs";
                DevicePolicy            = "closed";
                LockPersonality         = true;
                RestrictSUIDSGID        = true;
                SystemCallArchitectures = "native";
              };
            };
        }
      ) cfg.vms);

    networking.nftables = lib.mkIf (cfg.blockVmLanEgress && vmUids != []) {
      enable = true;
      tables.kikko_vm_egress = {
        family  = "inet";
        content = ''
          chain output {
            type filter hook output priority 10; policy accept;
            oifname "lo" meta skuid { ${lib.concatStringsSep ", " vmUids} } ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept
            meta skuid { ${lib.concatStringsSep ", " vmUids} } ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10, 224.0.0.0/4, 255.255.255.255 } reject
            meta skuid { ${lib.concatStringsSep ", " vmUids} } ip6 daddr { ::1/128, fc00::/7, fe80::/10, ff00::/8 } reject
          }
        '';
      };
    };

    environment.systemPackages = [
      pkgs.qemu_kvm
      pkgs.virtiofsd
      pkgs.passt
    ];
  };
}
