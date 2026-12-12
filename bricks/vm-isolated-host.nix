# bricks/vm-isolated-host.nix
/**
  Standalone Kikko utility brick: privilege-separated QEMU/KVM Host containment
  primitives — static per-VM locked UIDs (`>= 10000`), namespace-sandboxed
  `virtiofsd` (`--sandbox=namespace --seccomp=kill`), hardened systemd QEMU
  units (`-nodefaults`, `-sandbox`, `RestrictNamespaces=true`,
  `PrivatePIDs=true`, `ProtectKernelTunables=true`, `ProtectProc=invisible`,
  `~io_uring_*`, `UMask=0077`, `IPAddressDeny=any` + `AF_UNIX`/`AF_VSOCK` +
  `~@mount` cage for both offline and `passt`-bridged VMs), cross-architecture
  `x86_64`/`aarch64` QEMU machine dispatch, and an independent
  `table inet kikko_vm_egress` nftables RFC1918/loopback/`0.0.0.0/8`/CGNAT
  egress filter.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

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
  # --- config.h ---
  defaults = {
    enable           = true;               # Provision privilege-separated KVM/virtiofsd units and egress cage
    cpuVendor        = "auto";             # "intel" | "amd" | "auto" (x86_64 KVM module autoload)
    stateDir         = "/var/lib/kikko-vms"; # Base Host directory for per-VM disk images (+C on Btrfs)
    userPrefix       = "kikko-vm-";        # Static per-VM account prefix (<prefix><uid>)
    vsockBackend     = "vhost-user";       # "vhost-user" (per-VM UDS + SO_PEERCRED, zero /dev/vhost-vsock) | "kernel"
    bridgeUsers      = [];                 # Host desktop users granted per-VM bridge group access in vhost-user mode
    blockVmLanEgress = true;               # Install table inet kikko_vm_egress RFC1918/loopback/CGNAT reject
    disableIpv6      = true;               # Pass -4 to passt bridges and keep IPv6 DNS closed
    defaultMemoryMiB = 4096;               # Default Guest RAM in MiB
    defaultVcpus     = 2;                  # Default Guest vCPU count
    defaultGuestUid  = 1000;               # Default Guest UID mapped via virtiofsd --translate-uid
    defaultGuestGid  = 100;                # Default Guest GID mapped via virtiofsd --translate-gid
    defaultOffline   = true;               # Default offline (network-disabled) posture for declared VMs
  };
  # --- /config.h ---

  cfg      = config.kikko.bricks.vmIsolatedHost;
  mkOpt    = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
  hostPlat = pkgs.stdenv.hostPlatform;
  qemuBin  = "${cfg.qemuPackage}/bin/qemu-system-${hostPlat.qemuArch}";
  baseMach = if hostPlat.isAarch64 then "virt,gic-version=max,accel=kvm" else "q35,accel=kvm";

  vmSubmodule = lib.types.submodule ({ name, ... }: {
    options = {
      uid           = lib.mkOption { type = lib.types.int; description = "Dedicated static Host UID/GID (`>= 10000`, e.g. `10100`) isolating this VM."; };
      memoryMiB     = lib.mkOption { type = lib.types.int; default = defaults.defaultMemoryMiB; description = "Guest RAM in MiB."; };
      vcpus         = lib.mkOption { type = lib.types.int; default = defaults.defaultVcpus; description = "Guest vCPU count."; };
      diskImage         = lib.mkOption { type = lib.types.str; default = "${cfg.stateDir}/${name}/disk.qcow2"; description = "Path to the VM's root disk image."; };
      sharedDir                = lib.mkOption { type = lib.types.nullOr lib.types.str; default = null; description = "Optional Host directory exported over namespace-sandboxed `virtiofsd` (read-only by default; writable `/home/*` is structurally forbidden)."; };
      sharedDirReadOnly        = lib.mkOption { type = lib.types.bool; default = true; description = "Mount `sharedDir` read-only (`BindReadOnlyPaths` + `virtiofsd --readonly`) to make Guest workspace poisoning impossible."; };
      allowUnsafeWritableShare = lib.mkOption { type = lib.types.bool; default = false; description = "Explicitly opt into a non-`/home` writable dropbox under `/var/lib/kikko-shares/<name>` when `sharedDirReadOnly = false`."; };
      guestUid          = lib.mkOption { type = lib.types.int; default = defaults.defaultGuestUid; description = "Guest UID mapped via `virtiofsd --translate-uid`."; };
      guestGid          = lib.mkOption { type = lib.types.int; default = defaults.defaultGuestGid; description = "Guest GID mapped via `virtiofsd --translate-gid`."; };
      offline           = lib.mkOption { type = lib.types.bool; default = defaults.defaultOffline; description = "Disable VM networking; QEMU is caged with `IPAddressDeny=any`, `AF_UNIX`/`AF_VSOCK`, and `~@mount`."; };
      cid               = lib.mkOption { type = lib.types.nullOr lib.types.int; default = null; description = "Optional Guest `AF_VSOCK` CID (`>= 3`); defaults to isolated per-VM `vhost-device-vsock` (zero `/dev/vhost-vsock`)."; };
      enablePasst       = lib.mkOption { type = lib.types.bool; default = false; description = "Spawn rootless `passt` bridge (`--no-map-gw --map-host-loopback none`) when `offline = false`."; };
      execStart         = lib.mkOption { type = lib.types.nullOr (lib.types.either lib.types.str lib.types.path); default = null; description = "Optional custom VMM launcher script overriding the default QEMU command line."; };
      extraQemuArgs     = lib.mkOption { type = lib.types.listOf lib.types.str; default = []; description = "Additional QEMU CLI flags."; };
    };
  });

  vmUserOf       = _name: vm: "${cfg.userPrefix}${toString vm.uid}";
  vmNames        = builtins.attrNames cfg.vms;
  vmValues       = builtins.attrValues cfg.vms;
  vmUids         = lib.mapAttrsToList (_: vm: toString vm.uid) cfg.vms;
  vmUidInts      = lib.mapAttrsToList (_: vm: vm.uid) cfg.vms;
  vmCids         = builtins.filter (c: c != null) (lib.mapAttrsToList (_: vm: vm.cid) cfg.vms);
  anyVfs         = lib.any (vm: vm.sharedDir != null) vmValues;
  anyPasst       = lib.any (vm: vm.enablePasst && !vm.offline) vmValues;
  anyUserVsock   = cfg.vsockBackend == "vhost-user" && vmCids != [];
  anyKernelVsock = cfg.vsockBackend == "kernel" && vmCids != [];

  blockedSharedRoots = [ "etc" "root" "var" "run" "nix" "boot" "dev" "proc" "sys" "usr" "tmp" ];
  isWritableSafeSharedDir = p:
    let segs = builtins.filter (s: s != "") (lib.splitString "/" p); in
    lib.hasPrefix "/var/lib/kikko-shares/" p
    && !(lib.hasInfix "~" p)
    && !(builtins.elem ".." segs)
    && builtins.length segs >= 4
    && !(builtins.any (s: lib.hasPrefix "." s) segs);
  isSafeSharedDir = p:
    let
      segs  = builtins.filter (s: s != "") (lib.splitString "/" p);
      first = builtins.head segs;
    in
    isWritableSafeSharedDir p
    || (lib.hasPrefix "/" p
      && !(lib.hasInfix "~" p)
      && !(builtins.elem ".." segs)
      && segs != []
      && !(builtins.elem first blockedSharedRoots)
      && !(builtins.any (s: lib.hasPrefix "." s) segs)
      && (first != "home" || builtins.length segs >= 3));
  sharedDirs = builtins.filter (d: d != null) (map (vm: vm.sharedDir) vmValues);

  # Pre-namespace Host preflight run BEFORE virtiofsd mounts `BindPaths=`: walks every
  # path component rejecting symlinks (which systemd `BindPaths=` would otherwise dereference)
  # and rejects sensitive credential/config entries before exposing `sharedDir` to any Guest.
  checkSharedDirBin = pkgs.writeShellScript "kikko-check-shared-dir" ''
    set -euo pipefail
    DIR="$1"
    SOCK="$2"
    if [ ! -d "$DIR" ] || [ -L "$DIR" ]; then
      echo "kikko-check-shared-dir: refusing non-directory or symlink '$DIR'" >&2
      exit 1
    fi
    CUR="$DIR"
    while [ "$CUR" != "/" ] && [ -n "$CUR" ]; do
      if [ -L "$CUR" ]; then
        echo "kikko-check-shared-dir: refusing symlink component '$CUR' in '$DIR'" >&2
        exit 1
      fi
      CUR="''${CUR%/*}"
      [ -z "$CUR" ] && CUR="/"
    done
    for bad in .ssh .gnupg .config .bashrc .profile .aws .kube .pki .netrc id_ed25519 id_rsa authorized_keys shadow passwd; do
      if [ -e "$DIR/$bad" ]; then
        echo "kikko-check-shared-dir: refusing '$DIR' (contains sensitive entry '$bad')" >&2
        exit 1
      fi
    done
    exec ${pkgs.coreutils}/bin/rm -f "$SOCK"
  '';

  commonSyscallDeny = [
    "~io_uring_setup"
    "~io_uring_enter"
    "~io_uring_register"
    "~@clock"
    "~@cpu-emulation"
    "~@debug"
    "~@module"
    "~@obsolete"
    "~@raw-io"
    "~@reboot"
    "~@swap"
  ];

  # Shared sandbox baseline factored across kikko-vm-*, kikko-vsock-*, kikko-virtiofs-*,
  # and kikko-passt-* units (blocks /run/dbus & /run/systemd AF_UNIX reachability too).
  hardenedSvc = u: {
    Slice                   = "kikko-vm.slice";
    User                    = u;
    Group                   = u;
    UMask                   = "0077";
    OOMScoreAdjust          = 500;
    CapabilityBoundingSet   = "";
    NoNewPrivileges         = true;
    PrivateTmp              = true;
    DevicePolicy            = "closed";
    ProtectSystem           = "strict";
    ProtectHome             = "tmpfs";
    ProtectHostname         = true;
    ProtectClock            = true;
    ProtectKernelTunables   = true;
    ProtectKernelModules    = true;
    ProtectKernelLogs       = true;
    ProtectControlGroups    = true;
    ProtectProc             = "invisible";
    InaccessiblePaths       = [ "-/run/dbus" "-/run/systemd" ];
    LockPersonality         = true;
    RestrictRealtime        = true;
    RestrictSUIDSGID        = true;
    SystemCallArchitectures = "native";
    SystemCallFilter        = commonSyscallDeny;
  };

  # Single parameterized socket-readiness helper shared across virtiofsd/passt/vhost-vsock units.
  # Traps SIGTERM/SIGINT explicitly so PID-1 under `PrivatePIDs=yes` exits immediately on stop.
  waitSockBin = pkgs.writeShellScript "kikko-wait-sock" ''
    set -euo pipefail
    trap 'exit 143' TERM
    trap 'exit 130' INT
    LABEL="$1"
    shift
    for SOCK in "$@"; do
      ok=0
      for ((i = 0; i < 100; i++)); do
        if [ -S "$SOCK" ]; then
          ok=1
          break
        fi
        if [ "$$" -ne 1 ] && [ -n "''${MAINPID:-}" ] && ! kill -0 "$MAINPID" 2>/dev/null; then
          echo "kikko-wait-sock ($LABEL): daemon exited before creating $SOCK" >&2
          exit 1
        fi
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      if [ "$ok" -ne 1 ]; then
        echo "kikko-wait-sock ($LABEL): timed out waiting for $SOCK" >&2
        exit 1
      fi
    done
  '';
in
{
  options.kikko.bricks.vmIsolatedHost = {
    enable           = mkOpt lib.types.bool "enable" "Provision privilege-separated Host KVM/virtiofsd units and UID-scoped egress containment.";
    cpuVendor        = mkOpt (lib.types.enum [ "intel" "amd" "auto" ]) "cpuVendor" "Host CPU vendor for loading `kvm-intel` / `kvm-amd` on x86_64.";
    stateDir         = mkOpt lib.types.str  "stateDir" "Base Host directory holding per-VM disk images and state.";
    userPrefix       = mkOpt lib.types.str  "userPrefix" "POSIX account prefix for static per-VM hypervisor accounts (`<prefix><uid>`).";
    vsockBackend     = mkOpt (lib.types.enum [ "vhost-user" "kernel" ]) "vsockBackend" "`vhost-user` isolates each VM via per-VM `vhost-device-vsock` UDS + `SO_PEERCRED` (zero `/dev/vhost-vsock`); `kernel` uses legacy shared `/dev/vhost-vsock`.";
    bridgeUsers      = mkOpt (lib.types.listOf lib.types.str) "bridgeUsers" "Host desktop users added to per-VM groups for `3770` `/run/kikko-vsock-bridge-<vm>` access in `vhost-user` mode (`0700` VM disks/sockets remain off-limits).";
    blockVmLanEgress = mkOpt lib.types.bool "blockVmLanEgress" "Install an independent `table inet kikko_vm_egress` nftables rule dropping VM UID egress to RFC1918, `0.0.0.0/8`, loopback, link-local, CGNAT, IPv4-mapped IPv6, and multicast.";
    disableIpv6      = mkOpt lib.types.bool "disableIpv6" "Pass `-4` to `passt` bridges when `enablePasst = true`.";
    qemuPackage = lib.mkOption {
      type        = lib.types.package;
      default     = pkgs.qemu_test;
      description = "Headless QEMU package providing `qemu-system-<arch>` (defaults to Hydra-cached `pkgs.qemu_test`, zero GTK/X11/audio/3D closure).";
    };
    vhostVsockPackage = lib.mkOption {
      type        = lib.types.package;
      default     = pkgs.vhost-device-vsock;
      description = "Per-VM `vhost-device-vsock` userspace daemon package used when `vsockBackend = \"vhost-user\"`.";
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
        assertion = builtins.all (u: u >= 10000) vmUidInts;
        message   = "kikko.bricks.vmIsolatedHost.vms: static Host UID must be >= 10000 (isolated from root/system/human UIDs).";
      }
      {
        assertion = builtins.length (lib.unique vmUidInts) == builtins.length vmUidInts;
        message   = "kikko.bricks.vmIsolatedHost.vms: duplicate static Host UID across VMs.";
      }
      {
        assertion = builtins.all (c: c >= 3) vmCids;
        message   = "kikko.bricks.vmIsolatedHost.vms: Guest AF_VSOCK CID must be >= 3.";
      }
      {
        assertion = builtins.length (lib.unique vmCids) == builtins.length vmCids;
        message   = "kikko.bricks.vmIsolatedHost.vms: duplicate Guest AF_VSOCK CID across VMs.";
      }
      {
        assertion = builtins.all isSafeSharedDir sharedDirs;
        message   = "kikko.bricks.vmIsolatedHost.vms: sharedDir must be an absolute, non-root, non-system, non-dotfile workspace directory (never /, ~, .., /etc, /home/<user>, or /home/<user>/.*).";
      }
      {
        assertion = builtins.all (vm:
          vm.sharedDir == null
          || vm.sharedDirReadOnly
          || (vm.allowUnsafeWritableShare && isWritableSafeSharedDir vm.sharedDir)
        ) vmValues;
        message   = "kikko.bricks.vmIsolatedHost.vms: writable sharedDir on /home/* is structurally forbidden (prevents Guest->Host .git/hooks, .envrc, and flake.nix repo poisoning). Keep sharedDirReadOnly = true and export code via vm-patch-airlock, or opt into allowUnsafeWritableShare = true strictly under /var/lib/kikko-shares/<name>.";
      }
    ];

    boot.kernelModules =
      lib.optional anyKernelVsock "vhost-vsock"
      ++ lib.optional (hostPlat.isx86_64 && cfg.cpuVendor == "intel") "kvm-intel"
      ++ lib.optional (hostPlat.isx86_64 && cfg.cpuVendor == "amd") "kvm-amd";

    services.udev.extraRules = lib.mkIf anyKernelVsock ''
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

    users.users = lib.mkMerge [
      (lib.mapAttrs' (name: vm:
        let u = vmUserOf name vm; in
        lib.nameValuePair u {
          isSystemUser = true;
          uid          = vm.uid;
          group        = u;
          extraGroups  = [ "kvm" ];
          description  = "Isolated QEMU/KVM account for VM ${name}";
        }
      ) cfg.vms)
      (lib.mkIf (anyUserVsock && cfg.bridgeUsers != []) (
        let
          vsockGroups = lib.mapAttrsToList vmUserOf (lib.filterAttrs (_: vm: vm.cid != null) cfg.vms);
        in
        lib.genAttrs (lib.unique cfg.bridgeUsers) (_: {
          extraGroups = vsockGroups;
        })
      ))
    ];

    systemd.tmpfiles.rules =
      [
        "d ${cfg.stateDir} 0711 root kvm -"
        # Set FS_NOCOW_FL (+C) on Btrfs VM image directory to prevent CoW write amplification; no-op on ext4/xfs/zfs.
        "h ${cfg.stateDir} - - - - +C"
      ]
      ++ lib.concatLists (lib.mapAttrsToList (name: vm:
        let u = vmUserOf name vm; in
        [ "d ${cfg.stateDir}/${name} 0700 ${u} ${u} -" ]
        ++ lib.optional (vm.sharedDir != null) "d /run/kikko-vfs-${name} 0700 ${u} ${u} -"
        ++ lib.optional (vm.enablePasst && !vm.offline) "d /run/kikko-net-${name} 0700 ${u} ${u} -"
        ++ lib.optionals (vm.cid != null && cfg.vsockBackend == "vhost-user") [
          "d /run/kikko-vsock-${name} 0700 ${u} ${u} -"
          # Root-owned sticky+setgid 3770: ONLY this VM user + Host bridgeUsers can access sockets here;
          # because root (not ${u}) owns the dir, neither side can unlink/squat the other's socket.
          "d /run/kikko-vsock-bridge-${name} 3770 root ${u} -"
        ]
      ) cfg.vms);

    systemd.services =
      (lib.mapAttrs' (name: vm:
        let
          u              = vmUserOf name vm;
          hasVfs         = vm.sharedDir != null;
          hasPasst       = vm.enablePasst && !vm.offline;
          hasUserVsock   = vm.cid != null && cfg.vsockBackend == "vhost-user";
          hasKernelVsock = vm.cid != null && cfg.vsockBackend == "kernel";
          hasSharedMem   = hasVfs || hasUserVsock;
          # Always network-cage QEMU itself (even when offline=false && enablePasst=false)
          # because all legitimate Guest networking flows over Unix sockets to rootless passt.
          isNetCaged     = true;
          vfsSock        = "/run/kikko-vfs-${name}/workspace.sock";
          netSock        = "/run/kikko-net-${name}/passt.sock";
          vsockVhostSock = "/run/kikko-vsock-${name}/vhost.sock";
          deps           = lib.optional hasVfs "kikko-virtiofs-${name}.service"
                        ++ lib.optional hasPasst "kikko-passt-${name}.service"
                        ++ lib.optional hasUserVsock "kikko-vsock-${name}.service";
          qemuArgs   = [
            qemuBin
            "-machine" (if hasSharedMem then "${baseMach},memory-backend=mem" else baseMach)
            "-cpu" "host"
            "-m" (toString vm.memoryMiB)
            "-smp" (toString vm.vcpus)
            "-nographic"
            "-nodefaults"
            "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
            "-serial" "stdio"
            "-drive" "file=${vm.diskImage},if=virtio,cache=none,aio=threads"
          ]
          ++ lib.optionals hostPlat.isAarch64 [
            "-bios" "${pkgs.OVMF.fd}/FV/QEMU_EFI.fd"
          ]
          ++ lib.optionals hasSharedMem [
            "-object" "memory-backend-memfd,id=mem,size=${toString vm.memoryMiB}M,share=on"
          ]
          ++ lib.optionals hasUserVsock [
            "-chardev" "socket,id=vsock0,path=${vsockVhostSock}"
            "-device" "vhost-user-vsock-pci,chardev=vsock0"
          ]
          ++ lib.optionals hasKernelVsock [
            "-device" "vhost-vsock-pci,guest-cid=${toString vm.cid}"
          ]
          ++ lib.optionals hasVfs [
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
          serviceConfig = (hardenedSvc u) // {
            PrivatePIDs         = true;
            SupplementaryGroups = [ "kvm" ];
            ExecStart           = if vm.execStart != null then "${vm.execStart}" else lib.escapeShellArgs qemuArgs;
            RestrictNamespaces  = true;
            SystemCallFilter    = commonSyscallDeny ++ lib.optional isNetCaged "~@mount";
            ReadWritePaths = [ "${cfg.stateDir}/${name}" ]
              ++ lib.optional hasVfs "/run/kikko-vfs-${name}"
              ++ lib.optional hasPasst "/run/kikko-net-${name}"
              ++ lib.optional hasUserVsock "/run/kikko-vsock-${name}";
            OOMPolicy   = "kill";
            # Default vhost-user backend grants ONLY /dev/kvm (zero /dev/vhost-vsock CID race).
            DeviceAllow = [ "/dev/kvm rw" ] ++ lib.optional hasKernelVsock "/dev/vhost-vsock rw";
          } // lib.optionalAttrs isNetCaged {
            IPAddressDeny           = "any";
            RestrictAddressFamilies = [ "AF_UNIX" ] ++ lib.optional hasKernelVsock "AF_VSOCK";
          };
        }
      ) cfg.vms)
      // (lib.concatMapAttrs (name: vm:
        lib.optionalAttrs (vm.cid != null && cfg.vsockBackend == "vhost-user") {
          "kikko-vsock-${name}" =
            let
              u          = vmUserOf name vm;
              vhostSock  = "/run/kikko-vsock-${name}/vhost.sock";
              bridgeSock = "/run/kikko-vsock-bridge-${name}/vsock.sock";
            in {
              description = "Per-VM Isolated vhost-device-vsock Daemon (${name})";
              partOf      = [ "kikko-vm-${name}.service" ];
              serviceConfig = (hardenedSvc u) // {
                # 0007 keeps bridgeSock 0660 for u:u inside root-owned 3770 bridge dir; vhostSock stays inside 0700 /run/kikko-vsock-<name>.
                UMask                    = "0007";
                RuntimeDirectory         = "kikko-vsock-${name}";
                RuntimeDirectoryMode     = "0700";
                RuntimeDirectoryPreserve = "yes";
                ExecStartPre             = "${pkgs.coreutils}/bin/rm -f ${vhostSock} ${bridgeSock}";
                ExecStart                = lib.escapeShellArgs [
                  "${cfg.vhostVsockPackage}/bin/vhost-device-vsock"
                  "--vm" "guest-cid=${toString vm.cid},socket=${vhostSock},uds-path=${bridgeSock}"
                ];
                ExecStartPost            = lib.escapeShellArgs [ "${waitSockBin}" "vsock-${name}" vhostSock bridgeSock ];
                ExecStopPost             = "-${pkgs.coreutils}/bin/rm -f ${vhostSock} ${bridgeSock}";
                TasksMax                 = 64;
                MemoryMax                = "128M";
                PrivateNetwork           = true;
                ReadWritePaths           = [ "/run/kikko-vsock-${name}" "/run/kikko-vsock-bridge-${name}" ];
                RestrictNamespaces       = true;
                RestrictAddressFamilies  = [ "AF_UNIX" ];
                SystemCallFilter         = commonSyscallDeny ++ [ "~@mount" ];
              };
            };
        }
      ) cfg.vms)
      // (lib.concatMapAttrs (name: vm:
        lib.optionalAttrs (vm.sharedDir != null) (
          let
            u       = vmUserOf name vm;
            vfsSock = "/run/kikko-vfs-${name}/workspace.sock";
          in {
            # Pre-namespace preflight validates the real Host `sharedDir` before `BindPaths=` runs.
            "kikko-vfs-preflight-${name}" = {
              description = "Pre-Namespace sharedDir Symlink & Sensitive-Entry Check (${name})";
              serviceConfig = {
                Type            = "oneshot";
                ExecStart       = lib.escapeShellArgs [ "${checkSharedDirBin}" vm.sharedDir vfsSock ];
                NoNewPrivileges = true;
                PrivateNetwork  = true;
              };
            };
            "kikko-virtiofs-${name}" = {
              description = "Namespace-Sandboxed virtiofsd for VM (${name})";
              requires    = [ "kikko-vfs-preflight-${name}.service" ];
              after       = [ "kikko-vfs-preflight-${name}.service" ];
              partOf      = [ "kikko-vm-${name}.service" ];
              serviceConfig = (hardenedSvc u) // {
                RuntimeDirectory         = "kikko-vfs-${name}";
                RuntimeDirectoryMode     = "0700";
                RuntimeDirectoryPreserve = "yes";
                ExecStart                = lib.escapeShellArgs ([
                  "${pkgs.virtiofsd}/bin/virtiofsd"
                  "--socket-path=${vfsSock}"
                  "--shared-dir=${vm.sharedDir}"
                  "--sandbox=namespace"
                  "--seccomp=kill"
                  "--cache=auto"
                  "--inode-file-handles=never"
                  "--no-announce-submounts"
                  "--rlimit-nofile=16384"
                  "--uid-map=:0:${toString vm.uid}:1:"
                  "--gid-map=:0:${toString vm.uid}:1:"
                  "--translate-uid=squash-host:0:${toString vm.guestUid}:4294967295"
                  "--translate-gid=squash-host:0:${toString vm.guestGid}:4294967295"
                  "--translate-uid=squash-guest:0:0:4294967295"
                  "--translate-gid=squash-guest:0:0:4294967295"
                ] ++ lib.optional vm.sharedDirReadOnly "--readonly");
                ExecStartPost           = lib.escapeShellArgs [ "${waitSockBin}" "vfs-${name}" vfsSock ];
                ExecStopPost            = "-${pkgs.coreutils}/bin/rm -f ${vfsSock}";
                LimitNOFILE             = 16384;
                TasksMax                = 64;
                MemoryMax               = "512M";
                PrivateNetwork          = true;
                RestrictAddressFamilies = [ "AF_UNIX" ];
              } // (if vm.sharedDirReadOnly then {
                BindReadOnlyPaths = [ vm.sharedDir ];
              } else {
                BindPaths = [ vm.sharedDir ];
              });
            };
          }
        )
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
              serviceConfig = (hardenedSvc u) // {
                RuntimeDirectory         = "kikko-net-${name}";
                RuntimeDirectoryMode     = "0700";
                RuntimeDirectoryPreserve = "yes";
                ExecStartPre             = "${pkgs.coreutils}/bin/rm -f ${netSock}";
                ExecStart                = lib.escapeShellArgs (
                  [
                    "${pkgs.passt}/bin/passt" "-f" "-q"
                    "--no-map-gw" "--map-host-loopback" "none" "--no-dhcp-search"
                    "-a" "10.0.2.15" "-n" "24" "-g" "10.0.2.2"
                    "--dns-forward" "169.254.0.53"
                  ]
                  ++ (if cfg.disableIpv6 then [ "-4" ] else [ "-a" "fd00::2" "--dns-forward" "fd00::53" ])
                  ++ [ "--socket" netSock ]
                );
                ExecStartPost           = lib.escapeShellArgs [ "${waitSockBin}" "net-${name}" netSock ];
                ExecStopPost            = "-${pkgs.coreutils}/bin/rm -f ${netSock}";
                TasksMax                = 64;
                MemoryMax               = "256M";
                RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_NETLINK" ] ++ lib.optional (!cfg.disableIpv6) "AF_INET6";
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
          ${lib.optionalString (!cfg.disableIpv6) ''
            oifname "lo" meta skuid { ${lib.concatStringsSep ", " vmUids} } ip6 daddr ::1 meta l4proto { tcp, udp } th dport 53 accept
          ''}
            meta skuid { ${lib.concatStringsSep ", " vmUids} } fib daddr type { local, broadcast, anycast, multicast } reject
            meta skuid { ${lib.concatStringsSep ", " vmUids} } ip daddr { 0.0.0.0/8, 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4, 255.255.255.255 } reject
            meta skuid { ${lib.concatStringsSep ", " vmUids} } ip6 daddr { ::/128, ::1/128, ::ffff:0:0/96, 64:ff9b::/96, 64:ff9b:1::/48, fc00::/7, fe80::/10, fec0::/10, ff00::/8 } reject
          }
        '';
      };
    };

    # Expose only the operator tools actually needed by declared VMs (units embed exact store paths).
    environment.systemPackages =
      [ cfg.qemuPackage ]
      ++ lib.optional anyVfs pkgs.virtiofsd
      ++ lib.optional anyPasst pkgs.passt
      ++ lib.optional anyUserVsock cfg.vhostVsockPackage;
  };
}
