# bricks/vm-app-guests.nix
/**
  Standalone Kikko utility brick: declarative NixOS GUI App VMs over `AF_VSOCK`
  (`waypipe --vsock` + `kikko-wayland-relay` + `kikko-vsock-gate` + optional
  user-session PipeWire audio and `kikko-fido2-broker`) with explicit per-Guest
  `allowUnfreePackages` allowlists so proprietary apps like Google Antigravity
  stay isolated in their own KVM Guest while the Host remains 100% free software.

  Composes directly on top of `./vm-isolated-host.nix` and `./vm-gui-wayland.nix`,
  building each Guest from standard `nixpkgs` (`guestPkgs.nixos` + immutable
  zstd SquashFS store), stripping `nix-daemon`, `qemu-guest-agent`, `sudo`, and
  coredumps inside Guests, supporting both `x86_64-linux` and `aarch64-linux`,
  and pinning `runAs = "root"` on Host `sudo`/`doas` launch rules.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.vm-app-guests ];
  kikko.bricks.vmAppGuests = {
    users = [ "admin" ];
    apps.antigravity = {
      uid                 = 10200;
      cid                 = 200;
      allowUnfree         = true;
      allowUnfreePackages = [ "antigravity" ]; # scoped ONLY to this Guest VM
      sharedDir           = "/home/admin/Projects";
      command             = "antigravity --enable-wayland-ime";
      packages            = p: [ p.antigravity ];
    };
  };
  ```
*/
{ config, lib, pkgs, modulesPath, ... }:
let
  # --- config.h ---
  defaults = {
    enable                  = true;         # Enable declarative NixOS GUI App VMs over isolated vsock
    users                   = [];           # Desktop users allowed to start/stop declared App VMs via sudo/doas
    vsockBackend            = "vhost-user"; # "vhost-user" (per-VM UDS + SO_PEERCRED, zero /dev/vhost-vsock) | "kernel"
    disableIpv6             = true;         # Disable IPv6 inside Guest App VMs
    allowUnprivilegedLaunch = true;         # Grant narrow NOPASSWD systemctl start/stop/restart for declared App VMs
    defaultGuestUser        = "app";        # Default unprivileged POSIX username inside Guests
    defaultMemoryMiB        = 4096;         # Default App VM RAM in MiB
    defaultVcpus            = 2;            # Default App VM vCPU count
    defaultDiskSizeGiB      = 16;           # Default sparse persistent ext4 root disk size in GiB
    defaultClipboardMode    = "explicit";   # "explicit" (--no-clipboard) | "shared"
    guestStateVersion       = "26.05";      # NixOS stateVersion inside synthesized App VM Guests
  };
  # --- /config.h ---

  cfg      = config.kikko.bricks.vmAppGuests;
  isoCfg   = config.kikko.bricks.vmIsolatedHost;
  mkOpt    = type: default: description: lib.mkOption { inherit type default description; };
  hostPlat = pkgs.stdenv.hostPlatform;
  qemuBin  = "${isoCfg.qemuPackage}/bin/qemu-system-${hostPlat.qemuArch}";
  baseMach = if hostPlat.isAarch64 then "virt,gic-version=max,accel=kvm" else "q35,accel=kvm";
  guestTty = if hostPlat.isAarch64 then "ttyAMA0" else "ttyS0";

  # Narrow 4-key fixpoint avoids shallow-copying the full ~25k-entry nixpkgs attrset.
  hasLocalIpc = builtins.pathExists ../pkgs/ipc-helpers.nix;
  localIpc =
    if hasLocalIpc then
      let base = { inherit (pkgs) stdenvNoCC pkgsStatic buildPackages runCommand; }; in
      lib.fix (self: base // (import ../pkgs/ipc-helpers.nix { repoRoot = ./..; } self pkgs))
    else
      {};

  appSubmodule = lib.types.submodule ({ name, config, ... }: {
    options = {
      uid = lib.mkOption { type = lib.types.int; description = "Static Host UID/GID (`>= 10000`)."; };
      cid = lib.mkOption { type = lib.types.int; description = "Unique Guest `AF_VSOCK` CID (`3..999`)."; };
      command = lib.mkOption { type = lib.types.str; description = "GUI command executed inside the Guest."; };
      desktopName = mkOpt lib.types.str "${name} (App VM)" "Launcher label.";
      packages = mkOpt (lib.types.functionTo (lib.types.listOf lib.types.package)) (_p: []) "`guestPkgs -> [Package]` for this Guest.";
      allowUnfree = mkOpt lib.types.bool false "Enable per-Guest `allowUnfreePackages` allowlist.";
      allowUnfreePackages = mkOpt (lib.types.listOf lib.types.str) [] "Unfree Nixpkgs names (`lib.getName`) allowed in this Guest.";
      memoryMiB = mkOpt lib.types.int defaults.defaultMemoryMiB "Guest RAM in MiB.";
      vcpus = mkOpt lib.types.int defaults.defaultVcpus "Guest vCPUs.";
      diskSizeGiB = mkOpt lib.types.int defaults.defaultDiskSizeGiB "Sparse ext4 root size in GiB.";
      ephemeral = mkOpt lib.types.bool false "RAM `tmpfs` DispVM rootfs and `/nix/.rw-store`.";
      sharedDir = mkOpt (lib.types.nullOr lib.types.str) null "Host dir exported to `/home/<guestUser>/workspace`.";
      sharedDirReadOnly = mkOpt lib.types.bool false "Mount `sharedDir` read-only (`BindReadOnlyPaths` + `--readonly`).";
      offline = mkOpt lib.types.bool false "Disable Guest NIC (`IPAddressDeny=any` + `~@mount`).";
      clipboardMode = mkOpt (lib.types.enum [ "explicit" "shared" ]) defaults.defaultClipboardMode "`explicit` strips Wayland clipboard.";
      audio = mkOpt lib.types.bool false "Forward user-session PipeWire-Pulse audio.";
      fido2 = mkOpt lib.types.bool false "Forward mediated CTAPHID/FIDO2 security keys (`uhid`).";
      urlBroker = mkOpt lib.types.bool false "Forward `xdg-open` URLs to Host approval gate.";
      urlOpenCommand = mkOpt lib.types.str "" "Optional Host command passed approved URL as `$1`.";
      autoStart = mkOpt lib.types.bool true "Autostart `command` over `waypipe` on boot.";
      guestUser = mkOpt lib.types.str defaults.defaultGuestUser "Unprivileged Guest POSIX username.";
      waylandPort = mkOpt lib.types.int (5000 + config.cid) "Host port for `waypipe`.";
      audioPort = mkOpt lib.types.int (6000 + config.cid) "Host port for audio.";
      fido2Port = mkOpt lib.types.int (7000 + config.cid) "Host port for FIDO2.";
      clipPort = mkOpt lib.types.int (8000 + config.cid) "Guest port for clip/launch daemon.";
      urlPort = mkOpt lib.types.int (9000 + config.cid) "Host port for URL gate.";
      extraGuestModules = mkOpt (lib.types.listOf lib.types.deferredModule) [] "Extra Guest NixOS modules.";
    };
  });

  appList       = lib.mapAttrsToList (name: app: app // { inherit name; }) cfg.apps;
  guestIpcPkg   = cfg.packages.guestIpc;
  fido2GuestPkg = cfg.packages.fido2Guest;
  guestIpcBin   = "${guestIpcPkg}/bin/kikko-guest-ipc";
  fido2GuestBin = "${fido2GuestPkg}/bin/kikko-fido2-guest";

  # Memoize scoped unfree nixpkgs evaluations by canonical sorted package allowlist,
  # preserving `pkgs.overlays` and explicitly forcing `allowUnfree = false`.
  allowlistKey = names: builtins.concatStringsSep "," (lib.sort builtins.lessThan (lib.unique names));
  unfreeKeys   = lib.unique (map (a: allowlistKey a.allowUnfreePackages)
    (builtins.filter (a: a.allowUnfree && a.allowUnfreePackages != []) appList));
  unfreePkgsCache = builtins.listToAttrs (map (k:
    let allowed = lib.splitString "," k; in
    {
      name  = k;
      value = import pkgs.path {
        system   = hostPlat.system;
        overlays = pkgs.overlays;
        config = {
          allowUnfree          = false;
          allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) allowed;
        };
      };
    }
  ) unfreeKeys);

  buildAppGuest = name: app:
    let
      gPkgs =
        if app.allowUnfree && app.allowUnfreePackages != [] then
          unfreePkgsCache.${allowlistKey app.allowUnfreePackages}
        else
          pkgs;
      hasShare = app.sharedDir != null;
      guestIpcShims = gPkgs.runCommand "kikko-guest-ipc-shims" {} ''
        mkdir -p "$out/bin"
        ln -s "${guestIpcBin}" "$out/bin/kikko-open"
        ln -s "${guestIpcBin}" "$out/bin/xdg-open"
        ln -s "${guestIpcBin}" "$out/bin/kikko-clip"
      '';
      wlEnv = [
        "NIXOS_OZONE_WL=1"
        "ELECTRON_OZONE_PLATFORM_HINT=wayland"
        "GDK_BACKEND=wayland"
        "MOZ_ENABLE_WAYLAND=1"
        "QT_QPA_PLATFORM=wayland;xcb"
        "SDL_VIDEODRIVER=wayland"
        "SAL_USE_VCLPLUGIN=gtk3"
        "XCURSOR_SIZE=24"
      ] ++ lib.optional app.audio "PULSE_SERVER=unix:/run/kikko-audio/pulse.sock";
      guestNixos = gPkgs.nixos ({ lib, modulesPath, ... }: {
        imports = [ "${modulesPath}/virtualisation/qemu-vm.nix" ] ++ app.extraGuestModules;

        # Strip unnecessary Guest root daemons, setuid sudo, coredumps, mutable users, and empty-password login.
        nix.enable                                    = false;
        services.qemuGuest.enable                     = lib.mkForce false;
        security.polkit.enable                        = lib.mkForce false;
        security.sudo.enable                          = lib.mkForce false;
        security.pam.services.login.allowNullPassword = lib.mkForce false;
        systemd.coredump.enable                       = false;
        users.mutableUsers                            = false;
        users.allowNoPasswordLogin                    = true;

        boot.kernel.sysctl = {
          "dev.tty.ldisc_autoload" = 0; "fs.suid_dumpable" = 0;
          "fs.protected_hardlinks" = 1; "fs.protected_symlinks" = 1;
          "fs.protected_fifos" = 2; "fs.protected_regular" = 2;
          "kernel.kptr_restrict" = 2; "kernel.dmesg_restrict" = 1; "kernel.sysrq" = 0;
          "kernel.yama.ptrace_scope" = 1; "kernel.unprivileged_bpf_disabled" = 1;
          "-kernel.perf_event_paranoid" = 2; "-kernel.kexec_load_disabled" = 1;
          "net.core.bpf_jit_harden" = 2; "net.ipv4.conf.all.rp_filter" = 1;
          "-vm.unprivileged_userfaultfd" = 0;
        };

        networking = {
          hostName        = "kikko-${name}";
          useDHCP         = !app.offline;
          enableIPv6      = !cfg.disableIpv6;
          firewall.enable = true;
        };

        boot.kernelPackages = lib.mkDefault gPkgs.linuxPackages_6_18;
        boot.initrd.systemd = {
          enable          = true;
          emergencyAccess = false;
          services.kikko-app-rw-store = {
            description = "Prepare root-owned overlayfs upper/work directories for App VM /nix/store";
            wantedBy    = [ "sysroot-nix-store.mount" ];
            before      = [ "sysroot-nix-store.mount" ];
            requires    = [ "sysroot.mount" ] ++ lib.optional app.ephemeral "sysroot-nix-.rw\\x2dstore.mount";
            after       = [ "sysroot.mount" ] ++ lib.optional app.ephemeral "sysroot-nix-.rw\\x2dstore.mount";
            unitConfig.DefaultDependencies = false;
            serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
            script = "mkdir -p /sysroot/nix/.rw-store/upper /sysroot/nix/.rw-store/work && chmod 0755 /sysroot/nix /sysroot/nix/.rw-store /sysroot/nix/.rw-store/upper /sysroot/nix/.rw-store/work";
          };
        };
        boot.initrd.kernelModules = lib.mkForce (
          [ "virtio_blk" "virtio_pci" "virtio_console" "virtio_rng" "vmw_vsock_virtio_transport" "ext4" "squashfs" "overlay" ]
          ++ lib.optionals hasShare [ "fuse" "virtiofs" ]
        );
        boot.kernelModules = lib.optional app.fido2 "uhid";

        virtualisation = {
          useNixStoreImage  = false;
          writableStore     = true;
          mountHostNixStore = false;
          fileSystems       = lib.mkForce {};
          graphics          = false;
        };

        fileSystems = lib.mkVMOverride ({
          "/" =
            if app.ephemeral then
              { device = "tmpfs"; fsType = "tmpfs"; options = [ "mode=0755" "size=50%" ]; neededForBoot = true; }
            else
              { device = "/dev/disk/by-label/nixos"; fsType = "ext4"; neededForBoot = true; };
          "/nix/store" = {
            overlay = { lowerdir = [ "/nix/.ro-store" ]; upperdir = "/nix/.rw-store/upper"; workdir = "/nix/.rw-store/work"; };
            neededForBoot = true;
          };
          "/nix/.ro-store" = {
            device = "/dev/disk/by-id/virtio-kikko-ro-store"; fsType = "squashfs"; options = [ "ro" ]; noCheck = true; neededForBoot = true;
          };
        } // lib.optionalAttrs app.ephemeral {
          "/nix/.rw-store" = { device = "tmpfs"; fsType = "tmpfs"; options = [ "mode=0755" "size=25%" ]; neededForBoot = true; };
        } // lib.optionalAttrs hasShare {
          "/home/${app.guestUser}/workspace" = { device = "workspace"; fsType = "virtiofs"; options = [ "nofail" "nodev" "nosuid" ] ++ lib.optional app.sharedDirReadOnly "ro"; };
        });

        users.groups = lib.optionalAttrs app.fido2 { fido = {}; kikko-uhid = {}; };
        users.users = {
          root.hashedPassword = "!";
          ${app.guestUser} = {
            isNormalUser = true;
            uid          = 1000;
            extraGroups  = lib.optional app.fido2 "fido";
          };
        } // lib.optionalAttrs app.fido2 {
          # Isolate `/dev/uhid` inside a dedicated system user so the Guest browser/app
          # user only accesses `/dev/hidraw*` and cannot inject raw kernel HID descriptors.
          kikko-uhid = { isSystemUser = true; group = "kikko-uhid"; };
        };
        services.udev.extraRules = lib.mkIf app.fido2 ''
          KERNEL=="uhid", GROUP="kikko-uhid", MODE="0660", OPTIONS+="static_node=uhid"
          KERNEL=="hidraw*", SUBSYSTEM=="hidraw", GROUP="fido", MODE="0660"
        '';
        systemd.tmpfiles.rules = [ "d /home/${app.guestUser} 0700 ${app.guestUser} users -" ];

        fonts = {
          packages = [ gPkgs.ibm-plex gPkgs.jetbrains-mono gPkgs.noto-fonts-color-emoji ];
          fontconfig.defaultFonts = {
            sansSerif = [ "IBM Plex Sans" "Noto Color Emoji" ];
            serif     = [ "IBM Plex Serif" "Noto Color Emoji" ];
            monospace = [ "JetBrains Mono" "IBM Plex Mono" "Noto Color Emoji" ];
            emoji     = [ "Noto Color Emoji" ];
          };
        };
        environment.etc."kikko/guest-broker.json" = {
          mode = "0644";
          text = builtins.toJSON {
            schemaVersion    = 1;
            devUser          = app.guestUser;
            isAppVm          = true;
            isCrosvmGpu      = false;
            appCommand       = app.command;
            vmName           = name;
            brokerVsockPort  = app.urlPort;
            defaultClipPort  = app.clipPort;
            defaultVsockPort = app.waylandPort;
            defaultAudioPort = app.audioPort;
            enableClipboard  = true;
            bins = {
              wlCopy  = "${gPkgs.wl-clipboard}/bin/wl-copy";
              wlPaste = "${gPkgs.wl-clipboard}/bin/wl-paste";
              waypipe = "${gPkgs.waypipe}/bin/waypipe";
              sleep   = "${gPkgs.coreutils}/bin/sleep";
              sh      = "${gPkgs.bash}/bin/bash";
            };
          } + "\n";
        };

        systemd.services = {
          kikko-guest-clip = {
            description = "Kikko Guest Control, App Launch & Clipboard AF_VSOCK Daemon";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "local-fs.target" ];
            serviceConfig = {
              Type = "simple"; User = app.guestUser; Group = "users";
              RuntimeDirectory = [ "kikko-clip" "kikko-wayland" ]; RuntimeDirectoryMode = "0700"; RuntimeDirectoryPreserve = "yes";
              NoNewPrivileges = true; ExecStart = "${guestIpcBin} --mode=clip-daemon"; Restart = "always"; RestartSec = 1;
              Environment = wlEnv;
            };
          };
          kikko-app-autostart = lib.mkIf app.autoStart {
            description = "Launch ${name} GUI over waypipe --vsock";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "kikko-guest-clip.service" ]
              ++ lib.optional (!app.offline) "network.target"
              ++ lib.optional app.audio "kikko-guest-audio.service"
              ++ lib.optional app.fido2 "kikko-guest-fido2.service";
            unitConfig.StartLimitIntervalSec = 0;
            path        = [ "/run/current-system/sw" ];
            serviceConfig = {
              Type = "simple"; User = app.guestUser; Group = "users"; WorkingDirectory = "/home/${app.guestUser}";
              RuntimeDirectory = "kikko-wayland"; RuntimeDirectoryMode = "0700"; RuntimeDirectoryPreserve = "yes";
              NoNewPrivileges = true; Restart = "on-failure"; RestartSec = 2;
              Environment = [ "XDG_RUNTIME_DIR=/run/kikko-wayland" "WAYLAND_DISPLAY=wayland-0" ] ++ wlEnv;
            };
            script = ''
              set -euo pipefail
              # Coordinate with kikko-guest-ipc's `.waypipe.lock` + `.waypipe.pid` so
              # subsequent `LAUNCH` requests reuse this running waypipe instead of unlinking it.
              exec 9>/run/kikko-wayland/.waypipe.lock
              ${gPkgs.util-linux}/bin/flock 9
              ${gPkgs.coreutils}/bin/rm -f /run/kikko-wayland/wayland-0
              printf '%s\n' "$$" > /run/kikko-wayland/.waypipe.pid
              exec 9>&-
              exec ${gPkgs.waypipe}/bin/waypipe --no-gpu --vsock -s "2:${toString app.waylandPort}" --display wayland-0 server -- ${gPkgs.bash}/bin/bash -lc ${lib.escapeShellArg app.command}
            '';
          };
          kikko-guest-audio = lib.mkIf app.audio {
            description = "Kikko Guest PipeWire-Pulse AF_VSOCK Proxy";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "local-fs.target" ];
            serviceConfig = {
              Type = "simple"; User = app.guestUser; Group = "users";
              RuntimeDirectory = "kikko-audio"; RuntimeDirectoryMode = "0700";
              NoNewPrivileges = true; ExecStart = "${guestIpcBin} --mode=audio-proxy"; Restart = "always"; RestartSec = 1;
            };
          };
          kikko-guest-fido2 = lib.mkIf app.fido2 {
            description = "Kikko Guest Virtual CTAPHID/FIDO2 UHID Client";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "systemd-udevd.service" "systemd-modules-load.service" ];
            serviceConfig = {
              Type = "simple"; User = "kikko-uhid"; Group = "kikko-uhid";
              NoNewPrivileges = true; ExecStart = "${fido2GuestBin} ${toString app.fido2Port}"; Restart = "always"; RestartSec = 1;
            };
          };
        };

        environment.systemPackages = [
          gPkgs.adwaita-icon-theme
          gPkgs.waypipe
          gPkgs.wl-clipboard
          guestIpcShims
        ] ++ lib.optional app.fido2 fido2GuestPkg ++ (app.packages gPkgs);

        system.stateVersion = defaults.guestStateVersion;
      });
      guestToplevel = guestNixos.config.system.build.toplevel;
      guestStoreImg = gPkgs.callPackage "${modulesPath}/../lib/make-squashfs.nix" {
        storeContents = [ guestToplevel ];
        comp          = "zstd -Xcompression-level 3";
      };
    in
    {
      guestConfig = guestNixos.config;
      inherit guestToplevel guestStoreImg;
    };

  builtApps = lib.mapAttrs buildAppGuest cfg.apps;

  mkVmRunner = name: app:
    let
      built    = builtApps.${name};
      vmKey         = "app-${name}";
      hasShare      = app.sharedDir != null;
      useUserVsock  = cfg.vsockBackend == "vhost-user";
      hasSharedMem  = hasShare || useUserVsock;
      vfsSock       = "/run/kikko-vfs-${vmKey}/workspace.sock";
      netSock       = "/run/kikko-net-${vmKey}/passt.sock";
      vsockVhost    = "/run/kikko-vsock-${vmKey}/vhost.sock";
      diskImg       = "${isoCfg.stateDir}/${vmKey}/root.ext4.img";
      cmdline       = lib.concatStringsSep " " ([
        "root=fstab"
        "init=${built.guestToplevel}/init"
        "console=${guestTty}"
        "vsyscall=none"
        "slab_nomerge"
        "init_on_alloc=1"
        "lockdown=integrity"
        "kikko.vsock_port=${toString app.waylandPort}"
        "kikko.audio_port=${toString app.audioPort}"
        "kikko.fido2_port=${toString app.fido2Port}"
        "kikko.clip_port=${toString app.clipPort}"
      ] ++ lib.optional cfg.disableIpv6 "ipv6.disable=1");
      qemuArgs = [
        qemuBin
        "-name" "kikko-${vmKey}"
        "-machine" (if hasSharedMem then "${baseMach},memory-backend=mem" else baseMach)
        "-cpu" "host"
        "-m" (toString app.memoryMiB)
        "-smp" (toString app.vcpus)
        "-nographic"
        "-nodefaults"
        "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
        "-kernel" "${built.guestToplevel}/kernel"
        "-initrd" "${built.guestToplevel}/initrd"
        "-append" cmdline
        "-serial" "stdio"
        "-drive" "file=${built.guestStoreImg},if=none,id=drv_store,format=raw,readonly=on"
        "-device" "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store"
        "-device" "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on"
      ] ++ lib.optionals hasSharedMem [
        "-object" "memory-backend-memfd,id=mem,size=${toString app.memoryMiB}M,share=on"
      ] ++ lib.optionals useUserVsock [
        "-chardev" "socket,id=vsock0,path=${vsockVhost}"
        "-device" "vhost-user-vsock-pci,chardev=vsock0"
      ] ++ lib.optionals (!useUserVsock) [
        "-device" "vhost-vsock-pci,guest-cid=${toString app.cid}"
      ] ++ lib.optionals (!app.ephemeral) [
        "-drive" "file=${diskImg},if=none,id=drv_root,format=raw,cache=writeback,discard=unmap"
        "-device" "virtio-blk-pci,drive=drv_root"
      ] ++ lib.optionals hasShare [
        "-chardev" "socket,id=vfs0,path=${vfsSock}"
        "-device" "vhost-user-fs-pci,chardev=vfs0,tag=workspace"
      ] ++ lib.optionals (!app.offline) [
        "-netdev" "stream,id=net0,server=off,addr.type=unix,addr.path=${netSock}"
        "-device" "virtio-net-pci,netdev=net0"
      ];
    in
    pkgs.writeShellScript "kikko-app-vm-run-${name}" ''
      set -euo pipefail
      ${lib.optionalString (!app.ephemeral) ''
        DISK=${lib.escapeShellArg diskImg}
        if [ ! -f "$DISK" ]; then
          TMP_DISK="$(${pkgs.coreutils}/bin/mktemp "''${DISK}.tmp.XXXXXX")"
          trap '${pkgs.coreutils}/bin/rm -f "$TMP_DISK"' EXIT INT TERM
          ${pkgs.coreutils}/bin/truncate -s ${toString app.diskSizeGiB}G "$TMP_DISK"
          ${pkgs.e2fsprogs}/bin/mkfs.ext4 -q -F -L nixos -E root_owner=0:0,root_perms=0755 "$TMP_DISK"
          ${pkgs.coreutils}/bin/mv -f "$TMP_DISK" "$DISK"
          trap - EXIT INT TERM
        fi
      ''}
      ${lib.optionalString useUserVsock ''
        [ -S ${lib.escapeShellArg vsockVhost} ] || { echo "kikko-app-vm-run-${name}: missing vhost-vsock socket ${vsockVhost}" >&2; exit 1; }
      ''}
      ${lib.optionalString hasShare ''
        [ -S ${lib.escapeShellArg vfsSock} ] || { echo "kikko-app-vm-run-${name}: missing virtiofs socket ${vfsSock}" >&2; exit 1; }
      ''}
      ${lib.optionalString (!app.offline) ''
        [ -S ${lib.escapeShellArg netSock} ] || { echo "kikko-app-vm-run-${name}: missing passt socket ${netSock}" >&2; exit 1; }
      ''}
      exec ${lib.escapeShellArgs qemuArgs}
    '';

  useDoas      = config.security.doas.enable;
  privBin      = if useDoas then "/run/wrappers/bin/doas" else "/run/wrappers/bin/sudo";
  guiBridgeBin = config.kikko.bricks.vmGuiWayland.guiBridgeBin;
  vsockGateBin = "${config.kikko.bricks.vmGuiWayland.packages.vsockGate}/bin/kikko-vsock-gate";

  appLaunchCli = pkgs.writeShellScriptBin "kikko-app-launch" ''
    set -euo pipefail
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
      echo "Usage: kikko-app-launch <app-name> [start|stop|restart|status]" >&2
      exit 1
    fi
    NAME="$1"
    ACTION="''${2:-start}"
    case "$NAME" in
      ""|*[!A-Za-z0-9._-]*)
        echo "kikko-app-launch: invalid app name '$NAME'" >&2
        exit 1
        ;;
    esac
    UNIT="kikko-vm-app-''${NAME}.service"
    case "$ACTION" in
      start)
        ${guiBridgeBin} start "$NAME"
        if ${pkgs.systemd}/bin/systemctl is-active --quiet "$UNIT"; then
          CID=""
          PORT=""
          UDS="-"
          if [ -r /etc/kikko/gui-bridges.tsv ]; then
            while IFS=$'\t' read -r col_name col_cid col_port col_uds _; do
              if [ "$col_name" = "$NAME" ]; then
                CID="$col_cid"
                PORT="$col_port"
                UDS="''${col_uds:--}"
                break
              fi
            done < /etc/kikko/gui-bridges.tsv
          fi
          if [ -z "$CID" ] || [ -z "$PORT" ]; then
            echo "kikko-app-launch: $UNIT is active but '$NAME' is missing from /etc/kikko/gui-bridges.tsv" >&2
            exit 1
          fi
          RESP=""
          gate_rc=0
          if [ "$UDS" != "-" ] && [ -n "$UDS" ]; then
            RESP="$(printf 'LAUNCH\n' | ${vsockGateBin} --ch-connect "$UDS" "$PORT" --timeout-ms 10000 --max-bytes 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
          else
            RESP="$(printf 'LAUNCH\n' | ${vsockGateBin} --connect "$CID" "$PORT" --timeout-ms 10000 --max-bytes 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
          fi
          if [ "$gate_rc" -eq 0 ] && [ "$RESP" = "OK" ]; then
            exit 0
          fi
          echo "kikko-app-launch: $UNIT is active, but Guest LAUNCH IPC failed (exit=$gate_rc resp='$RESP')" >&2
          exit 1
        fi
        ${pkgs.libnotify}/bin/notify-send "Kikko App VM" "Starting [''${NAME}]..." >/dev/null 2>&1 || true
        exec ${privBin} ${pkgs.systemd}/bin/systemctl start "$UNIT"
        ;;
      restart)
        ${guiBridgeBin} restart "$NAME"
        ${pkgs.libnotify}/bin/notify-send "Kikko App VM" "Restarting [''${NAME}]..." >/dev/null 2>&1 || true
        exec ${privBin} ${pkgs.systemd}/bin/systemctl restart "$UNIT"
        ;;
      stop)
        vm_rc=0
        br_rc=0
        ${privBin} ${pkgs.systemd}/bin/systemctl stop "$UNIT" || vm_rc=$?
        ${guiBridgeBin} stop "$NAME" || br_rc=$?
        if [ "$vm_rc" -ne 0 ]; then exit "$vm_rc"; fi
        exit "$br_rc"
        ;;
      status)
        br_rc=0
        vm_rc=0
        ${guiBridgeBin} status "$NAME" || br_rc=$?
        ${pkgs.systemd}/bin/systemctl status "$UNIT" || vm_rc=$?
        if [ "$vm_rc" -ne 0 ]; then exit "$vm_rc"; fi
        exit "$br_rc"
        ;;
      *)
        echo "kikko-app-launch: unknown action '$ACTION'" >&2
        exit 1
        ;;
    esac
  '';

  desktopItems = lib.mapAttrsToList (name: app:
    pkgs.makeDesktopItem {
      name        = "kikko-app-${name}";
      desktopName = app.desktopName;
      exec        = "${appLaunchCli}/bin/kikko-app-launch ${name}";
      terminal    = false;
      categories  = [ "System" "Utility" ];
    }
  ) cfg.apps;
