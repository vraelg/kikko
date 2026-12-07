# modules/options/default.nix
# =============================================================================
# Kikko Typed Inter-Module NixOS Option Schema (`options.kikko.*`)
# =============================================================================
/**
  Typed, read-only NixOS module option schema (`options.kikko.{vars,kernel,host,guest,microvm,cli}`)
  governing cross-module communication across Kikko's Host, Kernel, Guest, App VM,
  and CLI subsystems.

  Replaces untyped `_module.args.*` injection so cross-module boundaries are
  type-checked by the NixOS module evaluator, participate in lazy `config.kikko.*`
  fixed-point resolution without `_module.args` recursion hazards, and remain
  inspectable via `nix repl` (`nixosConfigurations.workstation.config.kikko.*`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ lib, ... }:

let
  inherit (lib) mkOption types;

  /**
    Construct an internal, read-only `lib.mkOption` descriptor for a typed
    cross-module Kikko export under `options.kikko.*`.

    # Type

    ```nix
    OptionType -> String -> Option
    ```
  */
  mkReadOnlyOpt = type: description:
    mkOption {
      inherit type description;
      internal = true;
      readOnly = true;
    };
  /**
    Strict typed `types.submodule` schema validating user-facing Kikko workstation
    settings (`options.kikko.settings`) via native NixOS option type checking (no
    `freeformType` on typed sections, so any typo or type mismatch fails at eval).

    # Type

    ```nix
    OptionType
    ```
  */
  kikkoSettingsSubmoduleType = types.submodule {
    imports = [
      (lib.mkRenamedOptionModule [ "sandboxes" ] [ "vms" ])
    ];
    options = {
      storage = mkOption {
        description = "Storage topology, filesystem, encryption, bootloader, and unlock settings.";
        default = {};
        type = types.submodule {
          options = {
            targetDisk           = mkOption { type = types.str; default = "/dev/nvme0n1"; };
            bootDisk             = mkOption { type = types.nullOr types.str; default = null; };
            portable             = mkOption { type = types.bool; default = false; };
            espPartitionSize     = mkOption { type = types.str; default = "550M"; };
            bootPartitionSize    = mkOption { type = types.str; default = "2G"; };
            rootPartitionSize    = mkOption { type = types.str; default = "100%"; };
            tmpNoexec            = mkOption { type = types.bool; default = true; };
            enableWorkspaceQuota = mkOption { type = types.bool; default = true; };
            allowDiscards        = mkOption { type = types.bool; default = false; };
            suspendLock          = mkOption { type = types.bool; default = false; };
            filesystem           = mkOption { type = types.enum [ "btrfs" "bcachefs" "zfs" "xfs" "ext4" ]; default = "btrfs"; };
            detachedHeader       = mkOption { type = types.bool; default = false; };
            lvm = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  enable       = mkOption { type = types.bool; default = false; };
                  vgName       = mkOption { type = types.str; default = "vg0"; };
                  thinPool     = mkOption { type = types.bool; default = false; };
                  thinPoolName = mkOption { type = types.str; default = "kikko_thinpool"; };
                  volumes      = mkOption { type = types.attrsOf types.str; default = {}; };
                };
              };
            };
            encryption = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  mode                   = mkOption { type = types.enum [ "none" "luks" "native" "luks+native" ]; default = "luks"; };
                  luksVersion            = mkOption { type = types.enum [ "luks1" "luks2" ]; default = "luks2"; };
                  allowUnencryptedNative = mkOption { type = types.bool; default = false; };
                };
              };
            };
            boot = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  loader         = mkOption { type = types.enum [ "grub" "limine" ]; default = "grub"; };
                  layout         = mkOption { type = types.enum [ "split" "unified" ]; default = "split"; };
                  encryption     = mkOption { type = types.enum [ "none" "grub-luks1" "grub-luks2" ]; default = "grub-luks1"; };
                  maxGenerations = mkOption { type = types.int; default = 10; };
                  limine = mkOption {
                    default = {};
                    type = types.submodule {
                      options = {
                        biosSupport             = mkOption { type = types.bool; default = false; };
                        enableEditor            = mkOption { type = types.bool; default = false; };
                        secureBoot              = mkOption { type = types.bool; default = false; };
                        panicOnChecksumMismatch = mkOption { type = types.bool; default = true; };
                      };
                    };
                  };
                };
              };
            };
            unlock = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  policy = mkOption { type = types.enum [ "none" "two-prompts" "single-prompt" "cryptenroll" ]; default = "two-prompts"; };
                  cryptenroll = mkOption {
                    default = {};
                    type = types.submodule {
                      options = {
                        method   = mkOption { type = types.enum [ "tpm2" "tpm2+pin" "fido2" ]; default = "tpm2+pin"; };
                        tpm2Pcrs = mkOption { type = types.str; default = "0+7"; };
                      };
                    };
                  };
                };
              };
            };
            luksBoot = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  type          = mkOption { type = types.enum [ "luks1" "luks2" ]; default = "luks1"; };
                  mapperName    = mkOption { type = types.str; default = "crypted-boot"; };
                  cipher        = mkOption { type = types.str; default = "aes-xts-plain64"; };
                  keySize       = mkOption { type = types.int; default = 512; };
                  hash          = mkOption { type = types.str; default = "sha512"; };
                  iterTimeMs    = mkOption { type = types.int; default = 2000; };
                  payloadOffset = mkOption { type = types.int; default = 0; };
                  sectorSize    = mkOption { type = types.int; default = 512; };
                };
              };
            };
            luksRoot = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  mapperName     = mkOption { type = types.str; default = "crypted-root"; };
                  cipher         = mkOption { type = types.str; default = "aes-xts-plain64"; };
                  keySize        = mkOption { type = types.int; default = 512; };
                  pbkdf          = mkOption { type = types.enum [ "argon2id" "argon2i" "pbkdf2" ]; default = "argon2id"; };
                  hash           = mkOption { type = types.str; default = "sha512"; };
                  iterTimeMs     = mkOption { type = types.int; default = 3000; };
                  pbkdfMemoryKiB = mkOption { type = types.int; default = 1048576; };
                  pbkdfParallel  = mkOption { type = types.int; default = 4; };
                  payloadOffset  = mkOption { type = types.int; default = 32768; };
                  sectorSize     = mkOption { type = types.int; default = 4096; };
                };
              };
            };
            zfs = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  poolName = mkOption { type = types.str; default = "rpool"; };
                  hostId   = mkOption { type = types.nullOr types.str; default = null; };
                  ashift   = mkOption { type = types.int; default = 12; };
                };
              };
            };
          };
        };
      };

      bootstrap = mkOption {
        description = "Multi-phase bootstrap, retry, substituter, and LiveISO settings.";
        default = {};
        type = types.submodule {
          options = {
            mode                       = mkOption { type = types.enum [ "two-phase" "single-phase" ]; default = "two-phase"; };
            phase                      = mkOption { type = types.enum [ "full" "phase1" "stage2a-host" "stage2b-host-full" ]; default = "full"; };
            maxRetries                 = mkOption { type = types.either types.int (types.enum [ "infinite" ]); default = 8; };
            retryInitialDelaySec       = mkOption { type = types.int; default = 3; };
            retryMaxDelaySec           = mkOption { type = types.int; default = 60; };
            netProbeTimeoutSec         = mkOption { type = types.int; default = 90; };
            netProbeUrl                = mkOption { type = types.str; default = "https://cache.nixos.org/nix-cache-info"; };
            fileTransferRetries        = mkOption { type = types.int; default = 6; };
            stalledDownloadTimeout     = mkOption { type = types.int; default = 20; };
            connectTimeout             = mkOption { type = types.int; default = 5; };
            flakyNet                   = mkOption { type = types.bool; default = false; };
            extraSubstituters          = mkOption { type = types.listOf types.str; default = []; };
            extraTrustedPublicKeys     = mkOption { type = types.listOf types.str; default = []; };
            ignoreUpstreamSubstituters = mkOption { type = types.bool; default = false; };
            persistSubstitutersToHost  = mkOption { type = types.bool; default = true; };
            allowUnsignedSubstituters  = mkOption { type = types.bool; default = false; };
            augment                    = mkOption { type = types.bool; default = false; };
            disableWifiPowerSave       = mkOption { type = types.bool; default = true; };
            pauseOnExhaustion          = mkOption { type = types.bool; default = true; };
            bakeIsoPhase1Store         = mkOption { type = types.bool; default = false; };
            bakeIsoWorkstationStore    = mkOption { type = types.bool; default = false; };
            fallbackStockKernels       = mkOption { type = types.bool; default = false; };
            fallbackBinaryFriendly     = mkOption { type = types.bool; default = false; };
          };
        };
      };

      system = mkOption {
        description = "Host identity, accounts, localization, networking, and security policy settings.";
        default = {};
        type = types.submodule {
          options = {
            hostName              = mkOption { type = types.str; default = "kikko"; };
            cpuVendor             = mkOption { type = types.enum [ "intel" "amd" "auto" ]; default = "intel"; };
            machineId             = mkOption { type = types.nullOr types.str; default = null; };
            grubUser              = mkOption { type = types.str; default = "grub"; };
            grubPasswordHash      = mkOption { type = types.str; default = ""; };
            adminUser             = mkOption { type = types.str; default = "admin"; };
            adminPasswordHash     = mkOption { type = types.nullOr types.str; default = null; };
            devUser               = mkOption { type = types.str; default = "dev"; };
            devPasswordHash       = mkOption { type = types.nullOr types.str; default = null; };
            sftpUser              = mkOption { type = types.str; default = "sftp"; };
            sftpPasswordHash      = mkOption { type = types.nullOr types.str; default = null; };
            rootPasswordHash      = mkOption { type = types.nullOr types.str; default = null; };
            winVmUser             = mkOption { type = types.str; default = "kikko-win"; };
            winVmUid              = mkOption { type = types.int; default = 20999; };
            vmUserPrefix          = mkOption { type = types.str; default = "kikko-vm-"; };
            sshAuthorizedKeys     = mkOption { type = types.attrsOf (types.listOf types.str); default = { admin = []; sftp = []; }; };
            timeZone              = mkOption { type = types.str; default = "America/New_York"; };
            locale                = mkOption { type = types.str; default = "en_US.UTF-8"; };
            gitPager              = mkOption { type = types.enum [ "delta" "comview" "difftastic" "diffr" "diff-so-fancy" "less" ]; default = "delta"; };
            consoleKeyMap         = mkOption { type = types.nullOr types.str; default = null; };
            xkbLayout             = mkOption { type = types.str; default = "us"; };
            xkbVariant            = mkOption { type = types.str; default = ""; };
            xkbOptions            = mkOption { type = types.str; default = "caps:backspace"; };
            inetInterface         = mkOption { type = types.str; default = "wlan0"; };
            enableWifi            = mkOption { type = types.bool; default = true; };
            airgap                = mkOption { type = types.bool; default = false; };
            allowPrebuiltBinaries = mkOption { type = types.bool; default = false; };
            allowUnfree           = mkOption { type = types.bool; default = false; };
            sshPort               = mkOption { type = types.int; default = 22; };
            sshAutoStart          = mkOption { type = types.bool; default = false; };
            sshPasswordAuth       = mkOption { type = types.bool; default = false; };
            useDoas               = mkOption { type = types.bool; default = false; };
            enableDoasSudoShim    = mkOption { type = types.bool; default = true; };
            disableIpv6           = mkOption { type = types.bool; default = true; };
            disableThunderbolt    = mkOption { type = types.bool; default = false; };
            disableBluetooth      = mkOption { type = types.bool; default = true; };
            randomizeMac          = mkOption { type = types.bool; default = true; };
            blockVmLanEgress      = mkOption { type = types.bool; default = true; };
            enableClassicIfnames  = mkOption { type = types.bool; default = true; };
            enableNftIncludes     = mkOption { type = types.bool; default = false; };
            strictOvercommit      = mkOption { type = types.bool; default = false; };
            isolateVmUids         = mkOption { type = types.bool; default = true; };
            fileMax               = mkOption { type = types.int; default = 2097152; };
            sysrqMask             = mkOption { type = types.int; default = 0; };
            swappiness            = mkOption { type = types.int; default = 100; };
          };
        };
      };

      pam = mkOption {
        description = "Host PAM hardening, lockout, U2F, and password quality settings.";
        default = {};
        type = types.submodule {
          options = {
            sshUsePam           = mkOption { type = types.bool; default = false; };
            denyRootConsole     = mkOption { type = types.bool; default = true; };
            wheelOnlySu         = mkOption { type = types.bool; default = true; };
            faillockEnable      = mkOption { type = types.bool; default = true; };
            faillockDeny        = mkOption { type = types.int; default = 5; };
            faillockIntervalSec = mkOption { type = types.int; default = 900; };
            faillockUnlockSec   = mkOption { type = types.int; default = 900; };
            failDelayMicros     = mkOption { type = types.int; default = 2000000; };
            umask               = mkOption { type = types.str; default = "0027"; };
            u2fEnable           = mkOption { type = types.bool; default = false; };
            u2fControl          = mkOption { type = types.enum [ "required" "requisite" "sufficient" "optional" ]; default = "required"; };
            passwordHash        = mkOption { type = types.enum [ "yescrypt" "sha512" ]; default = "yescrypt"; };
            passwordRounds      = mkOption { type = types.nullOr types.int; default = null; };
            passwordMaxDays     = mkOption { type = types.int; default = 99999; };
            passwordMinDays     = mkOption { type = types.int; default = 0; };
            passwordWarnAge     = mkOption { type = types.int; default = 7; };
            pwqualityEnable     = mkOption { type = types.bool; default = false; };
            pwquality = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  minlen         = mkOption { type = types.int; default = 14; };
                  minclass       = mkOption { type = types.int; default = 3; };
                  dcredit        = mkOption { type = types.int; default = 0; };
                  ucredit        = mkOption { type = types.int; default = 0; };
                  lcredit        = mkOption { type = types.int; default = 0; };
                  ocredit        = mkOption { type = types.int; default = 0; };
                  maxrepeat      = mkOption { type = types.int; default = 3; };
                  difok          = mkOption { type = types.int; default = 4; };
                  retry          = mkOption { type = types.int; default = 3; };
                  enforceForRoot = mkOption { type = types.bool; default = true; };
                };
              };
            };
          };
        };
      };

      serialConsole = mkOption {
        description = "Host and Guest serial console configuration.";
        default = {};
        type = types.submodule {
          options = {
            host     = mkOption { type = types.bool; default = false; };
            guests   = mkOption { type = types.bool; default = true; };
            hostPort = mkOption { type = types.str; default = "ttyS0"; };
            hostBaud = mkOption { type = types.int; default = 115200; };
            hostUnit = mkOption { type = types.int; default = 0; };
          };
        };
      };

      host = mkOption {
        description = "Host hypervisor kernel, GPU, minimal profile, and extra package customization.";
        default = {};
        type = types.submodule {
          options = {
            kernel                 = mkOption { type = types.nullOr (types.either types.str (types.either (types.functionTo types.raw) (types.attrsOf types.raw))); default = "hardened-lts"; };
            kernelToolchain        = mkOption { type = types.enum [ "gcc" "clang-cfi" ]; default = "gcc"; };
            enableHardenedPatchset = mkOption { type = types.bool; default = true; };
            memoryAllocator   = mkOption { type = types.enum [ "graphene-hardened-light" "graphene-hardened" "scudo" "libc" ]; default = "graphene-hardened-light"; };
            theme             = mkOption { type = types.str; default = "preto"; };
            minimal           = mkOption { type = types.bool; default = false; };
            enablePolkit      = mkOption { type = types.bool; default = false; };
            networkBackend    = mkOption { type = types.enum [ "wpa_supplicant" "iwd" "networkmanager" ]; default = "wpa_supplicant"; };
            rtkit             = mkOption { type = types.bool; default = false; };
            udisks2           = mkOption { type = types.bool; default = false; };
            enableXwayland    = mkOption { type = types.bool; default = true; };
            windowsKvm        = mkOption { type = types.bool; default = false; };
            disableSmt        = mkOption { type = types.bool; default = false; };
            enableWebcam      = mkOption { type = types.bool; default = false; };
            enableIntelMei    = mkOption { type = types.bool; default = false; };
            enableKernelRust  = mkOption { type = types.bool; default = false; };
            usbGuard = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  enable               = mkOption { type = types.bool; default = false; };
                  dbus                 = mkOption { type = types.bool; default = false; };
                  presentDevicePolicy  = mkOption { type = types.enum [ "allow" "block" "reject" "keep" "apply-policy" ]; default = "allow"; };
                  implicitPolicyTarget = mkOption { type = types.enum [ "block" "reject" "allow" ]; default = "block"; };
                  rules                = mkOption { type = types.lines; default = ""; };
                };
              };
            };
            dnscryptCache     = mkOption { type = types.bool; default = false; };
            dnscryptForceTcp  = mkOption { type = types.bool; default = true; };
            extraShells       = mkOption { type = types.listOf (types.enum [ "nushell" "elvish" ]); default = []; };
            gpu = mkOption {
              default = {};
              type = types.submodule {
                options = {
                  driver                = mkOption { type = types.enum [ "auto" "modesetting" "intel" "amd" "nvidia" "nvidia-open" "none" ]; default = "auto"; };
                  hardwareVideoAccel    = mkOption { type = types.bool; default = true; };
                  nvidiaPackage         = mkOption { type = types.enum [ "stable" "beta" "production" ]; default = "stable"; };
                  nvidiaSettings        = mkOption { type = types.bool; default = false; };
                  nvidiaPowerManagement = mkOption { type = types.bool; default = false; };
                  prime = mkOption {
                    default = {};
                    type = types.submodule {
                      options = {
                        enable      = mkOption { type = types.bool; default = false; };
                        mode        = mkOption { type = types.enum [ "offload" "sync" "reverse-sync" ]; default = "offload"; };
                        nvidiaBusId = mkOption { type = types.str; default = ""; };
                        intelBusId  = mkOption { type = types.str; default = ""; };
                        amdgpuBusId = mkOption { type = types.str; default = ""; };
                      };
                    };
                  };
                };
              };
            };
            kernelPatches     = mkOption { type = types.listOf types.raw; default = []; };
            extraKernelParams = mkOption { type = types.listOf types.str; default = []; };
            extraSysctl       = mkOption { type = types.attrsOf types.raw; default = {}; };
            extraPackages     = mkOption { type = types.listOf types.raw; default = []; };
            packagePatches    = mkOption { type = types.attrsOf types.raw; default = {}; };
            provision         = mkOption { type = types.listOf types.raw; default = []; };
            env               = mkOption { type = types.attrsOf types.str; default = {}; };
            shellAliases      = mkOption { type = types.attrsOf types.str; default = {}; };
            bootScript        = mkOption { type = types.str; default = ""; };
            userInitScript    = mkOption { type = types.str; default = ""; };
          };
        };
      };

      vms     = mkOption { type = types.raw; default = {}; description = "Configured Sandbox Guest VMs."; };
      appVms  = mkOption { type = types.raw; default = {}; description = "Configured Desktop GUI App VMs."; };
      palette = mkOption { type = types.attrsOf types.str; default = {}; description = "Monochrome grayscale palette."; };
    };
  };

  /**
    Typed `types.submodule` schema validating the core fields of `kikkoVars`
    (`config.kikko.vars`) while permitting lazy combinator/catalog pass-through
    fields (`vmLib`, `guests`, `vms`, `appVms`, `rootfs`) via `freeformType`.

    # Type

    ```nix
    OptionType
    ```
  */
  kikkoVarsSubmoduleType = types.submodule {
    freeformType = types.lazyAttrsOf types.raw;
    options = {
      adminUser             = mkReadOnlyOpt types.str "Host administrator account name.";
      devUser               = mkReadOnlyOpt types.str "Unprivileged developer & VM account name.";
      sftpUser              = mkReadOnlyOpt types.str "Chrooted SFTP dropbox account name.";
      winVmUser             = mkReadOnlyOpt types.str "Locked system account name for isolated Windows KVM instances.";
      winVmUid              = mkReadOnlyOpt types.int "Static UID/GID (20700..59999) for isolated Windows KVM instances.";
      vmUserPrefix          = mkReadOnlyOpt types.str "Prefix for isolated per-VM hypervisor accounts (<prefix><vmUid>) and workspace traverse group (<prefix>ws).";
      grubUser              = mkReadOnlyOpt types.str "GRUB2 superuser identifier.";
      hostName              = mkReadOnlyOpt types.str "Workstation hostname.";
      cpuVendor             = mkReadOnlyOpt (types.enum [ "intel" "amd" "auto" ]) "Host x86_64 CPU vendor (\"auto\" enables dual Intel+AMD microcode & dynamic KVM).";
      machineId             = mkReadOnlyOpt (types.nullOr types.str) "Optional Whonix-style anti-fingerprinting static /etc/machine-id (\"whonix\" or 32-hex).";
      targetDisk            = mkReadOnlyOpt types.str "Primary target block device path.";
      bootDisk              = mkReadOnlyOpt (types.nullOr types.str) "Optional separate `/boot` / detached-header disk.";
      luksRootSectorSize    = mkReadOnlyOpt types.int "Root LUKS2 sector size in bytes.";
      luksRootPayloadOffset = mkReadOnlyOpt types.int "Root LUKS2 payload offset in 512B sectors.";
      avoidDoublePassword   = mkReadOnlyOpt types.bool "Whether Stage-1 reuses `/etc/secrets/initrd/luks.key`.";
      tmpNoexec             = mkReadOnlyOpt types.bool "Whether Host `/tmp` is mounted `noexec`.";
      enableWorkspaceQuota  = mkReadOnlyOpt types.bool "Whether per-VM workspace project quotas are enforced.";
      sshPort               = mkReadOnlyOpt types.int "Host OpenSSH TCP listen port.";
      sshAutoStart          = mkReadOnlyOpt types.bool "Whether `sshd.service` starts automatically at boot.";
      sshPasswordAuth       = mkReadOnlyOpt types.bool "Whether `sshd` permits password authentication.";
      useDoas               = mkReadOnlyOpt types.bool "Whether OpenDoas replaces `sudo`.";
      enableDoasSudoShim    = mkReadOnlyOpt types.bool "Whether `doas-sudo-shim` is installed when `useDoas = true`.";
      disableIpv6           = mkReadOnlyOpt types.bool "Whether IPv6 is disabled at runtime via `ipv6.disable=1` and sysctls.";
      disableThunderbolt    = mkReadOnlyOpt types.bool "Whether Thunderbolt / USB4 DMA modules are disabled.";
      disableBluetooth      = mkReadOnlyOpt types.bool "Whether Bluetooth HCI/profile drivers are disabled.";
      randomizeMac          = mkReadOnlyOpt types.bool "Whether Wi-Fi and Ethernet MAC address randomization is enabled.";
      enableWifi            = mkReadOnlyOpt types.bool "Whether Host Wi-Fi (`wpa_supplicant`, `iw`, wireless Kconfig/modules) is enabled.";
      airgap                = mkReadOnlyOpt types.bool "Whether the Host operates in permanently air-gapped mode (loopback-only nftables output, no dhcpcd/chrony/dnscrypt/Wi-Fi, `nix.settings.substitute = false`).";
      allowPrebuiltBinaries = mkReadOnlyOpt types.bool "Whether prebuilt release overlay binaries (`ante`, `kwt`, `comview`, `clj-pulse`, `zigdoc`, `let-go`) are allowed (`false` default builds all open-source tools from source and omits closed-source `ante`).";
      allowUnfree           = mkReadOnlyOpt types.bool "Whether unfree Nixpkgs packages (such as `antigravity`, Nvidia proprietary drivers, or non-redistributable firmware) are allowed (`false` by default; explicit opt-in).";
      enableClassicIfnames  = mkReadOnlyOpt types.bool "Whether classic `eth0`/`wlan0` interface names are used.";
      enableNftIncludes     = mkReadOnlyOpt types.bool "Whether dynamic `/etc/nftables/includes/*` globs are enabled.";
      strictOvercommit      = mkReadOnlyOpt types.bool "Whether `vm.overcommit_memory = 2` is enforced.";
      isolateVmUids         = mkReadOnlyOpt types.bool "Whether each Sandbox and App VM runs under a dedicated deterministic static system UID (`<vmUserPrefix><uid>`).";
      gitPager              = mkReadOnlyOpt (types.enum [ "delta" "comview" "difftastic" "diffr" "diff-so-fancy" "less" ]) "Default Host and Guest CLI Git pager / diff renderer.";
      i18n                  = mkReadOnlyOpt types.attrs "Normalized multilingual font, locale, fontconfig, and Wayland Fcitx5 IME configuration (`kikkoVars.i18n`).";
      fileMax               = mkReadOnlyOpt types.int "Kernel `fs.file-max` descriptor ceiling.";
      sysrqMask             = mkReadOnlyOpt types.int "Kernel `kernel.sysrq` bitmask.";
      swappiness            = mkReadOnlyOpt types.int "Kernel `vm.swappiness` parameter.";
      vmBaseStateDir        = mkReadOnlyOpt types.str "Host directory housing Guest VM state subvolumes.";
      devWorkspacesDir      = mkReadOnlyOpt types.str "Host directory housing per-VM shared workspaces.";
      sftpChrootDir         = mkReadOnlyOpt types.str "Host directory housing the chrooted SFTP dropbox.";
      vmCgroupCpuWeight     = mkReadOnlyOpt types.int "Cgroup v2 `CPUWeight` for `ai-vm@` and `ai-sandbox.slice`.";
      vmCgroupMemoryHigh    = mkReadOnlyOpt types.str "Per-VM cgroup v2 `MemoryHigh` throttle threshold.";
      vmCgroupMemoryMax     = mkReadOnlyOpt types.str "Per-VM cgroup v2 `MemoryMax` hard ceiling.";
      vmCgroupMemorySwapMax = mkReadOnlyOpt types.str "Per-VM cgroup v2 `MemorySwapMax` ceiling.";
      vmCgroupTasksMax      = mkReadOnlyOpt types.int "Per-VM cgroup v2 `TasksMax` PID ceiling.";
      vmSliceMemoryHigh     = mkReadOnlyOpt types.str "Aggregate `ai-sandbox.slice` `MemoryHigh` threshold.";
      vmSliceMemoryMax      = mkReadOnlyOpt types.str "Aggregate `ai-sandbox.slice` `MemoryMax` hard ceiling.";
      vmIds                 = mkReadOnlyOpt (types.listOf types.str) "Ordered list of normalized Sandbox VM IDs.";
      normalizedVms         = mkReadOnlyOpt (types.listOf types.attrs) "Normalized Sandbox Guest VM specifications.";
      normalizedAppVms      = mkReadOnlyOpt (types.listOf types.attrs) "Normalized desktop GUI App VM specifications.";
      palette               = mkReadOnlyOpt (types.attrsOf types.str) "24-step `vim-preto` grayscale hex palette.";
    };
  };
