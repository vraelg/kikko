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
        description = "Optional Host directory exported to the Guest over a namespace-sandboxed `virtiofsd` unit.";
      };
      offline = lib.mkOption {
        type        = lib.types.bool;
        default     = true;
        description = "Cage the VMM with `IPAddressDeny=any`, `RestrictAddressFamilies=[AF_UNIX AF_VSOCK]`, and `~@mount`.";
      };
      extraQemuArgs = lib.mkOption {
        type        = lib.types.listOf lib.types.str;
        default     = [];
        description = "Additional QEMU CLI flags (kernel, initrd, append, extra devices).";
      };
    };
  });

  vmUserOf = _name: vm: "${cfg.userPrefix}${toString vm.uid}";
  vmUids   = lib.mapAttrsToList (_: vm: toString vm.uid) cfg.vms;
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
    vms = lib.mkOption {
      type        = lib.types.attrsOf vmSubmodule;
      default     = {};
      description = "Named privilege-separated QEMU/KVM VM units to generate.";
    };
  };

  config = lib.mkIf cfg.enable {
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
      ++ lib.mapAttrsToList (name: vm:
        let u = vmUserOf name vm; in
        "d ${cfg.stateDir}/${name} 0750 ${u} ${u} -"
      ) cfg.vms;

    systemd.services =
      (lib.mapAttrs' (name: vm:
        let
          u         = vmUserOf name vm;
          hasVfs    = vm.sharedDir != null;
          vfsSock   = "/run/kikko-vfs-${name}/workspace.sock";
          qemuArgs  = [
            "${pkgs.qemu_kvm}/bin/qemu-system-x86_64"
            "-machine" "q35,accel=kvm"
            "-cpu" "host"
            "-m" (toString vm.memoryMiB)
            "-smp" (toString vm.vcpus)
            "-nographic"
            "-drive" "file=${vm.diskImage},if=virtio,cache=none,aio=threads"
          ]
          ++ lib.optionals hasVfs [
            "-object" "memory-backend-memfd,id=mem,size=${toString vm.memoryMiB}M,share=on"
            "-numa" "node,memdev=mem"
            "-chardev" "socket,id=vfs0,path=${vfsSock}"
            "-device" "vhost-user-fs-pci,chardev=vfs0,tag=workspace"
          ]
          ++ vm.extraQemuArgs;
        in
        lib.nameValuePair "kikko-vm-${name}" {
          description = "Isolated QEMU/KVM Guest (${name})";
          requires    = lib.optional hasVfs "kikko-virtiofs-${name}.service";
          after       = [ "network.target" ] ++ lib.optional hasVfs "kikko-virtiofs-${name}.service";
          serviceConfig = {
            Slice                   = "kikko-vm.slice";
            User                    = u;
            Group                   = u;
            SupplementaryGroups     = [ "kvm" ];
            ExecStart               = lib.escapeShellArgs qemuArgs;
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
            ReadWritePaths = [ "${cfg.stateDir}/${name}" ] ++ lib.optional hasVfs "/run/kikko-vfs-${name}";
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
            let u = vmUserOf name vm; in {
              description = "Namespace-Sandboxed virtiofsd for VM (${name})";
              partOf      = [ "kikko-vm-${name}.service" ];
              serviceConfig = {
                Slice                   = "kikko-vm.slice";
                User                    = u;
                Group                   = u;
                RuntimeDirectory        = "kikko-vfs-${name}";
                RuntimeDirectoryMode    = "0750";
                ExecStart               = lib.escapeShellArgs [
                  "${pkgs.virtiofsd}/bin/virtiofsd"
                  "--socket-path=/run/kikko-vfs-${name}/workspace.sock"
                  "--shared-dir=${vm.sharedDir}"
                  "--sandbox=namespace"
                  "--seccomp=kill"
                  "--cache=auto"
                ];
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
      ) cfg.vms);

    networking.nftables = lib.mkIf (cfg.blockVmLanEgress && vmUids != []) {
      enable = true;
      tables.kikko_vm_egress = {
        family  = "inet";
        content = ''
          chain output {
            type filter hook output priority 10; policy accept;
            meta skuid { ${lib.concatStringsSep ", " vmUids} } ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10 } reject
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