in
{
  imports = [
    ./vm-isolated-host.nix
    ./vm-gui-wayland.nix
  ];

  options.kikko.bricks.vmAppGuests = {
    enable                  = mkOpt lib.types.bool defaults.enable "Enable declarative NixOS GUI App VMs over isolated vsock.";
    users                   = mkOpt (lib.types.listOf lib.types.str) defaults.users "Desktop users permitted to start/stop declared App VMs without Polkit (narrow `runAs = root` sudo/doas rules).";
    vsockBackend            = mkOpt (lib.types.enum [ "vhost-user" "kernel" ]) defaults.vsockBackend "Vsock isolation backend (`vhost-user` eliminates `/dev/vhost-vsock`; `kernel` uses legacy shared device).";
    disableIpv6             = mkOpt lib.types.bool defaults.disableIpv6 "Disable IPv6 inside Guest App VMs.";
    allowUnprivilegedLaunch = mkOpt lib.types.bool defaults.allowUnprivilegedLaunch "Grant `users` least-privilege passwordless `systemctl start/stop/restart` strictly for declared `kikko-vm-app-*.service` units.";
    packages = {
      guestIpc   = mkOpt lib.types.package (pkgs.kikko-guest-ipc or localIpc.kikko-guest-ipc) "Static-PIE `kikko-guest-ipc` package installed inside App VM Guests.";
      fido2Guest = mkOpt lib.types.package (pkgs.kikko-fido2-guest or localIpc.kikko-fido2-guest) "Static-PIE `kikko-fido2-guest` package installed inside FIDO2-enabled App VM Guests.";
    };
    apps = mkOpt (lib.types.attrsOf appSubmodule) {} "Declarative GUI App VMs to synthesize and isolate on this Host.";
    builtApps = lib.mkOption {
      type        = lib.types.attrsOf lib.types.raw;
      readOnly    = true;
      internal    = true;
      default     = if cfg.enable then builtApps else {};
      description = "Evaluated Guest NixOS configs, toplevels, and SquashFS store images keyed by App name.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.all (n: builtins.match "[A-Za-z0-9._-]+" n != null) (builtins.attrNames cfg.apps);
        message   = "kikko.bricks.vmAppGuests.apps: App VM names must match [A-Za-z0-9._-]+.";
      }
      {
        assertion = builtins.all (a: a.cid >= 3 && a.cid <= 999) appList;
        message   = "kikko.bricks.vmAppGuests.apps: Guest AF_VSOCK CID must be in 3..999.";
      }
      {
        assertion = builtins.all (a: !a.allowUnfree || a.allowUnfreePackages != []) appList;
        message   = "kikko.bricks.vmAppGuests.apps: allowUnfree = true requires explicit allowUnfreePackages (blanket allowUnfree is forbidden).";
      }
      {
        assertion = builtins.all (a: a.allowUnfree || a.allowUnfreePackages == []) appList;
        message   = "kikko.bricks.vmAppGuests.apps: allowUnfreePackages must be empty when allowUnfree = false.";
      }
    ];

    kikko.bricks.vmIsolatedHost = {
      vsockBackend = lib.mkDefault cfg.vsockBackend;
      bridgeUsers  = lib.mkIf (cfg.vsockBackend == "vhost-user") cfg.users;
      disableIpv6  = lib.mkDefault cfg.disableIpv6;
      vms = lib.mapAttrs' (name: app:
        lib.nameValuePair "app-${name}" {
          uid               = app.uid;
          cid               = app.cid;
          memoryMiB         = app.memoryMiB;
          vcpus             = app.vcpus;
          sharedDir         = app.sharedDir;
          sharedDirReadOnly = app.sharedDirReadOnly;
          offline           = app.offline;
          enablePasst       = !app.offline;
          execStart         = mkVmRunner name app;
        }
      ) cfg.apps;
    };

    kikko.bricks.vmGuiWayland = {
      users = cfg.users;
      vms = lib.mapAttrs (name: app: {
        cid           = app.cid;
        vsockUds      = if cfg.vsockBackend == "vhost-user" then "/run/kikko-vsock-bridge-app-${name}/vsock.sock" else null;
        peerUid       = app.uid;
        waylandPort   = app.waylandPort;
        clipPort      = app.clipPort;
        clipboardMode = app.clipboardMode;
        titlePrefix   = "[${name}] ";
        audio         = { enable = app.audio; port = app.audioPort; };
        fido2         = { enable = app.fido2; port = app.fido2Port; };
        urlBroker     = { enable = app.urlBroker; port = app.urlPort; openCommand = app.urlOpenCommand; };
      }) cfg.apps;
    };

    security.sudo.extraRules = lib.mkIf (cfg.allowUnprivilegedLaunch && !useDoas && cfg.users != [] && cfg.apps != {}) [
      {
        users    = cfg.users;
        runAs    = "root";
        commands = lib.concatMap (name:
          map (act: {
            command = "${pkgs.systemd}/bin/systemctl ${act} kikko-vm-app-${name}.service";
            options = [ "NOPASSWD" ];
          }) [ "start" "stop" "restart" ]
        ) (builtins.attrNames cfg.apps);
      }
    ];

    security.doas.extraRules = lib.mkIf (cfg.allowUnprivilegedLaunch && useDoas && cfg.users != [] && cfg.apps != {}) (
      lib.concatMap (u:
        lib.concatMap (name:
          map (act: {
            users  = [ u ];
            runAs  = "root";
            noPass = true;
            cmd    = "${pkgs.systemd}/bin/systemctl";
            args   = [ act "kikko-vm-app-${name}.service" ];
          }) [ "start" "stop" "restart" ]
        ) (builtins.attrNames cfg.apps)
      ) cfg.users
    );

    environment.systemPackages = [ appLaunchCli ] ++ desktopItems;
  };
}
