# lib/disko-builder.nix
# =============================================================================
# Zero-`kikkoVars` Bespoke Disko Storage & LiveUSB Recovery Compiler
# =============================================================================
/**
  Pure-Nix, zero-`kikkoVars` Disko device-tree, NixOS companion module, dual-mode
  standalone `./disko.nix`, and offline LiveUSB recovery-spec compiler driven by
  `lib/storage.nix` (`compileStoragePlan`).

  Bridges Kikko's 5-axis storage planner (`filesystem`, `lvm`, `encryption`,
  `boot`, `unlock`, `bootDisk`, `detachedHeader`) so the unprivileged TUI
  planner (`scripts/kikko-plan.janet`) can materialize bespoke layouts
  (`btrfs-luks2`, `bcachefs-luks2`, custom-sized `xfs-thin-lvm-luks2`,
  `zfs-native`, `ext4-luks2`, GRUB or Limine, dual-disk `/boot`, and full
  detached LUKS2 headers with Stage-1 `crypttab(5)` unlock) with matching
  offline LiveUSB recovery guides and zero Kikko runtime framework on target.

  # Type

  ```nix
  { lib :: AttrSet } -> AttrSet
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`pkgs.lib`).

  # Examples

  ```nix
  builder = import ./lib/disko-builder.nix { inherit lib; };
  layout  = builder.mkDiskoLayout {
    storage = {
      targetDisk     = "/dev/disk/by-id/nvme-Example";
      bootDisk       = "/dev/disk/by-id/usb-BootKey";
      detachedHeader = true;
      filesystem     = "btrfs";
      encryption.mode = "luks";
      boot = { loader = "limine"; layout = "split"; encryption = "none"; };
    };
  };
  ```
*/
{ lib }:

