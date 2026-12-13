# lib/storage.nix
# =============================================================================
# Pure-Nix Kikko Storage Topology Planner, Constraint Solver & TUI Schema IR
# =============================================================================
# Compiles the 5 orthogonal user choices in `kikko.nix` (`filesystem`/`lvm`,
# `encryption`, `boot`, `unlock`, and `detachedHeader`/`bootDisk`) into a single
# canonical `storagePlan` IR consumed uniformly across:
#   - `modules/storage/disko.nix` (`disko-config.nix`)
#   - `modules/kernel/{kconfig,default}.nix` (whittled Kconfig, GRUB2 & systemd Stage-1)
#   - `modules/host/default.nix` (Softpanorama mount-policy table & `/etc/kikko/ctl.json`)
#   - `rust/bins/kikko-sys-cli/src/{ctl,doctor,storage_ops}.rs`
#   - `flake.nix` (`kikko-install` preflight, disk-capacity check & future TUI)
# =============================================================================
/**
  Pure-Nix storage topology planner, Softpanorama mount-policy compiler, LVM
  logical-volume calculator, pre-bootstrap constraint solver, and machine-readable
  TUI schema generator (`import ./lib/storage.nix { inherit lib; }`).

  # Type

  ```nix
  { lib :: AttrSet } -> AttrSet
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`pkgs.lib`).
*/
{ lib }:

