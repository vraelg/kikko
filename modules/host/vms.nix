# modules/host/vms.nix
# =============================================================================
# Kikko Host VM Closure Staging, Storage Quotas & `ai-vm@.service` Supervision
# =============================================================================
/**
  Defines Kikko's Host-side Sandbox VM hypervisor plumbing: root-validated
  `kikko-prepare-vm-closure-store` CoW staging, `/boot` FAT32 metadata mirroring
  (`kikko-sync-boot-meta`), multi-backend `kikko-storage-init.service` subvolume
  and project-quota provisioning, `ai-sandbox.slice` cgroup v2 caps, and the
  hardened `ai-vm@<name>.service` template unit (with `SIGRTMIN+8` Waybar push).

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, kikkoCli
, storagePlan
, normalizedVms
, normalizedAppVms ? []
, hostConfig
, adminUser
, devUser
, isolateVmUids ? true
, vmWsGroup ? "kikko-vm-ws"
, vmBaseStateDir
, devWorkspacesDir
, vmCgroupCpuWeight
, vmCgroupMemoryHigh
, vmCgroupMemoryMax
, vmCgroupMemorySwapMax
, vmCgroupTasksMax
, vmSliceMemoryHigh
, vmSliceMemoryMax
, isPhase1 ? false
}:

let
  /**
    Activation garbage-collector pruning obsolete `/nix/.kikko-vm-closures/<profileKey>`
    directories (and abandoned `.staging-*` / `.lock-*` leftovers) that do not belong to
    any Sandbox or App VM in the currently activated Host generation or any live
    `booted.json` previous-generation VM, backed by static-PIE Rust `kikko-vm-cli`.

    # Type

    ```nix
    Derivation
    ```
  */
  gcVmClosureStoresScript = pkgs.runCommand "kikko-gc-vm-closure-stores" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Root-executed, `flock`-serialized `ExecStartPre` helper materializing an isolated,
    closure-only `/nix/.kikko-vm-closures/<profileKey>` directory (`root:root`, `0755`)
    strictly from `guestClosureInfo/store-paths` via same-mount `bcachefs` `FICLONE`
    CoW reflinks whenever `:storeBackend == "hardlink-virtiofs"`.

    Verifies `0:0` root ownership on the `.json` manifest via TOCTOU-free `open`+`fstat`
    inside static-PIE Rust `kikko-vm-cli` without Bash or `source`.

    # Type

    ```nix
    Derivation
    ```
  */
  prepareVmClosureStore = pkgs.runCommand "kikko-prepare-vm-closure-store" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Idempotent `ExecStartPre` helper (`kikko-prepare-vfs-store`) staging a minimal
    `virtiofsd`-only `/nix/.kikko-vmm-stores/vfs-{sandbox,app}-<slot>` store (zero
    QEMU/passt/Guest images) and optional `hardlink-virtiofs` closure store for
    dedicated `kikko-virtiofs-{vm,app}@.service` units.

    # Type

    ```nix
    Derivation
    ```
  */
  prepareVfsClosureStore = pkgs.runCommand "kikko-prepare-vfs-store" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Dedicated per-VM `virtiofsd` supervisor (`kikko-virtiofs-supervisor`) invoked by
    `kikko-virtiofs-{vm,app}@.service`, launching one `--sandbox=namespace --seccomp=kill`
    `virtiofsd` daemon per share (`pivot_root` + `umount2(oldroot)`) and signalling
    `sd_notify("READY=1")` once every vhost-user socket is live.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoVirtiofsSupervisor = pkgs.runCommand "kikko-virtiofs-supervisor" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Stop-time root `ExecStopPost` helper (`kikko-teardown-vm-hw`) deleting a VM's
    ephemeral Host L2 `tap` interface and revoking its per-UID `/dev/vfio/<group>`
    ACL when `ai-vm@` or `kikko-app-vm@` stops.

    # Type

    ```nix
    Derivation
    ```
  */
  teardownVmHw = pkgs.runCommand "kikko-teardown-vm-hw" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Graceful ACPI shutdown helper (`ExecStop`) sending `system_powerdown` over a
    Sandbox VM's QMP socket (`/run/ai-vm-<id>/qmp.sock`) directly via `AF_UNIX`
    in static-PIE `kikko-vm-cli` (zero `socat`, zero Bash) and waiting up to 25s
    for clean guest poweroff before systemd falls back to `SIGTERM`/`SIGKILL`.

    # Type

    ```nix
    Derivation
    ```
  */
  acpiStopAiVm = pkgs.runCommand "kikko-acpi-stop" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  /**
    Idempotent Host script that flushes `/boot` + `/boot/efi` VFS/FAT32 metadata to NVMe
    (`sync -f`) and mirrors lightweight bootloader configuration & EFI binaries
    (`limine.conf`, `grub.cfg`, `EFI/`) — intentionally excluding any detached LUKS
    header (`kikko-root-luks.hdr`) — into `0700 root:root` `/var/backups/kikko-boot-meta`
    on the journaled/checksummed root filesystem for instant FAT32 ESP recovery.

    # Type

    ```nix
    Derivation
    ```
  */
  syncAndMirrorBootMetaScript = pkgs.writeShellScript "kikko-sync-boot-meta" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.rsync ]}:$PATH"

    if [ -d /boot ]; then
      sync -f /boot 2>/dev/null || sync
    fi
    if [ -d /boot/efi ]; then
      sync -f /boot/efi 2>/dev/null || true
    fi

    backup_dir="/var/backups/kikko-boot-meta"
    install -d -m 0700 -o root -g root /var/backups "$backup_dir"

    for f in \
      /boot/limine.conf \
      /boot/limine/limine.conf \
      /boot/limine-bios.sys \
      /boot/limine/limine-bios.sys \
      /boot/grub/grub.cfg
    do
      if [ -f "$f" ] && [ ! -L "$f" ]; then
        rel="''${f#/boot/}"
        install -D -m 0600 -o root -g root "$f" "''${backup_dir}/''${rel}"
      fi
    done

    if [ -d /boot/EFI ] && [ ! -L /boot/EFI ]; then
      install -d -m 0700 -o root -g root "''${backup_dir}/EFI"
      rsync -rlptD --safe-links --delete --chmod=Du=rwx,Dg=,Do=,Fu=rw,Fg=,Fo= /boot/EFI/ "''${backup_dir}/EFI/"
    elif [ -d /boot/efi/EFI ] && [ ! -L /boot/efi/EFI ]; then
      install -d -m 0700 -o root -g root "''${backup_dir}/efi/EFI"
      rsync -rlptD --safe-links --delete --chmod=Du=rwx,Dg=,Do=,Fu=rw,Fg=,Fo= /boot/efi/EFI/ "''${backup_dir}/efi/EFI/"
    fi
  '';

  systemdSlices = {
    ai-sandbox = {
      description = "Resource-Isolated Slice for AI Sandbox & App VMs";
      sliceConfig = {
        CPUAccounting = true;
        CPUWeight = vmCgroupCpuWeight;
        MemoryAccounting = true;
        MemoryHigh = vmSliceMemoryHigh;
        MemoryMax = vmSliceMemoryMax;
        TasksAccounting = true;
        IOAccounting = true;
      };
    };
  };

  systemdServices = {
    kikko-storage-init = {
      description = "Provision Kikko VM State Directories/Subvolumes and Workspace Quotas (${storagePlan.filesystem})";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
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

        if [ ! -d "/.snapshots" ]; then
          ${if storagePlan.filesystem == "btrfs" then
              if isPhase1 then ''
                btrfs subvolume create "/.snapshots" 2>/dev/null || mkdir -p "/.snapshots"
              '' else ''
                ${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-ctl subvol create --fallback-mkdir "/.snapshots"
              ''
            else if storagePlan.filesystem == "bcachefs" then
              if isPhase1 then ''
                bcachefs subvolume create "/.snapshots" 2>/dev/null || mkdir -p "/.snapshots"
              '' else ''
                ${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-ctl subvol create --fallback-mkdir "/.snapshots"
              ''
            else ''
              mkdir -p "/.snapshots"
            ''}
        fi
        chown root:root "/.snapshots"
        chmod 0700 "/.snapshots"

        ${lib.optionalString (storagePlan.filesystem == "btrfs" && storagePlan.enableWorkspaceQuota) ''
          btrfs quota enable --simple "/home" 2>/dev/null || true
        ''}
        ${lib.optionalString (storagePlan.filesystem == "bcachefs") ''
          bcachefs set-file-option \
            --compression=zstd:3 \
            --background_compression=none \
            "/nix" || true
        ''}

        mkdir -p "/nix/.kikko-vm-closures" "/nix/.kikko-vmm-stores" "${vmBaseStateDir}" "${devWorkspacesDir}"
        chown root:root "/nix/.kikko-vm-closures" "/nix/.kikko-vmm-stores"
        chmod 0755 "/nix/.kikko-vm-closures" "/nix/.kikko-vmm-stores"
        chown root:kvm "${vmBaseStateDir}"
        chmod ${if isolateVmUids then "0711" else "0751"} "${vmBaseStateDir}"
        chown ${devUser}:users "${devWorkspacesDir}"
        chmod 0750 "${devWorkspacesDir}"
        ${lib.optionalString isolateVmUids ''
          if [ -d "${vmBaseStateDir}/.checkpoints" ] && [ ! -L "${vmBaseStateDir}/.checkpoints" ]; then
            chown -h root:root "${vmBaseStateDir}/.checkpoints"
            chmod 0700 "${vmBaseStateDir}/.checkpoints"
          fi
          if [ -d "/home/${devUser}" ] && [ ! -L "/home/${devUser}" ]; then
            setfacl -m g:${vmWsGroup}:x "/home/${devUser}" || true
          fi
          setfacl -m g:${vmWsGroup}:x "${devWorkspacesDir}" || true
        ''}
        if [ -d "/home/${devUser}" ] && [ ! -L "/home/${devUser}" ]; then
          setfacl -m u:${adminUser}:x "/home/${devUser}" || true
        fi
        setfacl -m u:${adminUser}:rx "${devWorkspacesDir}" || true
        ${lib.optionalString (storagePlan.enableWorkspaceQuota && storagePlan.filesystem == "ext4") ''
          quotaon -P ${lib.escapeShellArg storagePlan.capabilities.workspaceQuotaMount} 2>/dev/null || true
        ''}

        ${lib.concatMapStringsSep "\n" (vm:
          let
            projid     = vm.projId;
            vmQuotaKiB = toString (vm.workspaceQuotaGiB * 1024 * 1024);
            vmQuotaGiB = toString vm.workspaceQuotaGiB;
          in ''
            state_subvol="${vmBaseStateDir}/${vm.id}"
            work_dir="${devWorkspacesDir}/${vm.id}"

            if [ -L "$state_subvol" ] || [ -L "$work_dir" ]; then
              echo "kikko-storage-init: refusing symlinked VM directory ($state_subvol / $work_dir)" >&2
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

            ${lib.optionalString storagePlan.enableWorkspaceQuota (
              if storagePlan.filesystem == "btrfs" then ''
                if btrfs subvolume show "$work_dir" >/dev/null 2>&1; then
                  btrfs qgroup limit "${vmQuotaGiB}G" "$work_dir" || true
                else
                  echo "kikko-storage-init: WARNING: $work_dir is not a Btrfs subvolume; ${vmQuotaGiB}G workspace quota not enforced" >&2
                fi
              '' else if storagePlan.filesystem == "zfs" then ''
                chattr -p "${toString projid}" +P "$work_dir" 2>/dev/null || true
                zfs_ds="$(zfs list -H -o name "$work_dir" 2>/dev/null || echo "${storagePlan.zfs.poolName}/home")"
                zfs set "projectquota@${toString projid}=${vmQuotaGiB}G" "$zfs_ds" 2>/dev/null || true
              '' else ''
                chattr -p "${toString projid}" +P "$work_dir" || true
                setquota -P "${vm.id}" 0 ${vmQuotaKiB} 0 0 ${lib.escapeShellArg storagePlan.capabilities.workspaceQuotaMount} || true
              ''
            )}
          ''
        ) normalizedVms}

        "${syncAndMirrorBootMetaScript}" || true
      '';
    };
  } // lib.optionalAttrs (!isPhase1) {
    "ai-vm@" = {
      description = "Hardened Rootless NixOS Sandbox VM Instance (%i)";
      after = [ "network.target" "kikko-storage-init.service" "kikko-kvm-autoload.service" "kikko-kernel-lockdown.service" ];
      requires = [ "kikko-storage-init.service" ];
      restartIfChanged = false;

      serviceConfig = {
        Type = "simple";
        Slice = "ai-sandbox.slice";
        User = devUser;
        Group = if isolateVmUids then "kvm" else "vmconsole";
        SupplementaryGroups = if isolateVmUids then [ "kvm" ] else [ "kvm" "users" ];
        UMask = "0007";

        RuntimeDirectory = "ai-vm-%i";
        RuntimeDirectoryMode = "0750";
        ExecStartPre  = "+${prepareVmClosureStore} /etc/kikko/vms/%i.json";
        ExecStart     = "${kikkoCli.startAiVmInstance} %i";
        ExecStop      = "${acpiStopAiVm} sandbox %i";
        TimeoutStopSec = 35;
        KillMode      = "mixed";
        ExecStartPost = "-+${pkgs.procps}/bin/pkill -x -RTMIN+8 waybar";
        ExecStopPost  = [
          "-+${teardownVmHw} /etc/kikko/vms/%i.json"
          "-+${pkgs.procps}/bin/pkill -x -RTMIN+8 waybar"
        ];
        Restart       = "on-failure";
        # Exceed `supervise_helpers_teardown`'s 1500 ms SIGTERM->SIGKILL bound so
        # `kikko-virtiofs-vm@%i` finishes tearing down single-accept `virtiofsd`
        # children before `ai-vm@%i` auto-restarts and pulls in fresh sockets.
        RestartSec    = 2;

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
        # Isolate `/run` into a private tmpfs with strictly this VM's runtime directory
        # bound in, preventing lateral cross-VM socket access across shared `devUser` units.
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
        # Deny high-risk kernel syscall classes on all Sandbox VMs (per-VM `ai-vm@<id>` drop-ins
        # append `~@mount` for every VM that does not use `passt`; `virtiofsd` runs separately
        # inside `kikko-virtiofs-vm@<id>.service`).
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
          "/run/ai-vm-%i"
          "-${vmBaseStateDir}/%i"
        ];
        # Host `/nix/store` is NEVER bind-mounted in full; per-VM `ai-vm@<id>` drop-ins bind
        # strictly `/nix/.kikko-vmm-stores/sandbox-<id>:/nix/store` (minimal VMM closure only).
        # Workspace & `extraShares` are NOT mounted in `ai-vm@` when `workspaceBackend = "virtiofs"`
        # (handled exclusively inside the dedicated `kikko-virtiofs-vm@<id>.service` unit).
      };
    };

    "kikko-virtiofs-vm@" = {
      description = "Isolated Namespace-Sandboxed VirtIO-FS Daemon for Sandbox VM (%i)";
      after = [ "kikko-storage-init.service" ];
      requires = [ "kikko-storage-init.service" ];
      partOf = [ "ai-vm@%i.service" ];
      onFailure = [ "kikko-virtiofs-fail-vm@%i.service" ];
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

        RuntimeDirectory = "kikko-vfs-vm-%i";
        RuntimeDirectoryMode = "0750";
        ExecStartPre = "+${prepareVfsClosureStore} /etc/kikko/vms/%i.json";
        ExecStart = "${kikkoVirtiofsSupervisor} sandbox %i";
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
        # Host `/proc` remains globally `hidepid=2,gid=proc`, and after `pivot_root` each
        # daemon has zero `/proc`, `/sys`, `/dev`, `/nix/store`, `/run`, or network stack.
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
          "/run/kikko-vfs-vm-%i"
          "-/run/systemd/notify"
        ];
      };
    };

    # Fires ONLY on unexpected non-zero crash (`SIGSYS`/`SIGSEGV`) of `kikko-virtiofs-vm@%i`
    # (never on clean `0` vhost-user EOF disconnect), recovering a wedged VMM cleanly without
    # `BindsTo=` cancelling `ai-vm@%i`'s `Restart=on-failure` timer.
    "kikko-virtiofs-fail-vm@" = {
      description = "Recover Sandbox VM (%i) After Unexpected VirtIO-FS Daemon Crash";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.systemd}/bin/systemctl try-restart ai-vm@%i.service";
      };
    };
  } // {

    kikko-host-boot-hook = lib.mkIf ((hostConfig.bootScript or "") != "") {
      description = "Kikko Host Root Boot Provisioning Hook";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" "network.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = hostConfig.bootScript;
    };

    kikko-host-user-hook = lib.mkIf ((hostConfig.userInitScript or "") != "") {
      description = "Kikko Host Administrator Provisioning Hook";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" "kikko-host-boot-hook.service" ];
      serviceConfig = {
        Type = "oneshot";
        User = adminUser;
        Group = "users";
        WorkingDirectory = "/home/${adminUser}";
        RemainAfterExit = true;
      };
      script = hostConfig.userInitScript;
    };
  };
in
{
  inherit
    prepareVmClosureStore
    prepareVfsClosureStore
    kikkoVirtiofsSupervisor
    teardownVmHw
    gcVmClosureStoresScript
    syncAndMirrorBootMetaScript
    systemdSlices
    systemdServices;
}