let
  storageLib = import ./storage.nix { inherit lib; };

  reservedZfsHostIds = [ "8425e349" "a1b2c3d4" "00000000" ];

  detachedHdrName         = "kikko-root-luks.hdr";
  detachedHdrStagingMount = "/run/kikko-boot-hdr";
  detachedHdrStagingFile  = "${detachedHdrStagingMount}/${detachedHdrName}";

  escapeSystemdUnit = s: builtins.replaceStrings [ "-" ] [ "\\x2d" ] s;

  nixKeywords = [ "if" "then" "else" "let" "in" "rec" "with" "inherit" "assert" "or" ];

  isSafeIdent = k:
    builtins.match "[A-Za-z_][A-Za-z0-9_-]*" k != null
    && !(builtins.elem k nixKeywords);

  escapeNixStr = s: builtins.replaceStrings [ "\${" ] [ "\\\${" ] (builtins.toJSON s);

  renderKey = k: if isSafeIdent k then k else escapeNixStr k;

  spaces = n: lib.concatStrings (builtins.genList (_: " ") n);

  renderNix = indent: val:
    let
      pad  = spaces indent;
      pad1 = spaces (indent + 2);
    in
    if builtins.isString val then
      escapeNixStr val
    else if builtins.isBool val then
      (if val then "true" else "false")
    else if builtins.isInt val then
      toString val
    else if val == null then
      "null"
    else if builtins.isAttrs val && (val._type or null) == "override" then
      let
        prio  = val.priority or 100;
        inner = renderNix indent val.content;
        wrap  = if builtins.isAttrs val.content && (val.content._type or null) == "override" then "(${inner})" else inner;
      in
      if prio == 50 then "lib.mkForce ${wrap}"
      else if prio == 1000 then "lib.mkDefault ${wrap}"
      else "lib.mkOverride ${toString prio} (${inner})"
    else if builtins.isList val then
      if val == [] then
        "[ ]"
      else if builtins.all (x: builtins.isString x || builtins.isInt x || builtins.isBool x) val
              && builtins.length val <= 6 then
        "[ ${lib.concatMapStringsSep " " (renderNix 0) val} ]"
      else
        "[\n${lib.concatMapStringsSep "\n" (x: "${pad1}${renderNix (indent + 2) x}") val}\n${pad}]"
    else if builtins.isAttrs val then
      let
        keys = builtins.sort (a: b: a < b) (builtins.attrNames val);
      in
      if keys == [] then
        "{ }"
      else
        "{\n${lib.concatMapStringsSep "\n" (k: "${pad1}${renderKey k} = ${renderNix (indent + 2) val.${k}};") keys}\n${pad}}"
    else
      throw "lib/disko-builder.nix: unsupported Nix value for serialization";

  # Pinned Disko unconditionally appends `--persistent` to `cryptsetup open` right after
  # `luksFormat`, which fails with `-ENOTSUP` (`exit 1`) on LUKS1 containers under `set -e`.
  # Pure bash (zero `pkgs.*`), scoped strictly inside the LUKS1 partition's own Disko subshell.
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

  detachedBootMeta = plan: {
    dev =
      if plan.boot.isLimine then "/dev/disk/by-partlabel/disk-boot-esp"
      else if plan.boot.hasGrubLuks then "/dev/mapper/${plan.luksBoot.mapperName}"
      else "/dev/disk/by-partlabel/disk-boot-boot";
    fsType = if plan.boot.isLimine then "vfat" else "ext4";
    rwOpts = if plan.boot.isLimine then "nodev,nosuid,noexec,fmask=0077,dmask=0077,flush" else "nodev,nosuid,noexec";
    roOpts = if plan.boot.isLimine then "ro,nodev,nosuid,noexec,fmask=0077,dmask=0077" else "ro,nodev,nosuid,noexec";
  };

  mkDetachedHeaderBootHooks = meta: {
    postCreateHook = ''
      udevadm settle --timeout=15 2>/dev/null || true
      mkdir -p "${detachedHdrStagingMount}"
      if ! mountpoint -q "${detachedHdrStagingMount}"; then
        mount -t ${meta.fsType} -o ${meta.rwOpts} "${meta.dev}" "${detachedHdrStagingMount}"
      fi
      if [ ! -f "${detachedHdrStagingFile}" ]; then
        (umask 0077 && : > "${detachedHdrStagingFile}")
        truncate -s 32M "${detachedHdrStagingFile}"
      fi
      sync
    '';
    preMountHook = ''
      if mountpoint -q "${detachedHdrStagingMount}"; then
        umount "${detachedHdrStagingMount}"
      fi
    '';
  };

  mkDetachedHeaderRootPreCreateHook = meta: ''
    udevadm settle --timeout=15 2>/dev/null || true
    mkdir -p "${detachedHdrStagingMount}"
    if ! mountpoint -q "${detachedHdrStagingMount}"; then
      if [ ! -b "${meta.dev}" ]; then
        echo "ERROR: Detached header boot device '${meta.dev}' is missing before root LUKS creation." >&2
        exit 1
      fi
      mount -t ${meta.fsType} -o ${meta.rwOpts} "${meta.dev}" "${detachedHdrStagingMount}"
    fi
    if [ ! -f "${detachedHdrStagingFile}" ]; then
      (umask 0077 && : > "${detachedHdrStagingFile}")
      truncate -s 32M "${detachedHdrStagingFile}"
    fi
  '';

  mkDetachedHeaderRootPostCreateHook = ''
    sync
    if mountpoint -q "${detachedHdrStagingMount}"; then
      umount "${detachedHdrStagingMount}"
    fi
  '';

  mkDetachedHeaderRootPreMountHook = plan: meta: ''
    udevadm settle --timeout=15 2>/dev/null || true
    if [ ! -e "/dev/mapper/${plan.luksRoot.mapperName}" ] && ! mountpoint -q "${detachedHdrStagingMount}"; then
      mkdir -p "${detachedHdrStagingMount}"
      ${lib.optionalString plan.boot.hasGrubLuks ''
      if [ ! -b "/dev/mapper/${plan.luksBoot.mapperName}" ] && [ -b /dev/disk/by-partlabel/disk-boot-boot ]; then
        if [ -r /dev/tty ]; then
          cryptsetup open /dev/disk/by-partlabel/disk-boot-boot "${plan.luksBoot.mapperName}" </dev/tty
        else
          cryptsetup open /dev/disk/by-partlabel/disk-boot-boot "${plan.luksBoot.mapperName}"
        fi
      fi
      ''}
      if [ -b "${meta.dev}" ]; then
        mount -t ${meta.fsType} -o ${meta.roOpts} "${meta.dev}" "${detachedHdrStagingMount}"
      fi
    fi
  '';

  /**
    Normalize and strictly validate a raw `storage` spec (or pre-compiled
    `storagePlan`) via `lib/storage.nix`, failing closed on any `storagePlan.errors`
    or reserved placeholder ZFS `hostId` values (`8425e349`, `a1b2c3d4`, `00000000`).

    # Type

    ```nix
    normalizePlan :: AttrSet -> AttrSet
    ```

    # Inputs

    `args`
    : Either `{ storagePlan :: AttrSet }` or `{ storage ? AttrSet, zfsHostId ? String, ... }`.
  */
  normalizePlan = args:
    let
      rawStorage = args.storage or {};
      zfsArgHid  = args.zfsHostId or "";
      mergedStorage =
        if (rawStorage.filesystem or "") == "zfs"
           && (rawStorage.zfs.hostId or "") == ""
           && zfsArgHid != ""
        then
          rawStorage // { zfs = (rawStorage.zfs or {}) // { hostId = zfsArgHid; }; }
        else
          rawStorage;
      plan =
        if builtins.isAttrs (args.storagePlan or null) then
          args.storagePlan
        else
          storageLib.compileStoragePlan {
            storage          = mergedStorage;
            sftpChrootDir    = args.sftpChrootDir or "/var/lib/sftp";
            vmBaseStateDir   = args.vmBaseStateDir or "/var/lib/kikko-vms";
            devWorkspacesDir = args.devWorkspacesDir or "/home/admin/workspaces";
          };
      errs = plan.errors or [];
      zfsHid = if plan.filesystem == "zfs" then (plan.zfs.hostId or "") else "";
      standaloneUnsupportedErrs =
        lib.optional ((plan.unlock.policy or "") == "cryptenroll")
          "storage.unlock.policy = \"cryptenroll\" (TPM2/FIDO2 auto-enrollment) is not provisioned by standalone disko-builder.nix; use \"single-prompt\" or \"two-prompts\" and enroll tokens post-install via systemd-cryptenroll"
        ++ lib.optional ((plan.unlock.policy or "") == "single-prompt" && (plan.boot.layout or "") == "split" && (plan.boot.hasGrubLuks or false))
          "storage.unlock.policy = \"single-prompt\" with split encrypted GRUB /boot requires initrd keyfile provisioning not emitted by standalone disko-builder.nix; use unlock.policy = \"two-prompts\""
        ++ lib.optional (plan.suspendLock or false)
          "storage.suspendLock = true is not emitted by standalone disko-builder.nix; mask sleep targets in configuration.nix"
        ++ lib.optional (plan.portable or false)
          "storage.portable = true is not emitted by standalone disko-builder.nix"
        ++ lib.optional (plan.boot.limine.biosSupport or false)
          "storage.boot.limine.biosSupport = true (Legacy BIOS EF02 stage) is not supported by UEFI-only standalone disko-builder.nix";
    in
    if errs != [] then
      throw "lib/disko-builder.nix: invalid storage plan: ${lib.concatStringsSep "; " errs}"
    else if standaloneUnsupportedErrs != [] then
      throw "lib/disko-builder.nix: unsupported standalone storage option(s): ${lib.concatStringsSep "; " standaloneUnsupportedErrs}"
    else if plan.filesystem == "zfs" && (zfsHid == "" || builtins.elem (lib.toLower zfsHid) reservedZfsHostIds) then
      throw "lib/disko-builder.nix: storage.zfs.hostId must be a unique random 8-hex ID (reserved placeholders ${lib.concatStringsSep "/" reservedZfsHostIds} are forbidden)"
    else
      plan;

  mkLuksFormatArgs = plan:
    let
      lr = plan.luksRoot;
      isLuks2 = plan.encryption.luksVersion == "luks2";
    in
    [
      "--type" plan.encryption.luksVersion
      "--cipher" lr.cipher
      "--key-size" (toString lr.keySize)
      "--hash" lr.hash
      "--iter-time" (toString lr.iterTimeMs)
    ]
    ++ lib.optionals isLuks2 [
      "--sector-size" (toString plan.luksRootSectorSize)
      "--pbkdf" lr.pbkdf
    ]
    ++ lib.optionals (isLuks2 && (lr.pbkdf == "argon2id" || lr.pbkdf == "argon2i")) [
      "--pbkdf-memory" (toString lr.pbkdfMemoryKiB)
      "--pbkdf-parallel" (toString lr.pbkdfParallel)
    ]
    ++ lib.optionals (plan.detachedHeader || lr.payloadOffset > 0) [
      "--offset" (toString lr.payloadOffset)
    ]
    ++ lib.optionals plan.detachedHeader [
      "--header" detachedHdrStagingFile
    ];

  mkLuksBootFormatArgs = plan:
    let
      lb = plan.luksBoot;
      isLuks2 = plan.luksBootType == "luks2";
    in
    [
      "--type" plan.luksBootType
      "--cipher" lb.cipher
      "--key-size" (toString lb.keySize)
      "--hash" lb.hash
      "--iter-time" (toString lb.iterTimeMs)
    ]
    ++ lib.optionals isLuks2 [
      "--sector-size" "512"
      "--pbkdf" "pbkdf2"
    ]
    ++ lib.optionals (lb.payloadOffset > 0) [
      "--offset" (toString lb.payloadOffset)
    ];

  unifiedXfsExtraArgs = [ "-f" "-m" "reflink=1,crc=1" "-b" "size=4096" "-s" "size=512" "-i" "nrext64=0" ];

  mkRootFsContent = plan:
    let
      fs = plan.filesystem;
      rootDevForBch =
        if plan.encryption.hasLuks then "/dev/mapper/${plan.luksRoot.mapperName}"
        else "/dev/disk/by-partlabel/disk-main-root";
    in
    if fs == "btrfs" then {
      type      = "btrfs";
      extraArgs = [ "-f" "-L" "kikko-root" "--csum" "xxhash" "--sectorsize" "4096" ];
      subvolumes = {
        "/@"          = { mountpoint = "/";           mountOptions = [ "compress=zstd:3" "noatime" ]; };
        "/@home"      = { mountpoint = "/home";       mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ]; };
        "/@nix"       = { mountpoint = "/nix";        mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ]; };
        "/@var_log"   = { mountpoint = "/var/log";    mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; };
        "/@snapshots" = { mountpoint = "/.snapshots"; mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; };
      };
    } else if fs == "bcachefs" then
      {
        type         = "filesystem";
        format       = "bcachefs";
        mountpoint   = "/";
        mountOptions = [ "noatime" ];
        extraArgs    =
          [
            "--compression=lz4"
            "--metadata_checksum=xxhash"
            "--data_checksum=xxhash"
            "--block_size=4k"
            "--label=kikko-root"
          ]
          ++ lib.optional plan.encryption.hasNativeEncryption "--encrypted";
      }
      // lib.optionalAttrs plan.encryption.hasNativeEncryption {
        preMountHook = ''
          keyctl link @u @s 2>/dev/null || true
          if bcachefs unlock -c "${rootDevForBch}" >/dev/null 2>&1; then
            bcachefs unlock -k session "${rootDevForBch}"
          fi
        '';
      }
    else if fs == "zfs" then {
      type = "zfs";
      pool = plan.zfs.poolName;
    } else if plan.lvm.enable then {
      type = "lvm_pv";
      vg   = plan.lvm.vgName;
    } else
      {
        type         = "filesystem";
        format       = fs;
        mountpoint   = "/";
        mountOptions = [ "noatime" ];
      }
      // lib.optionalAttrs (plan.boot.isUnified && fs == "xfs") {
        extraArgs = unifiedXfsExtraArgs;
      };

  # When `ephemeralRoot = true` on LVM, omit separate `/var` and `/var/lib/kikko-vms` LVs
  # (which would collide with `ephemeral-root`'s Stage-1 `/var/lib/nixos` and `/var/lib/kikko-vms`
  # bind mounts) and emit a dedicated `var_log` LV mounted at `/var/log`, preserving custom LV sizes.
  effectiveLvmVolumes = plan: ephemeralRoot:
    if !ephemeralRoot then
      plan.lvm.resolvedVolumes
    else
      let
        kept = builtins.filter (v: v.mountPoint != "/var" && v.mountPoint != "/var/lib/kikko-vms") plan.lvm.resolvedVolumes;
        varVols = builtins.filter (v: v.mountPoint == "/var") plan.lvm.resolvedVolumes;
        varLogSize = if varVols != [] then (builtins.head varVols).size else "16G";
      in
      kept ++ [
        {
          name       = "var_log";
          size       = varLogSize;
          mountPoint = "/var/log";
          mountFlags = [ "nodev" "nosuid" "noexec" ];
        }
      ];

  mkLvmVg = plan: ephemeralRoot:
    let
      fs       = plan.filesystem;
      vg       = plan.lvm.vgName;
      poolName = plan.lvm.thinPoolName;
      isThin   = plan.lvm.thinPool;
      vols     = effectiveLvmVolumes plan ephemeralRoot;
      lvEntries = builtins.listToAttrs (map (vol: {
        name  = vol.name;
        value =
          {
            size    = vol.size;
            content =
              {
                type         = "filesystem";
                format       = fs;
                mountpoint   = vol.mountPoint;
                mountOptions = [ "noatime" ] ++ vol.mountFlags;
              }
              // lib.optionalAttrs (plan.boot.isUnified && fs == "xfs" && vol.mountPoint == "/") {
                extraArgs = unifiedXfsExtraArgs;
              };
          }
          // lib.optionalAttrs isThin {
            lvm_type = "thinlv";
            pool     = poolName;
          }
          // lib.optionalAttrs (!isThin && lib.hasSuffix "%FREE" vol.size) {
            # Ensure Disko creates fixed-size LVs before `%FREE` LVs (alphabetical order would starve `root`/`nix`/`var`).
            priority = 1500;
          };
      }) vols);
    in
    lib.optionalAttrs plan.lvm.enable {
      lvm_vg.${vg} = {
        type = "lvm_vg";
        lvs =
          lib.optionalAttrs isThin {
            ${poolName} = {
              size     = "90%FREE";
              lvm_type = "thin-pool";
            };
          }
          // lvEntries;
      };
    };

  mkZpool = plan:
    let
      pool   = plan.zfs.poolName;
      native = plan.encryption.hasNativeEncryption;
    in
    lib.optionalAttrs (plan.filesystem == "zfs") {
      zpool.${pool} = {
        type    = "zpool";
        options = {
          ashift   = toString plan.zfs.ashift;
          autotrim = "on";
        };
        rootFsOptions =
          {
            acltype        = "posixacl";
            canmount       = "off";
            compression    = "zstd";
            dnodesize      = "auto";
            mountpoint     = "none";
            normalization  = "formD";
            relatime       = "on";
            xattr          = "sa";
          }
          // lib.optionalAttrs native {
            encryption  = "aes-256-gcm";
            keyformat   = "passphrase";
            keylocation = "prompt";
          };
        datasets = {
          root      = { type = "zfs_fs"; mountpoint = "/";        options = { canmount = "noauto"; }; };
          home      = { type = "zfs_fs"; mountpoint = "/home";    options = { canmount = "noauto"; devices = "off"; setuid = "off"; }; };
          nix       = { type = "zfs_fs"; mountpoint = "/nix";     options = { canmount = "noauto"; atime = "off"; devices = "off"; setuid = "off"; }; };
          var       = { type = "zfs_fs"; options = { canmount = "off"; mountpoint = "none"; }; };
          "var/log" = { type = "zfs_fs"; mountpoint = "/var/log"; options = { canmount = "noauto"; devices = "off"; exec = "off"; setuid = "off"; }; };
        };
      };
    };

  /**
    Build a standard, zero-`kikkoVars` Disko `disko.devices` attribute set from
    any valid `storagePlan` (all 5 filesystems, LUKS2/LUKS1/native/luks+native,
    linear or thin LVM with custom LV sizes, GRUB or Limine, split or unified
    `/boot`, dual-disk `bootDisk`, and full detached LUKS2 headers with staging
    `preCreateHook`/`postCreateHook`/`preMountHook`).

    # Type

    ```nix
    mkDiskoDevices :: AttrSet -> AttrSet
    ```

    # Inputs

    `args`
    : `{ storagePlan :: AttrSet }` or `{ storage ? AttrSet, allowDiscards ? Bool, ephemeralRoot ? Bool }`.
  */
  mkDiskoDevices = args:
    let
      plan          = normalizePlan args;
      allowDiscards = args.allowDiscards or (plan.allowDiscards or false);
      ephemeralRoot = args.ephemeralRoot or false;
      hdrMeta       = detachedBootMeta plan;
      espMount      = if plan.boot.isLimine then "/boot" else plan.boot.efiMountPoint;
      espPart = {
        size    = plan.boot.effectiveEspSize;
        type    = "EF00";
        content =
          {
            type         = "filesystem";
            format       = "vfat";
            mountpoint   = espMount;
            mountOptions = [ "fmask=0077" "dmask=0077" "nodev" "nosuid" "noexec" "flush" ];
          }
          // lib.optionalAttrs (plan.detachedHeader && plan.boot.isLimine) (
            mkDetachedHeaderBootHooks hdrMeta
          );
      };
      splitBootPart =
        let
          bootFs =
            {
              type         = "filesystem";
              format       = "ext4";
              mountpoint   = "/boot";
              mountOptions = [ "nodev" "nosuid" "noexec" ];
            }
            // lib.optionalAttrs (plan.detachedHeader && !plan.boot.isLimine) (
              mkDetachedHeaderBootHooks hdrMeta
            );
        in
        if plan.boot.hasGrubLuks then {
          size    = plan.bootPartitionSize;
          content =
            {
              type                   = "luks";
              name                   = plan.luksBoot.mapperName;
              extraFormatArgs        = mkLuksBootFormatArgs plan;
              settings.allowDiscards = allowDiscards;
              content                = bootFs;
            }
            // lib.optionalAttrs (plan.luksBootType == "luks1") {
              preCreateHook = luks1NoPersistentHook;
            };
        } else {
          size    = plan.bootPartitionSize;
          content = bootFs;
        };
      needsSplitBootPart = (!plan.boot.isLimine) && (!plan.boot.isUnified);
      rootInner          = mkRootFsContent plan;
      rootPreCreate = lib.concatStringsSep "\n" (
        lib.optional (plan.encryption.hasLuks && plan.encryption.luksVersion == "luks1") luks1NoPersistentHook
        ++ lib.optional plan.detachedHeader (mkDetachedHeaderRootPreCreateHook hdrMeta)
      );
      rootWrapped =
        if plan.encryption.hasLuks then
          {
            type            = "luks";
            name            = plan.luksRoot.mapperName;
            extraFormatArgs = mkLuksFormatArgs plan;
            settings =
              { inherit allowDiscards; }
              // lib.optionalAttrs (!plan.boot.isUnified) {
                bypassWorkqueues = true;
              }
              // lib.optionalAttrs plan.detachedHeader {
                header = detachedHdrStagingFile;
              };
            content = rootInner;
          }
          // lib.optionalAttrs plan.detachedHeader {
            extraOpenArgs  = [ "--header" detachedHdrStagingFile ];
            postCreateHook = mkDetachedHeaderRootPostCreateHook;
            preMountHook   = mkDetachedHeaderRootPreMountHook plan hdrMeta;
          }
          // lib.optionalAttrs (rootPreCreate != "") {
            preCreateHook = rootPreCreate;
          }
        else
          rootInner;
      bootPartitions =
        { esp = espPart; }
        // lib.optionalAttrs needsSplitBootPart { boot = splitBootPart; };
      disks =
        if plan.usesSeparateBootDisk then
          {
            boot = {
              type    = "disk";
              device  = plan.bootDisk;
              content = {
                type       = "gpt";
                partitions = bootPartitions;
              };
            };
            main =
              if plan.detachedHeader then {
                type    = "disk";
                device  = plan.targetDisk;
                content = rootWrapped;
              } else {
                type    = "disk";
                device  = plan.targetDisk;
                content = {
                  type       = "gpt";
                  partitions = {
                    root = {
                      size    = plan.rootPartitionSize;
                      content = rootWrapped;
                    };
                  };
                };
              };
          }
        else
          {
            main = {
              type    = "disk";
              device  = plan.targetDisk;
              content = {
                type       = "gpt";
                partitions =
                  bootPartitions
                  // {
                    root = {
                      size    = plan.rootPartitionSize;
                      content = rootWrapped;
                    };
                  };
              };
            };
          };
    in
    { disk = disks; } // (mkLvmVg plan ephemeralRoot) // (mkZpool plan);

  /**
    Build the companion NixOS module options required alongside `disko.devices`
    for a bespoke layout (Stage-1 detached LUKS2 `crypttab(5)` header unlock,
    LVM `dmeventd`, Btrfs `autoScrub`, bcachefs initrd driver, ZFS
    `hostId`/`devNodes`/`forceImportRoot`/import ordering, or optional `zramSwap`).

    # Type

    ```nix
    mkNixosStorageConfig :: AttrSet -> AttrSet
    ```

    # Inputs

    `args`
    : `{ storagePlan :: AttrSet }` or `{ storage ? AttrSet, zfsHostId ? String, zramSwap ? Bool }`.
  */
  mkNixosStorageConfig = args:
    let
      plan      = normalizePlan args;
      zfsHostId = if plan.filesystem == "zfs" then plan.zfs.hostId else "";
      zramSwap  = args.zramSwap or false;
      hdrMeta   = detachedBootMeta plan;
      rootUnit  = "systemd-cryptsetup@${escapeSystemdUnit plan.luksRoot.mapperName}";
      bootUnit  = "systemd-cryptsetup@${escapeSystemdUnit plan.luksBoot.mapperName}.service";

      initrdServices =
        lib.optionalAttrs (plan.detachedHeader && plan.boot.hasGrubLuks) {
          ${rootUnit} = {
            overrideStrategy = "asDropin";
            after            = [ bootUnit ];
            requires         = [ bootUnit ];
          };
        }
        // lib.optionalAttrs (plan.filesystem == "zfs" && plan.encryption.hasLuks) {
          "zfs-import-${plan.zfs.poolName}" = {
            after    = [ "cryptsetup.target" ];
            requires = [ "cryptsetup.target" ];
          };
        };

      initrdCfg =
        lib.optionalAttrs plan.detachedHeader {
          systemd.enable = lib.mkDefault true;
          luks.devices.${plan.luksRoot.mapperName}.header = lib.mkForce "/${detachedHdrName}:${hdrMeta.dev}";
          supportedFilesystems = [ hdrMeta.fsType ];
        }
        // lib.optionalAttrs (plan.detachedHeader || plan.usesSeparateBootDisk) {
          availableKernelModules = [ "uas" "usb_storage" "sd_mod" ];
        }
        // lib.optionalAttrs (plan.filesystem == "bcachefs") {
          kernelModules = [ "bcachefs" ];
        }
        // lib.optionalAttrs (initrdServices != {}) {
          systemd =
            (lib.optionalAttrs plan.detachedHeader { enable = lib.mkDefault true; })
            // { services = initrdServices; };
        };

      bootCfg =
        lib.optionalAttrs (plan.filesystem == "bcachefs") {
          supportedFilesystems = [ "bcachefs" ];
        }
        // lib.optionalAttrs (plan.filesystem == "zfs") {
          supportedFilesystems = [ "zfs" ];
          zfs = {
            devNodes        = if plan.encryption.hasLuks then "/dev/mapper" else "/dev/disk/by-partlabel";
            forceImportRoot = false;
          };
        }
        // lib.optionalAttrs (initrdCfg != {}) {
          initrd = initrdCfg;
        };
    in
    lib.optionalAttrs (bootCfg != {}) { boot = bootCfg; }
    // lib.optionalAttrs (plan.filesystem == "btrfs") {
      services.btrfs.autoScrub = {
        enable      = true;
        interval    = "monthly";
        fileSystems = [ "/" ];
      };
    }
    // lib.optionalAttrs plan.lvm.enable (
      {
        services.lvm = {
          enable           = true;
          boot.thin.enable = plan.lvm.thinPool;
          dmeventd.enable  = plan.lvm.thinPool;
        };
      }
      // lib.optionalAttrs plan.lvm.thinPool {
        environment.etc."lvm/lvm.conf".text = ''
          activation/thin_pool_autoextend_threshold = 80
          activation/thin_pool_autoextend_percent = 20
        '';
      }
    )
    // lib.optionalAttrs (plan.filesystem == "zfs") {
      networking.hostId             = zfsHostId;
      services.zfs.autoScrub.enable = true;
    }
    // lib.optionalAttrs zramSwap {
      zramSwap = {
        enable        = lib.mkDefault true;
        algorithm     = lib.mkDefault "zstd";
        memoryPercent = lib.mkDefault 25;
      };
    };

  /**
    Generate exact, structured offline LiveUSB recovery steps (`preflightSteps`,
    `unlockSteps`, `preMountSteps`, `mounts`, `verifyMountCmd`, `enterCmd`,
    `diskoMountCmd`, `teardownSteps`, `liveUsbPackages`, `bootEscapeHatch`,
    `repairHint`) for any bespoke `storagePlan`.

    # Type

    ```nix
    mkRecoverySpec :: AttrSet -> AttrSet
    ```

    # Inputs

    `args`
    : `{ storagePlan :: AttrSet }` or `{ storage ? AttrSet, ephemeralRoot ? Bool }`.
  */
  mkRecoverySpec = args:
    let
      plan          = normalizePlan args;
      ephemeralRoot = args.ephemeralRoot or false;
      fs            = plan.filesystem;
      hdrMeta    = detachedBootMeta plan;
      rootMapper = plan.luksRoot.mapperName;
      bootMapper = plan.luksBoot.mapperName;
      vg         = plan.lvm.vgName;
      pool       = plan.zfs.poolName;
      zfsDevDir  = if plan.encryption.hasLuks then "/dev/mapper" else "/dev/disk/by-partlabel";
      espDev     = if plan.usesSeparateBootDisk then "/dev/disk/by-partlabel/disk-boot-esp" else "/dev/disk/by-partlabel/disk-main-esp";
      bootPart   = if plan.usesSeparateBootDisk then "/dev/disk/by-partlabel/disk-boot-boot" else "/dev/disk/by-partlabel/disk-main-boot";
      rootPart   = if plan.detachedHeader then plan.targetDisk else "/dev/disk/by-partlabel/disk-main-root";
      rootDev    = if plan.encryption.hasLuks then "/dev/mapper/${rootMapper}" else rootPart;
      espMount   = if plan.boot.isLimine then "/mnt/boot" else "/mnt${plan.boot.efiMountPoint}";
      needsSplitBoot = (!plan.boot.isLimine) && (!plan.boot.isUnified);
      unlockBoot =
        lib.optionals (needsSplitBoot && plan.boot.hasGrubLuks) [
          "sudo cryptsetup open --allow-discards ${bootPart} ${bootMapper}"
        ];
      unlockRoot =
        lib.optionals plan.encryption.hasLuks (
          if plan.detachedHeader then [
            "sudo mkdir -p /tmp/kikko-hdr && sudo mount -t ${hdrMeta.fsType} -o ${hdrMeta.roOpts} ${hdrMeta.dev} /tmp/kikko-hdr"
            "sudo cryptsetup open --allow-discards --header /tmp/kikko-hdr/${detachedHdrName} ${rootPart} ${rootMapper}"
          ] else [
            "sudo cryptsetup open --allow-discards ${rootPart} ${rootMapper}"
          ]
        )
        ++ lib.optionals (plan.lvm.enable && plan.lvm.thinPool) [
          "sudo modprobe dm_thin_pool"
          "sudo vgchange -ay --config 'global/thin_check_executable=\"\"' ${vg}"
        ]
        ++ lib.optionals (plan.lvm.enable && !plan.lvm.thinPool) [
          "sudo vgchange -ay ${vg}"
        ]
        ++ lib.optionals (fs == "zfs") [
          "sudo zpool import -f -R /mnt -N -d ${zfsDevDir} ${pool}"
        ]
        ++ lib.optionals (fs == "zfs" && plan.encryption.hasNativeEncryption) [
          "sudo zfs load-key ${pool}"
        ]
        ++ lib.optionals (fs == "bcachefs" && plan.encryption.hasNativeEncryption) [
          "sudo keyctl link @u @s || true"
          "sudo bcachefs unlock -k session ${rootDev}"
        ];
      bootMounts =
        lib.optionals needsSplitBoot [
          {
            device  = if plan.boot.hasGrubLuks then "/dev/mapper/${bootMapper}" else bootPart;
            target  = "/mnt/boot";
            fsType  = "ext4";
            options = [ "nodev" "nosuid" "noexec" ];
          }
        ]
        ++ [
          {
            device  = espDev;
            target  = espMount;
            fsType  = "vfat";
            options = [ "fmask=0077" "dmask=0077" "nodev" "nosuid" "noexec" "flush" ];
          }
        ];
      fsMounts =
        if fs == "btrfs" then [
          { device = rootDev; target = "/mnt";            fsType = "btrfs"; options = [ "subvol=@" "compress=zstd:3" "noatime" ]; }
          { device = rootDev; target = "/mnt/home";       fsType = "btrfs"; options = [ "subvol=@home" "compress=zstd:3" "noatime" "nodev" "nosuid" ]; }
          { device = rootDev; target = "/mnt/nix";        fsType = "btrfs"; options = [ "subvol=@nix" "compress=zstd:3" "noatime" "nodev" "nosuid" ]; }
          { device = rootDev; target = "/mnt/var/log";    fsType = "btrfs"; options = [ "subvol=@var_log" "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = rootDev; target = "/mnt/.snapshots"; fsType = "btrfs"; options = [ "subvol=@snapshots" "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; }
        ] else if fs == "zfs" then [
          # Datasets use `canmount=noauto` with native ZFS mountpoints (compatible with `ephemeral-root` `-o zfsutil`).
          { device = "${pool}/root";    target = "/mnt";         fsType = "zfs"; options = [ "zfsutil" ]; }
          { device = "${pool}/home";    target = "/mnt/home";    fsType = "zfs"; options = [ "zfsutil" "nodev" "nosuid" ]; }
          { device = "${pool}/nix";     target = "/mnt/nix";     fsType = "zfs"; options = [ "zfsutil" "nodev" "nosuid" ]; }
          { device = "${pool}/var/log"; target = "/mnt/var/log"; fsType = "zfs"; options = [ "zfsutil" "nodev" "nosuid" "noexec" ]; }
        ] else if plan.lvm.enable then
          map (vol: {
            device  = "/dev/${vg}/${vol.name}";
            target  = if vol.mountPoint == "/" then "/mnt" else "/mnt${vol.mountPoint}";
            fsType  = fs;
            options = [ "noatime" ] ++ vol.mountFlags;
          }) (effectiveLvmVolumes plan ephemeralRoot)
        else [
          { device = rootDev; target = "/mnt"; fsType = fs; options = [ "noatime" ]; }
        ];
      allMounts = fsMounts ++ bootMounts;
      preMountDirs = builtins.filter (t: t != "/mnt") (map (m: m.target) allMounts);
      # Unmount `/tmp/kikko-hdr` and Disko's `/run/kikko-boot-hdr` BEFORE closing `bootMapper` to avoid EBUSY when `/boot` is encrypted.
      teardownSteps =
        [ "sync" "sudo umount -R /mnt" ]
        ++ lib.optionals plan.detachedHeader [
          "sudo umount /tmp/kikko-hdr 2>/dev/null || true"
          "sudo umount ${detachedHdrStagingMount} 2>/dev/null || true"
        ]
        ++ lib.optional (fs == "zfs") "sudo zpool export ${pool}"
        ++ lib.optional plan.lvm.enable "sudo vgchange -an ${vg}"
        ++ lib.optional plan.encryption.hasLuks "sudo cryptsetup close ${rootMapper}"
        ++ lib.optional (needsSplitBoot && plan.boot.hasGrubLuks) "sudo cryptsetup close ${bootMapper}";
      liveUsbPackages =
        lib.optional plan.encryption.hasLuks "cryptsetup"
        ++ lib.optional (fs == "btrfs") "btrfs-progs"
        ++ lib.optional (fs == "bcachefs") "bcachefs-tools"
        ++ lib.optional (fs == "xfs") "xfsprogs"
        ++ lib.optional (fs == "ext4") "e2fsprogs"
        ++ lib.optionals plan.lvm.enable ([ "lvm2" ] ++ lib.optional plan.lvm.thinPool "thin-provisioning-tools")
        ++ lib.optional (fs == "zfs") "zfs";
      repairDev = if plan.lvm.enable then "/dev/${vg}/root" else rootDev;
      repairHint =
        if fs == "xfs" then "xfs_repair ${repairDev}"
        else if fs == "bcachefs" then "bcachefs fsck ${repairDev}"
        else if fs == "btrfs" then "btrfs check --readonly ${repairDev}"
        else if fs == "zfs" then "zpool status -v ${pool}"
        else "e2fsck -f ${repairDev}";
    in
    {
      encryption     = "${plan.encryption.mode}${lib.optionalString plan.encryption.hasLuks " (${plan.encryption.luksVersion})"}${lib.optionalString plan.detachedHeader " + detached-header"}";
      preflightSteps = [
        "test -d /sys/firmware/efi/efivars && echo UEFI || echo LEGACY-BIOS"
        "lsblk -f && ls -la /dev/disk/by-partlabel/"
      ];
      unlockSteps    = unlockBoot ++ unlockRoot;
      preMountSteps  = lib.optional (preMountDirs != []) "sudo mkdir -p ${lib.concatStringsSep " " preMountDirs}";
      mounts         = allMounts;
      verifyMountCmd = "findmnt -R /mnt";
      enterCmd       = "sudo nixos-enter --root /mnt";
      diskoMountCmd  = "sudo nix --experimental-features \"nix-command flakes\" run .#disko -- --mode mount ./disko.nix";
      inherit teardownSteps liveUsbPackages repairHint;
      bootEscapeHatch =
        if fs == "zfs" then
          "If ZFS refuses import due to a mismatched hostid, append `zfs_force=1` to the kernel cmdline once."
        else if plan.boot.isLimine && (plan.boot.limine.secureBoot or false) then
          "Limine Secure Boot halts on checksum mismatch (`panicOnChecksumMismatch = true`); boot a signed fallback generation or rescue LiveUSB to re-enroll keys."
        else if plan.boot.isLimine then
          "Limine validates BLAKE2b checksums on every kernel/initrd entry (`panicOnChecksumMismatch = true`); choose an earlier generation or boot LiveUSB to rebuild."
        else
          "If a UEFI NVRAM reset wipes the boot entry, re-install with `boot.loader.grub.efiInstallAsRemovable = true` inside `nixos-enter`.";
    };

  /**
    Render a standalone, human-readable dual-mode `./disko.nix` file (with a
    normalized `# --- config.h ---` header) for any bespoke `storagePlan`.
    Works identically with `nix run .#disko -- --mode destroy,format,mount ./disko.nix`
    and when imported as a NixOS module alongside `disko.nixosModules.disko`.

    # Type

    ```nix
    mkStandaloneDiskoNix :: AttrSet -> String
    ```

    # Inputs

    `args`
    : `{ storagePlan :: AttrSet }` or `{ storage ? AttrSet, allowDiscards ? Bool, zfsHostId ? String, zramSwap ? Bool }`.
  */
  mkStandaloneDiskoNix = args:
    let
      plan          = normalizePlan args;
      isZfs         = plan.filesystem == "zfs";
      zfsHostId     = if isZfs then plan.zfs.hostId else "";
      zramSwap      = args.zramSwap or false;
      devices       = mkDiskoDevices (args // { storagePlan = plan; });
      extraNixosRaw = mkNixosStorageConfig (args // { storagePlan = plan; zramSwap = false; });
      extraNixos    = removeAttrs extraNixosRaw (if isZfs then [ "zramSwap" "networking" ] else [ "zramSwap" ]);
      diskoSummary  = "${plan.filesystem} / enc=${plan.encryption.mode}${lib.optionalString plan.detachedHeader "+detached-header"}${lib.optionalString plan.lvm.enable (if plan.lvm.thinPool then " / thin-lvm" else " / lvm")} / boot=${plan.boot.loader}-${plan.boot.layout}";
    in
    ''
      # disko.nix — Generated by Kikko bespoke storage compiler (${diskoSummary})
      # Dual-mode: works both with `nix run .#disko -- --mode destroy,format,mount ./disko.nix`
      # and as a NixOS module (`imports = [ disko.nixosModules.disko ./disko.nix ];`).
      args@{ config ? null, lib, ... }:
      let
        # --- config.h ---
        defaults = {
          disk     = ${escapeNixStr plan.targetDisk}; # Target block device WIPED by Disko (verify with `lsblk`)
          bootDisk = ${escapeNixStr (if plan.usesSeparateBootDisk then plan.bootDisk else "")}; # Optional separate boot disk
          espSize  = ${escapeNixStr plan.boot.effectiveEspSize}; # EFI System Partition size${lib.optionalString isZfs "\n          zfsHostId = ${escapeNixStr zfsHostId}; # Unique 8-hex ZFS networking.hostId"}
        };
        # --- /config.h ---

        baseDevices = ${renderNix 2 devices};

        patchEsp = d: sz:
          if (d ? content) && (d.content ? partitions) && (d.content.partitions ? esp) then
            d // {
              content = d.content // {
                partitions = d.content.partitions // {
                  esp = d.content.partitions.esp // { size = sz; };
                };
              };
            }
          else
            d;

        mkDevices = c:
          baseDevices // {
            disk =
              baseDevices.disk
              // {
                main = patchEsp (baseDevices.disk.main // { device = c.disk; }) c.espSize;
              }
              // lib.optionalAttrs (baseDevices.disk ? boot && c.bootDisk != "") {
                boot = patchEsp (baseDevices.disk.boot // { device = c.bootDisk; }) c.espSize;
              };
          };

        mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.''${name}; };
      in
      if !(args ? options) then
        { disko.devices = mkDevices defaults; }
      else
        {
          options.kikko.disko = {
            disk     = mkOpt lib.types.str "disk"     "Target block device WIPED by Disko (verify with `lsblk`).";
            bootDisk = mkOpt lib.types.str "bootDisk" "Optional separate boot disk when dual-disk layout is enabled.";
            espSize  = mkOpt lib.types.str "espSize"  "EFI System Partition size.";${lib.optionalString isZfs "\n            zfsHostId = mkOpt lib.types.str \"zfsHostId\" \"Unique 8-hex ZFS hostId (must not be a reserved placeholder).\";"}
          };

          config = lib.mkMerge [
            { disko.devices = mkDevices config.kikko.disko; }
            ${renderNix 6 extraNixos}${lib.optionalString isZfs ''

            {
              assertions = [
                {
                  assertion = builtins.match "[0-9a-fA-F]{8}" config.kikko.disko.zfsHostId != null
                    && !(builtins.elem (lib.toLower config.kikko.disko.zfsHostId) [ "8425e349" "a1b2c3d4" "00000000" ]);
                  message = "kikko.disko.zfsHostId must be a unique 8-hex hostId (not 8425e349/a1b2c3d4/00000000).";
                }
              ];
              networking.hostId = config.kikko.disko.zfsHostId;
            }''}${lib.optionalString zramSwap "\n            { zramSwap = { enable = lib.mkDefault true; algorithm = lib.mkDefault \"zstd\"; memoryPercent = lib.mkDefault 25; }; }"}
          ];
        }
    '';

  /**
    One-call bespoke storage layout compiler exported as `flake.lib.mkDiskoLayout`.
    Accepts any `storage` specification valid under `lib/storage.nix` and returns
    `{ storagePlan, devices, nixosConfig, standaloneDiskoNix, recovery }`.

    # Type

    ```nix
    mkDiskoLayout :: AttrSet -> AttrSet
    ```

    # Inputs

    `args`
    : `{ storage ? AttrSet, allowDiscards ? Bool, zfsHostId ? String, zramSwap ? Bool }`.

    # Examples

    ```nix
    kikko.lib.mkDiskoLayout {
      storage = {
        targetDisk = "/dev/nvme0n1";
        filesystem = "xfs";
        lvm = { enable = true; thinPool = true; };
        encryption.mode = "luks";
        boot = { loader = "limine"; layout = "split"; encryption = "none"; };
      };
    }
    ```
  */
  mkDiskoLayout = args:
    let
      plan = normalizePlan args;
      norm = args // { storagePlan = plan; };
    in
    {
      storagePlan        = plan;
      devices            = mkDiskoDevices norm;
      nixosConfig        = mkNixosStorageConfig norm;
      standaloneDiskoNix = mkStandaloneDiskoNix norm;
      recovery           = mkRecoverySpec norm;
    };
in
{
  inherit
    normalizePlan
    mkDiskoDevices
    mkNixosStorageConfig
    mkRecoverySpec
    mkStandaloneDiskoNix
    mkDiskoLayout;
}