let
  /**
    Supported root/pool filesystems selectable via `storage.filesystem`.

    # Type

    ```nix
    supportedFilesystems :: [String]
    ```
  */
  supportedFilesystems = [ "btrfs" "bcachefs" "zfs" "xfs" "ext4" ];

  /**
    Supported disk encryption modes selectable via `storage.encryption.mode`.

    # Type

    ```nix
    supportedEncryptionModes :: [String]
    ```
  */
  supportedEncryptionModes = [ "none" "luks" "native" "luks+native" ];

  /**
    Supported `/boot` bootloaders selectable via `storage.boot.loader`.

    # Type

    ```nix
    supportedBootLoaders :: [String]
    ```
  */
  supportedBootLoaders = [ "grub" "limine" ];

  /**
    Supported `/boot` topology layouts selectable via `storage.boot.layout`.

    # Type

    ```nix
    supportedBootLayouts :: [String]
    ```
  */
  supportedBootLayouts = [ "split" "unified" ];

  /**
    Supported `/boot` encryption modes selectable via `storage.boot.encryption`.

    # Type

    ```nix
    supportedBootEncryptions :: [String]
    ```
  */
  supportedBootEncryptions = [ "none" "grub-luks1" "grub-luks2" ];

  /**
    Supported boot-time unlock policies selectable via `storage.unlock.policy`.

    # Type

    ```nix
    supportedUnlockPolicies :: [String]
    ```
  */
  supportedUnlockPolicies = [ "none" "two-prompts" "single-prompt" "cryptenroll" ];

  /**
    Supported `systemd-cryptenroll` hardware unlock methods (`storage.unlock.cryptenroll.method`).

    # Type

    ```nix
    supportedCryptenrollMethods :: [String]
    ```
  */
  supportedCryptenrollMethods = [ "tpm2" "tpm2+pin" "fido2" ];

  /**
    Canonical defaults for the encrypted `/boot` LUKS volume (`storage.luksBoot`),
    unlocked by GRUB2 `cryptodisk` (`PBKDF2`, 512-byte sectors).

    # Type

    ```nix
    defaultLuksBootDict :: AttrSet
    ```
  */
  defaultLuksBootDict = {
    mapperName    = "crypted-boot";   # Device-mapper name under `/dev/mapper/<mapperName>`
    type          = "luks1";          # Derived from `boot.encryption` ("grub-luks1" -> "luks1", "grub-luks2" -> "luks2")
    cipher        = "aes-xts-plain64";
    keySize       = 512;              # 512-bit XTS = AES-256 + 256-bit XTS tweak
    hash          = "sha512";         # GRUB2-supported PBKDF2 digest ("sha256", "sha512", "ripemd160", "whirlpool")
    iterTimeMs    = 2000;
    payloadOffset = 0;                # 0 = cryptsetup aligned default, or explicit multiple of 8 512B sectors
  };

  /**
    Canonical defaults for the encrypted `/` root LUKS volume (`storage.luksRoot`),
    unlocked by Linux systemd Stage-1 initrd (`Argon2id` + 4096-byte sectors in `split`
    mode; automatically downgraded to `PBKDF2` + 512-byte sectors when `boot.layout = "unified"`).

    # Type

    ```nix
    defaultLuksRootDict :: AttrSet
    ```
  */
  defaultLuksRootDict = {
    mapperName     = "crypted-root";  # Device-mapper name under `/dev/mapper/<mapperName>`
    cipher         = "aes-xts-plain64";
    keySize        = 512;
    pbkdf          = "argon2id";      # "argon2id" (default), "argon2i", or "pbkdf2"
    hash           = "sha512";        # Keyslot/AF digest ("sha256", "sha512", "blake2b-512", "blake2s-256", "whirlpool", "ripemd160")
    iterTimeMs     = 3000;
    pbkdfMemoryKiB = 1048576;         # 1 GiB Argon2id memory cost
    pbkdfParallel  = 4;
    payloadOffset  = 32768;           # 32768 * 512B = 16 MiB aligned payload offset (0 when detachedHeader = true)
  };

  /**
    Parses a Disko / LVM size token (`"550M"`, `"80G"`, `"1T"`, `"85%FREE"`, `"100%FREE"`, `"100%"`)
    into `{ kind = "fixed" | "pct-vg" | "pct-disk"; mib = Int; }` or `null` when malformed.

    # Type

    ```nix
    parseSizeSpec :: String -> (AttrSet | null)
    ```

    # Inputs

    `raw`
    : Size string such as `"512M"`, `"80G"`, `"85%FREE"`, `"100%FREE"`, or `"100%"`.
  */
  parseSizeSpec = raw:
    if !(builtins.isString raw) then
      null
    else if raw == "100%" then
      { kind = "pct-disk"; mib = 0; }
    else
      let
        mPct = builtins.match "^([1-9][0-9]?|100)%FREE$" raw;
      in
      if mPct != null then
        { kind = "pct-vg"; mib = 0; pct = lib.toIntBase10 (builtins.elemAt mPct 0); }
      else
        let
          m = builtins.match "^([1-9][0-9]*)([MGTP])$" raw;
        in
        if m == null then
          null
        else
          let
            n    = lib.toIntBase10 (builtins.elemAt m 0);
            unit = builtins.elemAt m 1;
            mult =
              if unit == "M" then 1
              else if unit == "G" then 1024
              else if unit == "T" then 1048576
              else 1073741824;
          in
          { kind = "fixed"; mib = n * mult; };

  /**
    Clean 5-LV LVM Logical Volume layout (`ext4+lvm` / `xfs+lvm`), replacing fragmented
    micro-LVs with five pragmatic volumes (`root`, `nix`, `var`, `ai-vms`, `home`) plus
    headroom for snapshots (`85%FREE` linear `/home` leaving 15% VG reserve, or virtual
    thin sizes inside a `90%FREE` dm-thin pool leaving 10% VG reserve for `dmeventd`
    autoextend and metadata).

    # Type

    ```nix
    mkDefaultLvmVolumeList :: { sftpChrootDir ? String, vmBaseStateDir ? String, thinPool ? Bool } -> [AttrSet]
    ```

    # Inputs

    `args`
    : Optional `sftpChrootDir`, `vmBaseStateDir`, and `thinPool` overrides.
  */
  mkDefaultLvmVolumeList =
    { sftpChrootDir ? "/var/lib/sftp"
    , vmBaseStateDir ? "/var/lib/ai-vms"
    , thinPool ? false
    }:
    let
      _ = sftpChrootDir;
    in
    if thinPool then [
      { name = "root";   mountPoint = "/";            size = "64G";  mountFlags = [];                            enablePrjQuota = false; }
      { name = "nix";    mountPoint = "/nix";         size = "256G"; mountFlags = [ "nodev" "nosuid" ];          enablePrjQuota = false; }
      { name = "var";    mountPoint = "/var";         size = "64G";  mountFlags = [ "nodev" "nosuid" "noexec" ]; enablePrjQuota = false; }
      { name = "ai-vms"; mountPoint = vmBaseStateDir; size = "512G"; mountFlags = [ "nodev" "nosuid" "noexec" ]; enablePrjQuota = false; }
      { name = "home";   mountPoint = "/home";        size = "1T";   mountFlags = [ "nodev" "nosuid" ];          enablePrjQuota = true;  }
    ] else [
      { name = "root";   mountPoint = "/";            size = "16G";     mountFlags = [];                            enablePrjQuota = false; }
      { name = "nix";    mountPoint = "/nix";         size = "80G";     mountFlags = [ "nodev" "nosuid" ];          enablePrjQuota = false; }
      { name = "var";    mountPoint = "/var";         size = "8G";      mountFlags = [ "nodev" "nosuid" "noexec" ]; enablePrjQuota = false; }
      { name = "ai-vms"; mountPoint = vmBaseStateDir; size = "128G";    mountFlags = [ "nodev" "nosuid" "noexec" ]; enablePrjQuota = false; }
      { name = "home";   mountPoint = "/home";        size = "85%FREE"; mountFlags = [ "nodev" "nosuid" ];          enablePrjQuota = true;  }
    ];

  /**
    Canonical Softpanorama + NixOS protective mount specification table mapping each
    system hierarchy path to its `nodev`/`nosuid`/`noexec` flags and whether multi-volume
    topologies (`btrfs`, `zfs`, or 5-LV `+lvm`) already mount or cover it directly.

    # Type

    ```nix
    mkProtectiveMountTable :: { sftpChrootDir ? String, vmBaseStateDir ? String } -> [AttrSet]
    ```

    # Inputs

    `args`
    : Optional `sftpChrootDir` and `vmBaseStateDir` path overrides.
  */
  mkProtectiveMountTable =
    { sftpChrootDir ? "/var/lib/sftp"
    , vmBaseStateDir ? "/var/lib/ai-vms"
    }:
    [
      { mountPoint = "/.snapshots";   flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = false; coveredInLvm = true;                                        bcachefsOnly = true; }
      { mountPoint = "/srv";          flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = false; }
      { mountPoint = "/var";          flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/var/log";      flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/var/opt";      flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/var/spool";    flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/var/tmp";      flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = sftpChrootDir;   flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = lib.hasPrefix "/var/" sftpChrootDir; }
      { mountPoint = vmBaseStateDir;  flags = [ "nodev" "nosuid" "noexec" ]; dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/home";         flags = [ "nodev" "nosuid" ];          dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/nix";          flags = [ "nodev" "nosuid" ];          dedicatedInZfs = true;  coveredInLvm = true;  }
      { mountPoint = "/opt";          flags = [ "nodev" "nosuid" ];          dedicatedInZfs = true;  coveredInLvm = false; }
      { mountPoint = "/root";         flags = [ "nodev" "nosuid" ];          dedicatedInZfs = false; coveredInLvm = false; }
    ];

  /**
    Generates the Host `fileSystems` self-bind-mount attribute set for `modules/host/default.nix`
    from a compiled `storagePlan`, returning `{}` on Btrfs (where Disko mounts every subvolume
    directly with Softpanorama flags) and avoiding collisions on 5-LV LVM and ZFS topologies.

    # Type

    ```nix
    mkHostProtectiveFileSystems :: AttrSet -> AttrSet
    ```

    # Inputs

    `storagePlan`
    : Compiled storage plan returned by `compileStoragePlan`.
  */
  mkHostProtectiveFileSystems = storagePlan:
    let
      fs    = storagePlan.filesystem or "btrfs";
      isLvm = (storagePlan.lvm or {}).enable or false;
      table = mkProtectiveMountTable {
        inherit (storagePlan) sftpChrootDir vmBaseStateDir;
      };
      activeEntries =
        if fs == "btrfs" then
          []
        else
          builtins.filter (entry:
            (if storagePlan.usesSelfBindMounts then true
             else if fs == "zfs" then !(entry.dedicatedInZfs or false)
             else if isLvm then !(entry.coveredInLvm or false)
             else false)
            && (!(entry.bcachefsOnly or false) || fs == "bcachefs")
          ) table;
    in
    builtins.listToAttrs (map (entry: {
      name  = entry.mountPoint;
      value = {
        device  = entry.mountPoint;
        fsType  = "none";
        options = [ "bind" "nofail" ] ++ entry.flags;
      };
    }) activeEntries);

  /**
    Canonical 5-axis `storage` configuration dictionary (`defaultStorageSpec`) defining
    Kikko's default in-tree `btrfs` on 4K LUKS2 + split GRUB LUKS1 `/boot` topology.

    # Type

    ```nix
    defaultStorageSpec :: AttrSet
    ```
  */
  defaultStorageSpec = {
    targetDisk           = "/dev/nvme0n1";
    bootDisk             = null;          # Optional distinct block device for `/boot` + optional detached LUKS root header
    portable             = false;         # Removable-media mode: universal x86_64 initrd modules, Intel+AMD microcode & dynamic KVM, skip live-host probe & Wi-Fi copy
    espPartitionSize     = "550M";
    bootPartitionSize    = "2G";
    rootPartitionSize    = "100%";
    tmpNoexec            = true;
    enableWorkspaceQuota = true;
    allowDiscards        = false;         # Opt-in NVMe TRIM on LUKS (`--allow-discards`; default `false`)
    suspendLock          = false;         # Opt-in anti-cold-boot sleep hardening (masks S3/s2idle sleep targets; forces S5 poweroff)

    filesystem = "btrfs";                 # "btrfs" (default, 100% in-tree) | "bcachefs" | "zfs" | "xfs" | "ext4"
    lvm = {
      enable       = false;               # Supported on "ext4" and "xfs" (clean 5-LV layout: root, nix, var, ai-vms, home)
      vgName       = "vg0";
      thinPool     = false;               # Optional 90%FREE dm-thin pool (10% VG reserve + dmeventd autoextend) with thin LVs & `lvcreate -s` snapshots
      thinPoolName = "kikko_thinpool";    # Custom LVM dm-thin pool name inside `vgName`
      volumes      = {};                  # Per-LV size overrides (`{ nix = "120G"; ai-vms = "256G"; }`)
    };

    encryption = {
      mode                   = "luks";    # "none" | "luks" | "native" | "luks+native"
      luksVersion            = "luks2";   # "luks2" (default) | "luks1"
      allowUnencryptedNative = false;     # Must be set `true` to acknowledge no-op when `mode = "native"` on `btrfs`/`ext4`/`xfs`
    };

    boot = {
      loader         = "grub";              # "grub" (default) | "limine" (unencrypted FAT32 `/boot` ESP; `layout = "split"` & `encryption = "none"`)
      layout         = "split";             # "split" | "unified" (`/boot` inside root LUKS; `btrfs`/`ext4`/`xfs` [+linear lvm] with `"grub"` only)
      encryption     = "grub-luks1";        # "none" | "grub-luks1" | "grub-luks2"
      maxGenerations = 10;                  # Bounded boot menu generations (`limine.maxGenerations` / `grub.configurationLimit`)
      limine = {
        biosSupport             = false;    # Dual UEFI + Legacy BIOS stage (`limine bios-install`)
        enableEditor            = false;    # Interactive boot cmdline editor (Limine has NO superuser password hash; default locked)
        secureBoot              = false;    # Sign Limine + kernels via `sbctl` (`boot.loader.limine.secureBoot.enable`)
        panicOnChecksumMismatch = true;     # Halt boot immediately on BLAKE2b kernel/initrd hash mismatch
      };
    };

    unlock = {
      policy      = "two-prompts";        # "none" | "two-prompts" | "single-prompt" | "cryptenroll"
      cryptenroll = {
        method   = "tpm2+pin";            # "tpm2" | "tpm2+pin" | "fido2"
        tpm2Pcrs = "0+7";                 # Firmware + Secure Boot state (non-UKI GRUB2/Limine do not extend PCR 11; opt-in PCR 4 post-first-NVMe-boot)
      };
    };

    detachedHeader = false;
    luksBoot       = defaultLuksBootDict;
    luksRoot       = defaultLuksRootDict;
    zfs = {
      poolName = "rpool";
      hostId   = null;                    # Required 8-hex-character ID when `filesystem = "zfs"`
      ashift   = 12;                      # 2^12 = 4096-byte ZFS sectors
    };
  };

  /**
    Compiles a user `storage` attribute set into a normalized, self-consistent
    `storagePlan` IR containing resolved volume tables, bootloader/initrd unlock flags,
    filesystem/checkpoint/quota capabilities, `minDiskMiB`, `warnings`, and `errors`.

    # Type

    ```nix
    compileStoragePlan :: {
      storage ? AttrSet,
      sftpChrootDir ? String,
      vmBaseStateDir ? String,
      devWorkspacesDir ? String,
    } -> AttrSet
    ```

    # Inputs

    `args`
    : Raw `storage` attribute set plus `sftpChrootDir`, `vmBaseStateDir`, and `devWorkspacesDir`.
  */
  compileStoragePlan =
    { storage ? {}
    , sftpChrootDir ? "/var/lib/sftp"
    , vmBaseStateDir ? "/var/lib/ai-vms"
    , devWorkspacesDir ? "/home/dev/workspaces"
    }:
    let
      raw = if builtins.isAttrs storage then storage else {};

      targetDisk           = raw.targetDisk           or defaultStorageSpec.targetDisk;
      bootDisk             = raw.bootDisk             or defaultStorageSpec.bootDisk;
      portable             = raw.portable             or defaultStorageSpec.portable;
      espPartitionSize     = raw.espPartitionSize     or defaultStorageSpec.espPartitionSize;
      bootPartitionSize    = raw.bootPartitionSize    or defaultStorageSpec.bootPartitionSize;
      rootPartitionSize    = raw.rootPartitionSize    or defaultStorageSpec.rootPartitionSize;
      tmpNoexec            = raw.tmpNoexec            or defaultStorageSpec.tmpNoexec;
      enableWorkspaceQuota = raw.enableWorkspaceQuota or defaultStorageSpec.enableWorkspaceQuota;
      allowDiscards        = raw.allowDiscards        or defaultStorageSpec.allowDiscards;
      suspendLock          = raw.suspendLock          or defaultStorageSpec.suspendLock;
      filesystem           = raw.filesystem           or defaultStorageSpec.filesystem;
      detachedHeader       = raw.detachedHeader       or defaultStorageSpec.detachedHeader;

      rawLvm = defaultStorageSpec.lvm // (if builtins.isAttrs (raw.lvm or null) then raw.lvm else {});
      rawEnc = defaultStorageSpec.encryption // (if builtins.isAttrs (raw.encryption or null) then raw.encryption else {});
      rawZfs = defaultStorageSpec.zfs // (if builtins.isAttrs (raw.zfs or null) then raw.zfs else {});

      encMode     = rawEnc.mode or "luks";
      luksVersion = rawEnc.luksVersion or "luks2";
      hasLuks     = encMode == "luks" || encMode == "luks+native";
      supportsNativeFsEnc = filesystem == "bcachefs" || filesystem == "zfs";
      requestedNativeEnc  = encMode == "native" || encMode == "luks+native";
      hasNativeEncryption = requestedNativeEnc && supportsNativeFsEnc;
      effectiveNativeNoop = encMode == "native" && !supportsNativeFsEnc;

      # Ergonomic inference when top-level `boot` or `unlock` blocks are omitted:
      explicitBoot = builtins.isAttrs (raw.boot or null);
      inferredBootEnc =
        if encMode == "none" || effectiveNativeNoop then
          "none"
        else if (raw ? luksBoot) && builtins.isAttrs raw.luksBoot && (raw.luksBoot ? type) then
          (if raw.luksBoot.type == "luks2" then "grub-luks2" else "grub-luks1")
        else if (raw ? luksBootType) then
          (if raw.luksBootType == "luks2" then "grub-luks2" else "grub-luks1")
        else
          defaultStorageSpec.boot.encryption;

      rawBootLimineVal =
        if explicitBoot && (raw.boot ? limine) then raw.boot.limine else {};
      rawLimine =
        defaultStorageSpec.boot.limine
        // (if builtins.isAttrs rawBootLimineVal then rawBootLimineVal else {});

      rawBoot = {
        loader         = defaultStorageSpec.boot.loader;
        layout         = defaultStorageSpec.boot.layout;
        encryption     = inferredBootEnc;
        maxGenerations = defaultStorageSpec.boot.maxGenerations;
        limine         = rawLimine;
      } // (if explicitBoot then raw.boot else {}) // {
        limine = rawLimine;
      };

      bootLoader  = rawBoot.loader or defaultStorageSpec.boot.loader;
      isLimine    = bootLoader == "limine";
      bootLayout  = rawBoot.layout or "split";
      bootEnc     =
        if explicitBoot && ((raw.boot or {}) ? encryption) then
          rawBoot.encryption
        else if isLimine then
          "none"
        else if !explicitBoot then
          inferredBootEnc
        else if encMode == "none" then
          "none"
        else if bootLayout == "unified" && hasLuks then
          (if luksVersion == "luks1" then "grub-luks1" else "grub-luks2")
        else
          defaultStorageSpec.boot.encryption;

      maxGenerations      = rawBoot.maxGenerations or defaultStorageSpec.boot.maxGenerations;
      limineBios          = rawLimine.biosSupport or false;
      limineEditor        = rawLimine.enableEditor or false;
      limineSecBoot       = rawLimine.secureBoot or false;
      liminePanicChecksum = rawLimine.panicOnChecksumMismatch or true;
      # Upstream NixOS `boot.loader.limine.enrollConfig` (`limine enroll-config`) embeds a
      # BLAKE2b digest of `limine.conf` inside UEFI `BOOTX64.EFI` only (incompatible with
      # `biosSupport = true` and disabled when `enableEditor = true` so interactive edits boot).
      limineEnrollConfig  = (builtins.isBool limineBios && !limineBios) && (builtins.isBool limineEditor && !limineEditor);
      efiMountPoint       = if isLimine then "/boot" else "/boot/efi";

      isUnified       = bootLayout == "unified";
      hasGrubLuks     = bootEnc == "grub-luks1" || bootEnc == "grub-luks2";
      grubLuksVersion =
        if bootEnc == "grub-luks1" then "luks1"
        else if bootEnc == "grub-luks2" then "luks2"
        else "none";

      explicitUnlock = builtins.isAttrs (raw.unlock or null);
      inferredUnlockPolicy =
        if encMode == "none" && !hasGrubLuks then
          "none"
        else if effectiveNativeNoop && !hasGrubLuks then
          "none"
        else if (raw ? avoidDoublePassword) then
          (if raw.avoidDoublePassword then "single-prompt" else "two-prompts")
        else if isUnified then
          "single-prompt"
        else if !hasGrubLuks && encMode == "luks+native" then
          "two-prompts"
        else if !hasGrubLuks then
          "single-prompt"
        else
          defaultStorageSpec.unlock.policy;

      rawUnlock = {
        policy      = inferredUnlockPolicy;
        cryptenroll = defaultStorageSpec.unlock.cryptenroll;
      } // (if explicitUnlock then raw.unlock else {}) // {
        cryptenroll =
          defaultStorageSpec.unlock.cryptenroll
          // (if explicitUnlock && builtins.isAttrs ((raw.unlock or {}).cryptenroll or null) then raw.unlock.cryptenroll else {});
      };

      unlockPolicy      = rawUnlock.policy or inferredUnlockPolicy;
      usesCryptenroll   = unlockPolicy == "cryptenroll";
      cryptenrollMethod = rawUnlock.cryptenroll.method or "tpm2+pin";
      cryptenrollPcrs   = rawUnlock.cryptenroll.tpm2Pcrs or "0+7";

      usesSeparateBootDisk = bootDisk != null && builtins.isString bootDisk && bootDisk != "" && bootDisk != targetDisk;
      headerPathOnBoot     = "/boot/kikko-root-luks.hdr";

      # Effective LUKS `/boot` & `/` parameters:
      # - When `boot.layout == "unified"`, GRUB2 `cryptodisk` unlocks the root LUKS container
      #   directly, forcing PBKDF2 + 512B sectors on `crypted-root`.
      # - When `detachedHeader == true`, the root ciphertext partition holds zero LUKS header,
      #   so `--offset 0` is used on `targetDisk` while the header resides at `/boot/kikko-root-luks.hdr`.
      rawLuksBootInput = if builtins.isAttrs (raw.luksBoot or null) then raw.luksBoot else {};
      rawLuksRootInput = if builtins.isAttrs (raw.luksRoot or null) then raw.luksRoot else {};

      effectiveLuksBootType =
        if grubLuksVersion == "luks2" then "luks2" else "luks1";

      effectiveRootSectorSize =
        if rawLuksRootInput ? sectorSize then rawLuksRootInput.sectorSize
        else if raw ? luksRootSectorSize then raw.luksRootSectorSize
        else if isUnified || luksVersion == "luks1" then 512
        else 4096;

      effectiveRootPbkdf =
        if isUnified || luksVersion == "luks1" then
          "pbkdf2"
        else
          (rawLuksRootInput.pbkdf or defaultLuksRootDict.pbkdf);

      effectiveRootOffset =
        if detachedHeader then
          (if (rawLuksRootInput.payloadOffset or defaultLuksRootDict.payloadOffset) == defaultLuksRootDict.payloadOffset
           then 0
           else rawLuksRootInput.payloadOffset)
        else if luksVersion == "luks1" then
          (if (rawLuksRootInput.payloadOffset or defaultLuksRootDict.payloadOffset) == defaultLuksRootDict.payloadOffset
           then 4096
           else rawLuksRootInput.payloadOffset)
        else if rawLuksRootInput ? payloadOffset then
          rawLuksRootInput.payloadOffset
        else if raw ? luksRootPayloadOffset then
          raw.luksRootPayloadOffset
        else
          defaultLuksRootDict.payloadOffset;

      luksBoot = defaultLuksBootDict // rawLuksBootInput // {
        type = effectiveLuksBootType;
      };

      luksRoot = defaultLuksRootDict // rawLuksRootInput // {
        pbkdf         = if isUnified then "pbkdf2" else effectiveRootPbkdf;
        payloadOffset = effectiveRootOffset;
      };

      # Keyfile & prompt derivations:
      enrollsKeyInBoot = !isUnified && hasGrubLuks;
      enrollsKeyInRoot =
        hasLuks
        && (
          isUnified
          || (hasGrubLuks && unlockPolicy == "single-prompt")
        );
      needsInitrdKeyfile = enrollsKeyInBoot || enrollsKeyInRoot;
      avoidDoublePassword = unlockPolicy == "single-prompt" || unlockPolicy == "none" || usesCryptenroll;

      grubPrompts = if hasGrubLuks then 1 else 0;
      initrdLuksPrompts =
        if !hasLuks || isUnified || enrollsKeyInRoot then 0
        else if usesCryptenroll then (if cryptenrollMethod == "tpm2" then 0 else 1)
        else 1;
      nativeFsPrompts = if hasNativeEncryption then 1 else 0;
      promptCount     = grubPrompts + initrdLuksPrompts + nativeFsPrompts;

      # Resolved LVM Logical Volume table & minimum disk size sum:
      baseLvs = mkDefaultLvmVolumeList {
        inherit sftpChrootDir vmBaseStateDir;
        thinPool = rawLvm.thinPool;
      };
      userLvOverrides = if builtins.isAttrs (rawLvm.volumes or null) then rawLvm.volumes else {};
      resolvedVolumes = map (lv:
        let
          ov = userLvOverrides.${lv.name} or null;
          newSize =
            if builtins.isString ov then ov
            else if builtins.isAttrs ov && (ov ? size) then ov.size
            else lv.size;
          parsed = parseSizeSpec newSize;
        in
        lv // {
          size       = newSize;
          parsedSize = parsed;
        }
      ) baseLvs;

      unknownLvNames = builtins.filter (
        k: !(lib.any (lv: lv.name == k) baseLvs)
      ) (builtins.attrNames userLvOverrides);

      extentsLvCount = builtins.length (builtins.filter (
        lv: lv.parsedSize != null && lv.parsedSize.kind == "pct-vg"
      ) resolvedVolumes);

      invalidLvEntries = builtins.filter (
        lv: lv.parsedSize == null || !(builtins.elem lv.parsedSize.kind [ "fixed" "pct-vg" ])
      ) resolvedVolumes;

      thinInvalidExtentLvs =
        if rawLvm.enable && rawLvm.thinPool then
          builtins.filter (lv: lv.parsedSize != null && lv.parsedSize.kind != "fixed") resolvedVolumes
        else
          [];

      fixedLvSumMiB = lib.foldl' (acc: lv:
        acc + (if lv.parsedSize != null && lv.parsedSize.kind == "fixed" then lv.parsedSize.mib else 0)
      ) 0 resolvedVolumes;

      espParsed  = parseSizeSpec espPartitionSize;
      bootParsed = parseSizeSpec bootPartitionSize;
      rootParsed = parseSizeSpec rootPartitionSize;

      espExplicitlySet =
        (raw ? espPartitionSize)
        && raw.espPartitionSize != defaultStorageSpec.espPartitionSize;
      effectiveEspSize =
        if isLimine && !espExplicitlySet then
          bootPartitionSize
        else
          espPartitionSize;
      effectiveEspParsed = parseSizeSpec effectiveEspSize;

      espMiB          = if espParsed != null && espParsed.kind == "fixed" then espParsed.mib else 550;
      rawBootPartMiB  = if bootParsed != null && bootParsed.kind == "fixed" then bootParsed.mib else 2048;
      effectiveEspMiB = if effectiveEspParsed != null && effectiveEspParsed.kind == "fixed" then effectiveEspParsed.mib else espMiB;
      bootMiB         = if isUnified || isLimine || usesSeparateBootDisk then 0 else rawBootPartMiB;
      luksOverheadMiB = (if hasLuks && !detachedHeader then 32 else 0) + (if !isUnified && hasGrubLuks && !usesSeparateBootDisk then 16 else 0);
      minRootPoolMiB =
        if rawLvm.enable && rawLvm.thinPool then
          32768 # >= 32 GiB physical floor for over-provisioned 90%FREE dm-thin pool
        else if rawLvm.enable then
          fixedLvSumMiB + (if isUnified then 2048 else 0) + 4096 # >= 4 GiB reserve for %FREE `/home`
        else
          16384; # >= 16 GiB sanity floor for non-LVM root
      minDiskMiB = (if detachedHeader then 0 else 2) + (if usesSeparateBootDisk then 0 else effectiveEspMiB) + bootMiB + luksOverheadMiB + minRootPoolMiB;
      minBootDiskMiB =
        if usesSeparateBootDisk then
          2 + effectiveEspMiB + (if isLimine then 0 else rawBootPartMiB) + (if hasGrubLuks then 16 else 0) + (if detachedHeader then 32 else 0)
        else
          0;

      # Capabilities matrix:
      # Note: OpenZFS `zfs_bclone` (`FICLONE`) rejects block-cloning encrypted datasets
      # (`aes-256-gcm` binds object/block IDs into MAC/IV), so natively encrypted ZFS
      # falls back cleanly to sparse copy (`copy-fallback`).
      checkpointBackend =
        if filesystem == "btrfs" then "btrfs-subvol"
        else if filesystem == "bcachefs" then "bcachefs-subvol"
        else if filesystem == "zfs" && !hasNativeEncryption then "ficlone-reflink"
        else if filesystem == "xfs" then "ficlone-reflink"
        else "copy-fallback";

      quotaBackend =
        if filesystem == "btrfs" then "btrfs-squota"
        else if filesystem == "zfs" then "zfs-projectquota"
        else "vfs-prjquota";

      workspaceQuotaMount =
        if (filesystem == "btrfs" || filesystem == "zfs" || rawLvm.enable) && lib.hasPrefix "/home/" devWorkspacesDir then "/home"
        else "/";

      supportsRootSnapshots =
        filesystem == "btrfs"
        || filesystem == "bcachefs"
        || filesystem == "zfs"
        || (rawLvm.enable && rawLvm.thinPool);
      usesSelfBindMounts = (!rawLvm.enable) && filesystem != "zfs" && filesystem != "btrfs";

      # Expected GPT partition layout on `targetDisk` and `bootDisk` for `alignment-validator` & `kikko-doctor`:
      expectedGptPartitions =
        if detachedHeader then []
        else if usesSeparateBootDisk then [ 1 ]
        else if isUnified || isLimine then [ 1 2 3 ]
        else [ 1 2 3 4 ];

      expectedBootDiskGptPartitions =
        if !usesSeparateBootDisk then []
        else if isLimine then [ 1 2 ]
        else [ 1 2 3 ];

      luksBootPartIndex =
        if !isUnified && hasGrubLuks then 3 else null;

      luksRootPartIndex =
        if !hasLuks || detachedHeader then null
        else if usesSeparateBootDisk then 1
        else if isUnified || isLimine then 3
        else 4;

      # Validation helpers:
      isMultipleOf8   = n: builtins.isInt n && (n - (n / 8) * 8 == 0);
      validDiskPath   = p:
        builtins.isString p
        && builtins.match "^/dev/[A-Za-z0-9._:/+-]+$" p != null
        && !(lib.hasInfix ".." p);
      validMapperName = s:
        builtins.isString s
        && builtins.match "^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$" s != null
        && s != "control";
      lbIsXts = builtins.isString (luksBoot.cipher or "") && builtins.match ".*-xts-.*" luksBoot.cipher != null;
      lrIsXts = builtins.isString (luksRoot.cipher or "") && builtins.match ".*-xts-.*" luksRoot.cipher != null;

      grubBootCiphers = [
        "aes-xts-plain64"
        "serpent-xts-plain64"
        "twofish-xts-plain64"
        "aes-cbc-essiv:sha256"
        "aes-cbc-plain64"
      ];
      grubBootHashes = [ "sha256" "sha512" "ripemd160" "whirlpool" ];
      rootCiphers = grubBootCiphers ++ [
        "serpent-cbc-essiv:sha256"
        "twofish-cbc-essiv:sha256"
      ];
      rootHashes   = [ "sha256" "sha512" "blake2b-512" "blake2s-256" "whirlpool" "ripemd160" ];
      pbkdf2Hashes = [ "sha256" "sha512" "whirlpool" "ripemd160" ];

      allowedStorageKeys = (builtins.attrNames defaultStorageSpec) ++ [
        "avoidDoublePassword"
        "luksBootType"
        "luksRootSectorSize"
        "luksRootPayloadOffset"
      ];
      storageExtraKeys   = builtins.filter (k: !(builtins.elem k allowedStorageKeys)) (builtins.attrNames raw);
      encExtraKeys =
        if builtins.isAttrs (raw.encryption or null) then
          builtins.filter (k: !(defaultStorageSpec.encryption ? ${k})) (builtins.attrNames raw.encryption)
        else [];
      unlockExtraKeys =
        if explicitUnlock then
          builtins.filter (k: !(defaultStorageSpec.unlock ? ${k})) (builtins.attrNames raw.unlock)
        else [];
      cryptenrollExtraKeys =
        if explicitUnlock && builtins.isAttrs ((raw.unlock or {}).cryptenroll or null) then
          builtins.filter (k: !(defaultStorageSpec.unlock.cryptenroll ? ${k})) (builtins.attrNames raw.unlock.cryptenroll)
        else [];
      lvmExtraKeys =
        if builtins.isAttrs (raw.lvm or null) then
          builtins.filter (k: !(defaultStorageSpec.lvm ? ${k})) (builtins.attrNames raw.lvm)
        else [];
      zfsExtraKeys =
        if builtins.isAttrs (raw.zfs or null) then
          builtins.filter (k: !(defaultStorageSpec.zfs ? ${k})) (builtins.attrNames raw.zfs)
        else [];

      allowedBootKeys = [ "loader" "layout" "encryption" "maxGenerations" "limine" ];
      bootExtraKeys =
        if explicitBoot then
          builtins.filter (k: !(builtins.elem k allowedBootKeys)) (builtins.attrNames raw.boot)
        else
          [];
      limineExtraKeys =
        if builtins.isAttrs rawBootLimineVal then
          builtins.filter (k: !(defaultStorageSpec.boot.limine ? ${k})) (builtins.attrNames rawBootLimineVal)
        else
          [];
      lbExtraKeys = builtins.filter (k: !(defaultLuksBootDict ? ${k}) && k != "sectorSize" && k != "pbkdf") (builtins.attrNames rawLuksBootInput);
      lrExtraKeys = builtins.filter (k: !(defaultLuksRootDict ? ${k}) && k != "sectorSize") (builtins.attrNames rawLuksRootInput);
      bootSecOverride = rawLuksBootInput.sectorSize or 512;

      errors =
        lib.optional (storageExtraKeys != [])
          "storage contains unknown option(s): ${lib.concatStringsSep ", " storageExtraKeys}."
        ++ lib.optional (encExtraKeys != [])
          "storage.encryption contains unknown option(s): ${lib.concatStringsSep ", " encExtraKeys}."
        ++ lib.optional (unlockExtraKeys != [])
          "storage.unlock contains unknown option(s): ${lib.concatStringsSep ", " unlockExtraKeys}."
        ++ lib.optional (cryptenrollExtraKeys != [])
          "storage.unlock.cryptenroll contains unknown option(s): ${lib.concatStringsSep ", " cryptenrollExtraKeys}."
        ++ lib.optional (lvmExtraKeys != [])
          "storage.lvm contains unknown option(s): ${lib.concatStringsSep ", " lvmExtraKeys}."
        ++ lib.optional (zfsExtraKeys != [])
          "storage.zfs contains unknown option(s): ${lib.concatStringsSep ", " zfsExtraKeys}."
        ++ lib.optional (!validDiskPath targetDisk)
          "storage.targetDisk ('${toString targetDisk}') must be a valid block device path under /dev/."
        ++ lib.optional (bootDisk != null && (!validDiskPath bootDisk || bootDisk == targetDisk))
          "storage.bootDisk ('${toString bootDisk}') must be null or a distinct /dev/* block device different from storage.targetDisk ('${toString targetDisk}')."
        ++ lib.optional (!(builtins.elem filesystem supportedFilesystems))
          "storage.filesystem ('${toString filesystem}') must be one of: ${lib.concatStringsSep ", " supportedFilesystems}."
        ++ lib.optional (!(builtins.isBool (rawLvm.enable or null)) || !(builtins.isBool (rawLvm.thinPool or null)))
          "storage.lvm.{enable,thinPool} must be booleans."
        ++ lib.optional (rawLvm.enable && !(builtins.elem filesystem [ "ext4" "xfs" ]))
          "storage.lvm.enable = true is supported only with storage.filesystem = \"ext4\" or \"xfs\" ('${toString filesystem}' manages pools/subvolumes natively without LVM)."
        ++ lib.optional (rawLvm.thinPool && !rawLvm.enable)
          "storage.lvm.thinPool = true requires storage.lvm.enable = true."
        ++ lib.optional (rawLvm.enable && (!(builtins.isString (rawLvm.vgName or "")) || builtins.match "^[a-zA-Z0-9_.-]{1,63}$" rawLvm.vgName == null))
          "storage.lvm.vgName ('${toString (rawLvm.vgName or "")}') must match ^[a-zA-Z0-9_.-]{1,63}$."
        ++ lib.optional (rawLvm.enable && rawLvm.thinPool && (!validMapperName (rawLvm.thinPoolName or "kikko_thinpool") || lib.any (lv: lv.name == (rawLvm.thinPoolName or "kikko_thinpool")) baseLvs))
          "storage.lvm.thinPoolName ('${toString (rawLvm.thinPoolName or "")}') must match ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$ and not collide with an LV name."
        ++ lib.optional (rawLvm.enable && unknownLvNames != [])
          "storage.lvm.volumes contains unknown logical volume key(s): ${lib.concatStringsSep ", " unknownLvNames}."
        ++ lib.optional (rawLvm.enable && invalidLvEntries != [])
          "storage.lvm.volumes contains invalid size specification(s) (expected fixed size M/G/T/P or \"<N>%FREE\", never bare \"100%\"): ${lib.concatMapStringsSep ", " (lv: "${lv.name}='${toString lv.size}'") invalidLvEntries}."
        ++ lib.optional (thinInvalidExtentLvs != [])
          "storage.lvm.volumes (${lib.concatMapStringsSep ", " (lv: "${lv.name}='${toString lv.size}'") thinInvalidExtentLvs}) must use fixed virtual sizes (e.g. \"64G\", \"512G\", \"1T\"), not \"%FREE\", when storage.lvm.thinPool = true (the thin-pool itself claims \"90%FREE\")."
        ++ lib.optional (rawLvm.enable && extentsLvCount > 1)
          "storage.lvm.volumes may assign \"%FREE\" to at most one logical volume (found ${toString extentsLvCount})."
        ++ lib.optional (!(builtins.elem encMode supportedEncryptionModes))
          "storage.encryption.mode ('${toString encMode}') must be one of: ${lib.concatStringsSep ", " supportedEncryptionModes}."
        ++ lib.optional (!(builtins.elem luksVersion [ "luks1" "luks2" ]))
          "storage.encryption.luksVersion ('${toString luksVersion}') must be \"luks1\" or \"luks2\"."
        ++ lib.optional (encMode == "luks+native" && !supportsNativeFsEnc)
          "storage.encryption.mode = \"luks+native\" requires storage.filesystem = \"bcachefs\" or \"zfs\" ('${toString filesystem}' has no whole-filesystem native encryption layer)."
        ++ lib.optional (effectiveNativeNoop && !(rawEnc.allowUnencryptedNative or false))
          "storage.encryption.mode = \"native\" is a no-op on '${toString filesystem}' (which lacks whole-filesystem native encryption); either choose \"luks\" or set storage.encryption.allowUnencryptedNative = true to acknowledge unencrypted deployment."
        ++ lib.optional (!(builtins.elem bootLoader supportedBootLoaders))
          "storage.boot.loader ('${toString bootLoader}') must be \"grub\" or \"limine\"."
        ++ lib.optional (bootExtraKeys != [])
          "storage.boot contains unknown option(s): ${lib.concatStringsSep ", " bootExtraKeys} (Limine-specific toggles belong under storage.boot.limine)."
        ++ lib.optional (!(builtins.isAttrs rawBootLimineVal))
          "storage.boot.limine must be an attribute set."
        ++ lib.optional (limineExtraKeys != [])
          "storage.boot.limine contains unknown option(s): ${lib.concatStringsSep ", " limineExtraKeys}."
        ++ lib.optional (!(builtins.isInt maxGenerations) || maxGenerations < 1 || maxGenerations > 200)
          "storage.boot.maxGenerations (${toString maxGenerations}) must be an integer between 1 and 200."
        ++ lib.optional (!(builtins.isBool limineBios) || !(builtins.isBool limineEditor) || !(builtins.isBool limineSecBoot) || !(builtins.isBool liminePanicChecksum))
          "storage.boot.limine.{biosSupport,enableEditor,secureBoot,panicOnChecksumMismatch} must be booleans."
        ++ lib.optional (!(builtins.elem bootLayout supportedBootLayouts))
          "storage.boot.layout ('${toString bootLayout}') must be \"split\" or \"unified\"."
        ++ lib.optional (!(builtins.elem bootEnc supportedBootEncryptions))
          "storage.boot.encryption ('${toString bootEnc}') must be \"none\", \"grub-luks1\", or \"grub-luks2\"."
        ++ lib.optional (isLimine && hasGrubLuks)
          "storage.boot.loader = \"limine\" conflicts with storage.boot.encryption ('${toString bootEnc}'): Limine intentionally omits LUKS cryptodisk drivers and requires an unencrypted FAT32 ESP mounted at /boot (set storage.boot.encryption = \"none\" or storage.boot.loader = \"grub\")."
        ++ lib.optional (isLimine && isUnified)
          "storage.boot.loader = \"limine\" conflicts with storage.boot.layout = \"unified\": Limine reads only unencrypted FAT32 ESP partitions and cannot boot from inside a root LUKS container (use storage.boot.layout = \"split\" or storage.boot.loader = \"grub\")."
        ++ lib.optional (isLimine && limineBios && limineSecBoot)
          "storage.boot.limine.biosSupport = true conflicts with storage.boot.limine.secureBoot = true: UEFI Secure Boot and config-hash enrollment (`enrollConfig`) apply exclusively to UEFI `BOOTX64.EFI`."
        ++ lib.optional (isLimine && limineEditor && limineSecBoot)
          "storage.boot.limine.enableEditor = true conflicts with storage.boot.limine.secureBoot = true: Limine firmware unconditionally locks out interactive boot editing when Secure Boot + enrolled BLAKE2b config hashes are active."
        ++ lib.optional (isLimine && !liminePanicChecksum && limineSecBoot)
          "storage.boot.limine.panicOnChecksumMismatch = false conflicts with storage.boot.limine.secureBoot = true: Secure Boot requires fatal checksum enforcement."
        ++ lib.optional (encMode == "none" && hasGrubLuks)
          "storage.boot.encryption ('${toString bootEnc}') conflicts with storage.encryption.mode = \"none\": encrypting /boot while leaving / unencrypted is unsupported."
        ++ lib.optional (isUnified && (!hasLuks || !hasGrubLuks))
          "storage.boot.layout = \"unified\" requires LUKS root encryption (`encryption.mode = \"luks\"`) paired with GRUB cryptodisk (`boot.encryption = \"grub-luks1\"` or `\"grub-luks2\"`)."
        ++ lib.optional (isUnified && hasLuks && hasGrubLuks && grubLuksVersion != luksVersion)
          "storage.boot.layout = \"unified\" requires matching LUKS versions on boot and root (got boot.encryption = '${bootEnc}' vs encryption.luksVersion = '${luksVersion}')."
        ++ lib.optional (isUnified && !(builtins.elem filesystem [ "btrfs" "ext4" "xfs" ]))
          "storage.boot.layout = \"unified\" is incompatible with storage.filesystem = '${toString filesystem}': GRUB2 cannot boot directly from '${toString filesystem}' inside a unified LUKS container (use boot.layout = \"split\")."
        ++ lib.optional (isUnified && rawLvm.thinPool)
          "storage.boot.layout = \"unified\" cannot place /boot inside an LVM dm-thin pool (GRUB2 lvm.mod only reads linear LVs; keep `root` linear or use boot.layout = \"split\")."
        ++ lib.optional (!(builtins.elem unlockPolicy supportedUnlockPolicies))
          "storage.unlock.policy ('${toString unlockPolicy}') must be one of: ${lib.concatStringsSep ", " supportedUnlockPolicies}."
        ++ lib.optional (encMode == "none" && unlockPolicy != "none")
          "storage.unlock.policy ('${toString unlockPolicy}') must be \"none\" when storage.encryption.mode = \"none\"."
        ++ lib.optional (encMode != "none" && !effectiveNativeNoop && unlockPolicy == "none")
          "storage.unlock.policy = \"none\" is invalid when disk encryption ('${encMode}') is active."
        ++ lib.optional (unlockPolicy == "two-prompts" && (isUnified || (!hasGrubLuks && encMode != "luks+native")))
          "storage.unlock.policy = \"two-prompts\" requires storage.boot.layout = \"split\" with either GRUB /boot encryption (`grub-luks1` / `grub-luks2`) or stacked `encryption.mode = \"luks+native\"`; use \"single-prompt\" or \"cryptenroll\" instead."
        ++ lib.optional (unlockPolicy == "single-prompt" && ((encMode == "native" && hasGrubLuks) || encMode == "luks+native"))
          (if encMode == "luks+native" then
            "storage.unlock.policy = \"single-prompt\" cannot unlock stacked `encryption.mode = \"luks+native\"` ('${toString filesystem}' native encryption prompts separately after LUKS); use \"two-prompts\" or \"cryptenroll\"."
           else
            "storage.unlock.policy = \"single-prompt\" cannot automatically unlock native '${toString filesystem}' encryption across a separate GRUB-encrypted /boot (at least 2 passphrases are required; use \"two-prompts\" or boot.encryption = \"none\").")
        ++ lib.optional (usesCryptenroll && (!hasLuks || luksVersion != "luks2"))
          "storage.unlock.policy = \"cryptenroll\" requires LUKS2 root encryption (`encryption.mode = \"luks\"` and `encryption.luksVersion = \"luks2\"`)."
        ++ lib.optional (usesCryptenroll && isUnified)
          "storage.unlock.policy = \"cryptenroll\" cannot unlock a GRUB-booted unified LUKS2 container (GRUB2 cryptodisk cannot consume systemd-cryptenroll TPM2/FIDO2 tokens; use boot.layout = \"split\" with boot.encryption = \"none\" or \"grub-luks2\")."
        ++ lib.optional (usesCryptenroll && !(builtins.elem cryptenrollMethod supportedCryptenrollMethods))
          "storage.unlock.cryptenroll.method ('${toString cryptenrollMethod}') must be \"tpm2\", \"tpm2+pin\", or \"fido2\"."
        ++ lib.optional (usesCryptenroll && builtins.match "^[0-9]+(\\+[0-9]+)*$" cryptenrollPcrs == null)
          "storage.unlock.cryptenroll.tpm2Pcrs ('${toString cryptenrollPcrs}') must be '+'-joined PCR indices such as \"0+2+4+7\"."
        ++ lib.optional (usesSeparateBootDisk && isUnified)
          "storage.bootDisk ('${toString bootDisk}') conflicts with storage.boot.layout = \"unified\": unified /boot lives inside the root LUKS container on targetDisk (set bootDisk = null or boot.layout = \"split\")."
        ++ lib.optional (!(builtins.isBool detachedHeader))
          "storage.detachedHeader must be a boolean."
        ++ lib.optional (!(builtins.isBool allowDiscards))
          "storage.allowDiscards must be a boolean."
        ++ lib.optional (!(builtins.isBool suspendLock))
          "storage.suspendLock must be a boolean."
        ++ lib.optional (!(builtins.isBool portable))
          "storage.portable must be a boolean."
        ++ lib.optional (portable == true && usesCryptenroll && (cryptenrollMethod == "tpm2" || cryptenrollMethod == "tpm2+pin"))
          "storage.portable = true forbids host-bound TPM2 unlock ('${cryptenrollMethod}'): portable removable media must boot across arbitrary x86_64 hosts (use \"fido2\", \"single-prompt\", or \"two-prompts\")."
        ++ lib.optional (detachedHeader && (!(builtins.isString targetDisk) || !(lib.hasPrefix "/dev/disk/by-" targetDisk)))
          "storage.detachedHeader = true forbids volatile kernel path '${toString targetDisk}' (partitionless raw-ciphertext disks have no PARTUUID/UUID): use a stable /dev/disk/by-id/... path."
        ++ lib.optional (portable == true && usesSeparateBootDisk && (!(builtins.isString bootDisk) || !(lib.hasPrefix "/dev/disk/by-" bootDisk)))
          "storage.portable = true with storage.bootDisk forbids volatile kernel path '${toString bootDisk}': use a stable /dev/disk/by-id/... or /dev/disk/by-partuuid/... path."
        ++ lib.optional (detachedHeader && (!hasLuks || isUnified || !usesSeparateBootDisk))
          "storage.detachedHeader = true requires LUKS root encryption, storage.boot.layout = \"split\", and a second distinct block device in storage.bootDisk."
        ++ lib.optional (filesystem == "zfs" && (!(builtins.isString (rawZfs.hostId or null)) || builtins.match "^[0-9a-fA-F]{8}$" rawZfs.hostId == null))
          "storage.zfs.hostId must be an 8-character hexadecimal string (e.g. \"8425e349\", generate via `head -c4 /dev/urandom | od -A none -t x4 | tr -d ' '`) when storage.filesystem = \"zfs\"."
        ++ lib.optional (filesystem == "zfs" && !(builtins.elem (rawZfs.ashift or 12) [ 9 12 13 ]))
          "storage.zfs.ashift (${toString (rawZfs.ashift or "")}) must be 9 (512B), 12 (4096B, recommended), or 13 (8192B)."
        ++ lib.optional (filesystem == "zfs" && (!(builtins.isString (rawZfs.poolName or "")) || builtins.match "^[a-zA-Z][a-zA-Z0-9_-]{0,31}$" rawZfs.poolName == null))
          "storage.zfs.poolName ('${toString (rawZfs.poolName or "")}') must match ^[a-zA-Z][a-zA-Z0-9_-]{0,31}$."
        ++ lib.optional (espParsed == null || espParsed.kind != "fixed")
          "storage.espPartitionSize ('${toString espPartitionSize}') must be a fixed size with unit M/G (e.g. \"550M\")."
        ++ lib.optional (!isUnified && (bootParsed == null || bootParsed.kind != "fixed"))
          "storage.bootPartitionSize ('${toString bootPartitionSize}') must be a fixed size with unit M/G (e.g. \"2G\"), not \"100%\"."
        ++ lib.optional (rootParsed == null || !(builtins.elem rootParsed.kind [ "fixed" "pct-disk" ]))
          "storage.rootPartitionSize ('${toString rootPartitionSize}') must be \"100%\" or a positive size with unit M/G/T/P (use \"100%FREE\" only inside storage.lvm.volumes)."
        ++ lib.optional (lbExtraKeys != [])
          "storage.luksBoot contains unknown option(s): ${lib.concatStringsSep ", " lbExtraKeys}."
        ++ lib.optional (lrExtraKeys != [])
          "storage.luksRoot contains unknown option(s): ${lib.concatStringsSep ", " lrExtraKeys}."
        ++ lib.optional (!isUnified && hasGrubLuks && bootSecOverride != 512)
          "storage.luksBoot.sectorSize (${toString bootSecOverride}) is locked to 512 bytes: GRUB2 cryptodisk cannot reliably unlock 4096B-sector /boot headers on 512e NVMe drives."
        ++ lib.optional (hasLuks && !isUnified && luksVersion == "luks2" && effectiveRootSectorSize != 4096)
          "storage.luksRoot.sectorSize (${toString effectiveRootSectorSize}) is locked to 4096 bytes in split LUKS2 mode to preserve Kikko's end-to-end 4K NVMe -> dm-crypt -> filesystem alignment invariant."
        ++ lib.optional (hasLuks && luksVersion == "luks1" && effectiveRootSectorSize != 512)
          "storage.luksRoot.sectorSize (${toString effectiveRootSectorSize}) must be 512 bytes when storage.encryption.luksVersion = \"luks1\" (LUKS1 supports only 512B sectors)."
        ++ lib.optional (hasLuks && isUnified && effectiveRootSectorSize != 512)
          "storage.luksRoot.sectorSize (${toString effectiveRootSectorSize}) must be 512 bytes when storage.boot.layout = \"unified\" so GRUB2 cryptodisk can unlock the unified container."
        ++ lib.optional (!isUnified && hasGrubLuks && ((rawLuksBootInput.pbkdf or "pbkdf2") != "pbkdf2"))
          "storage.luksBoot.pbkdf ('${toString rawLuksBootInput.pbkdf}') conflicts with GRUB2 cryptodisk: /boot must use \"pbkdf2\" (Argon2i/Argon2id is supported only on split storage.luksRoot)."
        ++ lib.optional (!isUnified && hasGrubLuks && !(builtins.elem (luksBoot.cipher or "") grubBootCiphers))
          "storage.luksBoot.cipher ('${toString (luksBoot.cipher or "")}') is unsupported by GRUB2 cryptodisk (allowed: ${lib.concatStringsSep ", " grubBootCiphers})."
        ++ lib.optional (!isUnified && hasGrubLuks && lbIsXts && !(builtins.elem (luksBoot.keySize or 0) [ 256 512 ]))
          "storage.luksBoot.keySize (${toString (luksBoot.keySize or 0)}) conflicts with XTS cipher '${luksBoot.cipher}': XTS splits the key in half and requires 256 (AES-128) or 512 (AES-256) bits."
        ++ lib.optional (!isUnified && hasGrubLuks && !lbIsXts && !(builtins.elem (luksBoot.keySize or 0) [ 128 256 ]))
          "storage.luksBoot.keySize (${toString (luksBoot.keySize or 0)}) conflicts with CBC cipher '${toString (luksBoot.cipher or "")}': expected 128 or 256 bits."
        ++ lib.optional (!isUnified && hasGrubLuks && !(builtins.elem (luksBoot.hash or "") grubBootHashes))
          "storage.luksBoot.hash ('${toString (luksBoot.hash or "")}') is unsupported by GRUB2 PBKDF2 (allowed: ${lib.concatStringsSep ", " grubBootHashes})."
        ++ lib.optional (!isUnified && hasGrubLuks && (!(builtins.isInt (luksBoot.iterTimeMs or null)) || luksBoot.iterTimeMs < 100 || luksBoot.iterTimeMs > 120000))
          "storage.luksBoot.iterTimeMs (${toString (luksBoot.iterTimeMs or "")}) must be an integer between 100 and 120000 ms."
        ++ lib.optional (!isUnified && hasGrubLuks && (!(builtins.isInt (luksBoot.payloadOffset or null)) || luksBoot.payloadOffset < 0 || !(isMultipleOf8 luksBoot.payloadOffset)))
          "storage.luksBoot.payloadOffset (${toString (luksBoot.payloadOffset or "")}) must be 0 or a non-negative multiple of 8 (512B sectors) for 4096B alignment."
        ++ lib.optional (hasLuks && !(builtins.elem (luksRoot.pbkdf or "") [ "argon2id" "argon2i" "pbkdf2" ]))
          "storage.luksRoot.pbkdf ('${toString (luksRoot.pbkdf or "")}') must be \"argon2id\", \"argon2i\", or \"pbkdf2\"."
        ++ lib.optional (hasLuks && !(builtins.elem (luksRoot.cipher or "") (if isUnified then grubBootCiphers else rootCiphers)))
          "storage.luksRoot.cipher ('${toString (luksRoot.cipher or "")}') must be one of: ${lib.concatStringsSep ", " (if isUnified then grubBootCiphers else rootCiphers)}."
        ++ lib.optional (hasLuks && lrIsXts && !(builtins.elem (luksRoot.keySize or 0) [ 256 512 ]))
          "storage.luksRoot.keySize (${toString (luksRoot.keySize or 0)}) conflicts with XTS cipher '${luksRoot.cipher}': XTS requires 256 or 512 bits."
        ++ lib.optional (hasLuks && !lrIsXts && !(builtins.elem (luksRoot.keySize or 0) [ 128 192 256 ]))
          "storage.luksRoot.keySize (${toString (luksRoot.keySize or 0)}) conflicts with CBC cipher '${toString (luksRoot.cipher or "")}': expected 128, 192, or 256 bits."
        ++ lib.optional (hasLuks && !(builtins.elem (luksRoot.hash or "") (if isUnified then grubBootHashes else rootHashes)))
          "storage.luksRoot.hash ('${toString (luksRoot.hash or "")}') must be one of: ${lib.concatStringsSep ", " (if isUnified then grubBootHashes else rootHashes)}."
        ++ lib.optional (hasLuks && (luksRoot.pbkdf or "") == "pbkdf2" && !(builtins.elem (luksRoot.hash or "") pbkdf2Hashes))
          "storage.luksRoot.hash ('${toString (luksRoot.hash or "")}') conflicts with luksRoot.pbkdf = \"pbkdf2\" (allowed PBKDF2 hashes: ${lib.concatStringsSep ", " pbkdf2Hashes})."
        ++ lib.optional (hasLuks && (!(builtins.isInt (luksRoot.iterTimeMs or null)) || luksRoot.iterTimeMs < 100 || luksRoot.iterTimeMs > 120000))
          "storage.luksRoot.iterTimeMs (${toString (luksRoot.iterTimeMs or "")}) must be an integer between 100 and 120000 ms."
        ++ lib.optional (hasLuks && (luksRoot.pbkdf or "") != "pbkdf2" && (!(builtins.isInt (luksRoot.pbkdfMemoryKiB or null)) || luksRoot.pbkdfMemoryKiB < 32768 || luksRoot.pbkdfMemoryKiB > 16777216))
          "storage.luksRoot.pbkdfMemoryKiB (${toString (luksRoot.pbkdfMemoryKiB or "")}) must be between 32768 (32 MiB) and 16777216 (16 GiB) KiB for Argon2."
        ++ lib.optional (hasLuks && (luksRoot.pbkdf or "") != "pbkdf2" && (!(builtins.isInt (luksRoot.pbkdfParallel or null)) || luksRoot.pbkdfParallel < 1 || luksRoot.pbkdfParallel > 64))
          "storage.luksRoot.pbkdfParallel (${toString (luksRoot.pbkdfParallel or "")}) must be an integer between 1 and 64."
        ++ lib.optional (hasLuks && !detachedHeader && luksVersion == "luks2" && (!(builtins.isInt (luksRoot.payloadOffset or null)) || (luksRoot.payloadOffset != 0 && luksRoot.payloadOffset < 32768) || !(isMultipleOf8 luksRoot.payloadOffset)))
          "storage.luksRoot.payloadOffset (${toString (luksRoot.payloadOffset or "")}) must be 0 or >= 32768 (16 MiB, leaving room for dual LUKS2 headers) and a multiple of 8 (512B sectors) for 4096B alignment."
        ++ lib.optional (hasLuks && !detachedHeader && luksVersion == "luks1" && (!(builtins.isInt (luksRoot.payloadOffset or null)) || !(isMultipleOf8 luksRoot.payloadOffset) || luksRoot.payloadOffset < 0))
          "storage.luksRoot.payloadOffset (${toString (luksRoot.payloadOffset or "")}) must be 0 or a non-negative multiple of 8 (512B sectors) for 4096B alignment."
        ++ lib.optional (!isUnified && hasGrubLuks && !validMapperName (luksBoot.mapperName or ""))
          "storage.luksBoot.mapperName ('${toString (luksBoot.mapperName or "")}') must match ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$ (and not be \"control\")."
        ++ lib.optional (hasLuks && !validMapperName (luksRoot.mapperName or ""))
          "storage.luksRoot.mapperName ('${toString (luksRoot.mapperName or "")}') must match ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$ (and not be \"control\")."
        ++ lib.optional (hasLuks && !isUnified && hasGrubLuks && (luksBoot.mapperName or "crypted-boot") == (luksRoot.mapperName or "crypted-root"))
          "storage.luksBoot.mapperName ('${toString (luksBoot.mapperName or "")}') and storage.luksRoot.mapperName must be distinct device-mapper names."
        ++ lib.optional (hasLuks && detachedHeader && (!(builtins.isInt (luksRoot.payloadOffset or null)) || !(isMultipleOf8 luksRoot.payloadOffset) || luksRoot.payloadOffset < 0))
          "storage.luksRoot.payloadOffset (${toString (luksRoot.payloadOffset or "")}) must be 0 (recommended for detached headers) or a non-negative multiple of 8.";

      warnings =
        lib.optional (isUnified && hasLuks && luksVersion == "luks2")
          "Unified LUKS2 (`/boot` + `/` on a single LUKS2 container) forces GRUB2-compatible `pbkdf2` and 512-byte crypto sectors onto the root volume instead of memory-hard `1 GiB` Argon2id + 4096B sectors, degrading offline GPU/ASIC brute-force resistance. Note: `luks1` offers simpler, deterministic binary-header parsing in GRUB2 for unified single-password setups; for full Argon2id + 4096B root protection, use `boot.layout = \"split\"`."
        ++ lib.optional (isUnified && hasLuks && luksVersion == "luks1")
          "Unified LUKS1 (`/boot` + `/` on a single LUKS1 volume) provides the simplest, most robust single-password GRUB2 boot path (no initrd keyfile chaining across separate LUKS partitions), at the trade-off of `pbkdf2` + 512B sectors on root rather than `1 GiB` Argon2id + 4096B sectors."
        ++ lib.optional (!isUnified && hasGrubLuks && hasLuks && unlockPolicy == "single-prompt")
          "Single-prompt split LUKS (`unlock.policy = \"single-prompt\"`) embeds `/etc/secrets/initrd/luks.key` inside GRUB-unlocked `/boot`, bounding offline passphrase cracking resistance by `/boot`'s PBKDF2 keyslot rather than root's Argon2id keyslot."
        ++ lib.optional (isLimine && limineEditor)
          "Limine interactive editor enabled (`storage.boot.limine.enableEditor = true`): unlike GRUB2 (`system.grubPasswordHash`), upstream Limine intentionally implements zero user/superuser password-hash authentication, so anyone at the physical console can edit kernel command-line parameters (and `enrollConfig` is disabled so edits can boot). Keep `enableEditor = false` outside trusted debugging."
        ++ lib.optional (isLimine && limineSecBoot)
          "Limine UEFI Secure Boot signing enabled (`storage.boot.limine.secureBoot = true`): enroll custom-only keys in `/var/lib/sbctl` (`sudo sbctl create-keys && sudo sbctl enroll-keys` in UEFI Setup Mode; avoid `--microsoft` when sealing TPM2 keys so third-party Microsoft-signed shims cannot unseal LUKS)."
        ++ lib.optional (isLimine && effectiveEspMiB < 1024)
          "Limine mounts the FAT32 ESP directly at `/boot` (`${effectiveEspSize}`); < 1 GiB may fill up across multiple kernel/initrd generations — >= 2G (`bootPartitionSize`) is recommended."
        ++ lib.optional (filesystem == "ext4" && rawLvm.enable && rawLvm.thinPool)
          "Ext4 with LVM dm-thin (`storage.lvm.thinPool = true`) provisions `kikko_thinpool` for thin space reclamation and `lvcreate -s` pool snapshots, but Ext4 lacks `ioctl(FICLONE)`, so per-VM `ai-vm-ctl checkpoint` uses cold sparse copies (use `storage.filesystem = \"xfs\"` with LVM for live zero-copy VM checkpoints)."
        ++ lib.optional (usesCryptenroll && cryptenrollMethod == "tpm2" && !hasGrubLuks && !(isLimine && limineSecBoot))
          "PIN-less TPM2 unlock (`cryptenroll.method = \"tpm2\"`) with unencrypted `/boot` leaves Stage-1 initrd unencrypted on disk; prefer `\"tpm2+pin\"` or `\"fido2\"` unless UEFI Secure Boot is enforced."
        ++ lib.optional (usesCryptenroll && (cryptenrollMethod == "tpm2" || cryptenrollMethod == "tpm2+pin") && builtins.elem "4" (lib.splitString "+" cryptenrollPcrs))
          "PCR 4 is included in `storage.unlock.cryptenroll.tpm2Pcrs` ('${cryptenrollPcrs}'): seal TPM2 after first NVMe boot (not from LiveUSB) so PCR 4 binds the installed NVMe ${if isLimine then "Limine" else "GRUB2"} binary rather than the LiveUSB bootloader."
        ++ lib.optional effectiveNativeNoop
          "Filesystem '${filesystem}' has no whole-filesystem native encryption; `encryption.mode = \"native\"` is acting as an explicit no-op (`allowUnencryptedNative = true`) and deploying an unencrypted root volume."
        ++ lib.optional (portable == true && isLimine && limineSecBoot)
          "Portable removable-media mode (`storage.portable = true`) with Limine UEFI Secure Boot (`secureBoot = true`) requires enrolling `sbctl` keys (or disabling Secure Boot) on every host machine that boots this drive.";
    in
    {
      inherit
        targetDisk
        bootDisk
        portable
        espPartitionSize
        bootPartitionSize
        rootPartitionSize
        tmpNoexec
        enableWorkspaceQuota
        allowDiscards
        suspendLock
        filesystem
        detachedHeader
        headerPathOnBoot
        usesSeparateBootDisk
        sftpChrootDir
        vmBaseStateDir
        devWorkspacesDir
        luksBoot
        luksRoot
        avoidDoublePassword
        promptCount
        minDiskMiB
        minBootDiskMiB
        expectedGptPartitions
        expectedBootDiskGptPartitions
        luksBootPartIndex
        luksRootPartIndex
        usesSelfBindMounts
        errors
        warnings;

      luksBootType          = effectiveLuksBootType;
      luksRootSectorSize    = effectiveRootSectorSize;
      luksRootPayloadOffset = luksRoot.payloadOffset;

      lvm = {
        enable          = rawLvm.enable;
        vgName          = rawLvm.vgName;
        thinPool        = rawLvm.thinPool;
        thinPoolName    = rawLvm.thinPoolName or "kikko_thinpool";
        volumes         = userLvOverrides;
        resolvedVolumes = resolvedVolumes;
        fixedLvSumMiB   = fixedLvSumMiB;
      };

      encryption = {
        mode                   = encMode;
        luksVersion            = luksVersion;
        allowUnencryptedNative = rawEnc.allowUnencryptedNative or false;
        inherit hasLuks hasNativeEncryption effectiveNativeNoop;
      };

      boot = {
        loader           = bootLoader;
        layout           = bootLayout;
        encryption       = bootEnc;
        maxGenerations   = maxGenerations;
        efiMountPoint    = efiMountPoint;
        effectiveEspSize = effectiveEspSize;
        limine = {
          biosSupport             = limineBios;
          enableEditor            = limineEditor;
          secureBoot              = limineSecBoot;
          panicOnChecksumMismatch = liminePanicChecksum;
          enrollConfig            = limineEnrollConfig;
        };
        inherit isLimine isUnified hasGrubLuks grubLuksVersion;
      };

      unlock = {
        policy = unlockPolicy;
        cryptenroll = {
          method   = cryptenrollMethod;
          tpm2Pcrs = cryptenrollPcrs;
        };
        inherit
          needsInitrdKeyfile
          enrollsKeyInBoot
          enrollsKeyInRoot
          usesCryptenroll;
      };

      zfs = {
        poolName = rawZfs.poolName or "rpool";
        hostId   = rawZfs.hostId or null;
        ashift   = rawZfs.ashift or 12;
      };

      capabilities = {
        inherit
          checkpointBackend
          quotaBackend
          workspaceQuotaMount
          supportsRootSnapshots
          usesSelfBindMounts;
      };

      # Compact inert-data summary embedded directly into `/etc/kikko/ctl.json` (`"storage"`)
      _rawStorageInput = storage;
      ctlSummary = {
        inherit
          filesystem
          portable
          detachedHeader
          expectedGptPartitions
          expectedBootDiskGptPartitions
          checkpointBackend
          quotaBackend
          workspaceQuotaMount
          supportsRootSnapshots;
        lvm                = rawLvm.enable;
        thinPool           = rawLvm.thinPool;
        encryptionMode     = encMode;
        luksVersion        = luksVersion;
        bootLoader         = bootLoader;
        bootLayout         = bootLayout;
        bootEncryption     = bootEnc;
        unlockPolicy       = unlockPolicy;
        bootDisk           = if usesSeparateBootDisk then bootDisk else "";
        luksBootPartIndex  = if luksBootPartIndex == null then 0 else luksBootPartIndex;
        luksRootPartIndex  = if luksRootPartIndex == null then 0 else luksRootPartIndex;
        luksBootMapperName = luksBoot.mapperName;
        luksRootMapperName = luksRoot.mapperName;
        lvmVgName          = rawLvm.vgName;
        lvmThinPoolName    = rawLvm.thinPoolName or "kikko_thinpool";
        luksRootSectorSize = effectiveRootSectorSize;
        zfsRootDataset     = if filesystem == "zfs" then "${rawZfs.poolName or "rpool"}/root" else "";
      };
    };

  /**
    Resolve or recompile a `compileStoragePlan` record from a `kikkoVars` attribute set,
    reusing `cfg.storagePlan` in $O(1)$ when `cfg.storage` and flat overrides are unchanged,
    and cleanly recompiling whenever a test or caller overrides `cfg.storage` or flat keys.

    # Type

    ```nix
    resolveStoragePlan :: AttrSet -> AttrSet
    ```

    # Inputs

    `cfg`
    : `kikkoVars` attribute set (supporting `storage`, `storagePlan`, and flat overrides).
  */
  resolveStoragePlan = cfg:
    let
      hasNestedStorage = builtins.isAttrs (cfg.storage or null);
      hasStoragePlan   = builtins.isAttrs (cfg.storagePlan or null);
      baseStorage      = if hasNestedStorage then cfg.storage else {};
      rawBaseline      =
        if hasStoragePlan && builtins.isAttrs (cfg.storagePlan._rawStorageInput or null) then
          cfg.storagePlan._rawStorageInput
        else
          baseStorage;
      directStorageKeys = [
        "targetDisk" "bootDisk" "portable" "espPartitionSize" "bootPartitionSize" "rootPartitionSize"
        "tmpNoexec" "enableWorkspaceQuota" "filesystem" "lvm" "encryption" "boot" "unlock"
        "detachedHeader" "luksBoot" "luksRoot" "zfs"
      ];
      matchesBaselineKey = k:
        let
          v = cfg.${k};
          matchesRaw  = (rawBaseline ? ${k}) && v == rawBaseline.${k};
          matchesPlan = hasStoragePlan && (cfg.storagePlan ? ${k}) && v == cfg.storagePlan.${k};
        in
        matchesRaw || matchesPlan;
      flatOverrides = builtins.listToAttrs (builtins.concatMap (k:
        if (cfg ? ${k}) && !(matchesBaselineKey k) then
          [ { name = k; value = cfg.${k}; } ]
        else
          []
      ) directStorageKeys);
      legacyFlatOverrides = lib.optionalAttrs (!hasNestedStorage) (
        builtins.intersectAttrs {
          luksBootType          = true;
          luksRootSectorSize    = true;
          luksRootPayloadOffset = true;
          avoidDoublePassword   = true;
        } cfg
      );
      sftpDir = cfg.sftpChrootDir    or "/var/lib/sftp";
      vmDir   = cfg.vmBaseStateDir   or "/var/lib/ai-vms";
      wsDir   = cfg.devWorkspacesDir or "/home/dev/workspaces";
      canReusePlan =
        hasStoragePlan
        && flatOverrides == {}
        && (!hasNestedStorage || (cfg.storagePlan._rawStorageInput or null) == baseStorage)
        && (cfg.storagePlan.sftpChrootDir or "/var/lib/sftp") == sftpDir
        && (cfg.storagePlan.vmBaseStateDir or "/var/lib/ai-vms") == vmDir
        && (cfg.storagePlan.devWorkspacesDir or "/home/dev/workspaces") == wsDir;
    in
    if canReusePlan then
      cfg.storagePlan
    else
      compileStoragePlan {
        storage          = baseStorage // legacyFlatOverrides // flatOverrides;
        sftpChrootDir    = sftpDir;
        vmBaseStateDir   = vmDir;
        devWorkspacesDir = wsDir;
      };

  /**
    JSON-serializable schema and constraint descriptor exported as `flake.lib.storage.tuiSchema`
    so a future interactive TUI bootstrap wizard can render valid choices, defaults,
    and disk-sizing floors without duplicating Nix constraint logic.

    # Type

    ```nix
    tuiSchema :: AttrSet
    ```
  */
  tuiSchema = {
    schemaVersion        = 1;
    bootstrapOverrideRel = "kikko-bootstrap.json";
    filesystems          = supportedFilesystems;
    lvmSupportedOn       = [ "ext4" "xfs" ];
    nativeEncryptionOn   = [ "bcachefs" "zfs" ];
    unifiedBootAllowedOn = [ "btrfs" "ext4" "xfs" ];
    encryptionModes      = supportedEncryptionModes;
    luksVersions         = [ "luks2" "luks1" ];
    bootLoaders          = supportedBootLoaders;
    bootLayouts          = supportedBootLayouts;
    bootEncryptions      = supportedBootEncryptions;
    unlockPolicies       = supportedUnlockPolicies;
    cryptenrollMethods   = supportedCryptenrollMethods;
    defaults             = defaultStorageSpec;
    defaultLvmVolumes    = mkDefaultLvmVolumeList {};
  };
in
{
  inherit
    supportedFilesystems
    supportedEncryptionModes
    supportedBootLoaders
    supportedBootLayouts
    supportedBootEncryptions
    supportedUnlockPolicies
    supportedCryptenrollMethods
    defaultLuksBootDict
    defaultLuksRootDict
    defaultStorageSpec
    parseSizeSpec
    mkDefaultLvmVolumeList
    mkProtectiveMountTable
    mkHostProtectiveFileSystems
    compileStoragePlan
    resolveStoragePlan
    tuiSchema;
}
