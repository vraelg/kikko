# lib/schema.nix
# =============================================================================
# Kikko Pure-Nix Strict Configuration Schema Validator (`kikko.nix` & `mkWorkstation`)
# =============================================================================
# Rejects unknown keys and malformed nested types (e.g. `storage.encryption = "none"`,
# `storage.diskSizeGB = 500`, `host.gpu = "nvidia"`, `pam = "bad"`) loudly at evaluation
# time across both pure-Nix evaluation (`tests/eval.nix`, `flake.lib.mkWorkstation`) and
# NixOS module evaluation (`options.kikko.settings`).
# =============================================================================
/**
  Pure-Nix strict schema validator for Kikko's user-facing workstation configuration
  (`kikko.nix`, `kikko-bootstrap.json`, and `flake.lib.mkWorkstation` overrides).

  Catches typos and type mismatches (such as `storage.encryption = "none"` instead of
  `{ mode = "none"; }`, `host.gpu = "nvidia"` instead of `{ driver = "nvidia"; }`, or
  misspelled keys under `storage`, `bootstrap`, `system`, `pam`, `serialConsole`, `i18n`,
  `host`, `rootfs`, and `palette`) immediately with actionable diagnostic errors.

  # Type

  ```nix
  { lib :: AttrSet } -> {
    validateUserConfig :: AttrSet -> AttrSet,
    allowedTopLevelKeys :: [String],
    allowedStorageKeys :: [String],
    allowedBootstrapKeys :: [String],
    allowedSystemKeys :: [String],
    allowedPamKeys :: [String],
    allowedHostKeys :: [String],
    allowedRootfsKeys :: [String],
  }
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`pkgs.lib`).
*/
{ lib }:

let
  checkAllowedKeys = ctx: allowed: attrs:
    let
      bad = builtins.filter (k: !(builtins.elem k allowed)) (builtins.attrNames attrs);
    in
    if bad != [] then
      throw "${ctx}: Unknown option(s) [${lib.concatStringsSep ", " bad}] (allowed: ${lib.concatStringsSep ", " allowed})."
    else
      attrs;

  expectAttrs = ctx: v:
    if builtins.isAttrs v && !(lib.isDerivation v) && !(v ? __functor) then
      v
    else
      throw "${ctx}: Expected an attribute set ({ ... }), got ${builtins.typeOf v}.";

  /**
    Allowed keys inside `storage.lvm`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedLvmKeys = [ "enable" "vgName" "thinPool" "thinPoolName" "volumes" ];

  /**
    Allowed keys inside `storage.encryption`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedEncryptionKeys = [ "mode" "luksVersion" "allowUnencryptedNative" ];

  /**
    Allowed keys inside `storage.boot.limine`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedLimineKeys = [ "biosSupport" "enableEditor" "secureBoot" "panicOnChecksumMismatch" ];

  /**
    Allowed keys inside `storage.boot`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedBootKeys = [ "loader" "layout" "encryption" "maxGenerations" "limine" ];

  /**
    Allowed keys inside `storage.unlock.cryptenroll`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedCryptenrollKeys = [ "method" "tpm2Pcrs" ];

  /**
    Allowed keys inside `storage.unlock`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedUnlockKeys = [ "policy" "cryptenroll" ];

  /**
    Allowed keys inside `storage.luksBoot`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedLuksBootKeys = [ "type" "mapperName" "cipher" "keySize" "hash" "iterTimeMs" "payloadOffset" "sectorSize" ];

  /**
    Allowed keys inside `storage.luksRoot`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedLuksRootKeys = [
    "mapperName" "cipher" "keySize" "pbkdf" "hash"
    "iterTimeMs" "pbkdfMemoryKiB" "pbkdfParallel" "payloadOffset" "sectorSize"
  ];

  /**
    Allowed keys inside `storage.zfs`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedZfsKeys = [ "poolName" "hostId" "ashift" ];

  /**
    Allowed keys inside `storage`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedStorageKeys = [
    "targetDisk" "bootDisk" "portable" "espPartitionSize" "bootPartitionSize"
    "rootPartitionSize" "tmpNoexec" "enableWorkspaceQuota" "allowDiscards" "suspendLock" "filesystem"
    "lvm" "encryption" "boot" "unlock" "detachedHeader"
    "luksBoot" "luksRoot" "zfs"
    "luksBootType" "luksRootSectorSize" "luksRootPayloadOffset" "avoidDoublePassword"
  ];

  /**
    Allowed keys inside `bootstrap`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedBootstrapKeys = [
    "mode" "phase" "maxRetries" "retryInitialDelaySec" "retryMaxDelaySec"
    "netProbeTimeoutSec" "netProbeUrl" "fileTransferRetries" "stalledDownloadTimeout"
    "connectTimeout" "flakyNet" "extraSubstituters" "extraTrustedPublicKeys"
    "ignoreUpstreamSubstituters" "persistSubstitutersToHost" "allowUnsignedSubstituters"
    "augment" "disableWifiPowerSave" "pauseOnExhaustion"
    "bakeIsoPhase1Store" "bakeIsoWorkstationStore"
    "fallbackStockKernels" "fallbackBinaryFriendly"
  ];

  /**
    Allowed keys inside `system`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedSystemKeys = [
    "hostName" "cpuVendor" "machineId" "grubUser" "grubPasswordHash"
    "adminUser" "adminPasswordHash" "devUser" "devPasswordHash"
    "sftpUser" "sftpPasswordHash" "rootPasswordHash" "winVmUser" "winVmUid" "vmUserPrefix" "sshAuthorizedKeys"
    "timeZone" "locale" "gitPager" "consoleKeyMap"
    "xkbLayout" "xkbVariant" "xkbOptions"
    "inetInterface" "enableWifi" "airgap" "allowPrebuiltBinaries" "allowUnfree"
    "sshPort" "sshAutoStart" "sshPasswordAuth"
    "useDoas" "enableDoasSudoShim"
    "disableIpv6" "disableThunderbolt" "disableBluetooth" "randomizeMac" "blockVmLanEgress"
    "enableClassicIfnames" "enableNftIncludes" "strictOvercommit"
    "isolateVmUids" "fileMax" "sysrqMask" "swappiness"
    "vmBaseStateDir" "devWorkspacesDir" "sftpChrootDir"
    "vmCgroupCpuWeight" "vmCgroupMemoryHigh" "vmCgroupMemoryMax"
    "vmCgroupMemorySwapMax" "vmCgroupTasksMax"
    "vmSliceMemoryHigh" "vmSliceMemoryMax"
    "enableWorkspaceQuota" "pam" "serialConsole" "i18n"
  ];

  /**
    Allowed keys inside `pam`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedPamKeys = [
    "sshUsePam" "denyRootConsole" "wheelOnlySu"
    "faillockEnable" "faillockDeny" "faillockIntervalSec" "faillockUnlockSec"
    "failDelayMicros" "umask" "u2fEnable" "u2fControl"
    "passwordHash" "passwordRounds" "passwordMaxDays" "passwordMinDays" "passwordWarnAge"
    "pwqualityEnable" "pwquality"
  ];

  /**
    Allowed keys inside `pam.pwquality`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedPwqualityKeys = [
    "minlen" "minclass" "dcredit" "ucredit" "lcredit" "ocredit"
    "maxrepeat" "difok" "retry" "enforceForRoot"
  ];

  /**
    Allowed keys inside `serialConsole`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedSerialConsoleKeys = [ "host" "guests" "hostPort" "hostBaud" "hostUnit" ];

  /**
    Allowed keys inside `i18n`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedI18nKeys = [ "enable" "inputMethod" "packs" "extraInputMethods" ];

  /**
    Allowed keys inside `host.gpu.prime`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedGpuPrimeKeys = [ "enable" "mode" "nvidiaBusId" "intelBusId" "amdgpuBusId" ];

  /**
    Allowed keys inside `host.gpu`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedGpuKeys = [
    "driver" "hardwareVideoAccel" "nvidiaPackage"
    "nvidiaSettings" "nvidiaPowerManagement" "prime"
  ];

  /**
    Allowed keys inside `host.usbGuard`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedUsbGuardKeys = [
    "enable" "dbus" "presentDevicePolicy" "implicitPolicyTarget" "rules"
  ];

  /**
    Allowed keys inside `host`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedHostKeys = [
    "kernel" "kernelToolchain" "enableHardenedPatchset" "memoryAllocator" "theme" "minimal" "enablePolkit"
    "networkBackend" "rtkit" "udisks2" "extraShells" "enableXwayland"
    "windowsKvm" "disableSmt" "enableWebcam" "enableIntelMei" "enableKernelRust" "usbGuard"
    "dnscryptCache" "dnscryptForceTcp" "gpu"
    "kernelPatches" "extraKernelParams" "extraSysctl" "extraPackages"
    "packagePatches" "provision" "env" "shellAliases" "bootScript" "userInitScript"
  ];

  /**
    Allowed keys inside `rootfs`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedRootfsKeys = [
    "enable" "source" "targets" "rsyncFlags"
    "autoPatchelf" "compileScdoc" "build" "routes"
  ];

  /**
    Allowed keys inside `fleet`.

    # Type

    ```nix
    [String]
    ```
  */
  allowedFleetKeys = [
    "vmBaseStateDir" "devWorkspacesDir" "sftpChrootDir"
    "vmCgroupCpuWeight" "vmCgroupMemoryHigh" "vmCgroupMemoryMax"
    "vmCgroupMemorySwapMax" "vmCgroupTasksMax"
    "vmSliceMemoryHigh" "vmSliceMemoryMax"
    "vmTemplate" "defaultVm" "appVms" "vms" "sandboxes"
  ];

  /**
    Allowed top-level keys in `kikko.nix` (structured sections plus compatibility
    flat storage/system overrides used by `flake.nix` internal helpers).

    # Type

    ```nix
    [String]
    ```
  */
  allowedTopLevelKeys = lib.unique (
    [
      "storage" "bootstrap" "system" "pam" "serialConsole" "i18n"
      "host" "rootfs" "fleet" "vmTemplate" "defaultVm" "appVms" "vms" "sandboxes" "palette"
      "_facterReportOverride"
    ]
    ++ allowedStorageKeys
    ++ allowedSystemKeys
  );

  validateStorageSection = raw:
    let
      s = checkAllowedKeys "kikko.storage" allowedStorageKeys (expectAttrs "kikko.storage" raw);
      _lvm = if s ? lvm then checkAllowedKeys "kikko.storage.lvm" allowedLvmKeys (expectAttrs "kikko.storage.lvm" s.lvm) else null;
      _enc = if s ? encryption then checkAllowedKeys "kikko.storage.encryption" allowedEncryptionKeys (expectAttrs "kikko.storage.encryption" s.encryption) else null;
      _boot =
        if s ? boot then
          let
            b = checkAllowedKeys "kikko.storage.boot" allowedBootKeys (expectAttrs "kikko.storage.boot" s.boot);
            _lim = if b ? limine then checkAllowedKeys "kikko.storage.boot.limine" allowedLimineKeys (expectAttrs "kikko.storage.boot.limine" b.limine) else null;
          in builtins.seq _lim b
        else null;
      _unlock =
        if s ? unlock then
          let
            u = checkAllowedKeys "kikko.storage.unlock" allowedUnlockKeys (expectAttrs "kikko.storage.unlock" s.unlock);
            _ce = if u ? cryptenroll then checkAllowedKeys "kikko.storage.unlock.cryptenroll" allowedCryptenrollKeys (expectAttrs "kikko.storage.unlock.cryptenroll" u.cryptenroll) else null;
          in builtins.seq _ce u
        else null;
      _lb = if s ? luksBoot then checkAllowedKeys "kikko.storage.luksBoot" allowedLuksBootKeys (expectAttrs "kikko.storage.luksBoot" s.luksBoot) else null;
      _lr = if s ? luksRoot then checkAllowedKeys "kikko.storage.luksRoot" allowedLuksRootKeys (expectAttrs "kikko.storage.luksRoot" s.luksRoot) else null;
      _zfs = if s ? zfs then checkAllowedKeys "kikko.storage.zfs" allowedZfsKeys (expectAttrs "kikko.storage.zfs" s.zfs) else null;
    in
    builtins.seq _lvm (builtins.seq _enc (builtins.seq _boot (builtins.seq _unlock (builtins.seq _lb (builtins.seq _lr (builtins.seq _zfs s))))));

  validatePamSection = raw:
    let
      p = checkAllowedKeys "kikko.pam" allowedPamKeys (expectAttrs "kikko.pam" raw);
      _pwq = if p ? pwquality then checkAllowedKeys "kikko.pam.pwquality" allowedPwqualityKeys (expectAttrs "kikko.pam.pwquality" p.pwquality) else null;
    in
    builtins.seq _pwq p;

  validateSerialConsoleSection = raw:
    if builtins.isBool raw then raw
    else checkAllowedKeys "kikko.serialConsole" allowedSerialConsoleKeys (expectAttrs "kikko.serialConsole" raw);

  allowedI18nPackKeys = [
    "cjk" "southeastAsian" "tibetan" "southAsian" "hebrew" "arabic" "russian"
  ];

  validateI18nSection = raw:
    if builtins.isBool raw || raw == null then raw
    else
      let
        ic = checkAllowedKeys "kikko.i18n" allowedI18nKeys (expectAttrs "kikko.i18n" raw);
        _packs =
          if ic ? packs then
            let
              pk = checkAllowedKeys "kikko.i18n.packs" allowedI18nPackKeys (expectAttrs "kikko.i18n.packs" ic.packs);
              badVals = builtins.filter (k: !(builtins.isBool pk.${k})) (builtins.attrNames pk);
            in
            if badVals != [] then
              throw "kikko.i18n.packs.${builtins.head badVals}: Expected a boolean."
            else pk
          else null;
      in
      builtins.seq _packs ic;

  validateHostSection = raw:
    let
      h = checkAllowedKeys "kikko.host" allowedHostKeys (expectAttrs "kikko.host" raw);
      _gpu =
        if h ? gpu then
          let
            g = checkAllowedKeys "kikko.host.gpu" allowedGpuKeys (expectAttrs "kikko.host.gpu" h.gpu);
            _pr = if g ? prime then checkAllowedKeys "kikko.host.gpu.prime" allowedGpuPrimeKeys (expectAttrs "kikko.host.gpu.prime" g.prime) else null;
          in builtins.seq _pr g
        else null;
      _usbGuard =
        if h ? usbGuard then
          checkAllowedKeys "kikko.host.usbGuard" allowedUsbGuardKeys (expectAttrs "kikko.host.usbGuard" h.usbGuard)
        else null;
    in
    builtins.seq _gpu (builtins.seq _usbGuard h);

  /**
    Strictly validate a raw user workstation configuration attribute set
    (`kikko.nix`, `kikko-bootstrap.json`, or `mkWorkstation` overrides), returning
    the input unchanged if valid or throwing a descriptive error on any unknown
    key or invalid nested section type.

    # Type

    ```nix
    validateUserConfig :: AttrSet -> AttrSet
    ```

    # Inputs

    `rawCfg`
    : Top-level workstation configuration attribute set.
  */
  validateUserConfig = rawCfg:
    let
      cfg = checkAllowedKeys "kikko.nix" allowedTopLevelKeys (expectAttrs "kikko.nix" rawCfg);
      flatStorageKeys = lib.filterAttrs (k: _: builtins.elem k allowedStorageKeys) cfg;
      _flatStorage = if flatStorageKeys != {} then validateStorageSection flatStorageKeys else null;
      _storage = if cfg ? storage then validateStorageSection cfg.storage else null;
      _boot    = if cfg ? bootstrap then checkAllowedKeys "kikko.bootstrap" allowedBootstrapKeys (expectAttrs "kikko.bootstrap" cfg.bootstrap) else null;
      _sys     =
        if cfg ? system then
          let
            sys = checkAllowedKeys "kikko.system" allowedSystemKeys (expectAttrs "kikko.system" cfg.system);
            _sp = if sys ? pam then validatePamSection sys.pam else null;
            _ss = if sys ? serialConsole then validateSerialConsoleSection sys.serialConsole else null;
            _si = if sys ? i18n then validateI18nSection sys.i18n else null;
          in builtins.seq _sp (builtins.seq _ss (builtins.seq _si sys))
        else null;
      _winUser =
        let
          sysCfg = if (cfg ? system) && builtins.isAttrs cfg.system then cfg.system else {};
          getSys = k: if sysCfg ? ${k} then sysCfg.${k} else if cfg ? ${k} then cfg.${k} else null;
          wu   = getSys "winVmUser";
          wuid = getSys "winVmUid";
          vup  = getSys "vmUserPrefix";
          effPrefix = if vup != null then vup else "kikko-vm-";
          au = (cfg.system.adminUser or cfg.adminUser or "admin");
          du = (cfg.system.devUser or cfg.devUser or "dev");
          su = (cfg.system.sftpUser or cfg.sftpUser or "sftp");
          baseReserved = [
            "root" au du su
            "proc" "kvm" "wheel" "users" "vmconsole" "fido" "dnscrypt-proxy"
            "seat" "video" "audio" "input" "render" "nobody"
          ];
          matchesPrefixUid = pref: s:
            let plen = builtins.stringLength pref; slen = builtins.stringLength s; in
            slen > plen
            && builtins.substring 0 plen s == pref
            && builtins.match "^[0-9]+$" (builtins.substring plen (slen - plen) s) != null;
          _checkPrefix =
            if vup != null then
              if !(builtins.isString vup) || builtins.match "^[a-z_][a-z0-9_-]{0,19}$" vup == null then
                throw "kikko.system.vmUserPrefix: Expected a valid POSIX prefix matching ^[a-z_][a-z0-9_-]{0,19}$, got ${builtins.toJSON vup}."
              else if builtins.elem "${vup}ws" baseReserved then
                throw "kikko.system.vmUserPrefix: Derived workspace group '${vup}ws' collides with a reserved system account or group."
              else if builtins.any (u: builtins.isString u && matchesPrefixUid vup u) [ au du su ] then
                throw "kikko.system.vmUserPrefix: Prefix '${vup}' collides with an existing Host account matching '${vup}<uid>'."
              else
                vup
            else null;
          _checkWinUid =
            if wuid != null then
              if !(builtins.isInt wuid) || wuid < 20700 || wuid > 59999 then
                throw "kikko.system.winVmUid: Expected an integer in 20700..59999 (disjoint from Nixpkgs <1000, normal users, VM UIDs 10000..20699, and systemd >=60000), got ${builtins.toJSON wuid}."
              else
                wuid
            else null;
          effWsGroup = "${if builtins.isString effPrefix then effPrefix else "kikko-vm-"}ws";
          reservedWinNames = baseReserved ++ [ effWsGroup ];
          _checkWinUser =
            if wu != null then
              if !(builtins.isString wu) || builtins.match "^[a-z_][a-z0-9_-]{0,31}$" wu == null then
                throw "kikko.system.winVmUser: Expected a valid POSIX username matching ^[a-z_][a-z0-9_-]{0,31}$, got ${builtins.toJSON wu}."
              else if (builtins.isString effPrefix && matchesPrefixUid effPrefix wu) || builtins.elem wu reservedWinNames then
                throw "kikko.system.winVmUser: '${wu}' collides with a reserved system account, group, or '${effPrefix}<uid>' VM user."
              else
                wu
            else null;
        in
        builtins.seq _checkPrefix (builtins.seq _checkWinUid _checkWinUser);
      _pam     = if cfg ? pam then validatePamSection cfg.pam else null;
      _serial  = if cfg ? serialConsole then validateSerialConsoleSection cfg.serialConsole else null;
      _i18n    = if cfg ? i18n then validateI18nSection cfg.i18n else null;
      _host    = if cfg ? host then validateHostSection cfg.host else null;
      _rootfs  = if cfg ? rootfs then checkAllowedKeys "kikko.rootfs" allowedRootfsKeys (expectAttrs "kikko.rootfs" cfg.rootfs) else null;
      _fleet   = if cfg ? fleet then checkAllowedKeys "kikko.fleet" allowedFleetKeys (expectAttrs "kikko.fleet" cfg.fleet) else null;
      _pal     =
        if cfg ? palette then
          let
            pal = expectAttrs "kikko.palette" cfg.palette;
            badPal = builtins.filter (k: !(builtins.isString pal.${k})) (builtins.attrNames pal);
          in
          if badPal != [] then
            throw "kikko.palette.${builtins.head badPal}: Expected a hex color string."
          else pal
        else null;
    in
    builtins.seq _flatStorage (
      builtins.seq _storage (
        builtins.seq _boot (
          builtins.seq _sys (
            builtins.seq _winUser (
              builtins.seq _pam (
                builtins.seq _serial (
                  builtins.seq _i18n (
                    builtins.seq _host (
                      builtins.seq _rootfs (
                        builtins.seq _fleet (
                          builtins.seq _pal cfg
                        )
                      )
                    )
                  )
                )
              )
            )
          )
        )
      )
    );
in
{
  inherit
    validateUserConfig
    allowedTopLevelKeys
    allowedStorageKeys
    allowedBootstrapKeys
    allowedSystemKeys
    allowedPamKeys
    allowedPwqualityKeys
    allowedSerialConsoleKeys
    allowedI18nKeys
    allowedHostKeys
    allowedGpuKeys
    allowedGpuPrimeKeys
    allowedUsbGuardKeys
    allowedRootfsKeys
    allowedFleetKeys;
}
