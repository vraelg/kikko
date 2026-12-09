# bricks/vm-app-guests.nix
/**
  Standalone Kikko utility brick: declarative NixOS GUI App VMs over `AF_VSOCK`
  (`waypipe --vsock` + `kikko-wayland-relay` + `kikko-vsock-gate` + optional
  mediated PipeWire audio and `kikko-fido2-broker`) with per-App scoped
  `allowUnfree` so proprietary apps like Google Antigravity stay isolated in
  their own KVM Guest while the Host remains 100% free software.

  Composes directly on top of `./vm-isolated-host.nix` (static Host UIDs,
  namespace-sandboxed `virtiofsd`, rootless `passt`, `kikko_vm_egress` nftables
  cage, hardened QEMU systemd units) and `./vm-gui-wayland.nix` (CID-pinned
  Host Wayland/clipboard/audio/FIDO2/URL sidecars). Builds each Guest directly
  from standard `nixpkgs` (`guestPkgs.nixos` + immutable zstd SquashFS store).

  Zero custom DSL, zero `specialArgs`, zero Polkit.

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
      uid         = 10200;
      cid         = 200;
      allowUnfree = true; # scoped ONLY to this Guest VM
      sharedDir   = "/home/admin/Projects";
      command     = "antigravity --enable-wayland-ime";
      packages    = p: [ p.antigravity ];
    };
    apps.firefox = {
      uid      = 10201;
      cid      = 201;
      audio    = true;
      fido2    = true;
      command  = "firefox";
      packages = p: [ p.firefox ];
    };
  };
  ```
*/
{ config, lib, pkgs, modulesPath, ... }:
let
  cfg    = config.kikko.bricks.vmAppGuests;
  isoCfg = config.kikko.bricks.vmIsolatedHost;

  hasLocalIpc = builtins.pathExists ../pkgs/ipc-helpers.nix;
  localIpc =
    if hasLocalIpc then
      lib.fix (self: pkgs // (import ../pkgs/ipc-helpers.nix { repoRoot = ./..; } self pkgs))
    else
      {};

  appSubmodule = lib.types.submodule ({ name, config, ... }: {
    options = {
      uid = lib.mkOption {
        type        = lib.types.int;
        description = "Dedicated static Host UID/GID (e.g. `10200`) isolating this App VM.";
      };
      cid = lib.mkOption {
        type        = lib.types.int;
        description = "Unique Guest `AF_VSOCK` CID (`3..999`), used to derive non-colliding default ports.";
      };
      command = lib.mkOption {
        type        = lib.types.str;
        description = "GUI command executed inside the Guest VM over Wayland (e.g. `antigravity --enable-wayland-ime`).";
      };
      desktopName = lib.mkOption {
        type        = lib.types.str;
        default     = "${name} (App VM)";
        description = "Label displayed in Fuzzel / desktop application launchers.";
      };
      packages = lib.mkOption {
        type        = lib.types.functionTo (lib.types.listOf lib.types.package);
        default     = _p: [];
        description = "Function `guestPkgs -> [Package]` selecting packages installed inside this App VM.";
      };
      allowUnfree = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Permit unfree packages exclusively inside this Guest VM's `nixpkgs` evaluation (Host stays free).";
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
      diskSizeGiB = lib.mkOption {
        type        = lib.types.int;
        default     = 16;
        description = "Sparse persistent ext4 root disk size in GiB (ignored when `ephemeral = true`).";
      };
      ephemeral = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Run Guest rootfs and `/nix/.rw-store` strictly in RAM `tmpfs` (DispVM).";
      };
      sharedDir = lib.mkOption {
        type        = lib.types.nullOr lib.types.str;
        default     = null;
        description = "Optional Host directory exported into `/home/<guestUser>/workspace` via sandboxed `virtiofsd` (ensure this VM's static UID has directory access/ACL).";
      };
      offline = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Disable Guest NIC and cage the QEMU unit with `IPAddressDeny=any` and `~@mount`.";
      };
      clipboardMode = lib.mkOption {
        type        = lib.types.enum [ "explicit" "shared" ];
        default     = "explicit";
        description = "`explicit` strips live Wayland clipboard access via `kikko-wayland-relay --no-clipboard`.";
      };
      audio = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Forward mediated PipeWire-Pulse audio over `AF_VSOCK`.";
      };
      fido2 = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Forward mediated CTAPHID/FIDO2 security keys over `AF_VSOCK` (`uhid`).";
      };
      urlBroker = lib.mkOption {
        type        = lib.types.bool;
        default     = false;
        description = "Forward `xdg-open` / `kikko-open` URLs to an interactive Host approval gate over `AF_VSOCK`.";
      };
      urlOpenCommand = lib.mkOption {
        type        = lib.types.str;
        default     = "";
        description = "Optional Host command passed approved URLs as `$1` (empty shows only Deny / Copy URL in the Host gate).";
      };
      autoStart = lib.mkOption {
        type        = lib.types.bool;
        default     = true;
        description = "Automatically launch `command` over `waypipe --vsock` once the Guest reaches `multi-user.target`.";
      };
      guestUser = lib.mkOption {
        type        = lib.types.str;
        default     = "app";
        description = "Unprivileged POSIX username inside the Guest VM.";
      };
      waylandPort = lib.mkOption {
        type        = lib.types.int;
        default     = 5000 + config.cid;
        description = "Host `AF_VSOCK` port for `waypipe --vsock`.";
      };
      audioPort = lib.mkOption {
        type        = lib.types.int;
        default     = 6000 + config.cid;
        description = "Host `AF_VSOCK` port for mediated PipeWire-Pulse audio.";
      };
      fido2Port = lib.mkOption {
        type        = lib.types.int;
        default     = 7000 + config.cid;
        description = "Host `AF_VSOCK` port for CTAPHID/FIDO2 brokering.";
      };
      clipPort = lib.mkOption {
        type        = lib.types.int;
        default     = 8000 + config.cid;
        description = "Guest `AF_VSOCK` port for `kikko-guest-ipc` control/clipboard daemon.";
      };
      urlPort = lib.mkOption {
        type        = lib.types.int;
        default     = 9000 + config.cid;
        description = "Host `AF_VSOCK` port for mediated URL opening.";
      };
      extraGuestModules = lib.mkOption {
        type        = lib.types.listOf lib.types.deferredModule;
        default     = [];
        description = "Additional NixOS modules merged into this Guest VM's evaluation.";
      };
    };
  });

  appList       = lib.mapAttrsToList (name: app: app // { inherit name; }) cfg.apps;
  guestIpcPkg   = cfg.packages.guestIpc;
  fido2GuestPkg = cfg.packages.fido2Guest;
  guestIpcBin   = "${guestIpcPkg}/bin/kikko-guest-ipc";
  fido2GuestBin = "${fido2GuestPkg}/bin/kikko-fido2-guest";

  unfreeGuestPkgs =
    if lib.any (a: a.allowUnfree) appList then
      import pkgs.path {
        system = pkgs.stdenv.hostPlatform.system;
        config.allowUnfree = true;
      }
    else
      pkgs;

  buildAppGuest = name: app:
    let
      gPkgs    = if app.allowUnfree then unfreeGuestPkgs else pkgs;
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

        security.polkit.enable = lib.mkForce false;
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
          "/home/${app.guestUser}/workspace" = { device = "workspace"; fsType = "virtiofs"; options = [ "nofail" ]; };
        });

        users.groups.fido = lib.mkIf app.fido2 {};
        users.users.${app.guestUser} = {
          isNormalUser = true;
          uid          = 1000;
          extraGroups  = lib.optional app.fido2 "fido";
        };
        services.udev.extraRules = lib.mkIf app.fido2 ''
          KERNEL=="uhid", GROUP="fido", MODE="0660", OPTIONS+="static_node=uhid"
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
              rm -f /run/kikko-wayland/wayland-0
              exec ${gPkgs.waypipe}/bin/waypipe --no-gpu --vsock -s "2:${toString app.waylandPort}" --display wayland-0 server -- ${gPkgs.bash}/bin/bash -lc ${lib.escapeShellArg app.command}
            '';
          };
          kikko-guest-audio = lib.mkIf app.audio {
            description = "Kikko Guest Mediated PipeWire-Pulse AF_VSOCK Proxy";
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
              Type = "simple"; User = app.guestUser; Group = "fido";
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

        system.stateVersion = "26.05";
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
      vmKey    = "app-${name}";
      hasShare = app.sharedDir != null;
      vfsSock  = "/run/kikko-vfs-${vmKey}/workspace.sock";
      netSock  = "/run/kikko-net-${vmKey}/passt.sock";
      diskImg  = "${isoCfg.stateDir}/${vmKey}/root.ext4.img";
      cmdline  = lib.concatStringsSep " " ([
        "root=fstab"
        "init=${built.guestToplevel}/init"
        "console=ttyS0"
        "kikko.vsock_port=${toString app.waylandPort}"
        "kikko.audio_port=${toString app.audioPort}"
        "kikko.fido2_port=${toString app.fido2Port}"
        "kikko.clip_port=${toString app.clipPort}"
        "regInfo=/nix/store/nix-path-registration"
      ] ++ lib.optional cfg.disableIpv6 "ipv6.disable=1");
      qemuArgs = [
        "${pkgs.qemu_kvm}/bin/qemu-system-x86_64"
        "-name" "kikko-${vmKey}"
        "-machine" (if hasShare then "q35,accel=kvm,memory-backend=mem" else "q35,accel=kvm")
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
        "-device" "vhost-vsock-pci,guest-cid=${toString app.cid}"
        "-device" "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on"
      ] ++ lib.optionals (!app.ephemeral) [
        "-drive" "file=${diskImg},if=none,id=drv_root,format=raw,cache=writeback,discard=unmap"
        "-device" "virtio-blk-pci,drive=drv_root"
      ] ++ lib.optionals hasShare [
        "-object" "memory-backend-memfd,id=mem,size=${toString app.memoryMiB}M,share=on"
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
        if [ ! -f ${lib.escapeShellArg diskImg} ]; then
          TMP_DISK="${diskImg}.tmp.$$"
          trap 'rm -f "$TMP_DISK"' EXIT
          ${pkgs.coreutils}/bin/truncate -s ${toString app.diskSizeGiB}G "$TMP_DISK"
          ${pkgs.e2fsprogs}/bin/mkfs.ext4 -q -F -L nixos -E root_owner=0:0,root_perms=0755 "$TMP_DISK"
          ${pkgs.coreutils}/bin/mv -f "$TMP_DISK" ${lib.escapeShellArg diskImg}
          trap - EXIT
        fi
      ''}
      ${lib.optionalString hasShare ''
        for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
          [ -S ${lib.escapeShellArg vfsSock} ] && break
          ${pkgs.coreutils}/bin/sleep 0.05
        done
        if [ ! -S ${lib.escapeShellArg vfsSock} ]; then
          echo "kikko-app-vm-run-${name}: timed out waiting for virtiofs socket ${vfsSock}" >&2
          exit 1
        fi
      ''}
      ${lib.optionalString (!app.offline) ''
        for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
          [ -S ${lib.escapeShellArg netSock} ] && break
          ${pkgs.coreutils}/bin/sleep 0.05
        done
        if [ ! -S ${lib.escapeShellArg netSock} ]; then
          echo "kikko-app-vm-run-${name}: timed out waiting for passt socket ${netSock}" >&2
          exit 1
        fi
      ''}
      exec ${lib.escapeShellArgs qemuArgs}
    '';

  useDoas      = config.security.doas.enable;
  privBin      = if useDoas then "/run/wrappers/bin/doas" else "/run/wrappers/bin/sudo";
  guiBridgeBin = config.kikko.bricks.vmGuiWayland.guiBridgeBin;
  vsockGateBin = "${config.kikko.bricks.vmGuiWayland.packages.vsockGate}/bin/kikko-vsock-gate";

  appLaunchCli = pkgs.writeShellScriptBin "kikko-app-launch" ''
    set -euo pipefail
    if [ "$#" -lt 1 ]; then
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
          ROW="$(${pkgs.gawk}/bin/awk -F '\t' -v n="$NAME" '$1 == n { print $2 "\t" $3; exit }' /etc/kikko/gui-bridges.tsv 2>/dev/null || true)"
          if [ -n "$ROW" ]; then
            CID="$(printf '%s' "$ROW" | ${pkgs.coreutils}/bin/cut -f1)"
            PORT="$(printf '%s' "$ROW" | ${pkgs.coreutils}/bin/cut -f2)"
            if [ "$(printf 'LAUNCH\n' | ${vsockGateBin} --connect "$CID" "$PORT" 2>/dev/null || true)" = "OK" ]; then
              exit 0
            fi
          fi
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
        ${privBin} ${pkgs.systemd}/bin/systemctl stop "$UNIT" || true
        exec ${guiBridgeBin} stop "$NAME"
        ;;
      status)
        ${guiBridgeBin} status "$NAME" || true
        exec ${pkgs.systemd}/bin/systemctl status "$UNIT"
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
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable declarative NixOS GUI App VMs forwarding Wayland over `AF_VSOCK`.";
    };
    users = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Desktop users permitted to start/stop declared App VMs without Polkit (via narrow sudo/doas rules).";
    };
    disableIpv6 = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Disable IPv6 inside Guest App VMs.";
    };
    allowUnprivilegedLaunch = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Grant `users` least-privilege passwordless `systemctl start/stop/restart` strictly for declared `kikko-vm-app-*.service` units.";
    };
    packages = {
      guestIpc = lib.mkOption {
        type        = lib.types.package;
        default     = pkgs.kikko-guest-ipc or localIpc.kikko-guest-ipc;
        description = "Static-PIE `kikko-guest-ipc` package installed inside App VM Guests.";
      };
      fido2Guest = lib.mkOption {
        type        = lib.types.package;
        default     = pkgs.kikko-fido2-guest or localIpc.kikko-fido2-guest;
        description = "Static-PIE `kikko-fido2-guest` package installed inside FIDO2-enabled App VM Guests.";
      };
    };
    apps = lib.mkOption {
      type        = lib.types.attrsOf appSubmodule;
      default     = {};
      description = "Declarative GUI App VMs to synthesize and isolate on this Host.";
    };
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
    ];

    kikko.bricks.vmIsolatedHost = {
      disableIpv6 = lib.mkDefault cfg.disableIpv6;
      vms = lib.mapAttrs' (name: app:
        lib.nameValuePair "app-${name}" {
          uid         = app.uid;
          cid         = app.cid;
          memoryMiB   = app.memoryMiB;
          vcpus       = app.vcpus;
          sharedDir   = app.sharedDir;
          offline     = app.offline;
          enablePasst = !app.offline;
          execStart   = mkVmRunner name app;
        }
      ) cfg.apps;
    };

    kikko.bricks.vmGuiWayland = {
      users = cfg.users;
      vms = lib.mapAttrs (name: app: {
        cid           = app.cid;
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
