# bricks/vm-app-guests.nix
/**
  Standalone Kikko utility brick: declarative NixOS GUI App VMs over isolated
  per-VM `vhost-user` vsock (`waypipe --no-gpu` + `kikko-wayland-relay` +
  `kikko-vsock-gate` + Guest-local `wayland-clip-proxy` under `clipboardMode =
  "explicit"` + optional PipeWire audio and `kikko-fido2-broker`), with explicit
  per-Guest `allowUnfreePackages` allowlists so proprietary apps stay isolated
  in KVM Guests while the Host remains 100% free software.

  Composes directly on top of `./vm-isolated-host.nix` and `./vm-gui-wayland.nix`,
  building each Guest from standard `nixpkgs` (`guestPkgs.nixos` + immutable
  zstd SquashFS store + volatile `tmpfs` `/nix/.rw-store`), stripping
  `nix-daemon`, `qemu-guest-agent`, `sudo`, and coredumps inside Guests,
  supporting both `x86_64-linux` and `aarch64-linux`, and pinning `runAs = "root"`
  on Host `sudo`/`sudo-rs`/`doas` launch rules.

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
    defaultClipboardMode    = "explicit";   # "explicit" (Host --no-clipboard + Guest-local clip proxy) | "shared"
    guestStateVersion       = "26.05";      # NixOS stateVersion inside synthesized App VM Guests
  };
  # --- /config.h ---

  cfg             = config.kikko.bricks.vmAppGuests;
  isoCfg          = config.kikko.bricks.vmIsolatedHost;
  effVsockBackend = isoCfg.vsockBackend;
  mkOpt           = type: default: description: lib.mkOption { inherit type default description; };
  hostPlat        = pkgs.stdenv.hostPlatform;
  qemuBin         = "${isoCfg.qemuPackage}/bin/qemu-system-${hostPlat.qemuArch}";
  baseMach        = if hostPlat.isAarch64 then "virt,gic-version=max,accel=kvm" else "q35,accel=kvm";
  guestTty        = if hostPlat.isAarch64 then "ttyAMA0" else "ttyS0";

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
      uid                 = lib.mkOption { type = lib.types.int; description = "Static Host UID/GID (`>= 10000`)."; };
      cid                 = lib.mkOption { type = lib.types.int; description = "Unique Guest `AF_VSOCK` CID (`3..999`)."; };
      command             = lib.mkOption { type = lib.types.str; description = "GUI command executed inside the Guest."; };
      desktopName         = mkOpt lib.types.str "${name} (App VM)" "Launcher label.";
      packages            = mkOpt (lib.types.functionTo (lib.types.listOf lib.types.package)) (_p: []) "`guestPkgs -> [Package]` for this Guest.";
      allowUnfree         = mkOpt lib.types.bool false "Enable per-Guest `allowUnfreePackages` allowlist.";
      allowUnfreePackages = mkOpt (lib.types.listOf lib.types.str) [] "Unfree Nixpkgs names (`lib.getName`) allowed in this Guest.";
      memoryMiB           = mkOpt lib.types.int defaults.defaultMemoryMiB "Guest RAM in MiB.";
      vcpus               = mkOpt lib.types.int defaults.defaultVcpus "Guest vCPUs.";
      diskSizeGiB         = mkOpt lib.types.int defaults.defaultDiskSizeGiB "Sparse ext4 root size in GiB.";
      ephemeral           = mkOpt lib.types.bool false "RAM `tmpfs` DispVM rootfs (`false` persists `/home` on ext4 while keeping `/nix/.rw-store` volatile).";
      sharedDir                = mkOpt (lib.types.nullOr lib.types.str) null "Optional read-only Host dir exported to `/home/<guestUser>/workspace` (writable `/home/*` is structurally forbidden).";
      sharedDirReadOnly        = mkOpt lib.types.bool true "Mount `sharedDir` read-only (`BindReadOnlyPaths` + `--readonly`) to make Guest workspace poisoning impossible.";
      allowUnsafeWritableShare = mkOpt lib.types.bool false "Explicit opt-in for non-`/home` writable dropbox strictly under `/var/lib/kikko-shares/<name>`.";
      offline                  = mkOpt lib.types.bool false "Disable Guest NIC (`IPAddressDeny=any` + `~@mount`).";
      patchAirlock             = mkOpt lib.types.bool true "Expose read-only Guest patch & `git-upload-pack` export listener on `patchPort` (`9500 + cid`).";
      clipboardMode            = mkOpt (lib.types.enum [ "explicit" "shared" ]) defaults.defaultClipboardMode "`explicit` isolates Host clipboard while enabling Guest-local `wayland-clip-proxy`.";
      borderColor              = mkOpt (lib.types.nullOr lib.types.str) null "Optional Hyprland 0.55+ `border_color` rule for this App VM.";
      audio                    = mkOpt lib.types.bool false "Forward user-session PipeWire-Pulse audio.";
      fido2                    = mkOpt lib.types.bool false "Forward mediated CTAPHID/FIDO2 security keys (`uhid`).";
      fido2AllowedRpIds        = mkOpt (lib.types.listOf lib.types.str) [] "Optional Host-sealed per-VM FIDO2 RP-ID allowlist enforced in dom0 `kikko-fido2-broker`.";
      fido2SakFile             = mkOpt (lib.types.nullOr lib.types.str) null "Optional Host SAK timestamp file required before FIDO2 ceremonies.";
      urlBroker                = mkOpt lib.types.bool false "Forward `xdg-open` URLs to Host approval gate.";
      urlOpenCommand           = mkOpt lib.types.str "" "Optional Host command passed approved URL as `$1`.";
      autoStart                = mkOpt lib.types.bool true "Autostart `command` over `waypipe` on boot.";
      guestUser                = mkOpt lib.types.str defaults.defaultGuestUser "Unprivileged Guest POSIX username.";
      waylandPort              = mkOpt lib.types.int (5000 + config.cid) "Host port for `waypipe`.";
      audioPort                = mkOpt lib.types.int (6000 + config.cid) "Host port for audio.";
      fido2Port                = mkOpt lib.types.int (7000 + config.cid) "Host port for FIDO2.";
      clipPort                 = mkOpt lib.types.int (8000 + config.cid) "Guest port for clip/launch daemon.";
      urlPort                  = mkOpt lib.types.int (9000 + config.cid) "Host port for URL gate.";
      patchPort                = mkOpt lib.types.int (9500 + config.cid) "Guest port for pure-data patch/git-upload-pack airlock.";
      extraGuestModules   = mkOpt (lib.types.listOf lib.types.deferredModule) [] "Extra Guest NixOS modules.";
    };
  });

  appList       = lib.mapAttrsToList (name: app: app // { inherit name; }) cfg.apps;
  uniqUsers     = lib.unique cfg.users;
  guestIpcPkg   = cfg.packages.guestIpc;
  fido2GuestPkg = cfg.packages.fido2Guest;
  guestIpcBin   = "${guestIpcPkg}/bin/kikko-guest-ipc";
  fido2GuestBin = "${fido2GuestPkg}/bin/kikko-fido2-guest";

  # Memoize scoped unfree nixpkgs evaluations by canonical sorted package allowlist,
  # and evaluate free-only Guests against an explicit `allowUnfree = false` + deny-all
  # `allowUnfreePredicate` instance whenever the Host has ANY unfree/insecure policy.
  hostAllowsUnfree =
    (pkgs.config.allowUnfree or false) == true
    || (pkgs.config ? allowUnfreePredicate)
    || ((pkgs.config.permittedInsecurePackages or []) != [])
    || ((pkgs.config.allowBroken or false) == true);
  freeGuestPkgs =
    if hostAllowsUnfree then
      import pkgs.path {
        system   = hostPlat.system;
        overlays = pkgs.overlays;
        config   = {
          allowUnfree               = false;
          allowUnfreePredicate      = _: false;
          permittedInsecurePackages = [];
          allowBroken               = false;
        };
      }
    else
      pkgs;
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
          freeGuestPkgs;
      hasShare   = app.sharedDir != null;
      isExplicit = app.clipboardMode == "explicit";
      wpDisplay  = if isExplicit then "wayland-upstream" else "wayland-0";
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
      waitGuestSock = sock: ''
        for ((i = 0; i < 100; i++)); do
          [ -S ${lib.escapeShellArg sock} ] && break
          ${gPkgs.coreutils}/bin/sleep 0.05
        done
        [ -S ${lib.escapeShellArg sock} ]
      '';
      guestNixos = gPkgs.nixos ({ lib, modulesPath, ... }: {
        imports = [ "${modulesPath}/virtualisation/qemu-vm.nix" ] ++ app.extraGuestModules;

        # Strip unnecessary Guest root daemons, setuid sudo, coredumps, mutable users, and empty-password login.
        nix.enable                                    = false;
        services.qemuGuest.enable                     = lib.mkForce false;
        security.polkit.enable                        = lib.mkForce false;
        security.sudo.enable                          = lib.mkForce false;
        security.lsm                                  = [ "lockdown" "integrity" ];
        security.pam.services.login.allowNullPassword = lib.mkForce false;
        systemd.coredump.enable                       = false;
        users.mutableUsers                            = false;
        users.allowNoPasswordLogin                    = true;

        boot.kernel.sysctl = {
          "dev.tty.ldisc_autoload"           = 0;
          "fs.suid_dumpable"                 = 0;
          "fs.protected_hardlinks"           = 1;
          "fs.protected_symlinks"            = 1;
          "fs.protected_fifos"               = 2;
          "fs.protected_regular"             = 2;
          "kernel.kptr_restrict"             = 2;
          "kernel.dmesg_restrict"            = 1;
          "-kernel.sysrq"                    = 0;
          "kernel.yama.ptrace_scope"         = 1;
          "kernel.unprivileged_bpf_disabled" = 1;
          "-kernel.perf_event_paranoid"      = 2;
          "-kernel.kexec_load_disabled"      = 1;
          "net.core.bpf_jit_harden"          = 2;
          "net.ipv4.conf.all.rp_filter"      = 1;
          "-vm.unprivileged_userfaultfd"     = 0;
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
            description = "Prepare volatile overlayfs upper/work directories for App VM /nix/store";
            wantedBy    = [ "sysroot-nix-store.mount" ];
            before      = [ "sysroot-nix-store.mount" ];
            requires    = [ "sysroot.mount" "sysroot-nix-.rw\\x2dstore.mount" ];
            after       = [ "sysroot.mount" "sysroot-nix-.rw\\x2dstore.mount" ];
            unitConfig.DefaultDependencies = false;
            serviceConfig = {
              Type            = "oneshot";
              RemainAfterExit = true;
            };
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
            overlay = {
              lowerdir = [ "/nix/.ro-store" ];
              upperdir = "/nix/.rw-store/upper";
              workdir  = "/nix/.rw-store/work";
            };
            neededForBoot = true;
          };
          "/nix/.ro-store" = {
            device        = "/dev/disk/by-id/virtio-kikko-ro-store";
            fsType        = "squashfs";
            options       = [ "ro" ];
            noCheck       = true;
            neededForBoot = true;
          };
          # Always keep `/nix/.rw-store` on volatile `tmpfs` (even on persistent ext4 App VMs)
          # so a compromised Guest cannot poison `/nix/store` across reboots.
          "/nix/.rw-store" = {
            device        = "tmpfs";
            fsType        = "tmpfs";
            options       = [ "mode=0755" "size=25%" ];
            neededForBoot = true;
          };
        } // lib.optionalAttrs hasShare {
          "/home/${app.guestUser}/workspace" = {
            device  = "workspace";
            fsType  = "virtiofs";
            options = [ "nofail" "nodev" "nosuid" ] ++ lib.optional app.sharedDirReadOnly "ro";
          };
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
            defaultAudioPort        = app.audioPort;
            enableClipboard         = true;
            waypipeManagedBySystemd = true;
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
          # Persistent decoupled waypipe server: closing the main GUI window never tears down
          # `waypipe` or breaks `kikko-gui-clip` / subsequent `LAUNCH` re-opens.
          kikko-guest-waypipe = {
            description = "Kikko Guest Persistent waypipe Server (${wpDisplay})";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "local-fs.target" ];
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type                     = "simple";
              User                     = app.guestUser;
              Group                    = "users";
              RuntimeDirectory         = "kikko-wayland";
              RuntimeDirectoryMode     = "0700";
              RuntimeDirectoryPreserve = "yes";
              NoNewPrivileges          = true;
              Restart                  = "always";
              RestartSec               = 1;
              Environment              = [ "XDG_RUNTIME_DIR=/run/kikko-wayland" ];
              ExecStartPre             = "-${gPkgs.coreutils}/bin/rm -f /run/kikko-wayland/${wpDisplay}";
              ExecStart                = lib.escapeShellArgs [
                "${gPkgs.waypipe}/bin/waypipe"
                "--no-gpu"
                "--vsock"
                "-s" "2:${toString app.waylandPort}"
                "--display" wpDisplay
                "server" "--"
                "${gPkgs.coreutils}/bin/sleep" "infinity"
              ];
              ExecStopPost             = "-${gPkgs.coreutils}/bin/rm -f /run/kikko-wayland/${wpDisplay}";
            };
          };

          # Under `clipboardMode = "explicit"`, Host `kikko-wayland-relay --no-clipboard`
          # strips Host clipboard completely; this Guest-local virtualizer provides intra-VM
          # `wl_data_device_manager` + `ext/zwlr_data_control_manager_v1` so Ctrl+C/Ctrl+V
          # and `kikko-gui-clip push/pull` work cleanly with zero Host clipboard exposure.
          kikko-guest-wayland-clip = lib.mkIf isExplicit {
            description = "Kikko Guest-Local Wayland Clipboard Proxy (wayland-0 -> wayland-upstream)";
            wantedBy    = [ "multi-user.target" ];
            requires    = [ "kikko-guest-waypipe.service" ];
            after       = [ "kikko-guest-waypipe.service" ];
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type                     = "simple";
              User                     = app.guestUser;
              Group                    = "users";
              RuntimeDirectory         = "kikko-wayland";
              RuntimeDirectoryMode     = "0700";
              RuntimeDirectoryPreserve = "yes";
              NoNewPrivileges          = true;
              Restart                  = "always";
              RestartSec               = 1;
            };
            script = ''
              set -euo pipefail
              ${waitGuestSock "/run/kikko-wayland/wayland-upstream"}
              exec ${guestIpcBin} --mode=wayland-clip-proxy /run/kikko-wayland/wayland-0 /run/kikko-wayland/wayland-upstream
            '';
          };

          kikko-guest-clip = {
            description = "Kikko Guest Control, App Launch & Clipboard AF_VSOCK Daemon";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "kikko-guest-waypipe.service" ]
              ++ lib.optional isExplicit "kikko-guest-wayland-clip.service";
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type                     = "simple";
              User                     = app.guestUser;
              Group                    = "users";
              RuntimeDirectory         = [ "kikko-clip" "kikko-wayland" ];
              RuntimeDirectoryMode     = "0700";
              RuntimeDirectoryPreserve = "yes";
              NoNewPrivileges          = true;
              ExecStart                = "${guestIpcBin} --mode=clip-daemon";
              Restart                  = "always";
              RestartSec               = 1;
              Environment              = wlEnv;
            };
          };

          kikko-app-autostart = lib.mkIf app.autoStart {
            description = "Launch ${name} GUI over decoupled Guest waypipe";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "kikko-guest-waypipe.service" "kikko-guest-clip.service" ]
              ++ lib.optional isExplicit "kikko-guest-wayland-clip.service"
              ++ lib.optional (!app.offline) "network.target"
              ++ lib.optional app.audio "kikko-guest-audio.service"
              ++ lib.optional app.fido2 "kikko-guest-fido2.service";
            unitConfig.StartLimitIntervalSec = 0;
            path        = [ "/run/current-system/sw" ];
            serviceConfig = {
              Type             = "simple";
              User             = app.guestUser;
              Group            = "users";
              WorkingDirectory = "/home/${app.guestUser}";
              NoNewPrivileges  = true;
              Restart          = "on-failure";
              RestartSec       = 2;
              Environment      = [ "XDG_RUNTIME_DIR=/run/kikko-wayland" "WAYLAND_DISPLAY=wayland-0" ] ++ wlEnv;
            };
            script = ''
              set -euo pipefail
              ${waitGuestSock "/run/kikko-wayland/wayland-0"}
              exec ${gPkgs.bash}/bin/bash -lc ${lib.escapeShellArg app.command}
            '';
          };

          kikko-guest-audio = lib.mkIf app.audio {
            description = "Kikko Guest PipeWire-Pulse AF_VSOCK Proxy";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "local-fs.target" ];
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type                 = "simple";
              User                 = app.guestUser;
              Group                = "users";
              RuntimeDirectory     = "kikko-audio";
              RuntimeDirectoryMode = "0700";
              NoNewPrivileges      = true;
              ExecStart            = "${guestIpcBin} --mode=audio-proxy";
              Restart              = "always";
              RestartSec           = 1;
            };
          };

          kikko-guest-fido2 = lib.mkIf app.fido2 {
            description = "Kikko Guest Virtual CTAPHID/FIDO2 UHID Client";
            wantedBy    = [ "multi-user.target" ];
            after       = [ "systemd-udevd.service" "systemd-modules-load.service" ];
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type            = "simple";
              User            = "kikko-uhid";
              Group           = "kikko-uhid";
              NoNewPrivileges = true;
              PrivateTmp      = true;
              ProtectHome     = true;
              ProtectSystem   = "strict";
              ExecStart       = "${fido2GuestBin} ${toString app.fido2Port}";
              Restart         = "always";
              RestartSec      = 1;
            };
          };

          kikko-guest-patch-export = lib.mkIf app.patchAirlock (
            let
              handler = gPkgs.writeShellScript "kikko-guest-patch-handler" ''
                set -euo pipefail
                IFS= read -r LINE || exit 1
                read -r CMD REPO BASE _EXTRA <<< "$LINE"
                case "$REPO" in ""|.|..|*/*|*[!A-Za-z0-9._-]*) exit 1 ;; esac
                DIR="/home/${app.guestUser}/repos/$REPO"
                [ -d "$DIR" ] && [ ! -L "$DIR" ] || exit 1
                case "$CMD" in
                  PATCH)
                    BASE="''${BASE:-HEAD~1}"
                    case "$BASE" in ""|-*|*[!A-Za-z0-9._/~^-]*) exit 1 ;; esac
                    exec ${gPkgs.git}/bin/git -C "$DIR" diff --no-ext-diff --no-textconv --no-renames --no-binary "$BASE..HEAD"
                    ;;
                  UPLOAD_PACK)
                    exec ${gPkgs.git}/bin/git-upload-pack --strict "$DIR"
                    ;;
                  *) exit 1 ;;
                esac
              '';
            in {
              description = "Kikko Guest Read-Only Patch & Git Upload-Pack Airlock";
              wantedBy    = [ "multi-user.target" ];
              after       = [ "local-fs.target" ];
              unitConfig.StartLimitIntervalSec = 0;
              serviceConfig = {
                Type            = "simple";
                User            = app.guestUser;
                Group           = "users";
                NoNewPrivileges = true;
                ProtectSystem   = "strict";
                ExecStart       = "${vsockGateBin} --listen ${toString app.patchPort} 2 --max-children 4 --rate-limit-ms 250 --exec ${handler}";
                Restart         = "always";
                RestartSec      = 2;
              };
            }
          );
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
      built        = builtApps.${name};
      vmKey        = "app-${name}";
      hasShare     = app.sharedDir != null;
      useUserVsock = effVsockBackend == "vhost-user";
      hasSharedMem = hasShare || useUserVsock;
      vfsSock      = "/run/kikko-vfs-${vmKey}/workspace.sock";
      netSock      = "/run/kikko-net-${vmKey}/passt.sock";
      vsockVhost   = "/run/kikko-vsock-${vmKey}/vhost.sock";
      diskImg      = "${isoCfg.stateDir}/${vmKey}/root.ext4.img";
      cmdline      = lib.concatStringsSep " " (lib.unique (
        [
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
        ]
        ++ lib.optional cfg.disableIpv6 "ipv6.disable=1"
        ++ (built.guestConfig.boot.kernelParams or [])
      ));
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
          trap '${pkgs.coreutils}/bin/rm -f "$TMP_DISK"' EXIT
          trap '${pkgs.coreutils}/bin/rm -f "$TMP_DISK"; exit 130' INT
          trap '${pkgs.coreutils}/bin/rm -f "$TMP_DISK"; exit 143' TERM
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
  useSudoRs    = (!useDoas) && (config.security.sudo-rs.enable or false);
  useSudo      = (!useDoas) && (!useSudoRs) && config.security.sudo.enable;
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
      ""|*[!A-Za-z0-9._-]*) echo "kikko-app-launch: invalid app name '$NAME'" >&2; exit 1 ;;
    esac
    UNIT="kikko-vm-app-''${NAME}.service"
    notify_err() {
      echo "kikko-app-launch: $1" >&2
      ${pkgs.libnotify}/bin/notify-send -u critical "Kikko App VM [$NAME]" "$1" >/dev/null 2>&1 || true
    }

    case "$ACTION" in
      start)
        if ! ${guiBridgeBin} start "$NAME"; then
          notify_err "GUI bridge failed to start"
          exit 1
        fi
        if ${pkgs.systemd}/bin/systemctl is-active --quiet "$UNIT"; then
          CID=""; PORT=""; UDS="-"; PEER_UID="-"
          if [ -r /etc/kikko/gui-bridges.tsv ]; then
            while IFS=$'\t' read -r col_name col_cid col_port col_uds col_uid _; do
              if [ "$col_name" = "$NAME" ]; then
                CID="$col_cid"; PORT="$col_port"; UDS="''${col_uds:--}"; PEER_UID="''${col_uid:--}"
                break
              fi
            done < /etc/kikko/gui-bridges.tsv
          fi
          if [ -z "$CID" ] || [ -z "$PORT" ]; then
            notify_err "$UNIT is active but '$NAME' is missing from /etc/kikko/gui-bridges.tsv"
            exit 1
          fi
          RESP=""; gate_rc=0
          # Length-prefixed LAUNCH_LEN 0 avoids SHUT_WR half-close stalls on vhost-device-vsock v0.3.0.
          if [ "$UDS" != "-" ] && [ -n "$UDS" ]; then
            uid_args=()
            [ "$PEER_UID" != "-" ] && [ -n "$PEER_UID" ] && uid_args=(--upstream-uid "$PEER_UID")
            RESP="$(printf 'LAUNCH_LEN 0\n' | ${vsockGateBin} --ch-connect "$UDS" "$PORT" "''${uid_args[@]}" --timeout-ms 10000 --max-bytes 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
          else
            RESP="$(printf 'LAUNCH_LEN 0\n' | ${vsockGateBin} --connect "$CID" "$PORT" --timeout-ms 10000 --max-bytes 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
          fi
          if [ "$gate_rc" -eq 0 ] && [ "$RESP" = "OK" ]; then
            exit 0
          fi
          notify_err "VM is booting or LAUNCH IPC failed (exit=$gate_rc resp='$RESP')"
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
        vm_rc=0; br_rc=0
        ${privBin} ${pkgs.systemd}/bin/systemctl stop "$UNIT" || vm_rc=$?
        ${guiBridgeBin} stop "$NAME" || br_rc=$?
        [ "$vm_rc" -ne 0 ] && exit "$vm_rc"
        exit "$br_rc"
        ;;
      status)
        br_rc=0; vm_rc=0
        ${guiBridgeBin} status "$NAME" || br_rc=$?
        ${pkgs.systemd}/bin/systemctl --no-pager status "$UNIT" || vm_rc=$?
        [ "$vm_rc" -ne 0 ] && exit "$vm_rc"
        exit "$br_rc"
        ;;
      *)
        echo "kikko-app-launch: unknown action '$ACTION'" >&2
        exit 1
        ;;
    esac
  '';

  sudoAppRules = lib.mkAfter [
    {
      users    = uniqUsers;
      runAs    = "root";
      commands = lib.concatMap (name:
        map (act: {
          command = "${pkgs.systemd}/bin/systemctl ${act} kikko-vm-app-${name}.service";
          options = [ "NOPASSWD" ];
        }) [ "start" "stop" "restart" ]
      ) (builtins.attrNames cfg.apps);
    }
  ];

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
      {
        assertion = builtins.all (a: builtins.all (p: builtins.match "[A-Za-z0-9._+-]+" p != null) a.allowUnfreePackages) appList;
        message   = "kikko.bricks.vmAppGuests.apps: allowUnfreePackages entries must match [A-Za-z0-9._+-]+ (no commas/delimiters).";
      }
      {
        assertion = isoCfg.vsockBackend == cfg.vsockBackend;
        message   = "kikko.bricks.vmAppGuests: vsockBackend (${cfg.vsockBackend}) must match kikko.bricks.vmIsolatedHost.vsockBackend (${isoCfg.vsockBackend}).";
      }
      {
        assertion = !(cfg.allowUnprivilegedLaunch && uniqUsers != [] && cfg.apps != {}) || (useDoas || useSudo || useSudoRs);
        message   = "kikko.bricks.vmAppGuests: allowUnprivilegedLaunch = true with users requires security.doas, security.sudo, or security.sudo-rs.";
      }
    ];

    kikko.bricks.vmIsolatedHost = {
      vsockBackend = lib.mkDefault cfg.vsockBackend;
      bridgeUsers  = lib.mkIf (effVsockBackend == "vhost-user") uniqUsers;
      disableIpv6  = lib.mkDefault cfg.disableIpv6;
      vms = lib.mapAttrs' (name: app:
        lib.nameValuePair "app-${name}" {
          uid               = app.uid;
          cid               = app.cid;
          memoryMiB         = app.memoryMiB;
          vcpus             = app.vcpus;
          sharedDir                = app.sharedDir;
          sharedDirReadOnly        = app.sharedDirReadOnly;
          allowUnsafeWritableShare = app.allowUnsafeWritableShare;
          offline                  = app.offline;
          enablePasst              = !app.offline;
          execStart                = mkVmRunner name app;
        }
      ) cfg.apps;
    };

    kikko.bricks.vmGuiWayland = {
      users = uniqUsers;
      vms = lib.mapAttrs (name: app: {
        cid           = app.cid;
        vsockUds      = if effVsockBackend == "vhost-user" then "/run/kikko-vsock-bridge-app-${name}/vsock.sock" else null;
        peerUid       = app.uid;
        peerGroup     = if effVsockBackend == "vhost-user" then "${isoCfg.userPrefix}${toString app.uid}" else null;
        waylandPort   = app.waylandPort;
        clipPort      = app.clipPort;
        clipboardMode = app.clipboardMode;
        titlePrefix   = "[${name}] ";
        borderColor   = app.borderColor;
        audio         = { enable = app.audio; port = app.audioPort; };
        fido2         = { enable = app.fido2; port = app.fido2Port; allowedRpIds = app.fido2AllowedRpIds; sakFile = app.fido2SakFile; };
        urlBroker     = { enable = app.urlBroker; port = app.urlPort; openCommand = app.urlOpenCommand; };
      }) cfg.apps;
    };

    security.sudo.extraRules    = lib.mkIf (cfg.allowUnprivilegedLaunch && useSudo   && uniqUsers != [] && cfg.apps != {}) sudoAppRules;
    security.sudo-rs.extraRules = lib.mkIf (cfg.allowUnprivilegedLaunch && useSudoRs && uniqUsers != [] && cfg.apps != {}) sudoAppRules;
    security.doas.extraRules    = lib.mkIf (cfg.allowUnprivilegedLaunch && useDoas   && uniqUsers != [] && cfg.apps != {}) (
      lib.mkAfter (lib.concatMap (u:
        lib.concatMap (name:
          map (act: {
            users  = [ u ];
            runAs  = "root";
            noPass = true;
            cmd    = "${pkgs.systemd}/bin/systemctl";
            args   = [ act "kikko-vm-app-${name}.service" ];
          }) [ "start" "stop" "restart" ]
        ) (builtins.attrNames cfg.apps)
      ) uniqUsers)
    );

    environment.systemPackages = [ appLaunchCli ] ++ desktopItems;
  };
}
