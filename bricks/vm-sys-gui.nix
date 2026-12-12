# bricks/vm-sys-gui.nix
/**
  Standalone Kikko isolation brick (Architecture B): Full Headless Dom0 Host +
  Ephemeral Offline `sys-gui` GPU-Passthrough Compositor VM.

  Moves the entire GPU driver stack (`amdgpu`/`i915`/`xe`/`nouveau`), Mesa,
  Vulkan, `seatd`, Hyprland, `PipeWire`, `waypipe`, and `kikko-wayland-relay`
  out of dom0 and into a RAM-only, NIC-free KVM Guest (`sys-gui`, UID `10050`,
  CID `50`), reusing `./desktop-hyprland-seatd.nix` inside the Guest with zero
  duplicated desktop code.

  Security & recoverability invariants enforced by construction:
  - **100% Headless Dom0**: eval assertions forbid Hyprland, X11, and
    `desktop-hyprland-seatd` on the Host.
  - **Two-Stage `simpledrm` -> `vfio-pci` Handoff**: Host blacklists native DRM
    drivers in Stage-2 while leaving UEFI `simpledrm` alive in Stage-1 initrd so
    LUKS2/ZFS passphrases always render cleanly before `kikko-sys-gui-handoff`
    verifies IOMMU group purity, `flr`/`bus`/`pm` reset support, unbinds
    `vtcon*`/`simple-framebuffer`, and binds declared `gpuBdfs` +
    `usbControllerBdfs` strictly by BDF `driver_override = "vfio-pci"`.
  - **45-Second Readiness Watchdog (`kikko-sys-gui-watchdog`)**: waits for
    `SYS_GUI_READY` over `SO_PEERCRED`-authenticated `vhost-user` vsock (sent
    only after `seatd` and `/dev/dri/card*` come up inside `sys-gui`). On
    timeout, `OnFailure=kikko-sys-gui-console-restore.service` stops `sys-gui`,
    unbinds `vfio-pci`, and restores Host TTY1 automatically.
  - **Zero-Parser Dom0 Star-Bridge**: each declared `appVms.<name>` gets a
    locked 16 MiB static-PIE `kikko-vsock-gate` byte-pump (`--listen-unix` +
    `SO_PEERCRED` -> `--upstream-uid 10050 --ch-target`), providing zero Wayland
    parsing in dom0 and zero App-to-App lateral reachability.
  - **Dom0 Retains FIDO2 Policy**: hardware FIDO2 USB keys stay on dom0 under
    `kikko-fido2-broker` (UID `20990`) so a compromised `sys-gui` cannot forge
    RP-ID allowlists or touch ceremonies.
  - **Mandatory `specialisation.host-tty-rescue`**: strips all `vm-sys-gui`
    bindings and GPU blacklists onto stock Linux 6.18 TTY1.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.vm-sys-gui ];
  kikko.bricks.vmSysGui = {
    gpuBdfs           = [ "0000:01:00.0" "0000:01:00.1" ];
    usbControllerBdfs = [ "0000:06:00.3" ]; # Dedicated PCIe xHCI for keyboard/mouse
    appVms.firefox    = { uid = 10201; cid = 201; waylandPort = 5201; borderColor = "rgba(d79921ee) rgba(7c5c19aa)"; };
  };
  ```
*/
{ config, options, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable = true; # Enable Headless Dom0 + ephemeral offline sys-gui compositor VM
    uid = 10050; # Static locked Host UID/GID for sys-gui QEMU & vhost-device-vsock
    cid = 50; # Static AF_VSOCK CID for sys-gui Guest (3..999)
    memoryMiB = 4096; # DMA-pinned RAM for sys-gui compositor VM (MiB)
    vcpus = 4; # vCPUs allocated to sys-gui
    gpuBdfs = []; # Exact PCI BDFs for display GPU + HDMI audio (0000:BB:DD.F)
    usbControllerBdfs = []; # Optional dedicated PCIe xHCI BDFs for keyboard/mouse (never raw Host evdev)
    guestUser = "gui"; # Unprivileged desktop user inside ephemeral sys-gui Guest
    guestHashedPassword = null; # Optional yescrypt/sha512 hash for hyprlock; null autologins via greetd initial_session
    displayManager = "tuigreet"; # "none" | "tuigreet" | "ly" | "agreety" inside sys-gui
    watchdogPort = 4950; # Host vsock readiness handshake port (SYS_GUI_READY)
    watchdogTimeoutSec = 45; # Seconds before watchdog restores Host TTY1 on black screen
    allowUnsafeReset = false; # Fail closed if GPU/xHCI lacks PCIe FLR/Bus/PM reset_method
    enableRescueBootEntry = true; # Emit mandatory specialisation.host-tty-rescue TTY1 boot entry
    userPrefix = "kikko-vm-"; # Prefix for static locked per-VM POSIX accounts
    stateDir = "/var/lib/kikko-vms"; # Root-owned state directory for OVMF vars
    guestStateVersion = "26.05"; # NixOS stateVersion inside synthesized sys-gui Guest
  };
  # --- /config.h ---

  cfg      = config.kikko.bricks.vmSysGui;
  mkOpt    = type: default: description: lib.mkOption { inherit type default description; };
  hostPlat = pkgs.stdenv.hostPlatform;
  isArm    = hostPlat.isAarch64;
  qemuBin  = "${cfg.qemuPackage}/bin/qemu-system-${hostPlat.qemuArch}";
  guestTty = if isArm then "ttyAMA0" else "ttyS0";
  baseMach = if isArm then "virt,gic-version=max,accel=kvm" else "q35,accel=kvm,kernel_irqchip=on";
  ovmfCode =
    if isArm then "${pkgs.OVMF.fd}/FV/AAVMF_CODE.fd"
    else "${pkgs.OVMF.fd}/FV/OVMF_CODE.fd";
  ovmfVars =
    if isArm then "${pkgs.OVMF.fd}/FV/AAVMF_VARS.fd"
    else "${pkgs.OVMF.fd}/FV/OVMF_VARS.fd";

  hasLocalIpc = builtins.pathExists ../pkgs/ipc-helpers.nix;
  localIpc =
    if hasLocalIpc then
      let base = { inherit (pkgs) stdenvNoCC pkgsStatic buildPackages runCommand; }; in
      lib.fix (self: base // (import ../pkgs/ipc-helpers.nix { repoRoot = ./..; } self pkgs))
    else
      {};

  bdfRegex    = "^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\\.[0-7]$";
  isValidBdf  = b: builtins.match bdfRegex b != null;
  colorRe     = "^rgba\\([0-9a-fA-F]{8}\\)( rgba\\([0-9a-fA-F]{8}\\))?( [0-9]{1,3}deg)?$";
  isValidCol  = c: builtins.match colorRe c != null;

  allBdfs     = cfg.gpuBdfs ++ cfg.usbControllerBdfs;
  sysGuiUser  = "${cfg.userPrefix}${toString cfg.uid}";
  sysGuiVsock = "/run/kikko-vsock-sys-gui/vhost.sock";
  sysGuiBrDir = "/run/kikko-vsock-bridge-sys-gui";
  sysGuiBrUds = "${sysGuiBrDir}/vsock.sock";

  vsockGateBin = "${cfg.packages.vsockGate}/bin/kikko-vsock-gate";
  relayBin     = "${cfg.packages.waylandRelay}/bin/kikko-wayland-relay";

  appVmSubmodule = lib.types.submodule ({ name, config, ... }: {
    options = {
      uid           = lib.mkOption { type = lib.types.int; description = "Static Host UID of this App VM (`>= 10000`)."; };
      cid           = lib.mkOption { type = lib.types.int; description = "Unique Guest `AF_VSOCK` CID (`3..999`)."; };
      waylandPort   = mkOpt lib.types.int (5000 + config.cid) "Wayland vsock port bridged zero-parser from App VM to `sys-gui`.";
      titlePrefix   = mkOpt lib.types.str "[${name}] " "Unforgeable window title prefix enforced by `kikko-wayland-relay` inside `sys-gui`.";
      borderColor   = mkOpt lib.types.str "rgba(d79921ee) rgba(7c5c19aa)" "Hyprland 0.55+ `border_color` rule rendered inside `sys-gui`.";
      clipboardMode = mkOpt (lib.types.enum [ "explicit" "shared" ]) "explicit" "`explicit` enforces `--no-clipboard` inside `sys-gui`'s relay.";
    };
  });

  appNames = builtins.attrNames cfg.appVms;
  appList  = lib.mapAttrsToList (name: v: v // { inherit name; }) cfg.appVms;

  # Build the ephemeral, offline, RAM-only sys-gui NixOS Guest reusing ./desktop-hyprland-seatd.nix.
  sysGuiGuest =
    let
      gPkgs = pkgs;
      borderRules = lib.concatMapStringsSep "\n" (a:
        "windowrule = border_color ${a.borderColor}, match:class ^(kikko-vm\\.${a.name}\\..*)$"
      ) appList;
      mkGuestAppBridge = a:
        let
          isExplicit = a.clipboardMode == "explicit";
        in
        gPkgs.writeShellScript "kikko-sysgui-app-bridge-${a.name}" ''
          set -euo pipefail
          XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$UID}"
          WL_NAME="''${WAYLAND_DISPLAY:-wayland-1}"
          WL_SOCK="$XDG_DIR/$WL_NAME"
          for ((i = 0; i < 100; i++)); do
            [ -S "$WL_SOCK" ] && break
            ${gPkgs.coreutils}/bin/sleep 0.1
          done
          [ -S "$WL_SOCK" ] || { echo "kikko-sysgui-app-${a.name}: missing Wayland socket $WL_SOCK" >&2; exit 1; }

          RELAY_NAME=".kikko-relay-${a.name}.sock"
          RELAY_SOCK="$XDG_DIR/$RELAY_NAME"
          WP_SOCK="$XDG_DIR/.kikko-waypipe-${a.name}.sock"
          PIDS=()
          cleanup() {
            for p in "''${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
            for p in "''${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
            ${gPkgs.coreutils}/bin/rm -f "$RELAY_SOCK" "$WP_SOCK"
          }
          trap cleanup EXIT INT TERM

          ${gPkgs.coreutils}/bin/rm -f "$RELAY_SOCK" "$WP_SOCK"
          RELAY_ARGS=(
            --allowlist
            --no-gpu
            --no-fullscreen
            --secctx ${lib.escapeShellArg "kikko:kikko.${a.name}:${a.name}"}
            --title-prefix ${lib.escapeShellArg a.titlePrefix}
            --app-id-prefix ${lib.escapeShellArg "kikko-vm.${a.name}."}
            --mode 0600
          )
          ${lib.optionalString isExplicit ''RELAY_ARGS+=(--no-clipboard)''}
          ${relayBin} "''${RELAY_ARGS[@]}" "$RELAY_SOCK" "$WL_SOCK" &
          PIDS+=("$!")
          for ((i = 0; i < 60; i++)); do
            [ -S "$RELAY_SOCK" ] && break
            ${gPkgs.coreutils}/bin/sleep 0.05
          done
          [ -S "$RELAY_SOCK" ] || { echo "kikko-sysgui-app-${a.name}: relay failed to bind" >&2; exit 1; }

          WAYLAND_DISPLAY="$RELAY_NAME" ${gPkgs.waypipe}/bin/waypipe --no-gpu --threads 4 -s "$WP_SOCK" client &
          PIDS+=("$!")
          for ((i = 0; i < 100; i++)); do
            [ -S "$WP_SOCK" ] && break
            ${gPkgs.coreutils}/bin/sleep 0.05
          done
          [ -S "$WP_SOCK" ] || { echo "kikko-sysgui-app-${a.name}: waypipe failed to bind" >&2; exit 1; }

          ${vsockGateBin} --listen ${toString a.waylandPort} 2 --max-children 16 --unix "$WP_SOCK" &
          PIDS+=("$!")
          wait -n "''${PIDS[@]}"
        '';

      guestNixos = gPkgs.nixos ({ lib, modulesPath, ... }: {
        imports = [
          "${modulesPath}/virtualisation/qemu-vm.nix"
          ./desktop-hyprland-seatd.nix
        ] ++ cfg.extraGuestModules;

        kikko.bricks.desktopHyprlandSeatd = {
          enable         = true;
          users          = [ cfg.guestUser ];
          displayManager = cfg.displayManager;
          enableXwayland = false;
          enablePipewire = true;
          enableRtkit    = false;
        };

        nix.enable = false;
        services.qemuGuest.enable = lib.mkForce false;
        security.polkit.enable = lib.mkForce false;
        security.sudo.enable = lib.mkForce false;
        security.lsm = [ "lockdown" "integrity" ];
        security.pam.services.login.allowNullPassword = lib.mkForce false;
        systemd.coredump.enable = false;
        users.mutableUsers = false;
        users.allowNoPasswordLogin = true;
        hardware.enableRedistributableFirmware = lib.mkDefault true;

        # Prevent unlockable screen locks when the ephemeral sys-gui account has password "!".
        kikko.bricks.desktopHyprlandSeatd.enableScreenLock = cfg.guestHashedPassword != null;

        services.greetd.settings.initial_session = lib.mkIf (cfg.guestHashedPassword == null && (cfg.displayManager == "tuigreet" || cfg.displayManager == "agreety")) {
          user = cfg.guestUser;
          command = "/run/current-system/sw/bin/kikko-hyprland";
        };

        # Completely offline, zero network interfaces, zero DNS.
        networking = {
          hostName        = "kikko-sys-gui";
          useDHCP         = false;
          enableIPv6      = false;
          firewall.enable = true;
        };

        boot.kernelPackages = lib.mkDefault gPkgs.linuxPackages_6_18;
        boot.initrd.systemd = {
          enable          = true;
          emergencyAccess = false;
          services.kikko-sysgui-rw-store = {
            description = "Prepare volatile overlayfs upper/work for ephemeral sys-gui /nix/store";
            wantedBy    = [ "sysroot-nix-store.mount" ];
            before      = [ "sysroot-nix-store.mount" ];
            requires    = [ "sysroot.mount" "sysroot-nix-.rw\\x2dstore.mount" ];
            after       = [ "sysroot.mount" "sysroot-nix-.rw\\x2dstore.mount" ];
            unitConfig.DefaultDependencies = false;
            serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
            script = "mkdir -p /sysroot/nix/.rw-store/upper /sysroot/nix/.rw-store/work && chmod 0755 /sysroot/nix /sysroot/nix/.rw-store /sysroot/nix/.rw-store/upper /sysroot/nix/.rw-store/work";
          };
        };
        boot.initrd.kernelModules = lib.mkForce [
          "virtio_blk" "virtio_pci" "virtio_console" "virtio_rng"
          "vmw_vsock_virtio_transport" "squashfs" "overlay"
        ];
        boot.kernel.sysctl = {
          "dev.tty.ldisc_autoload"           = 0;
          "fs.suid_dumpable"                 = 0;
          "fs.protected_hardlinks"           = 1;
          "fs.protected_symlinks"            = 1;
          "kernel.kptr_restrict"             = 2;
          "kernel.dmesg_restrict"            = 1;
          "-kernel.sysrq"                    = 0;
          "kernel.yama.ptrace_scope"         = 1;
          "kernel.unprivileged_bpf_disabled" = 1;
          "-kernel.kexec_load_disabled"      = 1;
        };

        virtualisation = {
          useNixStoreImage  = false;
          writableStore     = true;
          mountHostNixStore = false;
          fileSystems       = lib.mkForce {};
          graphics          = false;
        };

        # 100% ephemeral RAM-only root + immutable SquashFS store: zero persistent disk.
        fileSystems = lib.mkVMOverride {
          "/" = { device = "tmpfs"; fsType = "tmpfs"; options = [ "mode=0755" "size=50%" ]; neededForBoot = true; };
          "/nix/store" = {
            overlay = { lowerdir = [ "/nix/.ro-store" ]; upperdir = "/nix/.rw-store/upper"; workdir = "/nix/.rw-store/work"; };
            neededForBoot = true;
          };
          "/nix/.ro-store" = {
            device = "/dev/disk/by-id/virtio-kikko-ro-store"; fsType = "squashfs"; options = [ "ro" ]; noCheck = true; neededForBoot = true;
          };
          "/nix/.rw-store" = {
            device = "tmpfs"; fsType = "tmpfs"; options = [ "mode=0755" "size=25%" ]; neededForBoot = true;
          };
        };

        users.users = {
          root.hashedPassword = "!";
          ${cfg.guestUser} = {
            isNormalUser = true;
            uid = 1000;
            hashedPassword = if cfg.guestHashedPassword != null then cfg.guestHashedPassword else "!";
          };
        };

        environment.etc."kikko/hypr-vm-borders.conf".text = lib.mkForce ''
          # Kikko sys-gui per-App-VM visual trust borders (Hyprland 0.55+ syntax)
          ${borderRules}
        '';

        # Signal dom0 watchdog once seatd and the passed-through DRM GPU (/dev/dri/card*) are live.
        systemd.services.kikko-sysgui-ready = {
          description = "Signal SYS_GUI_READY to Dom0 Watchdog After GPU & seatd Init";
          wantedBy    = [ "multi-user.target" ];
          after       = [ "seatd.service" "systemd-udev-settle.service" ];
          serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
          script = ''
            set -euo pipefail
            shopt -s nullglob
            for ((i = 0; i < 300; i++)); do
              cards=(/dev/dri/card*)
              if [ "''${#cards[@]}" -gt 0 ] && ${gPkgs.systemd}/bin/systemctl is-active --quiet seatd.service; then
                if printf 'SYS_GUI_READY\n' | ${vsockGateBin} --connect-host ${toString cfg.watchdogPort} --timeout-ms 5000; then
                  exit 0
                fi
              fi
              ${gPkgs.coreutils}/bin/sleep 0.15
            done
            echo "kikko-sysgui-ready: GPU /dev/dri/card* or seatd failed to initialize" >&2
            exit 1
          '';
        };

        systemd.user.services = builtins.listToAttrs (map (a: {
          name = "kikko-sysgui-app-${a.name}";
          value = {
            description = "Kikko sys-gui Wayland Relay & waypipe Client (${a.name})";
            wantedBy    = [ "graphical-session.target" ];
            partOf      = [ "graphical-session.target" ];
            after       = [ "graphical-session.target" ];
            serviceConfig = {
              Type            = "simple";
              ExecStart       = "${mkGuestAppBridge a}";
              Restart         = "on-failure";
              RestartSec      = 2;
              NoNewPrivileges = true;
            };
          };
        }) appList);

        system.stateVersion = cfg.guestStateVersion;
      });
      guestToplevel = guestNixos.config.system.build.toplevel;
      guestStoreImg = gPkgs.callPackage "${gPkgs.path}/nixos/lib/make-squashfs.nix" {
        storeContents = [ guestToplevel ];
        comp          = "zstd -Xcompression-level 3";
      };
    in
    {
      guestConfig = guestNixos.config;
      inherit guestToplevel guestStoreImg;
    };

  # Two-Stage simpledrm -> vfio-pci handoff script (runs in Stage-2 AFTER LUKS2/ZFS passphrase unlock).
  handoffScript = pkgs.writeShellScript "kikko-sys-gui-handoff" ''
    set -euo pipefail
    shopt -s nullglob
    GPU_BDFS=(${lib.escapeShellArgs cfg.gpuBdfs})
    ALL_BDFS=(${lib.escapeShellArgs allBdfs})
    VM_USER=${lib.escapeShellArg sysGuiUser}
    ALLOW_UNSAFE_RESET=${if cfg.allowUnsafeReset then "1" else "0"}

    if [ "''${#GPU_BDFS[@]}" -eq 0 ]; then
      echo "kikko-sys-gui-handoff: kikko.bricks.vmSysGui.gpuBdfs is empty; run kikko-vfio-audit and declare your GPU BDF(s)" >&2
      exit 1
    fi

    is_declared() {
      local cand="$1"
      for b in "''${ALL_BDFS[@]}"; do
        [ "$b" = "$cand" ] && return 0
      done
      return 1
    }

    ${pkgs.kmod}/bin/modprobe vfio-pci

    GROUPS=()
    for bdf in "''${ALL_BDFS[@]}"; do
      dev="/sys/bus/pci/devices/$bdf"
      [ -d "$dev" ] || { echo "kikko-sys-gui-handoff: missing PCI device $bdf" >&2; exit 1; }
      [ -L "$dev/iommu_group" ] || { echo "kikko-sys-gui-handoff: $bdf has no IOMMU group (check BIOS VT-d/AMD-Vi and iommu=force)" >&2; exit 1; }
      grp_path="$(${pkgs.coreutils}/bin/readlink -f "$dev/iommu_group")"
      grp_num="$(${pkgs.coreutils}/bin/basename "$grp_path")"
      GROUPS+=("$grp_num")

      for sib_path in "$grp_path"/devices/*; do
        sib="$(${pkgs.coreutils}/bin/basename "$sib_path")"
        if is_declared "$sib"; then continue; fi
        cls="$(cat "$sib_path/class" 2>/dev/null || echo "")"
        case "$cls" in
          0x0604*|0x0600*) continue ;; # PCIe root port / host bridge
        esac
        echo "kikko-sys-gui-handoff: UNSAFE IOMMU group $grp_num — undeclared sibling $sib (class=$cls) shares group with $bdf!" >&2
        exit 1
      done

      if [ "$ALLOW_UNSAFE_RESET" != "1" ]; then
        rmethod="$(cat "$dev/reset_method" 2>/dev/null || echo "")"
        if ! printf '%s' "$rmethod" | ${pkgs.gnugrep}/bin/grep -Eq '(flr|bus|pm)'; then
          echo "kikko-sys-gui-handoff: $bdf lacks flr/bus/pm reset_method ('$rmethod')" >&2
          exit 1
        fi
      fi
    done

    # Unbind Stage-1 UEFI framebuffer / virtual consoles cleanly before stealing primary display GPU.
    for vt in /sys/class/vtconsole/vtcon*; do
      [ -w "$vt/bind" ] && printf '0\n' > "$vt/bind" || true
    done
    for fb in /sys/bus/platform/drivers/simple-framebuffer/simple-framebuffer.* /sys/bus/platform/drivers/efi-framebuffer/efi-framebuffer.*; do
      [ -e "$fb" ] || continue
      fb_name="$(${pkgs.coreutils}/bin/basename "$fb")"
      fb_drv="$(${pkgs.coreutils}/bin/dirname "$fb")"
      [ -w "$fb_drv/unbind" ] && printf '%s' "$fb_name" > "$fb_drv/unbind" || true
    done

    # Bind strictly by BDF driver_override = vfio-pci (never wildcard vfio-pci.ids).
    for bdf in "''${ALL_BDFS[@]}"; do
      dev="/sys/bus/pci/devices/$bdf"
      cur_drv=""
      [ -L "$dev/driver" ] && cur_drv="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/driver")")"
      if [ "$cur_drv" != "vfio-pci" ]; then
        printf 'vfio-pci' > "$dev/driver_override"
        if [ -n "$cur_drv" ] && [ -w "$dev/driver/unbind" ]; then
          printf '%s' "$bdf" > "$dev/driver/unbind"
        fi
        printf '%s' "$bdf" > /sys/bus/pci/drivers_probe
      fi
      final_drv="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/driver")")"
      [ "$final_drv" = "vfio-pci" ] || { echo "kikko-sys-gui-handoff: failed to bind $bdf to vfio-pci (got '$final_drv')" >&2; exit 1; }
    done

    for g in "''${GROUPS[@]}"; do
      if [ -c "/dev/vfio/$g" ]; then
        ${pkgs.coreutils}/bin/chown "$VM_USER:$VM_USER" "/dev/vfio/$g"
        ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/$g"
      fi
    done
    for bdf in "''${ALL_BDFS[@]}"; do
      for cdev in "/sys/bus/pci/devices/$bdf/vfio-dev"/vfio*; do
        [ -e "$cdev" ] || continue
        cname="$(${pkgs.coreutils}/bin/basename "$cdev")"
        if [ -c "/dev/vfio/devices/$cname" ]; then
          ${pkgs.coreutils}/bin/chown "$VM_USER:$VM_USER" "/dev/vfio/devices/$cname"
          ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/devices/$cname"
        fi
      done
    done
  '';

  handoffStopScript = pkgs.writeShellScript "kikko-sys-gui-handoff-stop" ''
    set -euo pipefail
    shopt -s nullglob
    BDFS=(${lib.escapeShellArgs allBdfs})
    for bdf in "''${BDFS[@]}"; do
      dev="/sys/bus/pci/devices/$bdf"
      if [ -L "$dev/iommu_group" ]; then
        grp_num="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/iommu_group")")"
        if [ -c "/dev/vfio/$grp_num" ]; then
          ${pkgs.coreutils}/bin/chown root:root "/dev/vfio/$grp_num" || true
          ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/$grp_num" || true
        fi
      fi
      for cdev in "$dev/vfio-dev"/vfio*; do
        [ -e "$cdev" ] || continue
        cname="$(${pkgs.coreutils}/bin/basename "$cdev")"
        if [ -c "/dev/vfio/devices/$cname" ]; then
          ${pkgs.coreutils}/bin/chown root:root "/dev/vfio/devices/$cname" || true
          ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/devices/$cname" || true
        fi
      done
      [ -w "$dev/reset" ] && printf '1\n' > "$dev/reset" || true
    done
  '';

  waitSocksBin = pkgs.writeShellScript "kikko-sys-gui-wait-socks" ''
    set -euo pipefail
    for sock in "$@"; do
      ok=0
      for ((i = 0; i < 100; i++)); do
        if [ -S "$sock" ]; then ok=1; break; fi
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      [ "$ok" = "1" ] || { echo "kikko-sys-gui-wait-socks: timed out on $sock" >&2; exit 1; }
    done
  '';

  # Automatic Host TTY1 console restore triggered if sys-gui fails to send SYS_GUI_READY within timeout.
  consoleRestoreScript = pkgs.writeShellScript "kikko-sys-gui-console-restore" ''
    set -euo pipefail
    shopt -s nullglob
    echo "kikko-sys-gui-console-restore: watchdog timeout — stopping sys-gui and restoring Host TTY1" >&2
    ${pkgs.systemd}/bin/systemctl stop kikko-sys-gui.service kikko-sys-gui-handoff.service 2>/dev/null || true
    BDFS=(${lib.escapeShellArgs allBdfs})
    for bdf in "''${BDFS[@]}"; do
      dev="/sys/bus/pci/devices/$bdf"
      [ -d "$dev" ] || continue
      printf '\n' > "$dev/driver_override" 2>/dev/null || true
      if [ -w "$dev/driver/unbind" ]; then
        printf '%s' "$bdf" > "$dev/driver/unbind" 2>/dev/null || true
      fi
    done
    # Restore EFI simple-framebuffer + vtconsole FIRST (works even under kernel confidentiality Lockdown).
    if [ -w /sys/bus/platform/drivers/simple-framebuffer/bind ]; then
      printf 'simple-framebuffer.0' > /sys/bus/platform/drivers/simple-framebuffer/bind 2>/dev/null || true
    fi
    # Best-effort native DRM reload when Lockdown permits; otherwise boot specialisation.host-tty-rescue.
    for bdf in "''${BDFS[@]}"; do
      dev="/sys/bus/pci/devices/$bdf"
      [ -d "$dev" ] || continue
      vend="$(cat "$dev/vendor" 2>/dev/null || echo "")"
      case "$vend" in
        0x1002) ${pkgs.kmod}/bin/modprobe --ignore-install amdgpu 2>/dev/null || echo "sys-gui-restore: amdgpu skipped (Lockdown/rescue)" >&2 ;;
        0x8086) ${pkgs.kmod}/bin/modprobe --ignore-install i915 2>/dev/null || ${pkgs.kmod}/bin/modprobe --ignore-install xe 2>/dev/null || echo "sys-gui-restore: i915/xe skipped (Lockdown/rescue)" >&2 ;;
        0x10de) ${pkgs.kmod}/bin/modprobe --ignore-install nouveau 2>/dev/null || echo "sys-gui-restore: nouveau skipped (Lockdown/rescue)" >&2 ;;
      esac
      printf '%s' "$bdf" > /sys/bus/pci/drivers_probe 2>/dev/null || true
    done
    for vt in /sys/class/vtconsole/vtcon*; do
      [ -w "$vt/bind" ] && printf '1\n' > "$vt/bind" || true
    done
    ${pkgs.systemd}/bin/systemctl start getty@tty1.service 2>/dev/null || true
  '';

  watchdogHandler = pkgs.writeShellScript "kikko-sys-gui-ready-handler" ''
    set -euo pipefail
    IFS= read -r -t 5 line || exit 1
    if [ "$line" = "SYS_GUI_READY" ]; then
      printf 'ready\n' > /run/kikko-sys-gui-watchdog/ready
      exit 0
    fi
    exit 1
  '';

  watchdogScript = pkgs.writeShellScript "kikko-sys-gui-watchdog" ''
    set -euo pipefail
    FLAG="/run/kikko-sys-gui-watchdog/ready"
    SOCK="${sysGuiBrUds}_${toString cfg.watchdogPort}"
    ${pkgs.coreutils}/bin/rm -f "$FLAG" "$SOCK"
    ${vsockGateBin} --listen-unix "$SOCK" ${toString cfg.uid} --mode 0660 --max-children 2 --exec ${watchdogHandler} &
    GATE_PID="$!"
    cleanup() {
      kill "$GATE_PID" 2>/dev/null || true
      wait "$GATE_PID" 2>/dev/null || true
      ${pkgs.coreutils}/bin/rm -f "$SOCK"
    }
    trap cleanup EXIT INT TERM

    DEADLINE=$(( $(${pkgs.coreutils}/bin/date +%s) + ${toString cfg.watchdogTimeoutSec} ))
    while [ "$(${pkgs.coreutils}/bin/date +%s)" -lt "$DEADLINE" ]; do
      if [ -f "$FLAG" ]; then
        echo "kikko-sys-gui-watchdog: received authenticated SYS_GUI_READY from sys-gui (UID ${toString cfg.uid})"
        exit 0
      fi
      if ! ${pkgs.systemd}/bin/systemctl is-active --quiet kikko-sys-gui.service; then
        echo "kikko-sys-gui-watchdog: kikko-sys-gui.service exited before SYS_GUI_READY" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/sleep 0.25
    done
    echo "kikko-sys-gui-watchdog: timed out after ${toString cfg.watchdogTimeoutSec}s waiting for SYS_GUI_READY" >&2
    exit 1
  '';

  sysGuiRunner =
    let
      vmDir   = "${cfg.stateDir}/sys-gui";
      varsImg = "${vmDir}/OVMF_VARS.fd";
      cmdline = lib.concatStringsSep " " [
        "root=fstab"
        "init=${sysGuiGuest.guestToplevel}/init"
        "console=${guestTty}"
        "vsyscall=none"
        "slab_nomerge"
        "init_on_alloc=1"
        "lockdown=integrity"
        "ipv6.disable=1"
      ];
      qemuArgs = [
        qemuBin
        "-name" "kikko-sys-gui"
        "-machine" "${baseMach},memory-backend=mem"
        "-cpu" "host"
        "-m" (toString cfg.memoryMiB)
        "-smp" (toString cfg.vcpus)
        "-nodefaults"
        "-nographic"
        "-display" "none"
        "-vga" "none"
        "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
        "-object" "memory-backend-memfd,id=mem,size=${toString cfg.memoryMiB}M,share=on"
        "-drive" "if=pflash,format=raw,readonly=on,file=${ovmfCode}"
        "-drive" "if=pflash,format=raw,file=${varsImg}"
        "-kernel" "${sysGuiGuest.guestToplevel}/kernel"
        "-initrd" "${sysGuiGuest.guestToplevel}/initrd"
        "-append" cmdline
        "-drive" "file=${sysGuiGuest.guestStoreImg},if=none,id=drv_store,format=raw,readonly=on"
        "-device" "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store"
        "-device" "virtio-rng-pci"
        "-chardev" "socket,id=vsock0,path=${sysGuiVsock}"
        "-device" "vhost-user-vsock-pci,chardev=vsock0"
        "-serial" "stdio"
      ]
      ++ lib.concatMap (bdf: [ "-device" "vfio-pci,host=${bdf},x-vga=off" ]) allBdfs;
    in
    pkgs.writeShellScript "kikko-sys-gui-run" ''
      set -euo pipefail
      VM_DIR=${lib.escapeShellArg vmDir}
      [ -S ${lib.escapeShellArg sysGuiVsock} ] || { echo "kikko-sys-gui-run: missing vhost-vsock socket ${sysGuiVsock}" >&2; exit 1; }
      [ -f "$VM_DIR/OVMF_VARS.fd" ] || { ${pkgs.coreutils}/bin/cp ${lib.escapeShellArg ovmfVars} "$VM_DIR/OVMF_VARS.fd" && ${pkgs.coreutils}/bin/chmod 0644 "$VM_DIR/OVMF_VARS.fd"; }
      exec ${lib.escapeShellArgs qemuArgs}
    '';

  falseBin = "${pkgs.coreutils}/bin/false";
  mkBlacklist = mods:
    (lib.concatMapStringsSep "\n" (m: "blacklist ${m}") mods)
    + "\n"
    + (lib.concatMapStringsSep "\n" (m: "install ${m} ${falseBin}") mods);

  rescueIssueText = ''
    === KIKKO HEADLESS DOM0 RESCUE CONSOLE (host-tty-rescue) ===
    sys-gui VFIO handoff & GPU blacklists disabled; stock 6.18 kernel on TTY1.
    1. Inspect PCI BDFs & IOMMU groups: kikko-vfio-audit
    2. Inspect prior boot failures:     journalctl -b -1 -u 'kikko-sys-gui*'
    3. Edit /etc/nixos/ & rebuild:      sudo nixos-rebuild switch --flake /etc/nixos
    4. Verify sealed config:            (cd /etc/nixos && sha256sum -c --strict SHA256SUMS)
  '';
in
{
  options.kikko.bricks.vmSysGui = {
    enable = mkOpt lib.types.bool defaults.enable "Enable Headless Dom0 + Ephemeral Offline `sys-gui` VM.";
    uid = mkOpt lib.types.int defaults.uid "Static locked Host UID/GID (`10000..39999`).";
    cid = mkOpt lib.types.int defaults.cid "Static `AF_VSOCK` CID (`3..999`).";
    memoryMiB = mkOpt lib.types.int defaults.memoryMiB "DMA-pinned RAM in MiB (`>= 1024`).";
    vcpus = mkOpt lib.types.int defaults.vcpus "vCPU count for `sys-gui`.";
    gpuBdfs = mkOpt (lib.types.listOf lib.types.str) defaults.gpuBdfs "PCI BDFs (`0000:BB:DD.F`) for display GPU + HDMI audio.";
    usbControllerBdfs = mkOpt (lib.types.listOf lib.types.str) defaults.usbControllerBdfs "Optional PCIe xHCI BDFs for keyboard/mouse.";
    guestUser = mkOpt lib.types.str defaults.guestUser "Desktop POSIX user inside `sys-gui`.";
    guestHashedPassword = mkOpt (lib.types.nullOr lib.types.str) defaults.guestHashedPassword "Optional hashed password (`null` autologins via `greetd`).";
    displayManager = mkOpt (lib.types.enum [ "none" "tuigreet" "ly" "agreety" ]) defaults.displayManager "Login manager inside `sys-gui`.";
    watchdogPort = mkOpt lib.types.int defaults.watchdogPort "Dom0 vsock port for `SYS_GUI_READY`.";
    watchdogTimeoutSec = mkOpt lib.types.int defaults.watchdogTimeoutSec "Seconds before restoring Host TTY1.";
    allowUnsafeReset = mkOpt lib.types.bool defaults.allowUnsafeReset "Allow devices lacking FLR/Bus/PM reset.";
    enableRescueBootEntry = mkOpt lib.types.bool defaults.enableRescueBootEntry "Emit `specialisation.host-tty-rescue` boot entry.";
    userPrefix = mkOpt lib.types.str defaults.userPrefix "Prefix for locked per-VM POSIX accounts.";
    stateDir = mkOpt lib.types.str defaults.stateDir "Root-owned parent dir for `sys-gui` OVMF vars.";
    guestStateVersion = mkOpt lib.types.str defaults.guestStateVersion "NixOS `stateVersion` inside `sys-gui`.";
    qemuPackage = mkOpt lib.types.package pkgs.qemu_kvm "QEMU package with PCIe/VFIO/OVMF support.";
    appVms = mkOpt (lib.types.attrsOf appVmSubmodule) {} "App VMs bridged zero-parser into `sys-gui`.";
    extraGuestModules = mkOpt (lib.types.listOf lib.types.deferredModule) [] "Extra NixOS modules for `sys-gui`.";
    packages = {
      vsockGate = mkOpt lib.types.package
        (pkgs.kikko-vsock-gate or localIpc.kikko-vsock-gate or (throw "vm-sys-gui: set packages.vsockGate"))
        "Static-PIE `kikko-vsock-gate` for dom0 star-bridge.";
      waylandRelay = mkOpt lib.types.package
        (pkgs.kikko-wayland-relay or localIpc.kikko-wayland-relay or (throw "vm-sys-gui: set packages.waylandRelay"))
        "Static-PIE `kikko-wayland-relay` inside `sys-gui`.";
    };
    builtSysGui = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      internal = true;
      description = "Evaluated `sys-gui` Guest config & SquashFS image.";
    };
  };

  config = lib.mkIf cfg.enable {
    kikko.bricks.vmSysGui.builtSysGui = sysGuiGuest;

    warnings =
      lib.optional (cfg.gpuBdfs == [])
        "kikko.bricks.vmSysGui: gpuBdfs is empty; inspect hardware with kikko-vfio-audit and configure gpuBdfs before starting kikko-sys-gui.service.";

    assertions = [
      { assertion = !(config.programs.hyprland.enable or false) && !(config.services.xserver.enable or false); message = "kikko.bricks.vmSysGui: Dom0 Host MUST stay 100% headless (Hyprland and X11 forbidden)."; }
      { assertion = !(((config.kikko.bricks or {}).desktopHyprlandSeatd or {}).enable or false); message = "kikko.bricks.vmSysGui: disable desktop-hyprland-seatd on Dom0 (runs inside sys-gui)."; }
      { assertion = !(((config.kikko.bricks or {}).vmGuiWayland or {}).enable or false); message = "kikko.bricks.vmSysGui: vm-gui-wayland conflicts with headless Dom0 star-bridge (sys-gui runs Wayland bridges)."; }
      { assertion = cfg.guestHashedPassword != null || (cfg.displayManager != "ly" && cfg.displayManager != "none"); message = "kikko.bricks.vmSysGui: displayManager 'ly'/'none' requires guestHashedPassword (tuigreet/agreety autologin via initial_session)."; }
      { assertion = cfg.uid >= 10000 && cfg.uid <= 39999 && cfg.cid >= 3 && cfg.cid <= 999; message = "kikko.bricks.vmSysGui: uid must be in 10000..39999 and cid in 3..999."; }
      { assertion = cfg.memoryMiB >= 1024 && cfg.vcpus >= 1 && cfg.watchdogTimeoutSec >= 10 && cfg.watchdogTimeoutSec <= 300; message = "kikko.bricks.vmSysGui: invalid memoryMiB/vcpus/watchdogTimeoutSec."; }
      { assertion = builtins.all isValidBdf allBdfs && builtins.length (lib.unique allBdfs) == builtins.length allBdfs; message = "kikko.bricks.vmSysGui: gpuBdfs/usbControllerBdfs must be unique 0000:BB:DD.F strings."; }
      { assertion = builtins.all (n: builtins.match "[A-Za-z0-9._-]+" n != null) appNames; message = "kikko.bricks.vmSysGui.appVms: names must match [A-Za-z0-9._-]+."; }
      { assertion = builtins.all (a: a.uid >= 10000 && a.uid != cfg.uid && a.cid >= 3 && a.cid != cfg.cid && a.waylandPort != cfg.watchdogPort && isValidCol a.borderColor) appList; message = "kikko.bricks.vmSysGui.appVms: invalid UID/CID/port collision or borderColor."; }
      { assertion = builtins.length (lib.unique (map (a: a.waylandPort) appList)) == builtins.length appList; message = "kikko.bricks.vmSysGui.appVms: duplicate waylandPort across bridged App VMs."; }
      { assertion = !(builtins.any (m: lib.hasInfix "kvmfr" (toString m)) ((config.boot.kernelModules or []) ++ (config.boot.extraModulePackages or []))); message = "kikko.bricks.vmSysGui: out-of-tree kvmfr.ko is forbidden."; }
      { assertion = !(builtins.any (p: lib.hasInfix "pcie_acs_override" p || lib.hasInfix "allow_unsafe_interrupts" p || lib.hasInfix "vfio-pci.ids=" p) (config.boot.kernelParams or [])); message = "kikko.bricks.vmSysGui: pcie_acs_override, allow_unsafe_interrupts, and vfio-pci.ids= are forbidden."; }
    ];

    # Two-Stage simpledrm -> vfio-pci: blacklist native DRM drivers in Stage-2 while leaving
    # Stage-1 UEFI simpledrm untouched so LUKS2/ZFS passphrases always render on screen.
    boot.kernelModules = [ "vfio" "vfio_pci" "vfio_iommu_type1" ];
    boot.kernelParams = [ "iommu=force" "iommu.passthrough=0" "iommu.strict=1" ]
      ++ lib.optionals (!isArm) [ "intel_iommu=on" "amd_iommu=force_isolation" ];
    boot.extraModprobeConfig = lib.mkAfter ("\n" + mkBlacklist [ "amdgpu" "i915" "xe" "nouveau" "radeon" ] + "\n");

    users.groups = {
      ${sysGuiUser}.gid = cfg.uid;
    } // builtins.listToAttrs (lib.concatMap (a: [
      { name = "kikko-sgb-${toString a.cid}"; value = { gid = 46000 + a.cid; }; }
      { name = "${cfg.userPrefix}${toString a.uid}"; value = { gid = lib.mkDefault a.uid; }; }
    ]) appList);

    users.users = {
      ${sysGuiUser} = {
        isSystemUser = true;
        uid          = cfg.uid;
        group        = sysGuiUser;
        extraGroups  = [ "kvm" ];
        shell        = pkgs.shadow + "/bin/nologin";
      };
    } // builtins.listToAttrs (map (a: {
      name = "kikko-sgb-${toString a.cid}";
      value = {
        isSystemUser = true;
        uid          = 46000 + a.cid;
        group        = "kikko-sgb-${toString a.cid}";
        extraGroups  = [ sysGuiUser "${cfg.userPrefix}${toString a.uid}" ];
        shell        = pkgs.shadow + "/bin/nologin";
      };
    }) appList);

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
      "d ${cfg.stateDir}/sys-gui 0700 ${sysGuiUser} ${sysGuiUser} -"
      "d ${sysGuiBrDir} 3770 root ${sysGuiUser} -"
      "d /run/kikko-sys-gui-watchdog 0700 root root -"
    ] ++ map (a: "d /run/kikko-vsock-bridge-app-${a.name} 3770 root ${cfg.userPrefix}${toString a.uid} -") appList;

    systemd.services = {
      kikko-vsock-sys-gui = {
        description = "Kikko Per-VM vhost-device-vsock Daemon (sys-gui)";
        after = [ "systemd-tmpfiles-setup.service" ];
        requires = [ "systemd-tmpfiles-setup.service" ];
        unitConfig = {
          PartOf = [ "kikko-sys-gui.service" ];
          StopWhenUnneeded = true;
        };
        serviceConfig = {
          Type = "simple";
          User = sysGuiUser;
          Group = sysGuiUser;
          UMask = "0007";
          RuntimeDirectory = "kikko-vsock-sys-gui";
          RuntimeDirectoryMode = "0700";
          ExecStartPre = "-${pkgs.coreutils}/bin/rm -f ${sysGuiVsock} ${sysGuiBrUds}";
          ExecStart = "${pkgs.vhost-device-vsock}/bin/vhost-device-vsock --vm guest-cid=${toString cfg.cid},socket=${sysGuiVsock},uds-path=${sysGuiBrUds}";
          ExecStartPost = "${waitSocksBin} ${sysGuiVsock} ${sysGuiBrUds}";
          ExecStopPost = "-${pkgs.coreutils}/bin/rm -f ${sysGuiVsock} ${sysGuiBrUds}";
          NoNewPrivileges = true;
          PrivateTmp = true;
          PrivateNetwork = true;
          IPAddressDeny = "any";
          ProtectHome = true;
          ProtectSystem = "strict";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictNamespaces = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          DevicePolicy = "closed";
          ReadWritePaths = [ sysGuiBrDir ];
          LimitCORE = 0;
        };
      };

      kikko-sys-gui-handoff = {
        description = "Kikko Two-Stage simpledrm -> vfio-pci Handoff (sys-gui)";
        after = [ "local-fs.target" "systemd-udev-settle.service" ];
        unitConfig = {
          PartOf = [ "kikko-sys-gui.service" ];
          StopWhenUnneeded = true;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${handoffScript}";
          ExecStop = "${handoffStopScript}";
          PrivateNetwork = true;
          ProtectHome = true;
          LimitCORE = 0;
        };
      };

      kikko-sys-gui = {
        description = "Kikko Ephemeral Offline sys-gui GPU-Passthrough Compositor VM";
        wantedBy = lib.mkIf (cfg.gpuBdfs != []) [ "multi-user.target" ];
        requires = [ "kikko-sys-gui-handoff.service" "kikko-vsock-sys-gui.service" ];
        wants = [ "kikko-sys-gui-watchdog.service" ];
        after = [ "kikko-sys-gui-handoff.service" "kikko-vsock-sys-gui.service" "local-fs.target" ];
        serviceConfig = {
          Type = "simple";
          User = sysGuiUser;
          Group = sysGuiUser;
          SupplementaryGroups = [ "kvm" ];
          ExecStart = "${sysGuiRunner}";
          NoNewPrivileges = true;
          PrivateTmp = true;
          PrivatePIDs = true;
          PrivateNetwork = true;
          IPAddressDeny = "any";
          ProtectHome = true;
          ProtectSystem = "strict";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectProc = "invisible";
          RestrictNamespaces = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [ "@system-service" "~@mount" "~@privileged" "~@obsolete" "~@debug" "~@reboot" "~@swap" ];
          RestrictAddressFamilies = [ "AF_UNIX" "AF_VSOCK" ];
          DevicePolicy = "closed";
          DeviceAllow = [ "/dev/kvm rw" "/dev/iommu rw" "/dev/vfio/vfio rw" "char-vfio-dev rw" "char-vfio rw" ];
          ReadWritePaths = [ "${cfg.stateDir}/sys-gui" "/run/kikko-vsock-sys-gui" ];
          LimitMEMLOCK = "${toString (cfg.memoryMiB + 512)}M";
          LimitCORE = 0;
        };
      };

      kikko-sys-gui-watchdog = {
        description = "Kikko sys-gui Readiness Watchdog (Auto-Restores Host TTY1 on Black Screen)";
        after = [ "kikko-vsock-sys-gui.service" "kikko-sys-gui.service" ];
        requires = [ "kikko-vsock-sys-gui.service" ];
        onFailure = [ "kikko-sys-gui-console-restore.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${watchdogScript}";
          PrivateNetwork = true;
          ProtectHome = true;
          LimitCORE = 0;
        };
      };

      kikko-sys-gui-console-restore = {
        description = "Kikko Emergency Host TTY1 Restore on sys-gui Watchdog Failure";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${consoleRestoreScript}";
          PrivateNetwork = true;
          ProtectHome = true;
          LimitCORE = 0;
        };
      };
    } // builtins.listToAttrs (map (a:
      let
        sgbUser = "kikko-sgb-${toString a.cid}";
        appBrDir = "/run/kikko-vsock-bridge-app-${a.name}";
      in
      {
        name = "kikko-sysgui-bridge-${a.name}";
        value = {
          description = "Kikko Zero-Parser Dom0 Star-Bridge (${a.name} -> sys-gui:${toString a.waylandPort})";
          wantedBy = [ "multi-user.target" ];
          after = [ "kikko-vsock-sys-gui.service" "systemd-tmpfiles-setup.service" ];
          requires = [ "kikko-vsock-sys-gui.service" ];
          serviceConfig = {
            Type = "simple";
            User = sgbUser;
            Group = sgbUser;
            SupplementaryGroups = [ sysGuiUser "${cfg.userPrefix}${toString a.uid}" ];
            ExecStart = "${vsockGateBin} --listen-unix ${appBrDir}/vsock.sock_${toString a.waylandPort} ${toString a.uid} --mode 0660 --max-children 16 --upstream-uid ${toString cfg.uid} --ch-target ${sysGuiBrUds} ${toString a.waylandPort}";
            Restart = "always";
            RestartSec = 1;
            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateNetwork = true;
            IPAddressDeny = "any";
            ProtectHome = true;
            ProtectSystem = "strict";
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            ProtectProc = "invisible";
            RestrictNamespaces = true;
            RestrictSUIDSGID = true;
            RestrictAddressFamilies = [ "AF_UNIX" ];
            DevicePolicy = "closed";
            ReadWritePaths = [ appBrDir sysGuiBrDir ];
            MemoryMax = "16M";
            TasksMax = 16;
            LimitCORE = 0;
          };
        };
      }
    ) appList);

    # Mandatory recovery boot entry stripping all sys-gui VFIO handoff & GPU blacklists onto stock 6.18 TTY1.
    specialisation = lib.mkIf cfg.enableRescueBootEntry {
      host-tty-rescue.configuration = lib.mkMerge [
        {
          kikko.bricks.vmSysGui.enable = lib.mkForce false;
          environment.etc."issue".text = lib.mkForce rescueIssueText;
        }
        (lib.optionalAttrs (options.kikko.bricks ? vmGpuPassthrough) {
          kikko.bricks.vmGpuPassthrough.enable = lib.mkForce false;
        })
        (lib.optionalAttrs (options.kikko.bricks ? kernelHardened) {
          kikko.bricks.kernelHardened.tier       = lib.mkForce "stock-6.18";
          kikko.bricks.kernelHardened.toolchain  = lib.mkForce "gcc";
          kikko.bricks.kernelHardened.enableVfio = lib.mkForce false;
        })
      ];
    };
  };
}