in
{
  options.kikko = {
    settings = mkOption {
      type        = kikkoSettingsSubmoduleType;
      default     = {};
      description = "Strictly typed user-facing Kikko workstation settings (`kikko.nix`).";
    };

    vars = mkReadOnlyOpt kikkoVarsSubmoduleType
      "Normalized Single Source of Truth workstation and VM fleet specification (`kikkoVars`).";

    kernel = {
      mkHostHardenedKconfig = mkReadOnlyOpt types.raw
        "Storage-plan-parameterized Host hardened Kconfig constructor (`AttrSet -> AttrSet`).";
      hostHardenedKconfig = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "Host-specific hardened Kconfig map (`bcachefs`/XFS/Ext4, KVM, `vhost-vsock`, lockdown).";
      guestVirtioHardenedKconfig = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "Headless VirtIO Guest VM hardened Kconfig map (`CAN = no`).";
      guestVirtioCanHardenedKconfig = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "VirtIO + virtual SocketCAN (`vcan`/`can_raw`) Guest VM Kconfig map (`domains.robotics`).";
      guestVirtioGpuHardenedKconfig = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "VirtIO-GPU / Rutabaga Guest VM hardened Kconfig map (`crosvm-gpu`).";
      resolveGuestKernelPackages = mkReadOnlyOpt types.raw
        "Headless Guest VM kernel package set resolver (`spec -> KernelPackages`).";
      resolveGuestCanKernelPackages = mkReadOnlyOpt types.raw
        "SocketCAN (`domains.robotics`) Guest VM kernel package set resolver (`spec -> KernelPackages`).";
      resolveGuestGpuKernelPackages = mkReadOnlyOpt types.raw
        "VirtIO-GPU Guest VM kernel package set resolver (`spec -> KernelPackages`).";
      resolveGuestKernelForSpec = mkReadOnlyOpt types.raw
        "Normalized Guest VM spec kernel resolver composing CAN, VirtIO-GPU, and Wine LDT flags (`vmSpec -> KernelPackages`).";
    };

    host = {
      storagePlan = mkReadOnlyOpt types.attrs
        "Compiled Host storage topology, unlock, LVM/ZFS, and capability plan (`lib/storage.nix`).";
      normalizedVms = mkReadOnlyOpt (types.listOf types.attrs)
        "Normalized list of Sandbox Guest VM specifications.";
      normalizedAppVms = mkReadOnlyOpt (types.listOf types.attrs)
        "Normalized list of compartmentalized desktop GUI App VM specifications.";
      totalVmCount = mkReadOnlyOpt types.int
        "Total number of configured Sandbox Guest VMs.";
      defaultVmId = mkReadOnlyOpt types.str
        "Identifier of the primary (first) Sandbox Guest VM.";
      vmRangeLabel = mkReadOnlyOpt types.str
        "Compact human-readable summary label for configured Sandbox VM IDs.";
      hostEnableGuiForwarding = mkReadOnlyOpt types.bool
        "Whether Wayland GUI forwarding (`waypipe` over `AF_VSOCK`) is enabled on the Host.";
      privCmd = mkReadOnlyOpt types.str
        "Active Host privilege-escalation command name (`sudo` or `doas`).";
      gomplateBaseContext = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "JSON-sanitized `gomplate` context derived from `kikkoVars`.";
      etcGomplateContext = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "Complete `gomplate` context passed to `./resources/etc` (`renderedEtcDir`).";
      mkDotfilesGomplateContext = mkReadOnlyOpt types.raw
        "Constructor returning the complete `gomplate` context for `./resources/dotfiles`.";
      mkDocsGomplateContext = mkReadOnlyOpt types.raw
        "Constructor returning the complete `gomplate` context for `./resources/docs`.";
      syncAndMirrorBootMetaScript = mkReadOnlyOpt types.package
        "Idempotent Host `/boot` + `/boot/efi` VFS sync and `/var/backups/kikko-boot-meta` metadata mirror script.";
      mkRenderedDotfilesDir = mkReadOnlyOpt types.raw
        "Profile-scoped dotfile template renderer (`AttrSet -> Derivation`).";
      nixdocApiBundle = mkReadOnlyOpt types.package
        "Offline RFC 145 Nix API Markdown documentation bundle (`lib.md`, `guests.md`, `modules.md`).";
      tealdeerOfflineCache = mkReadOnlyOpt types.package
        "Pre-seeded offline `tealdeer` (`tldr`) cache with custom Kikko command pages.";
      mkKikkoDocsBundle = mkReadOnlyOpt types.raw
        "Host/Guest tailored offline Markdown, man-page, and static HTML handbook builder.";
      hostDocsBundle = mkReadOnlyOpt types.package
        "Rendered Host offline handbook, man pages, and `/root/RECOVERY.md` derivation.";
      kikkoDocsCli = mkReadOnlyOpt types.package
        "Host `kikko-docs` offline handbook browser CLI derivation.";
      mkHjemUserConfig = mkReadOnlyOpt types.raw
        "Role-separated Hjem `xdg` and `systemd --user` configuration constructor.";
      prepareVmClosureStore = mkReadOnlyOpt types.package
        "Idempotent isolated VMM & Guest `/nix/store` closure staging helper (`kikko-prepare-vm-closure-store`).";
      prepareVfsClosureStore = mkReadOnlyOpt types.package
        "Idempotent minimal `virtiofsd`-only store staging helper (`kikko-prepare-vfs-store`) for `kikko-virtiofs-{vm,app}@`.";
      kikkoVirtiofsSupervisor = mkReadOnlyOpt types.package
        "Dedicated `--sandbox=namespace` `virtiofsd` supervisor (`kikko-virtiofs-supervisor`) for `kikko-virtiofs-{vm,app}@`.";
      teardownVmHw = mkReadOnlyOpt types.package
        "Stop-time root hardware passthrough cleanup helper (`kikko-teardown-vm-hw`) revoking VFIO ACLs and ephemeral TAP devices.";
      kikkoNftSyncCmd = mkReadOnlyOpt types.str
        "Stateless `kikko-sys-cli --mode=nft-sync` Netlink firewall set synchronization command.";
      dnscryptBaseToml = mkReadOnlyOpt types.package
        "Declarative TOML store derivation for `/etc/dnscrypt-proxy/kikko-base.toml` consumed by `kikko-wg-server-up`.";
      commonUserXdgTmpfilesRules = mkReadOnlyOpt (types.listOf types.str)
        "Shared XDG state/cache `systemd.user.tmpfiles.rules` across Host and Guest VMs.";
      resolvePackageListFor = mkReadOnlyOpt types.raw
        "Mixed package specification resolver against an explicit `pkgsSet`.";
      mkRootfsSyncBundle = mkReadOnlyOpt types.raw
        "Declarative `./rootfs` + `provision` overlay staging & `rsync -rlptDc` activation script builder.";
      mkCommonPackages = mkReadOnlyOpt types.raw
        "Constructor for the Desktop Host CLI & unconditional Host scripting quartet package list.";
      commonPackages = mkReadOnlyOpt (types.listOf types.package)
        "Desktop Host CLI & unconditional scripting quartet packages resolved against Host `pkgs`.";
      mkGuestMinimalPackages = mkReadOnlyOpt types.raw
        "Constructor for the lean App VM / minimal Guest package base (no dev/host bloat or extra shells).";
      mkGuestDevPackages = mkReadOnlyOpt types.raw
        "Constructor for Sandbox developer Guest CLI + language-gated scripting quartet packages.";
      minimalHostPackages = mkReadOnlyOpt (types.listOf types.package)
        "Stripped-down minimal Host CLI package set active when `host.minimal = true`.";
      commonMonochromeCliEnv = mkReadOnlyOpt (types.attrsOf types.str)
        "Shared XDG Base Directory and `vim-preto` monochrome environment variables.";
      i18nCfg = mkReadOnlyOpt types.attrs
        "Normalized multilingual configuration (`enable`, `inputMethod`, `packs`, `extraInputMethods`).";
      i18nLocales = mkReadOnlyOpt (types.listOf types.str)
        "Verified glibc UTF-8 `i18n.extraLocales` entries derived from enabled `i18n.packs`.";
      i18nFontconfigDefaults = mkReadOnlyOpt types.attrs
        "Multilingual `fonts.fontconfig.defaultFonts` fallback chains (`monospace`, `sansSerif`, `serif`, `emoji`).";
      mkI18nFonts = mkReadOnlyOpt types.raw
        "Constructor returning multilingual font packages for enabled `i18n.packs` against a given `pkgsSet`.";
      mkI18nHunspellDicts = mkReadOnlyOpt types.raw
        "Constructor returning available `hunspellDicts` matching enabled `i18n.packs` for `domains.office`.";
    };

    guest = {
      mkGuestVmProfile = mkReadOnlyOpt types.raw
        "Synthesize a Guest NixOS profile (`guestToplevel`, `guestKernel`, `guestInitrd`, store image) from a normalized VM spec.";
      uniqueVmProfiles = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "Content-addressed map from `profileKey` to deduplicated Guest VM build artifacts.";
      mkNvimPluginPack = mkReadOnlyOpt types.raw
        "Construct a `vim-pack-dir`-style `linkFarm` of pinned Neovim plugins.";
      nvimPluginPack = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "Default Guest Neovim plugin pack with Treesitter grammars enabled.";
      mkCompiledNvimConfig = mkReadOnlyOpt types.raw
        "AOT-compile `resources/dotfiles/nvim` Gomplate + `nfnl` Fennel sources into Lua and verify via headless `nvim`.";
      mkCompiledNvimConfigForVm = mkReadOnlyOpt types.raw
        "Compile and headlessly verify the Neovim configuration for a normalized `vmSpec`.";
      mkRenderedHelixConfigForVm = mkReadOnlyOpt types.raw
        "Render the Steel-enabled Helix configuration (`config.toml`, `languages.toml`, `helix.scm`, `init.scm`, `preto.toml`) for a `vmSpec`.";
      guestWinePkg = mkReadOnlyOpt types.raw
        "Lazy Wine Wayland/WoW64 package used by Guest VMs with `gui.windows.enable = true`.";
      guiHeadlessShotCli = mkReadOnlyOpt types.raw
        "Lazy `gui-headless-shot` Cage + `grim` headless Wayland screenshot verification CLI.";
    };

    microvm = {
      normalizedAppVms = mkReadOnlyOpt (types.listOf types.attrs)
        "Normalized list of compartmentalized desktop GUI App VM specifications.";
      appVmProfiles = mkReadOnlyOpt (types.lazyAttrsOf types.raw)
        "Content-addressed map from `profileKey` to deduplicated App VM build artifacts.";
      startKikkoAppVmInstance = mkReadOnlyOpt types.package
        "Systemd launcher script (`start-kikko-app-vm`) supporting `qemu-kvm`, `microvm`, `cloud-hypervisor`, and `crosvm`.";
      kikkoAppCli = mkReadOnlyOpt types.package
        "Unprivileged `kikko-app` Wayland launcher and lifecycle CLI.";
    };

    cli = {
      startAiVmInstance = mkReadOnlyOpt types.package
        "Systemd `ai-vm@<name>.service` QEMU/KVM launcher script (`start-ai-vm-instance`).";
      aiVmAdminCli = mkReadOnlyOpt types.package
        "Sandbox Guest VM lifecycle CLI (`ai-vm-ctl`, unified into `kikkoCtlCli`).";
      vmshellCli = mkReadOnlyOpt types.package
        "Unprivileged `virtio-console` Guest shell attachment CLI (`vmshell`).";
      vmfindCli = mkReadOnlyOpt types.package
        "Interactive `fzf` / Fuzzel Guest VM fuzzy finder and action launcher (`vmfind` / `vmf`).";
      vmguiCli = mkReadOnlyOpt types.package
        "Unprivileged Host `waypipe` over `AF_VSOCK` listener CLI (`vmgui`).";
      kikkoVmSidecarCli = mkReadOnlyOpt types.package
        "Systemd `--user` supervised per-VM Host sidecar manager (`kikko-vm-sidecar`).";
      kikkoHyprlandWrapper = mkReadOnlyOpt types.package
        "Polkit-free Hyprland session launcher with clean `kikko-hyprland-session.target` exit teardown (`kikko-hyprland`).";
      kikkoBrokerCli = mkReadOnlyOpt types.package
        "Host cross-realm `AF_VSOCK` URL confirmation broker (`kikko-broker`).";
      kikkoClipCli = mkReadOnlyOpt types.package
        "Explicit Host-initiated cross-realm clipboard push/pull CLI (`kikko-clip`).";
      kikkoMenuCli = mkReadOnlyOpt types.package
        "Omarchy-style hierarchical Fuzzel workstation menu (`kikko-menu`).";
      kikkoThemeCli = mkReadOnlyOpt types.package
        "Cross-application live color theme & wallpaper switcher (`kikko-theme`).";
      kikkoThemesBundle = mkReadOnlyOpt types.package
        "Curated stock `colors.toml` theme bundle (`preto`, `tokyo-night`, `catppuccin`, `gruvbox`, ...).";
      kikkoHyprCli = mkReadOnlyOpt types.package
        "Hyprland workspace layout (`dwindle`/`scrolling`), pop-out, gaps, and bar toggle helper (`kikko-hypr`).";
      kikkoOsdCli = mkReadOnlyOpt types.package
        "Audio/brightness change helper feeding socket-activated `wob` (`kikko-osd`).";
      kikkoCaptureCli = mkReadOnlyOpt types.package
        "Wayland screenshot, Satty annotation, `wf-recorder`, and color-picker CLI (`kikko-capture`).";
      kikkoNightlightCli = mkReadOnlyOpt types.package
        "Warm 4300K `hyprsunset` toggle CLI (`kikko-nightlight`).";
      kikkoCaffeineCli = mkReadOnlyOpt types.package
        "Idle-lock / DPMS inhibitor toggle CLI (`kikko-caffeine`).";
      kikkoKeybindingsCli = mkReadOnlyOpt types.package
        "Searchable Hyprland keybinding cheatsheet launcher (`kikko-keybindings`).";
      kikkoCtlCli = mkReadOnlyOpt types.package
        "Multicall `kikko-ctl`, `kikko-ssh`, `kikko-sftp`, `kikko-lan`, and `ai-vm-ctl` symlink derivation.";
      startWindowsKvmInstance = mkReadOnlyOpt types.package
        "Systemd `kikko-win-vm@<name>.service` QEMU/KVM + OVMF + `swtpm` launcher script.";
      kikkoWinVmCli = mkReadOnlyOpt types.package
        "Polkit-free licensed Windows 10/11 QEMU/KVM + OVMF + TPM 2.0 + loopback FreeRDP manager (`kikko-win-vm`).";
      kikkoVmCompletions = mkReadOnlyOpt types.package
        "Generated Bash and Fish vendor completions for Kikko Host CLIs.";
      waybarVmStatusCli = mkReadOnlyOpt types.package
        "Event-driven Waybar Guest VM & App VM telemetry script (`waybar-vm-status`).";
      waybarDesktopStatusCli = mkReadOnlyOpt types.package
        "Waybar desktop indicator telemetry script (`waybar-desktop-status`).";
      alignmentValidatorCli = mkReadOnlyOpt types.package
        "4-layer 4096-byte storage stack alignment verifier (`alignment-validator`).";
      kikkoDoctorCli = mkReadOnlyOpt types.package
        "Read-only 9-point Host security, alignment, and flake verification CLI (`kikko-doctor`).";
      kikkoWgCli = mkReadOnlyOpt types.package
        "Voidvault-ported Host WireGuard server `PostUp`/`PostDown` helpers (`kikko-wg-server-up`, `kikko-wg-server-down`).";
      kikkoKernelCli = mkReadOnlyOpt types.package
        "Custom kernel advisor, algorithmic Kconfig differ, and binary-cache matrix publisher (`kikko-kernel`).";
      kikkoSyncBundleCli = mkReadOnlyOpt types.package
        "Air-gapped sneakernet USB update bundle export/verify/apply CLI (`kikko-sync-bundle`).";
      kikkoHydrateCli = mkReadOnlyOpt types.package
        "Phase-2 post-install NVMe hydration and decoupled Guest/App VM materialization CLI (`kikko-hydrate`).";
    };
  };
}
