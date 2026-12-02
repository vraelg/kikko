# modules/microvm/default.nix
# =============================================================================
# Kikko Compartmentalized Desktop GUI App VMs (`kikkoVars.appVms` & `kikko-app`)
# =============================================================================
# Inspired by Omarchy's keyboard-driven Hyprland workflow paired with Qubes/Spectrum
# compartmentalization: browsers (`app-firefox`) and office suites (`app-libreoffice`)
# never install on the Host hypervisor. Instead, they run inside isolated App VMs
# and forward their Wayland windows to Host Hyprland over `AF_VSOCK` (`waypipe`).
/**
  Compartmentalized desktop GUI App VM synthesis, structured `/etc/kikko/app-vms/*.json`
  manifests, systemd template units (`kikko-app-vm@.service`), Fuzzel `.desktop`
  launchers, and static-PIE `kikko-vm-cli` launchers (`start-kikko-app-vm-instance`,
  `kikko-app`).

  Exports `config.kikko.microvm` (`options.kikko.microvm`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ config, pkgs, lib, kikkoVars, ... }:

let
  inherit (kikkoVars)
    devUser
    vmBaseStateDir
    devWorkspacesDir
    vmCgroupCpuWeight
    vmCgroupMemoryHigh
    vmCgroupMemoryMax
    vmCgroupMemorySwapMax
    vmCgroupTasksMax;

  vmLib                = kikkoVars.vmLib;
  storageLib           = vmLib.storage or (import ../../lib/storage.nix { inherit lib; });
  storagePlan          = storageLib.resolveStoragePlan kikkoVars;
  rawAppVms            = kikkoVars.appVms or {};
  enableWorkspaceQuota = storagePlan.enableWorkspaceQuota;
  isolateVmUids        = kikkoVars.isolateVmUids or true;
  vmUserPrefix         = kikkoVars.vmUserPrefix or "kikko-vm-";
  vmWsGroup            = if builtins.isString vmUserPrefix then "${vmUserPrefix}ws" else "kikko-vm-ws";

  /**
    Normalized list of compartmentalized GUI App VM specifications enriched with
    `appKey`, `shortAlias`, `appCid` (`200..899`), `appVsockPort` (`5200..5899`),
    `appProjId` (`60000..60699`), `vmUid` (`20000..20699`), and `vmUser`.

    # Type

    ```nix
    [AttrSet]
    ```
  */
  normalizedAppVms =
    kikkoVars.normalizedAppVms or (vmLib.normalizeAppVms {
      appVmsInput = rawAppVms;
      baseVmDict  = kikkoVars.defaultVm or vmLib.defaultVmDict;
      inherit (kikkoVars) rootfs;
      inherit vmUserPrefix;
    });

  vmRuntimeHelpers = import ../../lib/vm-runtime-helpers.nix { inherit lib; };

  inherit (config.kikko.guest) mkGuestVmProfile uniqueVmProfiles;
  inherit (config.kikko.host) prepareVmClosureStore kikkoNftSyncCmd;

  /**
    Deduplicated map from `profileKey` to built Guest VM artifacts for `normalizedAppVms`,
    reusing `uniqueVmProfiles` whenever a profile hash is already built.

    # Type

    ```nix
    AttrSet
    ```
  */
  appVmProfiles = builtins.foldl' (
    acc: vmSpec:
      if acc ? ${vmSpec.profileKey} then acc
      else if uniqueVmProfiles ? ${vmSpec.profileKey} then acc // { ${vmSpec.profileKey} = uniqueVmProfiles.${vmSpec.profileKey}; }
      else acc // { ${vmSpec.profileKey} = mkGuestVmProfile vmSpec; }
  ) {} normalizedAppVms;

  # Per-App-VM declarative JSON manifest in `/etc/kikko/app-vms/<appKey>.json` so
  # `kikko-app-vm@.service` stays static across `./guests` edits and `nixos-rebuild switch`
  # never kills open GUI apps. Consumed directly by static-PIE Rust `kikko-vm-cli`.
  appVmEtcEntries = builtins.listToAttrs (map (vm:
    let
      prof         = appVmProfiles.${vm.profileKey};
      appCmd       = vm.appCommand or vm.shortAlias;
      hv               = vm.hypervisor or "qemu-kvm";
      storeBackend     = vm.storeBackend or "squashfs";
      workspaceBackend = vm.workspaceBackend or "9p";
      guiAccel         = vm.gui.accel or "waypipe";
      clipMode     = vm.gui.clipboard or "shared";
      compiledNet  = vmRuntimeHelpers.compileVmNetAndShares {
        inherit vm;
        runDir = "/run/kikko-app-${vm.appKey}";
      };
    in
    {
      name = "kikko/app-vms/${vm.appKey}.json";
      value = {
        mode = "0644";
        text = builtins.toJSON {
          schemaVersion     = 1;
          kind              = "app";
          appKey            = vm.appKey;
          shortAlias        = vm.shortAlias;
          appCommand        = appCmd;
          description       = vm.description;
          profileKey        = vm.profileKey;
          vmUid             = vm.vmUid;
          vmUser            = vm.vmUser;
          guestCid          = vm.appCid;
          vsockPort         = vm.appVsockPort;
          audioPort         = vm.audioVsockPort;
          fido2Port         = vm.fido2VsockPort;
          clipPort          = vm.clipboardVsockPort;
          devPreviewPort    = vm.devPreviewVsockPort or 9200;
          devPreviewPorts   = vm.network.devPreviewPorts or [];
          ephemeral         = vm.ephemeral or false;
          tapIface          = vm.network.tapIface or "";
          tapBridge         = vm.network.tapBridge or "";
          hwUsb             = (vm.hardware or {}).usb or [];
          hwSerial          = (vm.hardware or {}).serial or [];
          hwVfioPci         = (vm.hardware or {}).vfioPci or [];
          hypervisor        = hv;
          inherit storeBackend workspaceBackend guiAccel;
          clipboardMode     = clipMode;
          audioEnable       = vm.audio.enable or false;
          audioMic          = vm.audio.mic or false;
          fido2Enable       = vm.fido2.enable or false;
          fido2Confirm      = vm.fido2.confirmTouch or true;
          serialConsole     = vm.serialConsole or true;
          diskSizeGiB       = vm.diskSizeGiB;
          workspaceQuotaGiB = vm.workspaceQuotaGiB;
          maxCpuPercent     = vm.maxCpuPercent;
          maxRamPercent     = vm.maxRamPercent;
          toplevel          = "${prof.guestToplevel}";
          kernel            = "${prof.guestKernel}";
          initrd            = "${prof.guestInitrd}";
          regInfo           = "${prof.guestClosureInfo}/registration";
          closurePaths      = "${prof.guestClosureInfo}/store-paths";
          storeImg          = "${prof.guestStoreImg}";
          netMode           = compiledNet.netMode;
          fwdTcp            = compiledNet.fwdTcpCsv;
          fwdUdp            = compiledNet.fwdUdpCsv;
          netArgs           = compiledNet.netArgsList;
          passtFwdArgs      = compiledNet.passtFwdArgsList;
          shareArgs         = compiledNet.extraShareArgsList;
          chShares          = compiledNet.chSharesList;
        } + "\n";
      };
    }
  ) normalizedAppVms);

  /**
    Static-PIE `musl` Rust multi-backend VMM launcher (`qemu-kvm`, QEMU x86
    `microvm`, Rust `cloud-hypervisor`, and Rust `crosvm` + `virtio-gpu` cross-domain)
    invoked by `kikko-app-vm@.service`, reading root-verified `/etc/kikko/app-vms/<instance>.json`
    while preserving zero Host `/nix/store` sharing across all `storeBackend` modes.

    # Type

    ```nix
    Derivation
    ```
  */
  startKikkoAppVmInstance = pkgs.runCommand "start-kikko-app-vm-instance" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Host CLI (`kikko-app`) for launching, listing, stopping, checkpointing, and
    restarting compartmentalized GUI App VMs over direct `AF_VSOCK` and `waypipe`,
    backed by static-PIE `musl` `kikko-vm-cli` (zero Bash, zero `socat`, zero `pgrep`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoAppCli = pkgs.runCommand "kikko-app" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/kikko-app"
  '';

  /**
    XDG `.desktop` launcher derivations exposing each configured App VM in Fuzzel on the Host.

    # Type

    ```nix
    [Derivation]
    ```
  */
  appDesktopItems = map (vm:
    let
      desktopTitle = vm.desktopName or "${vm.shortAlias} (App VM)";
    in
    pkgs.makeDesktopItem {
      name = "kikko-${vm.appKey}";
      desktopName = desktopTitle;
      comment = vm.description;
      exec = "${kikkoAppCli}/bin/kikko-app ${vm.shortAlias} %U";
      terminal = false;
      categories = [ "Application" ];
    }
  ) normalizedAppVms;

  acpiStopAppVm = pkgs.runCommand "kikko-acpi-stop" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';
in
{
  /**
    Compartmentalized GUI App VM records and launcher derivations published under
    `config.kikko.microvm`.

    # Type

    ```nix
    AttrSet
    ```
  */
  kikko.microvm = {
    inherit
      normalizedAppVms
      appVmProfiles
      startKikkoAppVmInstance
      kikkoAppCli;
  };

  environment.etc = appVmEtcEntries;

  systemd.services =
    {
      kikko-app-vm-storage = lib.mkIf (normalizedAppVms != []) {
        description = "Provision Kikko GUI App VM State Directories/Subvolumes and Quotas (${storagePlan.filesystem})";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" "kikko-storage-init.service" ];
        requires = [ "kikko-storage-init.service" ];
        unitConfig = {
          RequiresMountsFor = [ vmBaseStateDir devWorkspacesDir ];
        };
        path =
          (with pkgs; [ coreutils e2fsprogs linuxquota ])
          ++ lib.optional isolateVmUids pkgs.acl
          ++ lib.optional (storagePlan.filesystem == "bcachefs") pkgs.bcachefs-tools
          ++ lib.optional (storagePlan.filesystem == "xfs") pkgs.xfsprogs
          ++ lib.optional (storagePlan.filesystem == "zfs") pkgs.zfs;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          ${lib.optionalString isolateVmUids ''
            if [ -d "/home/${devUser}" ] && [ ! -L "/home/${devUser}" ]; then
              setfacl -m g:${vmWsGroup}:x "/home/${devUser}" || true
            fi
            if [ -d "${devWorkspacesDir}" ] && [ ! -L "${devWorkspacesDir}" ]; then
              setfacl -m g:${vmWsGroup}:x "${devWorkspacesDir}" || true
            fi
          ''}
          ${lib.optionalString (enableWorkspaceQuota && storagePlan.filesystem == "ext4") ''
            quotaon -P ${lib.escapeShellArg storagePlan.capabilities.workspaceQuotaMount} 2>/dev/null || true
          ''}

          ${lib.concatMapStringsSep "\n" (vm:
            let
              projid     = vm.appProjId;
              vmQuotaKiB = toString (vm.workspaceQuotaGiB * 1024 * 1024);
              vmQuotaGiB = toString vm.workspaceQuotaGiB;
            in ''
              state_subvol="${vmBaseStateDir}/${vm.appKey}"
              work_dir="${devWorkspacesDir}/${vm.appKey}"
              if [ -L "$state_subvol" ] || [ -L "$work_dir" ]; then
                echo "kikko-app-vm-storage: refusing symlinked App VM directory ($state_subvol / $work_dir)" >&2
                exit 1
              fi
              if [ ! -d "$state_subvol" ]; then
                ${if storagePlan.filesystem == "bcachefs" then ''
                  ${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-ctl subvol create --fallback-mkdir "$state_subvol"
                '' else ''
                  mkdir -p "$state_subvol"
                ''}
              fi
              ${if isolateVmUids then ''
                chown -h ${vm.vmUser}:${vm.vmUser} "$state_subvol"
                chmod 0700 "$state_subvol"
                if [ -f "$state_subvol/root.ext4.img" ] && [ ! -L "$state_subvol/root.ext4.img" ]; then
                  chown -h ${vm.vmUser}:${vm.vmUser} "$state_subvol/root.ext4.img"
                  chmod 0600 "$state_subvol/root.ext4.img"
                fi
              '' else ''
                chown -h ${devUser}:kvm "$state_subvol"
                chmod 0750 "$state_subvol"
              ''}
              ${lib.optionalString (storagePlan.filesystem == "bcachefs") ''
                bcachefs set-file-option \
                  --compression=none \
                  --background_compression=none \
                  --data_checksum=none \
                  "$state_subvol" || true
              ''}

              mkdir -p "$work_dir"
              ${if isolateVmUids then ''
                chown -h ${devUser}:${vm.vmUser} "$work_dir"
                chmod 2770 "$work_dir"
                setfacl -m "u:${vm.vmUser}:rwX,d:u:${vm.vmUser}:rwX,u:${devUser}:rwX,d:u:${devUser}:rwX" "$work_dir" || true
              '' else ''
                chown -h ${devUser}:users "$work_dir"
                chmod 0750 "$work_dir"
              ''}

              # Host-owned per-App-VM socket directory (2750 devUser:vmGroup, setgid) so Host relays
              # (`kikko-wayland-relay` for crosvm-gpu) create sockets group-owned by vmGroup without
              # ever binding/unlinking inside a VM-owned `/run` dir.
              host_sock_dir="/run/kikko-host-app-${vm.appKey}"
              if [ -L "$host_sock_dir" ]; then
                echo "kikko-app-vm-storage: refusing symlinked host socket dir ($host_sock_dir)" >&2
                exit 1
              fi
              install -d -m 2750 -o ${devUser} -g ${if isolateVmUids then vm.vmUser else "vmconsole"} "$host_sock_dir"
              chown -h ${devUser}:${if isolateVmUids then vm.vmUser else "vmconsole"} "$host_sock_dir"
              chmod 2750 "$host_sock_dir"

              ${lib.optionalString enableWorkspaceQuota (
                if storagePlan.filesystem == "zfs" then ''
                  chattr -p "${toString projid}" +P "$work_dir" 2>/dev/null || true
                  zfs_ds="$(zfs list -H -o name "$work_dir" 2>/dev/null || echo "${storagePlan.zfs.poolName}/home")"
                  zfs set "projectquota@${toString projid}=${vmQuotaGiB}G" "$zfs_ds" 2>/dev/null || true
                '' else ''
                  chattr -p "${toString projid}" +P "$work_dir" || true
                  setquota -P "${vm.appKey}" 0 ${vmQuotaKiB} 0 0 ${lib.escapeShellArg storagePlan.capabilities.workspaceQuotaMount} || true
                ''
              )}
            ''
          ) normalizedAppVms}
        '';
      };

      "kikko-app-vm@" = lib.mkIf (normalizedAppVms != []) {
        description = "Hardened Compartmentalized Wayland GUI App VM (%i)";
        after = [ "network.target" "kikko-storage-init.service" "kikko-app-vm-storage.service" "kikko-kvm-autoload.service" "kikko-kernel-lockdown.service" ];
        requires = [ "kikko-app-vm-storage.service" ];
        # Never close running GUI App VMs (`app-firefox`, `app-libreoffice`) during `nixos-rebuild switch`
        restartIfChanged = false;

        serviceConfig = {
          Type = "simple";
          Slice = "ai-sandbox.slice";
          User = devUser;
          Group = if isolateVmUids then "kvm" else "vmconsole";
          SupplementaryGroups = if isolateVmUids then [ "kvm" ] else [ "kvm" "users" ];
          UMask = "0007";

          RuntimeDirectory = "kikko-app-%i";
          RuntimeDirectoryMode = "2770";
          ExecStartPre  = "+${prepareVmClosureStore} /etc/kikko/app-vms/%i.json";
          ExecStart     = "${startKikkoAppVmInstance} %i";
          ExecStop      = "${acpiStopAppVm} app %i";
          TimeoutStopSec = 35;
          KillMode      = "mixed";
          ExecStartPost = "-+${kikkoNftSyncCmd} app-open %i";
          ExecStopPost  = "-+${kikkoNftSyncCmd} app-close %i";
          Restart = "on-failure";

          CPUAccounting = true;
          CPUWeight = vmCgroupCpuWeight;
          MemoryAccounting = true;
          MemoryHigh = vmCgroupMemoryHigh;
          MemoryMax = vmCgroupMemoryMax;
          MemorySwapMax = vmCgroupMemorySwapMax;
          TasksAccounting = true;
          TasksMax = vmCgroupTasksMax;
          IOAccounting = true;
          OOMPolicy = "kill";
          OOMScoreAdjust = 500;

          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = "tmpfs";
          # Isolate `/run` into a private tmpfs with strictly this App VM's runtime directory
          # (plus root-only systemd control paths for `ExecStartPost` `kikkoNftSyncCmd`).
          TemporaryFileSystem = "/run:mode=0755";
          ProtectProc = "invisible";
          DevicePolicy = "closed";
          DeviceAllow = [
            "/dev/kvm rw"
            "/dev/vhost-vsock rw"
            "/dev/vhost-net rw"
          ];
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectHostname = true;
          ProtectClock = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          # Deny high-risk kernel syscall classes (also block `@mount` whenever no App VM needs
          # mount namespaces for `passt` (`pivot_root`) or `virtiofsd --sandbox=namespace`)
          SystemCallFilter =
            let
              anyAppNeedsMount = lib.any (v:
                (v.workspaceBackend or "9p") == "virtiofs"
                || (v.storeBackend or "squashfs") == "hardlink-virtiofs"
                || (v.network.mode or "passt") == "passt"
                || builtins.elem (v.hypervisor or "qemu-kvm") [ "cloud-hypervisor" "crosvm" ]
              ) normalizedAppVms;
            in
            [
              "~@clock"
              "~@cpu-emulation"
              "~@debug"
              "~@module"
              "~@obsolete"
              "~@raw-io"
              "~@reboot"
              "~@swap"
            ]
            ++ lib.optional (!anyAppNeedsMount) "~@mount";
          BindPaths = [
            "/run/kikko-app-%i"
            "-/run/kikko-host-app-%i"
            "-${vmBaseStateDir}/%i"
            "-${devWorkspacesDir}/%i"
          ];
          BindReadOnlyPaths = [
            "/nix/store"
            "-/nix/.kikko-vm-closures"
          ];
        };
      };
    }
    // builtins.listToAttrs (
      lib.concatMap (vm:
        let
          isGpu    = (vm.gui.accel or "waypipe") == "crosvm-gpu";
          rwShares = map (s: "-${s.hostPath}") (builtins.filter (s: !(s.readOnly or true)) (vm.extraShares or []));
          roShares = map (s: "-${s.hostPath}") (builtins.filter (s: s.readOnly or true) (vm.extraShares or []));
          hw       = vm.hardware or { usb = []; serial = []; vfioPci = []; };
          hwUsb    = hw.usb or [];
          hwSerial = hw.serial or [];
          hwVfio   = hw.vfioPci or [];
          isTap    = (vm.network.mode or "passt") == "tap";
          allDeviceAllow =
            lib.optionals isGpu [ "/dev/udmabuf rw" "char-drm rw" ]
            ++ lib.optional isTap "/dev/net/tun rw"
            ++ lib.optional (hwUsb != []) "char-usb_device rw"
            ++ map (p: "${p} rw") hwSerial
            ++ lib.optionals (hwVfio != []) [ "/dev/vfio/vfio rw" "char-vfio rw" ];
          allRwBindPaths =
            lib.optional isGpu "-/dev/dri"
            ++ rwShares
            ++ lib.optional (hwUsb != []) "-/dev/bus/usb"
            ++ map (p: "-${p}") hwSerial
            ++ lib.optional (hwVfio != []) "-/dev/vfio";
        in
        lib.optional (isolateVmUids || isGpu || allRwBindPaths != [] || roShares != [] || allDeviceAllow != []) {
          name  = "kikko-app-vm@${vm.appKey}";
          value = {
            overrideStrategy = "asDropin";
            serviceConfig =
              (lib.optionalAttrs isolateVmUids {
                User = vm.vmUser;
                Group = vm.vmUser;
              })
              // (lib.optionalAttrs isGpu {
                SupplementaryGroups = [ "video" "render" ];
              })
              // (lib.optionalAttrs (allDeviceAllow != []) {
                DeviceAllow = allDeviceAllow;
              })
              // (lib.optionalAttrs (allRwBindPaths != []) {
                BindPaths = allRwBindPaths;
              })
              // (lib.optionalAttrs (isGpu || roShares != []) {
                BindReadOnlyPaths =
                  (lib.optionals isGpu [ "-/run/opengl-driver" "-/run/opengl-driver-32" ])
                  ++ roShares;
              })
              // (lib.optionalAttrs (hwVfio != []) {
                LimitMEMLOCK = "infinity";
              });
          };
        }
      ) normalizedAppVms
    );

  environment.systemPackages = lib.optionals (normalizedAppVms != []) ([ kikkoAppCli ] ++ appDesktopItems);
}
