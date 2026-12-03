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
    adminUser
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
  inherit (config.kikko.host) prepareVmClosureStore prepareVfsClosureStore kikkoVirtiofsSupervisor teardownVmHw kikkoNftSyncCmd;
  ldPreloadSource =
    if (config.environment.etc or {}) ? "ld-nix.so.preload" then
      config.environment.etc."ld-nix.so.preload".source
    else
      null;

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
      workspaceBackend = vm.workspaceBackend or "virtiofs";
      guiAccel         = vm.gui.accel or "waypipe";
      clipMode     = vm.gui.clipboard or "shared";
      compiledNet  = vmRuntimeHelpers.compileVmNetAndShares {
        inherit vm;
        runDir = "/run/kikko-app-${vm.appKey}";
      };
      useVfsWs = workspaceBackend == "virtiofs" || builtins.elem hv [ "cloud-hypervisor" "crosvm" ];
      needsVfs = useVfsWs || storeBackend == "hardlink-virtiofs";
      vmmClosureInfo = pkgs.closureInfo {
        rootPaths =
          [
            startKikkoAppVmInstance
            acpiStopAppVm
            pkgs.kikko-ipc-helpers
            pkgs.coreutils
            pkgs.e2fsprogs
          ]
          ++ lib.optional (hv == "qemu-kvm" || hv == "microvm") pkgs.qemu_kvm
          ++ lib.optional (hv == "cloud-hypervisor") pkgs.cloud-hypervisor
          ++ lib.optional (hv == "crosvm") pkgs.crosvm
          ++ lib.optional (compiledNet.netMode == "passt" || hv == "cloud-hypervisor" || hv == "crosvm") pkgs.passt
          ++ lib.optionals (guiAccel == "crosvm-gpu" && (config ? hardware) && (config.hardware ? graphics)) (
            lib.optional ((config.hardware.graphics.package or null) != null) config.hardware.graphics.package
            ++ (config.hardware.graphics.extraPackages or [])
          )
          ++ lib.optional (ldPreloadSource != null) ldPreloadSource;
      };
      vfsClosureInfo =
        if needsVfs then
          pkgs.closureInfo {
            rootPaths =
              [
                kikkoVirtiofsSupervisor
                pkgs.kikko-ipc-helpers
                pkgs.virtiofsd
              ]
              ++ lib.optional (ldPreloadSource != null) ldPreloadSource;
          }
        else
          null;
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
          vmmClosurePaths   = "${vmmClosureInfo}/store-paths";
          vfsClosurePaths   = if vfsClosureInfo != null then "${vfsClosureInfo}/store-paths" else "";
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
          (with pkgs; [ coreutils e2fsprogs linuxquota acl ])
          ++ lib.optional (storagePlan.filesystem == "btrfs") pkgs.btrfs-progs
          ++ lib.optional (storagePlan.filesystem == "bcachefs") pkgs.bcachefs-tools
          ++ lib.optional (storagePlan.filesystem == "xfs") pkgs.xfsprogs
          ++ lib.optional (storagePlan.filesystem == "zfs") pkgs.zfs;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          ${lib.optionalString (enableWorkspaceQuota && storagePlan.filesystem == "btrfs") ''
            btrfs quota enable --simple "/home" 2>/dev/null || true
          ''}
          ${lib.optionalString isolateVmUids ''
            if [ -d "/home/${devUser}" ] && [ ! -L "/home/${devUser}" ]; then
              setfacl -m g:${vmWsGroup}:x "/home/${devUser}" || true
            fi
            if [ -d "${devWorkspacesDir}" ] && [ ! -L "${devWorkspacesDir}" ]; then
              setfacl -m g:${vmWsGroup}:x "${devWorkspacesDir}" || true
            fi
          ''}
          if [ -d "/home/${devUser}" ] && [ ! -L "/home/${devUser}" ]; then
            setfacl -m u:${adminUser}:x "/home/${devUser}" || true
          fi
          if [ -d "${devWorkspacesDir}" ] && [ ! -L "${devWorkspacesDir}" ]; then
            setfacl -m u:${adminUser}:rx "${devWorkspacesDir}" || true
          fi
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
                ${if storagePlan.filesystem == "btrfs" || storagePlan.filesystem == "bcachefs" then ''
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
              ${lib.optionalString (storagePlan.filesystem == "btrfs") ''
                chattr +C "$state_subvol" || true
              ''}
              ${lib.optionalString (storagePlan.filesystem == "bcachefs") ''
                bcachefs set-file-option \
                  --compression=none \
                  --background_compression=none \
                  --data_checksum=none \
                  "$state_subvol" || true
              ''}

              if [ ! -d "$work_dir" ]; then
                ${if storagePlan.filesystem == "btrfs" then ''
                  btrfs subvolume create "$work_dir" 2>/dev/null || mkdir -p "$work_dir"
                '' else ''
                  mkdir -p "$work_dir"
                ''}
              fi
              ${if isolateVmUids then ''
                chown -h ${devUser}:${vm.vmUser} "$work_dir"
                chmod 2770 "$work_dir"
                setfacl -m "u:${vm.vmUser}:rwX,d:u:${vm.vmUser}:rwX,u:${devUser}:rwX,d:u:${devUser}:rwX,u:${adminUser}:rwX,d:u:${adminUser}:rwX" "$work_dir" || true
              '' else ''
                chown -h ${devUser}:users "$work_dir"
                chmod 0750 "$work_dir"
                setfacl -m "u:${devUser}:rwX,d:u:${devUser}:rwX,u:${adminUser}:rwX,d:u:${adminUser}:rwX" "$work_dir" || true
              ''}

              # Host-owned per-App-VM socket directory (2750 devUser:vmGroup, setgid) so Host relays
              # (`kikko-wayland-relay` for crosvm-gpu) create sockets group-owned by vmGroup without
              # ever binding/unlinking inside a VM-owned `/run` dir. Grant `adminUser` `rwx` ACL so
              # `admin` runs `crosvm-gpu` App VMs with full parity while `vm.vmUser` stays `r-x`.
              host_sock_dir="/run/kikko-host-app-${vm.appKey}"
              if [ -L "$host_sock_dir" ]; then
                echo "kikko-app-vm-storage: refusing symlinked host socket dir ($host_sock_dir)" >&2
                exit 1
              fi
              install -d -m 2750 -o ${devUser} -g ${if isolateVmUids then vm.vmUser else "vmconsole"} "$host_sock_dir"
              chown -h ${devUser}:${if isolateVmUids then vm.vmUser else "vmconsole"} "$host_sock_dir"
              chmod 2750 "$host_sock_dir"
              setfacl -m "u:${adminUser}:rwx" "$host_sock_dir" || true

              ${lib.optionalString enableWorkspaceQuota (
                if storagePlan.filesystem == "btrfs" then ''
                  if btrfs subvolume show "$work_dir" >/dev/null 2>&1; then
                    btrfs qgroup limit "${vmQuotaGiB}G" "$work_dir" || true
                  else
                    echo "kikko-app-vm-storage: WARNING: $work_dir is not a Btrfs subvolume; ${vmQuotaGiB}G workspace quota not enforced" >&2
                  fi
                '' else if storagePlan.filesystem == "zfs" then ''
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
          ExecStopPost  = [
            "-+${teardownVmHw} /etc/kikko/app-vms/%i.json"
            "-+${kikkoNftSyncCmd} app-close %i"
          ];
          Restart = "on-failure";
          # Exceed `supervise_helpers_teardown`'s 1500 ms SIGTERM->SIGKILL bound so
          # `kikko-virtiofs-app@%i` finishes tearing down single-accept `virtiofsd`
          # children before `kikko-app-vm@%i` auto-restarts and pulls in fresh sockets.
          RestartSec = 2;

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
          PrivatePIDs = true;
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
          # Deny high-risk kernel syscall classes on all App VMs (per-VM `kikko-app-vm@<key>`
          # drop-ins append `~@mount` for every App VM that needs neither `passt` (including
          # online `cloud-hypervisor`) nor `crosvm` mount namespaces — e.g. offline `app-libreoffice`;
          # `virtiofsd` runs separately in `kikko-virtiofs-app@`).
          SystemCallFilter = [
            "~@clock"
            "~@cpu-emulation"
            "~@debug"
            "~@module"
            "~@obsolete"
            "~@raw-io"
            "~@reboot"
            "~@swap"
            "~io_uring_setup"
            "~io_uring_enter"
            "~io_uring_register"
          ];
          BindPaths = [
            "/run/kikko-app-%i"
            "-/run/kikko-host-app-%i"
            "-${vmBaseStateDir}/%i"
          ];
          # Host `/nix/store` is NEVER bind-mounted in full; per-VM `kikko-app-vm@<key>` drop-ins
          # bind strictly `/nix/.kikko-vmm-stores/app-<key>:/nix/store` (minimal VMM closure only).
          # Workspace & `extraShares` are NOT mounted in `kikko-app-vm@` when `virtiofs` is active
          # (handled exclusively inside the dedicated `kikko-virtiofs-app@<key>.service` unit).
        };
      };

      "kikko-virtiofs-app@" = lib.mkIf (normalizedAppVms != []) {
        description = "Isolated Namespace-Sandboxed VirtIO-FS Daemon for GUI App VM (%i)";
        after = [ "kikko-storage-init.service" "kikko-app-vm-storage.service" ];
        requires = [ "kikko-app-vm-storage.service" ];
        partOf = [ "kikko-app-vm@%i.service" ];
        onFailure = [ "kikko-virtiofs-fail-app@%i.service" ];
        unitConfig.StopWhenUnneeded = true;
        restartIfChanged = false;

        serviceConfig = {
          Type = "notify";
          NotifyAccess = "main";
          Slice = "ai-sandbox.slice";
          User = devUser;
          Group = if isolateVmUids then "nogroup" else "vmconsole";
          SupplementaryGroups = lib.optionals (!isolateVmUids) [ "users" ];
          UMask = "0007";

          RuntimeDirectory = "kikko-vfs-app-%i";
          RuntimeDirectoryMode = "0750";
          ExecStartPre = "+${prepareVfsClosureStore} /etc/kikko/app-vms/%i.json";
          ExecStart = "${kikkoVirtiofsSupervisor} app %i";
          TimeoutStartSec = 20;
          TimeoutStopSec = 15;
          KillMode = "control-group";

          NoNewPrivileges = true;
          PrivateTmp = true;
          PrivatePIDs = true;
          PrivateNetwork = true;
          ProtectSystem = "strict";
          ProtectHome = "tmpfs";
          TemporaryFileSystem = "/run:mode=0755";
          DevicePolicy = "closed";
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          ProtectHostname = true;
          ProtectClock = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          # Intentionally omits `ProtectKernelTunables`, `ProtectKernelLogs`, and `ProtectProc`
          # ONLY for the ~2 ms before each `virtiofsd --sandbox=namespace` child calls
          # `unshare(NEWUSER|NEWPID|NEWNS|NEWNET)` + `mount("proc")` + `pivot_root(shared_dir)`
          # + `umount2(oldroot, MNT_DETACH)` (preventing Linux `mnt_already_visible()` `EPERM`).
          SystemCallFilter = [
            "~@clock"
            "~@cpu-emulation"
            "~@debug"
            "~@module"
            "~@obsolete"
            "~@raw-io"
            "~@reboot"
            "~@swap"
            "~io_uring_setup"
            "~io_uring_enter"
            "~io_uring_register"
          ];
          BindPaths = [
            "/run/kikko-vfs-app-%i"
            "-/run/systemd/notify"
          ];
        };
      };

      "kikko-virtiofs-fail-app@" = lib.mkIf (normalizedAppVms != []) {
        description = "Recover GUI App VM (%i) After Unexpected VirtIO-FS Daemon Crash";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.systemd}/bin/systemctl try-restart kikko-app-vm@%i.service";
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
          isTap     = (vm.network.mode or "passt") == "tap";
          isOffline = builtins.elem (vm.network.mode or "passt") [ "offline" "airgap" "none" ];
          hv        = vm.hypervisor or "qemu-kvm";
          useVfsWs = (vm.workspaceBackend or "virtiofs") == "virtiofs" || builtins.elem hv [ "cloud-hypervisor" "crosvm" ];
          useVfsSt = (vm.storeBackend or "squashfs") == "hardlink-virtiofs";
          needsVfs = useVfsWs || useVfsSt;
          needsMountNs =
            (vm.network.mode or "passt") == "passt"
            || hv == "crosvm"
            || (hv == "cloud-hypervisor" && !(builtins.elem (vm.network.mode or "passt") [ "offline" "airgap" "none" ]));
          allDeviceAllow =
            lib.optionals isGpu [ "/dev/udmabuf rw" "char-drm rw" ]
            ++ lib.optional isTap "/dev/net/tun rw"
            ++ lib.optional (hwUsb != []) "char-usb_device rw"
            ++ map (p: "${p} rw") hwSerial
            ++ lib.optionals (hwVfio != []) [ "/dev/vfio/vfio rw" "char-vfio rw" ];
          allRwBindPaths =
            lib.optional needsVfs "/run/kikko-vfs-app-${vm.appKey}"
            ++ lib.optional isGpu "-/dev/dri"
            ++ lib.optionals (!useVfsWs) ([ "-${devWorkspacesDir}/${vm.appKey}" ] ++ rwShares)
            ++ lib.optional (hwUsb != []) "-/dev/bus/usb"
            ++ map (p: "-${p}") hwSerial
            ++ lib.optional (hwVfio != []) "-/dev/vfio";
          allRoBindPaths =
            [ "/nix/.kikko-vmm-stores/app-${vm.appKey}:/nix/store" ]
            ++ lib.optionals isGpu [ "-/run/opengl-driver" "-/run/opengl-driver-32" ]
            ++ lib.optionals (!useVfsWs) roShares;
          vfsRwBindPaths =
            lib.optionals useVfsWs ([ "-${devWorkspacesDir}/${vm.appKey}" ] ++ rwShares);
          vfsRoBindPaths =
            [ "/nix/.kikko-vmm-stores/vfs-app-${vm.appKey}:/nix/store" ]
            ++ lib.optional useVfsSt "-/nix/.kikko-vm-closures/${vm.profileKey}"
            ++ lib.optionals useVfsWs roShares;
        in
        [
          {
            name  = "kikko-app-vm@${vm.appKey}";
            value = {
              overrideStrategy = "asDropin";
              serviceConfig =
                {
                  BindReadOnlyPaths = allRoBindPaths;
                }
                // (lib.optionalAttrs isolateVmUids {
                  User = vm.vmUser;
                  Group = vm.vmUser;
                })
                // (lib.optionalAttrs (!needsMountNs) {
                  SystemCallFilter = [ "~@mount" ];
                })
                // (lib.optionalAttrs isOffline {
                  IPAddressDeny = "any";
                  RestrictAddressFamilies = [ "AF_UNIX" "AF_VSOCK" ];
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
                // (lib.optionalAttrs (hwVfio != []) {
                  LimitMEMLOCK = "infinity";
                });
            } // (lib.optionalAttrs needsVfs {
              # Use `requires` + `after` (never `bindsTo`) so clean `0` EOF exits of single-accept
              # `virtiofsd` on a VMM crash never cancel `kikko-app-vm@`'s `Restart=on-failure` timer.
              requires = [ "kikko-virtiofs-app@${vm.appKey}.service" ];
              after    = [ "kikko-virtiofs-app@${vm.appKey}.service" ];
            });
          }
        ]
        ++ lib.optional needsVfs {
          name  = "kikko-virtiofs-app@${vm.appKey}";
          value = {
            overrideStrategy = "asDropin";
            serviceConfig =
              {
                BindReadOnlyPaths = vfsRoBindPaths;
              }
              // (lib.optionalAttrs isolateVmUids {
                User = vm.vmUser;
                Group = vm.vmUser;
              })
              // (lib.optionalAttrs (vfsRwBindPaths != []) {
                BindPaths = vfsRwBindPaths;
              });
          };
        }
      ) normalizedAppVms
    );

  environment.systemPackages = lib.optionals (normalizedAppVms != []) ([ kikkoAppCli ] ++ appDesktopItems);
}
