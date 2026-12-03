# modules/storage/disko.nix
# =============================================================================
# Composable Multi-Backend Disko Partition, Encryption, LVM/ZFS & Filesystem Builder
# =============================================================================
# Consumes `storagePlan` from `lib/storage.nix` and composes Disko device trees across:
#   1. Block / Partition Topology : single-disk GPT, dual-disk (`bootDisk` + `targetDisk`),
#                                   or partitionless raw ciphertext (`detachedHeader = true`)
#   2. Boot Topology              : `split` (GRUB `/boot` plain `ext4`, `grub-luks1`, `grub-luks2`,
#                                   or Limine `2G` FAT32 ESP mounted directly at `/boot`)
#                                   vs. `unified` (`/boot` inside root LUKS on `btrfs`/`ext4`/`xfs` [+linear LVM])
#   3. Encryption Layer           : `none`, `luks` (`luks1` / `luks2`), `native` (`bcachefs` / `zfs`),
#                                   or `luks+native`
#   4. Volume & Filesystem Layer  : `btrfs` (default), `bcachefs`, `zfs` (`zpool` + datasets), `xfs`,
#                                   `ext4`, `xfs+lvm`, or `ext4+lvm` (5-LV linear or 90%FREE `dm-thin` pool)
# =============================================================================
/**
  Composable Disko device-graph NixOS module driven by `lib/storage.nix` (`compileStoragePlan`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ lib, pkgs, kikkoVars, ... }:

let
  storageLib = import ../../lib/storage.nix { inherit lib; };

  vmIds              = kikkoVars.vmIds              or [];
  vmBaseStateDir     = kikkoVars.vmBaseStateDir     or "/var/lib/ai-vms";
  devWorkspacesDir   = kikkoVars.devWorkspacesDir   or "/home/dev/workspaces";
  sftpChrootDir      = kikkoVars.sftpChrootDir      or "/var/lib/sftp";
  vmWorkspaceQuotaGiB =
    if kikkoVars ? defaultVm && builtins.isAttrs kikkoVars.defaultVm && (kikkoVars.defaultVm ? workspaceQuotaGiB) then
      kikkoVars.defaultVm.workspaceQuotaGiB
    else
      64;

  storagePlan  = storageLib.resolveStoragePlan kikkoVars;
  bootMapper   = storagePlan.luksBoot.mapperName or "crypted-boot";
  rootMapper   = storagePlan.luksRoot.mapperName or "crypted-root";
  thinPoolName = storagePlan.lvm.thinPoolName    or "kikko_thinpool";

  normalizedVms = kikkoVars.normalizedVms or (map (id: {
    inherit id;
    projId            = 1000;
    workspaceQuotaGiB = vmWorkspaceQuotaGiB;
  }) vmIds);

  normalizedAppVms = kikkoVars.normalizedAppVms or [];
  appVmKeys        = map (v: v.appKey) normalizedAppVms;
  allVmDiskIds     = vmIds ++ appVmKeys;
  allQuotaWorkspaces =
    normalizedVms
    ++ (map (v: {
      id                = v.appKey;
      projId            = v.appProjId or (59800 + v.appCid);
      workspaceQuotaGiB = v.workspaceQuotaGiB or vmWorkspaceQuotaGiB;
    }) normalizedAppVms);

  relVmBaseStateDir   = lib.removePrefix "/" vmBaseStateDir;
  relDevWorkspacesDir = lib.removePrefix "/" devWorkspacesDir;
  relSftpChrootDir    = lib.removePrefix "/" sftpChrootDir;

  bcachefsSubvolumePaths =
    [
      ".snapshots"
      "home"
      "nix"
      "opt"
      "srv"
      "var"
      "var/log"
      "var/opt"
      "var/spool"
      "var/tmp"
      relSftpChrootDir
      relVmBaseStateDir
    ]
    ++ (map (id: "${relVmBaseStateDir}/${id}") allVmDiskIds);

  singleFsDirPaths =
    [
      ".snapshots"
      "home"
      "nix"
      "opt"
      "srv"
      "var"
      "var/log"
      "var/opt"
      "var/spool"
      "var/tmp"
      "root"
      "mnt"
      relSftpChrootDir
      relVmBaseStateDir
    ]
    ++ lib.optional storagePlan.boot.isUnified "boot"
    ++ (map (id: "${relVmBaseStateDir}/${id}") allVmDiskIds);

  mkVfsWorkspaceQuotaHook = quotaMount: ''
    ${lib.optionalString (storagePlan.enableWorkspaceQuota && storagePlan.filesystem == "ext4") ''
      quotaon -P ${quotaMount} 2>/dev/null || true
    ''}
    ${lib.concatMapStringsSep "\n" (v:
      let
        projId       = toString v.projId;
        slotQuotaKiB = toString ((v.workspaceQuotaGiB or vmWorkspaceQuotaGiB) * 1024 * 1024);
      in ''
        work_dir="/mnt/${relDevWorkspacesDir}/${v.id}"
        mkdir -p "$work_dir"
        ${lib.optionalString storagePlan.enableWorkspaceQuota ''
          chattr -p ${projId} +P "$work_dir" || true
          setquota -P ${projId} 0 ${slotQuotaKiB} 0 0 ${quotaMount} || true
        ''}
      ''
    ) allQuotaWorkspaces}
  '';

  # ---------------------------------------------------------------------------
  # Layer 1: Single-Filesystem Root Content (`btrfs` | `bcachefs` | `xfs` | `ext4`)
  # ---------------------------------------------------------------------------
  mkSingleFsRootContent =
    if storagePlan.filesystem == "btrfs" then {
      type      = "btrfs";
      extraArgs = [
        "-f"
        "-L" "kikko-root"
        # Verified empirically with pinned GRUB 2.12 (`grub-fstest`): GRUB's Btrfs driver
        # skips checksum validation and reads `--csum xxhash` `/@` subvolumes byte-for-byte.
        "--csum" "xxhash"
        "--sectorsize" "4096"
      ];
      subvolumes = {
        "/@" = {
          mountpoint   = "/";
          mountOptions = [ "compress=zstd:3" "noatime" ];
        };
        "/@nix" = {
          mountpoint   = "/nix";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ];
        };
        "/@home" = {
          mountpoint   = "/home";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ];
        };
        "/@var" = {
          mountpoint   = "/var";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ];
        };
        "/@var-log" = {
          mountpoint   = "/var/log";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ];
        };
        "/@srv" = {
          mountpoint   = "/srv";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ];
        };
        "/@opt" = {
          mountpoint   = "/opt";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ];
        };
        "/@root" = {
          mountpoint   = "/root";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ];
        };
        "/@ai-vms" = {
          mountpoint   = vmBaseStateDir;
          mountOptions = [ "noatime" "nodev" "nosuid" "noexec" ];
        };
        "/@snapshots" = {
          mountpoint   = "/.snapshots";
          mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ];
        };
      };
      # Disko invokes `postMountHook` after each subvolume mount; guard every action
      # with `findmnt -M` so subvolumes and directories are created strictly inside
      # their mounted target subvolume and remain idempotent across re-runs.
      postMountHook = ''
        export PATH="${lib.makeBinPath [ pkgs.btrfs-progs pkgs.coreutils pkgs.e2fsprogs pkgs.util-linux ]}:$PATH"

        if findmnt -M "/mnt/.snapshots" >/dev/null 2>&1; then
          chown root:root "/mnt/.snapshots"
          chmod 0700 "/mnt/.snapshots"
        fi
        if findmnt -M "/mnt/root" >/dev/null 2>&1; then
          chown root:root "/mnt/root"
          chmod 0700 "/mnt/root"
        fi
        if findmnt -M "/mnt" >/dev/null 2>&1; then
          install -d -m 0755 -o root -g root "/mnt/mnt"
          ${lib.optionalString storagePlan.boot.isUnified ''
            install -d -m 0755 -o root -g root "/mnt/boot"
          ''}
        fi
        if findmnt -M "/mnt/var" >/dev/null 2>&1; then
          install -d -m 0755 -o root -g root "/mnt/var/opt" "/mnt/var/spool"
          install -d -m 1777 -o root -g root "/mnt/var/tmp"
          mkdir -p "/mnt/${relSftpChrootDir}"
        fi

        # Per-VM state subvolumes under `/@ai-vms` with `chattr +C` (nodatacow) to eliminate
        # CoW write amplification & compression on raw `root.ext4.img` disks (note Btrfs
        # `compress=zstd:3` is superblock-wide, so `chattr +C` is what actually disables CoW/zstd).
        if findmnt -M "/mnt/${relVmBaseStateDir}" >/dev/null 2>&1; then
          chattr +C "/mnt/${relVmBaseStateDir}" || true
          for id in ${lib.escapeShellArgs allVmDiskIds}; do
            sv="/mnt/${relVmBaseStateDir}/$id"
            if ! btrfs subvolume show "$sv" >/dev/null 2>&1; then
              rm -rf "$sv" 2>/dev/null || true
              btrfs subvolume create "$sv"
            fi
            chattr +C "$sv" || true
          done
        fi

        # Per-VM workspace subvolumes under `/@home` with Linux 6.7+ Btrfs simple quotas (`squota`).
        if findmnt -M "/mnt/home" >/dev/null 2>&1; then
          mkdir -p "/mnt/${relDevWorkspacesDir}"
          ${lib.optionalString storagePlan.enableWorkspaceQuota ''
            btrfs quota enable --simple "/mnt/home" || true
          ''}
          ${lib.concatMapStringsSep "\n" (v:
            let
              slotQuotaGiB = toString (v.workspaceQuotaGiB or vmWorkspaceQuotaGiB);
            in ''
              work_dir="/mnt/${relDevWorkspacesDir}/${v.id}"
              if ! btrfs subvolume show "$work_dir" >/dev/null 2>&1; then
                rm -rf "$work_dir" 2>/dev/null || true
                btrfs subvolume create "$work_dir"
              fi
              ${lib.optionalString storagePlan.enableWorkspaceQuota ''
                btrfs qgroup limit "${slotQuotaGiB}G" "$work_dir" || true
              ''}
            ''
          ) allQuotaWorkspaces}
        fi
      '';
    }
    else if storagePlan.filesystem == "bcachefs" then {
      type       = "filesystem";
      format     = "bcachefs";
      mountpoint = "/";
      extraArgs  =
        [
          "--compression=lz4"
          "--metadata_checksum=xxhash"
          "--data_checksum=xxhash"
          "--metadata_replicas=2"
          "--prjquota"
          "--block_size=4k"
          "--btree_node_size=256k"
          "--errors=ro"
          "--label=kikko-root"
        ]
        ++ lib.optional storagePlan.encryption.hasNativeEncryption "--encrypted";
      mountOptions = [
        "noatime"
      ];
    }
    // lib.optionalAttrs storagePlan.encryption.hasNativeEncryption {
      preMountHook =
        let
          bcachefsRootDev =
            if storagePlan.encryption.hasLuks then
              "/dev/mapper/${rootMapper}"
            else
              "/dev/disk/by-partlabel/disk-main-root";
        in ''
          if ${pkgs.bcachefs-tools}/bin/bcachefs unlock -c "${bcachefsRootDev}" >/dev/null 2>&1; then
            ${pkgs.bcachefs-tools}/bin/bcachefs unlock -k session "${bcachefsRootDev}"
            ${pkgs.keyutils}/bin/keyctl link @u @s 2>/dev/null || true
          fi
        '';
    }
    // {
      postMountHook = ''
        export PATH="${lib.makeBinPath [ pkgs.bcachefs-tools pkgs.coreutils pkgs.e2fsprogs pkgs.linuxquota ]}:$PATH"

        # 1. Create bcachefs subvolumes dynamically
        for subvol in ${lib.escapeShellArgs bcachefsSubvolumePaths}; do
          if [ ! -e "/mnt/$subvol" ]; then
            mkdir -p "$(dirname "/mnt/$subvol")"
            bcachefs subvolume create "/mnt/$subvol"
          fi
        done
        chown root:root "/mnt/.snapshots"
        chmod 0700 "/mnt/.snapshots"
        install -d -m 0700 -o root -g root "/mnt/root"
        install -d -m 0755 -o root -g root "/mnt/mnt" "/mnt/srv"

        # 2. Configure single-pass zstd:3 compression on /nix
        bcachefs set-file-option \
          --compression=zstd:3 \
          --background_compression=none \
          "/mnt/nix" || true

        # 3. Disable compression & data checksums on VM raw disk subvolumes
        for id in ${lib.escapeShellArgs allVmDiskIds}; do
          bcachefs set-file-option \
            --compression=none \
            --background_compression=none \
            --data_checksum=none \
            "/mnt/${relVmBaseStateDir}/$id" || true
        done

        # 4. Create regular workspace directories & enforce per-VM project quotas
        ${mkVfsWorkspaceQuotaHook "/mnt"}
      '';
    }
    else if storagePlan.filesystem == "xfs" then {
      type       = "filesystem";
      format     = "xfs";
      mountpoint = "/";
      # Note: Mainline Linux `fs/xfs` and `xfsprogs` (`mkfs.xfs`) do NOT implement kernel
      # `fscrypt` (`FS_IOC_SET_ENCRYPTION_POLICY` RFCs were never merged upstream), so XFS
      # enables `reflink=1,crc=1` + `prjquota` while Ext4 enables `-O encrypt,project,quota`.
      extraArgs  =
        [
          "-f"
          "-m" "reflink=1,crc=1"
          "-b" "size=4096"
          "-s" "size=${toString (if storagePlan.boot.isUnified then 512 else 4096)}"
          "-L" "kikko-root"
        ]
        ++ lib.optionals storagePlan.boot.isUnified [ "-i" "nrext64=0" ];
      mountOptions = [ "noatime" "prjquota" ];
      postMountHook = ''
        export PATH="${lib.makeBinPath [ pkgs.xfsprogs pkgs.coreutils pkgs.e2fsprogs pkgs.linuxquota ]}:$PATH"
        for d in ${lib.escapeShellArgs singleFsDirPaths}; do
          mkdir -p "/mnt/$d"
        done
        chmod 0700 "/mnt/.snapshots" "/mnt/root"
        ${mkVfsWorkspaceQuotaHook "/mnt"}
      '';
    }
    else {
      type       = "filesystem";
      format     = "ext4";
      mountpoint = "/";
      extraArgs  = [
        "-F"
        "-b" "4096"
        "-O" "encrypt,project,quota"
        "-L" "kikko-root"
      ];
      mountOptions = [ "noatime" "prjquota" ];
      postMountHook = ''
        export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.e2fsprogs pkgs.linuxquota ]}:$PATH"
        for d in ${lib.escapeShellArgs singleFsDirPaths}; do
          mkdir -p "/mnt/$d"
        done
        chmod 0700 "/mnt/.snapshots" "/mnt/root"
        ${mkVfsWorkspaceQuotaHook "/mnt"}
      '';
    };

  # ---------------------------------------------------------------------------
  # Layer 2: Volume-Managed Root Content (`lvm_pv` | `zfs` | direct single-FS)
  # ---------------------------------------------------------------------------
  mkRootInnerContent =
    if storagePlan.lvm.enable then {
      type = "lvm_pv";
      vg   = storagePlan.lvm.vgName;
    }
    else if storagePlan.filesystem == "zfs" then {
      type = "zfs";
      pool = storagePlan.zfs.poolName;
    }
    else
      mkSingleFsRootContent;

  mkLvmLvEntry = lv:
    let
      isThinLv = storagePlan.lvm.thinPool;
      fsExtraArgs =
        if storagePlan.filesystem == "xfs" then
          [
            "-f"
            "-m" "reflink=1,crc=1"
            "-b" "size=4096"
            "-s" "size=${toString (if storagePlan.boot.isUnified && lv.name == "root" then 512 else 4096)}"
          ]
          ++ lib.optionals (storagePlan.boot.isUnified && lv.name == "root") [ "-i" "nrext64=0" ]
        else
          [
            "-F"
            "-b" "4096"
            "-O" (if lv.enablePrjQuota then "encrypt,project,quota" else "encrypt")
          ];
      fsMountOpts =
        [ "noatime" ]
        ++ lv.mountFlags
        ++ lib.optional lv.enablePrjQuota "prjquota";
      postHook =
        if lv.name == "root" then ''
          ${pkgs.coreutils}/bin/install -d -m 0700 -o root -g root "/mnt/.snapshots" "/mnt/root"
          ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root "/mnt/mnt" "/mnt/srv" "/mnt/opt"
          ${lib.optionalString storagePlan.boot.isUnified ''
            ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root "/mnt/boot"
          ''}
        ''
        else if lv.name == "var" then ''
          ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root "/mnt/var/log" "/mnt/var/opt" "/mnt/var/spool"
          ${pkgs.coreutils}/bin/install -d -m 1777 -o root -g root "/mnt/var/tmp"
          ${pkgs.coreutils}/bin/mkdir -p "/mnt/${relSftpChrootDir}"
        ''
        else if lv.name == "ai-vms" then ''
          for id in ${lib.escapeShellArgs allVmDiskIds}; do
            ${pkgs.coreutils}/bin/mkdir -p "/mnt/${relVmBaseStateDir}/$id"
          done
        ''
        else if lv.name == "home" then ''
          export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.e2fsprogs pkgs.linuxquota ]}:$PATH"
          ${mkVfsWorkspaceQuotaHook "/mnt/home"}
        ''
        else "";
    in
    {
      size = lv.size;
      content = {
        type         = "filesystem";
        format       = storagePlan.filesystem;
        extraArgs    = fsExtraArgs;
        mountpoint   = lv.mountPoint;
        mountOptions = fsMountOpts;
      } // lib.optionalAttrs (postHook != "") {
        postMountHook = postHook;
      };
    } // lib.optionalAttrs isThinLv {
      lvm_type = "thinlv";
      pool     = thinPoolName;
    } // lib.optionalAttrs (!isThinLv && lib.hasInfix "%" lv.size) {
      # Pinned Disko only bumps LV creation priority for `"100%"` sizes; explicitly
      # defer any relative `%FREE` linear LV (e.g. `home = "85%FREE"`) past fixed LVs.
      priority = 1500;
    };

  lvmVgDevices = lib.optionalAttrs storagePlan.lvm.enable (
    let
      baseLvs = builtins.listToAttrs (map (lv: {
        name  = lv.name;
        value = mkLvmLvEntry lv;
      }) storagePlan.lvm.resolvedVolumes);
      thinPoolEntry = lib.optionalAttrs storagePlan.lvm.thinPool {
        ${thinPoolName} = {
          # Claim 90%FREE, leaving a 10% VG reserve for dm-thin metadata growth
          # and `dmeventd` automatic pool extension (`thin_pool_autoextend_threshold = 80`).
          size     = "90%FREE";
          lvm_type = "thin-pool";
        };
      };
    in
    {
      ${storagePlan.lvm.vgName} = {
        type = "lvm_vg";
        lvs  = thinPoolEntry // baseLvs;
      };
    }
  );

  zpoolDevices = lib.optionalAttrs (storagePlan.filesystem == "zfs") {
    ${storagePlan.zfs.poolName} = {
      type = "zpool";
      options = {
        ashift   = toString storagePlan.zfs.ashift;
        autotrim = "off";
      };
      rootFsOptions = {
        compression = "zstd";
        acltype     = "posixacl";
        xattr       = "sa";
        dnodesize   = "auto";
        atime       = "off";
        mountpoint  = "none";
        canmount    = "off";
      } // lib.optionalAttrs storagePlan.encryption.hasNativeEncryption {
        encryption  = "aes-256-gcm";
        keyformat   = "passphrase";
        keylocation = "prompt";
      };
      datasets = {
        "root" = {
          type         = "zfs_fs";
          mountpoint   = "/";
          options      = { canmount = "noauto"; };
          mountOptions = [ "zfsutil" ];
          postMountHook = ''
            ${pkgs.coreutils}/bin/install -d -m 0700 -o root -g root "/mnt/.snapshots" "/mnt/root"
            ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root "/mnt/mnt"
          '';
        };
        "nix" = {
          type         = "zfs_fs";
          mountpoint   = "/nix";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" ];
        };
        "opt" = {
          type         = "zfs_fs";
          mountpoint   = "/opt";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" ];
        };
        "srv" = {
          type         = "zfs_fs";
          mountpoint   = "/srv";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "var" = {
          type         = "zfs_fs";
          mountpoint   = "/var";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "var/log" = {
          type         = "zfs_fs";
          mountpoint   = "/var/log";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "var/opt" = {
          type         = "zfs_fs";
          mountpoint   = "/var/opt";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "var/spool" = {
          type         = "zfs_fs";
          mountpoint   = "/var/spool";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "var/tmp" = {
          type         = "zfs_fs";
          mountpoint   = "/var/tmp";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "sftp" = {
          type         = "zfs_fs";
          mountpoint   = sftpChrootDir;
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
        };
        "ai-vms" = {
          type         = "zfs_fs";
          mountpoint   = vmBaseStateDir;
          options      = { canmount = "noauto"; compression = "off"; devices = "off"; setuid = "off"; exec = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" "noexec" ];
          postMountHook = ''
            for id in ${lib.escapeShellArgs allVmDiskIds}; do
              ${pkgs.coreutils}/bin/mkdir -p "/mnt/${relVmBaseStateDir}/$id"
            done
          '';
        };
        "home" = {
          type         = "zfs_fs";
          mountpoint   = "/home";
          options      = { canmount = "noauto"; devices = "off"; setuid = "off"; };
          mountOptions = [ "zfsutil" "nodev" "nosuid" ];
          postMountHook = ''
            for id in ${lib.escapeShellArgs (map (v: v.id) allQuotaWorkspaces)}; do
              ${pkgs.coreutils}/bin/mkdir -p "/mnt/${relDevWorkspacesDir}/$id"
            done
          '';
        };
      };
    };
  };

  # ---------------------------------------------------------------------------
  # Layer 3: Encryption Wrappers (`crypted-boot` & `crypted-root`)
  # ---------------------------------------------------------------------------
  # When `detachedHeader = true`, Disko runs all `_create` hooks (`disk.boot` then `disk.main`)
  # before any `_mount` hooks, and mounts `/` before `/boot`. Staging `/boot` temporarily at
  # `/run/kikko-boot-hdr` in `postCreateHook` ensures `/run/kikko-boot-hdr/kikko-root-luks.hdr`
  # exists on `/boot` (`ext4` under GRUB or `vfat` ESP under Limine) before `disk.main` runs
  # `cryptsetup luksFormat`/`open`, and unmounts `/run/kikko-boot-hdr` cleanly in `preMountHook`
  # before `/mnt/boot` mounts.
  detachedHdrStagingMount = "/run/kikko-boot-hdr";
  detachedHdrStagingFile  = "${detachedHdrStagingMount}/kikko-root-luks.hdr";
  detachedBootDevPath     =
    if storagePlan.boot.isLimine then
      "/dev/disk/by-partlabel/disk-boot-esp"
    else if storagePlan.boot.hasGrubLuks then
      "/dev/mapper/${bootMapper}"
    else
      "/dev/disk/by-partlabel/disk-boot-boot";
  detachedBootFsType = if storagePlan.boot.isLimine then "vfat" else "ext4";
  detachedBootRoOpts =
    if storagePlan.boot.isLimine then
      "ro,nodev,nosuid,noexec,fmask=0077,dmask=0077"
    else
      "ro,nodev,nosuid,noexec";

  # Pinned Disko unconditionally appends `--persistent` to `cryptsetup open` right after
  # `luksFormat`, which fails with `-ENOTSUP` (`exit 1`) on LUKS1 containers under `set -e`.
  # Scoped strictly inside the LUKS1 partition's own Disko subshell `( # luks ... # )`.
  luks1NoPersistentHook = ''
    cryptsetup() {
      if [ "''${1:-}" = "open" ]; then
        local _args=() _arg
        for _arg in "$@"; do
          if [ "$_arg" != "--persistent" ]; then
            _args+=("$_arg")
          fi
        done
        command cryptsetup "''${_args[@]}"
      else
        command cryptsetup "$@"
      fi
    }
  '';

  mkDetachedHeaderBootHooks = fsType: rwOpts: {
    postCreateHook = ''
      ${pkgs.systemd}/bin/udevadm settle --timeout=15 2>/dev/null || true
      ${pkgs.coreutils}/bin/mkdir -p "${detachedHdrStagingMount}"
      if ! ${pkgs.util-linux}/bin/mountpoint -q "${detachedHdrStagingMount}"; then
        ${pkgs.util-linux}/bin/mount -t ${fsType} -o ${rwOpts} "${detachedBootDevPath}" "${detachedHdrStagingMount}"
      fi
      if [ ! -f "${detachedHdrStagingFile}" ]; then
        (umask 0077 && : > "${detachedHdrStagingFile}")
        ${pkgs.coreutils}/bin/truncate -s 32M "${detachedHdrStagingFile}"
      fi
      ${pkgs.coreutils}/bin/sync
    '';
    preMountHook = ''
      if ${pkgs.util-linux}/bin/mountpoint -q "${detachedHdrStagingMount}"; then
        ${pkgs.util-linux}/bin/umount "${detachedHdrStagingMount}"
      fi
    '';
  };

  bootFsContent = {
    type       = "filesystem";
    format     = "ext4";
    mountpoint = "/boot";
    mountOptions = [
      "noatime"
      "nodev"
      "nosuid"
      "noexec"
    ];
  } // lib.optionalAttrs (storagePlan.detachedHeader && !storagePlan.boot.isLimine) (
    mkDetachedHeaderBootHooks "ext4" "nodev,nosuid,noexec"
  );

  mkBootPartitionEntry = priority:
    if storagePlan.boot.hasGrubLuks then {
      luks_boot = {
        size = storagePlan.bootPartitionSize;
        inherit priority;
        content = {
          type = "luks";
          name = bootMapper;
          extraFormatArgs =
            (if storagePlan.luksBoot.type == "luks1" then [
              "--type" "luks1"
            ] else [
              "--type" "luks2"
              "--sector-size" "512"
              "--pbkdf" "pbkdf2"
            ])
            ++ [
              "--cipher" storagePlan.luksBoot.cipher
              "--key-size" (toString storagePlan.luksBoot.keySize)
              "--hash" storagePlan.luksBoot.hash
              "--iter-time" (toString storagePlan.luksBoot.iterTimeMs)
            ]
            ++ lib.optionals (storagePlan.luksBoot.payloadOffset > 0) [
              "--offset" (toString storagePlan.luksBoot.payloadOffset)
            ];
          additionalKeyFiles = lib.optional storagePlan.unlock.enrollsKeyInBoot "/tmp/luks.key";
          settings = {
            allowDiscards = storagePlan.allowDiscards or false;
          };
          content = bootFsContent;
        } // lib.optionalAttrs (storagePlan.luksBoot.type == "luks1") {
          preCreateHook = luks1NoPersistentHook;
        };
      };
    } else {
      boot = {
        size    = storagePlan.bootPartitionSize;
        inherit priority;
        content = bootFsContent;
      };
    };

  detachedHdrRootPreCreateHook =
    let
      rwOpts =
        if storagePlan.boot.isLimine then
          "nodev,nosuid,noexec,fmask=0077,dmask=0077,flush"
        else
          "nodev,nosuid,noexec";
    in ''
      ${pkgs.systemd}/bin/udevadm settle --timeout=15 2>/dev/null || true
      ${pkgs.coreutils}/bin/mkdir -p "${detachedHdrStagingMount}"
      if ! ${pkgs.util-linux}/bin/mountpoint -q "${detachedHdrStagingMount}"; then
        if [ ! -b "${detachedBootDevPath}" ]; then
          echo "ERROR: Detached header boot device '${detachedBootDevPath}' is missing before root LUKS creation." >&2
          exit 1
        fi
        ${pkgs.util-linux}/bin/mount -t ${detachedBootFsType} -o ${rwOpts} "${detachedBootDevPath}" "${detachedHdrStagingMount}"
      fi
      if [ ! -f "${detachedHdrStagingFile}" ]; then
        (umask 0077 && : > "${detachedHdrStagingFile}")
        ${pkgs.coreutils}/bin/truncate -s 32M "${detachedHdrStagingFile}"
      fi
    '';

  mkLuksRootContent = innerContent:
    let
      rootPreCreate =
        lib.concatStringsSep "\n" (
          lib.optional (storagePlan.encryption.luksVersion == "luks1") luks1NoPersistentHook
          ++ lib.optional storagePlan.detachedHeader detachedHdrRootPreCreateHook
        );
    in {
    type = "luks";
    name = rootMapper;
    extraFormatArgs =
      (if storagePlan.encryption.luksVersion == "luks1" then [
        "--type" "luks1"
      ] else [
        "--type" "luks2"
        "--sector-size" (toString storagePlan.luksRootSectorSize)
        "--pbkdf" storagePlan.luksRoot.pbkdf
      ])
      ++ [
        "--cipher" storagePlan.luksRoot.cipher
        "--key-size" (toString storagePlan.luksRoot.keySize)
        "--hash" storagePlan.luksRoot.hash
        "--iter-time" (toString storagePlan.luksRoot.iterTimeMs)
      ]
      ++ lib.optionals (
        storagePlan.encryption.luksVersion == "luks2"
        && storagePlan.luksRoot.pbkdf != "pbkdf2"
      ) [
        "--pbkdf-memory" (toString storagePlan.luksRoot.pbkdfMemoryKiB)
        "--pbkdf-parallel" (toString storagePlan.luksRoot.pbkdfParallel)
      ]
      ++ lib.optionals (storagePlan.luksRoot.payloadOffset > 0) [
        "--offset" (toString storagePlan.luksRoot.payloadOffset)
      ]
      ++ lib.optionals storagePlan.detachedHeader [
        "--header" detachedHdrStagingFile
      ];
    extraOpenArgs = lib.optionals storagePlan.detachedHeader [
      "--header" detachedHdrStagingFile
    ];
    additionalKeyFiles =
      if storagePlan.detachedHeader then
        []
      else
        lib.optional storagePlan.unlock.enrollsKeyInRoot "/tmp/luks.key";
    settings = {
      allowDiscards = storagePlan.allowDiscards or false;
    } // lib.optionalAttrs (!storagePlan.boot.isUnified) {
      bypassWorkqueues = true;
    } // lib.optionalAttrs storagePlan.detachedHeader {
      header = detachedHdrStagingFile;
    };
    content = innerContent;
  } // lib.optionalAttrs (rootPreCreate != "") {
    preCreateHook = rootPreCreate;
  } // lib.optionalAttrs storagePlan.detachedHeader {
    postCreateHook = lib.optionalString storagePlan.unlock.enrollsKeyInRoot ''
      if [ -f /tmp/luks.key ] && ! cryptsetup open --test-passphrase --header "${detachedHdrStagingFile}" --key-file=/tmp/luks.key "${storagePlan.targetDisk}" 2>/dev/null; then
        echo "Enrolling Stage-1 initrd keyfile (/tmp/luks.key) into detached LUKS header (${detachedHdrStagingFile})..." >&2
        if [ -n "''${password:-}" ]; then
          cryptsetup luksAddKey --header "${detachedHdrStagingFile}" --key-file <(set +x; printf '%s' "$password") "${storagePlan.targetDisk}" /tmp/luks.key
        elif [ -r /dev/tty ]; then
          cryptsetup luksAddKey --header "${detachedHdrStagingFile}" "${storagePlan.targetDisk}" /tmp/luks.key </dev/tty
        else
          echo "ERROR: Cannot enroll /tmp/luks.key into detached header without cached passphrase or interactive TTY." >&2
          exit 1
        fi
      fi
      ${pkgs.coreutils}/bin/sync
    '';
    preMountHook = ''
      ${pkgs.systemd}/bin/udevadm settle --timeout=15 2>/dev/null || true
      if [ ! -e "/dev/mapper/${rootMapper}" ] && ! ${pkgs.util-linux}/bin/mountpoint -q "${detachedHdrStagingMount}"; then
        ${pkgs.coreutils}/bin/mkdir -p "${detachedHdrStagingMount}"
        ${lib.optionalString storagePlan.boot.hasGrubLuks ''
        if [ ! -b "/dev/mapper/${bootMapper}" ] && [ -b /dev/disk/by-partlabel/disk-boot-luks_boot ]; then
          if [ -r /dev/tty ]; then
            cryptsetup open /dev/disk/by-partlabel/disk-boot-luks_boot "${bootMapper}" </dev/tty
          else
            cryptsetup open /dev/disk/by-partlabel/disk-boot-luks_boot "${bootMapper}"
          fi
        fi
        ''}
        if [ -b "${detachedBootDevPath}" ]; then
          ${pkgs.util-linux}/bin/mount -t ${detachedBootFsType} -o ${detachedBootRoOpts} "${detachedBootDevPath}" "${detachedHdrStagingMount}"
        fi
      fi
    '';
  };

  mkRootPartitionEntry = priority:
    if storagePlan.encryption.hasLuks then {
      luks_root = {
        size    = storagePlan.rootPartitionSize;
        inherit priority;
        content = mkLuksRootContent mkRootInnerContent;
      };
    } else {
      root = {
        size    = storagePlan.rootPartitionSize;
        inherit priority;
        content = mkRootInnerContent;
      };
    };

  biosAndEspPartitions = {
    bios = {
      size     = "2M";
      type     = "EF02";
      priority = 1;
    };
    esp = {
      size     = storagePlan.boot.effectiveEspSize;
      type     = "EF00";
      priority = 2;
      content = {
        type       = "filesystem";
        format     = "vfat";
        mountpoint = storagePlan.boot.efiMountPoint;
        # `flush` writes modified FAT32 cluster/directory tables out to NVMe immediately as
        # files close rather than holding dirty FAT chains in VFS page cache across power loss.
        mountOptions = [
          "nodev"
          "nosuid"
          "noexec"
          "fmask=0077"
          "dmask=0077"
          "flush"
        ];
      } // lib.optionalAttrs (storagePlan.detachedHeader && storagePlan.boot.isLimine) (
        mkDetachedHeaderBootHooks "vfat" "nodev,nosuid,noexec,fmask=0077,dmask=0077,flush"
      );
    };
  };

  diskDevices =
    if storagePlan.usesSeparateBootDisk then {
      boot = {
        device = lib.mkDefault storagePlan.bootDisk;
        type   = "disk";
        content = {
          type = "gpt";
          partitions =
            biosAndEspPartitions
            // (lib.optionalAttrs (!storagePlan.boot.isLimine) (mkBootPartitionEntry 3));
        };
      };
      main = {
        device = lib.mkDefault storagePlan.targetDisk;
        type   = "disk";
        content =
          if storagePlan.detachedHeader then
            mkLuksRootContent mkRootInnerContent
          else {
            type       = "gpt";
            partitions = mkRootPartitionEntry 1;
          };
      };
    } else {
      main = {
        device = lib.mkDefault storagePlan.targetDisk;
        type   = "disk";
        content = {
          type = "gpt";
          partitions =
            biosAndEspPartitions
            // (lib.optionalAttrs (!storagePlan.boot.isUnified && !storagePlan.boot.isLimine) (mkBootPartitionEntry 3))
            // (mkRootPartitionEntry (if (storagePlan.boot.isUnified || storagePlan.boot.isLimine) then 3 else 4));
        };
      };
    };
in
{
  disko.devices =
    { disk = diskDevices; }
    // lib.optionalAttrs (lvmVgDevices != {}) { lvm_vg = lvmVgDevices; }
    // lib.optionalAttrs (zpoolDevices != {}) { zpool = zpoolDevices; };
}
