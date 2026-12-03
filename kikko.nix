# kikko.nix — Single Source of Truth for your Kikko Workstation
/**
  User-facing Single Source of Truth configuration function for the Kikko NixOS
  Workstation (`storage`, `bootstrap`, `system`, `pam`, `serialConsole`, `host`,
  `rootfs`, `appVms`, and `vms`).

  Imported by `flake.nix` with `{ lib, pkgs, vmLib, guests }`.

  # Type

  ```nix
  { lib :: AttrSet, pkgs :: AttrSet, vmLib :: AttrSet, guests :: AttrSet, ... } -> AttrSet
  ```
*/
{ lib, pkgs, vmLib, guests, ... }:
let
  inherit (vmLib)
    installFile
    installFiles
    installDir
    installBin
    installLib
    installMan
    installDoc
    installConf
    installLicense
    installFont
    installLink
    installCompletion
    installService
    installTmpfiles
    installSysusers
    patchPkg;

  # Optional shared template applied to VMs via `(guests.sandbox vmTemplate)`
  # Inspired by Chimera Linux's `cbuild` (`install_file`, `install_files`, `install_dir`,
  # `install_bin`, `install_lib`, `install_man`, `install_license`, `install_link`,
  # `install_completion`, `install_service`, `install_tmpfiles`, `install_sysusers`)
  # and Void Linux's `void-mklive -I`:
  #
  # Example:
  #   vmTemplate = {
  #     extraPackages = with pkgs; [
  #       pkg-config
  #       scdoc
  #       openssl
  #       zlib
  #       htop
  #       ripgrep
  #     ];
  #     provision = [
  #       (installFile       ./etc/myapp.conf       { mode = 644; })
  #       (installBin        ./scripts/my-helper.sh)
  #       (installLib        ./vendor/libfoo.so     { autoPatchelf = true; })
  #       (installMan        ./docs/my-helper.1.scd)
  #       (installDoc        ./docs/README.md)
  #       (installLicense    ./LICENSE)
  #       (installCompletion ./completions/my-helper.zsh "zsh")
  #       (installService    ./services/my-daemon.service { enable = true; })
  #       (installFont       ./fonts/BerkeleyMono.zip { family = "Berkeley Mono"; })
  #       (installDir        "/var/cache/custom-sdk" { mode = 750; user = "dev"; group = "users"; })
  #       (installLink       "/usr/local/bin/vi" "/run/current-system/sw/bin/nvim")
  #     ];
  #     userInitScript = ''
  #       echo "Initialized custom SDK"
  #     '';
  #   };
  vmTemplate = {};
in
{
  # 1. Storage Topology, Encryption, Bootloader Unlock & Filesystem (`lib/storage.nix`)
  #    Compiled into a single validated `storagePlan` IR before Disko, NixOS modules,
  #    `/etc/kikko/ctl.json`, or `nix run .#install` (Step [0/9]) ever touch `targetDisk`.
  #    An optional pure-data `./kikko-bootstrap.json` override file (for TUI wizards) is
  #    merged automatically over this file when present (`flake.lib.storage.tuiSchema`).
  storage = {
    targetDisk           = "/dev/nvme0n1"; # Primary root/pool block device
    bootDisk             = null;           # Optional distinct block device for `/boot` + optional detached LUKS root header
    portable             = false;          # Removable-media mode (`--portable`): universal x86_64 initrd, Intel+AMD microcode & dynamic KVM, skips live-host PCI probe & Wi-Fi copy
    espPartitionSize     = "550M";         # UEFI System Partition (`/boot/efi` VFAT on GRUB; auto-promoted to `bootPartitionSize` at `/boot` on Limine)
    bootPartitionSize    = "2G";           # `/boot` partition (`ext4` on GRUB split, or unified FAT32 `/boot` ESP size on Limine)
    rootPartitionSize    = "100%";         # Root/pool partition (`"100%"` or fixed size like `"500G"`)
    tmpNoexec            = true;           # Mount Host `/tmp` tmpfs `nodev,nosuid,noexec` (toggle live via `kikko-tmp window 15m` for `mise`/`cpanm`/`zef`)
    enableWorkspaceQuota = true;           # Enforce 64 GiB per-VM workspace project/dataset quotas
    allowDiscards        = false;          # Opt-in NVMe TRIM on LUKS volumes (default `false` prevents ciphertext free-space leak; set `true` for NVMe longevity/perf)
    suspendLock          = false;          # Opt-in anti-cold-boot sleep hardening (masks S3/s2idle sleep targets so LUKS2 keys never sit in suspended RAM; forces S5 poweroff)

    # 1a. Filesystem & Optional LVM Volume Topology:
    #     - `filesystem`: "btrfs" (default, 100% in-tree Linux 6.18, early boot lockdown + Clang-KCFI ready)
    #       | "bcachefs" | "zfs" | "xfs" | "ext4"
    #     - `lvm`: supported on "ext4" and "xfs" (clean 5-LV layout: `root`, `nix`, `var`,
    #       `ai-vms`, `home`; linear leaves 15% VG reserve, `thinPool = true` allocates a 90%FREE
    #       dm-thin pool with 10% VG reserve + `dmeventd` autoextend + `lvcreate -s` snapshots)
    filesystem = "btrfs";
    lvm = {
      enable       = false;
      vgName       = "vg0";
      thinPool     = false; # Optional 90%FREE dm-thin pool (`thinPoolName`, 10% VG reserve + `dmeventd` autoextend) with thin LVs & `lvcreate -s` snapshots (pair with `filesystem = "xfs"` for live per-VM `FICLONE` checkpoints)
      thinPoolName = "kikko_thinpool";
      volumes      = {};    # Optional per-LV size overrides, e.g. `{ nix = "120G"; ai-vms = "256G"; }`
    };

    # 1b. Disk Encryption Layering:
    #     - `mode`: "none" | "luks" (default) | "native" (`bcachefs`/`zfs`; warned no-op on `ext4`/`xfs`) | "luks+native"
    #     - `luksVersion`: "luks2" (default) | "luks1"
    encryption = {
      mode                   = "luks";
      luksVersion            = "luks2";
      allowUnencryptedNative = false; # Must be `true` to acknowledge no-op if `mode = "native"` on `ext4`/`xfs`
    };

    # 1c. Bootloader (`grub` | `limine`), `/boot` Layout & Early-Boot Encryption:
    #     - `loader`: "grub" (default; required for `grub-luks1`/`grub-luks2` or `layout = "unified"`)
    #               | "limine" (~30k LoC KISS alternative when `layout = "split"` & `encryption = "none"`;
    #                 mounts a `2G` `flush`-backed FAT32 ESP directly at `/boot`, omits `system.grubPasswordHash`,
    #                 locks interactive editing via `enableEditor = false`, and embeds BLAKE2b config/kernel hashes)
    #     - `layout`: "split" (separate `/boot`) | "unified" (`/boot` inside root LUKS; `ext4`/`xfs` [+LVM] with `"grub"` only —
    #       simplest single-password setup; prefer `luks1` over `luks2` for unified GRUB2 `cryptodisk`)
    #     - `encryption`: "none" | "grub-luks1" (default) | "grub-luks2"
    #     - `maxGenerations`: caps boot menu entries (`limine.maxGenerations` / `grub.configurationLimit`)
    #     - Note on Limine superuser passwords: upstream Limine (`limine-bootloader/limine`) intentionally has
    #       ZERO user/superuser password-hash directives (no `grub-mkpasswd-pbkdf2` equivalent exists); setting
    #       `limine.enableEditor = true` permits unauthenticated console cmdline editing and disables `enrollConfig`.
    boot = {
      loader         = "grub";
      layout         = "split";
      encryption     = "grub-luks1";
      maxGenerations = 10;
      limine = {
        biosSupport             = false; # Dual UEFI + Legacy BIOS stage (`limine bios-install`)
        enableEditor            = false; # Interactive boot cmdline editor (default locked; unauthenticated if `true`)
        secureBoot              = false; # Sign Limine + kernels via custom-only `sbctl` keys (`sudo sbctl create-keys && sudo sbctl enroll-keys`; avoid `--microsoft` with TPM2!)
        panicOnChecksumMismatch = true;  # Halt boot immediately on BLAKE2b kernel/initrd hash mismatch
      };
    };

    # 1d. Boot-Time Unlock & Passphrase-Prompt Policy:
    #     - `policy`: "none" | "two-prompts" (triple-pw avoidance: GRUB PBKDF2 + Stage-1 Argon2id)
    #               | "single-prompt" (double-pw avoidance: 1 prompt) | "cryptenroll" (systemd Stage-1 TPM2/FIDO2 on LUKS2)
    unlock = {
      policy = "two-prompts";
      cryptenroll = {
        method   = "tpm2+pin"; # "tpm2" | "tpm2+pin" | "fido2"
        tpm2Pcrs = "0+4+7+11"; # Firmware + EFI boot + Secure Boot + UKI/kernel measurements (seal after first NVMe boot with custom-only Secure Boot keys)
      };
    };

    # 1e. Detached Root LUKS Header (`true` stores `/boot/kikko-root-luks.hdr` on `bootDisk`
    #     and formats `targetDisk` as partitionless headerless ciphertext):
    detachedHeader = false;

    # Encrypted `/boot` (`/dev/mapper/<mapperName>`) — unlocked by GRUB2 `cryptodisk` (`PBKDF2` only):
    luksBoot = {
      mapperName    = "crypted-boot";      # Custom `/dev/mapper/<name>` device-mapper label (Voidvault `--bootvault-name` parity)
      cipher        = "aes-xts-plain64";   # GRUB-compatible XTS/CBC cipher ("aes-xts-plain64", "serpent-xts-plain64", "twofish-xts-plain64", "aes-cbc-essiv:sha256")
      keySize       = 512;                 # 512-bit XTS = AES-256 + 256-bit tweak (or 256 for AES-128-XTS)
      hash          = "sha512";            # "sha256", "sha512", "ripemd160", or "whirlpool"
      iterTimeMs    = 2000;                # PBKDF2 iteration time in milliseconds (`--iter-time`)
      payloadOffset = 0;                   # 0 = cryptsetup aligned default, or multiple of 8 (512B sectors)
      # HERE BE DRAGONS — `sectorSize` on `/boot` is intentionally locked to 512 bytes:
      # GRUB2's early-boot `cryptodisk` driver assumes 512-byte sector addressing on LUKS1
      # and cannot reliably unlock 4096-byte LUKS2 headers on 512e NVMe namespaces.
      # sectorSize  = 512;
    };

    # Encrypted `/` (`/dev/mapper/<mapperName>`) — unlocked by systemd Stage-1 initrd `cryptsetup`:
    luksRoot = {
      mapperName     = "crypted-root";     # Custom `/dev/mapper/<name>` device-mapper label (Voidvault `--vault-name` parity)
      cipher         = "aes-xts-plain64";  # XTS/CBC cipher ("aes-xts-plain64", "serpent-xts-plain64", "twofish-xts-plain64", ...)
      keySize        = 512;                # 512-bit XTS = AES-256 + 256-bit tweak
      pbkdf          = "argon2id";         # "argon2id" (default), "argon2i", or "pbkdf2" (forced to "pbkdf2" when `boot.layout = "unified"`)
      hash           = "sha512";           # Keyslot/AF digest ("sha256", "sha512", "blake2b-512", "blake2s-256", "whirlpool", "ripemd160")
      iterTimeMs     = 3000;               # KDF iteration time in milliseconds (`--iter-time`)
      pbkdfMemoryKiB = 1048576;            # 1 GiB Argon2 memory cost (`--pbkdf-memory`, ignored for `pbkdf2`)
      pbkdfParallel  = 4;                  # Argon2 thread count (`--pbkdf-parallel`, 1..64)
      payloadOffset  = 32768;              # `--offset` in 512B sectors: 32768 * 512B = 16 MiB (>= 16 MiB for dual LUKS2 headers & divisible by 8)
      # HERE BE DRAGONS — `sectorSize` on `/` is intentionally locked to 4096 bytes in `split` mode:
      # Kikko's entire storage stack (NVMe physical pages -> 16 MiB-aligned GPT -> `dm-crypt`
      # `--sector-size 4096` -> 4K filesystem blocks, audited by `alignment-validator`
      # and `kikko-doctor`) relies on 4096B crypto sectors to eliminate 512B read-modify-write
      # amplification, AES-XTS narrow-block IV reuse, and torn-sector write penalties.
      # sectorSize   = 4096;
    };

    # ZFS pool settings (active when `filesystem = "zfs"`):
    zfs = {
      poolName = "rpool";
      hostId   = null; # Required 8-hex-char ID when `filesystem = "zfs"` (`head -c4 /dev/urandom | od -A none -t x4 | tr -d ' '`)
      ashift   = 12;   # 2^12 = 4096-byte sectors
    };
  };

  # 1b. LiveUSB Bootstrap, Multi-Phase Hydration, Network Resilience & Custom LiveISO
  #     (`nix run .#install` -> Phase 1 minimal encrypted base; `sudo kikko-hydrate` -> Phase 2 Desktop/Kernels/VMs)
  bootstrap = {
    mode                    = "two-phase"; # "two-phase" (default: Phase 1 installs minimal stock-6.18 base onto encrypted disk fast, then `sudo kikko-hydrate` installs Desktop/Kernels/VMs on NVMe) | "single-phase" (install full workstation in one LiveUSB pass)
    maxRetries              = 8;     # Outer supervisor retries per network step (integer >= 0, or "infinite")
    retryInitialDelaySec    = 3;     # Initial exponential-backoff delay in seconds
    retryMaxDelaySec        = 60;    # Maximum backoff cap in seconds
    netProbeTimeoutSec      = 90;    # Max seconds to wait for L3/DNS/TLS reachability before each retry
    netProbeUrl             = "https://cache.nixos.org/nix-cache-info"; # Connectivity health-gate URL
    fileTransferRetries     = 6;     # Native Nix libcurl `filetransfer-retry-attempts` per NAR/narinfo
    stalledDownloadTimeout  = 20;    # Reset hung TCP streams after 20s (Nix default: 300s)
    connectTimeout          = 5;     # TCP/TLS connect timeout in seconds
    flakyNet                = false; # Throttle to 4 connections / 4 jobs / HTTP/1.1 (auto-enabled after retry #2)
    extraSubstituters          = [];    # Prepend self-hosted/USB/LAN caches (e.g. [ "file:///mnt/usb-cache" "https://cache.corp.internal" ])
    extraTrustedPublicKeys     = [];    # Public keys for signed self-hosted caches (local `file://` caches are trusted automatically)
    ignoreUpstreamSubstituters = false; # `true` drops `https://cache.nixos.org` & its key during install + on Host (Voidvault `--ignore-conf-repos` parity)
    persistSubstitutersToHost  = true;  # Persist custom substituters (and `ignoreUpstreamSubstituters`) into installed Host `/etc/nix/nix.conf`
    allowUnsignedSubstituters  = false; # Explicit opt-in for unsigned internal caches (`require-sigs = false`)
    augment                    = false; # Voidvault `--augment`: drop into root `nixos-enter --root /mnt` shell before completing install
    disableWifiPowerSave       = true;  # Run `iw dev <iface> set power_save off` during install to prevent TLS drops
    pauseOnExhaustion          = true;  # Interactive `[r]etry / [f]laky-net / [o]ffline / [s]hell / [a]bort` on TTY
    bakeIsoPhase1Store         = false; # Embed compact Phase-1 base closure (~1 GiB) into `nix build .#install-iso` for 100% offline Phase-1 install (also built directly via `nix build .#install-iso-phase1`)
    bakeIsoWorkstationStore    = false; # Embed full Host + Guest VM `/nix/store` closure in `nix build .#install-iso` (also built via `nix build .#install-iso-offline`)
    fallbackStockKernels       = false; # Temporary fast-bootstrap override: substitute stock `"6.18"` LTS kernels (with out-of-tree `bcachefs` / `zfs_2_4` from `cache.nixos.org`)
    fallbackBinaryFriendly     = false; # Temporary fast-bootstrap override: skip uncached heavy source builds (`helix-steel`, `herdr`, `carp`, source-only overlays, patches) during LiveUSB bootstrap
  };

  # 2. System Identity, CPU Vendor, Bootloader & Account Hashes, Keymap & Hardened Networking
  system = {
    hostName             = "kikko";
    cpuVendor            = "intel";            # "intel", "amd", or "auto" (enables dual microcode + dynamic KVM; implied by `storage.portable = true`)
    machineId            = null;               # Optional Whonix-style static `/etc/machine-id`: `null` (systemd persistent) | `"whonix"` (`b08dfa6083e7567a1921a715000001fb`) | `"<32-hex>"`
    # GRUB2 bootloader superuser username & PBKDF2-SHA512 hash (REQUIRED when `storage.boot.loader = "grub"`;
    # unused when `storage.boot.loader = "limine"` since Limine locks editing via `limine.enableEditor = false`):
    #   Generate locally without trusting Kikko with your cleartext passphrase:
    #     nix --extra-experimental-features "nix-command flakes" shell nixpkgs#grub2 -c grub-mkpasswd-pbkdf2
    #   Paste the resulting `grub.pbkdf2.sha512.10000...` token into `grubPasswordHash` below:
    grubUser             = "grub";
    grubPasswordHash     = "";

    # User account names & optional pre-computed `crypt(3)` password hashes:
    #   Generate locally without exposing cleartext passwords in shell history or Kikko scripts:
    #     nix --extra-experimental-features "nix-command flakes" shell nixpkgs#mkpasswd -c mkpasswd -m yescrypt
    #     # (or `openssl passwd -6` for SHA-512 `$6$...`)
    #   - `null` (default): leaves `root` locked (`!`) and prompts interactively via `passwd`
    #     for `admin`, `dev`, and `sftp` at Step [9/9] of `nix run .#install`.
    #   - `"$y$..."` / `"$6$..."`: sets `users.users.<name>.hashedPassword` declaratively and
    #     automatically skips that account's interactive Step [9/9] `passwd` prompt during install.
    #   - `"*"`: disables password login while keeping the account unlocked for SSH/SFTP
    #     public-key authentication under OpenSSH `UsePAM no` (whereas `"!"` fully locks the
    #     account in `/etc/shadow` and blocks even Ed25519 keys when `UsePAM no` is active).
    adminUser            = "admin";
    adminPasswordHash    = null;
    devUser              = "dev";
    devPasswordHash      = null;
    sftpUser             = "sftp";
    sftpPasswordHash     = null;
    rootPasswordHash     = null;
    # Locked `nologin` system account (`isSystemUser = true`, no password) used to isolate
    # `kikko-win-vm@.service` when both `isolateVmUids = true` and `host.windowsKvm = true`.
    # `winVmUid` defaults to `20999` (disjoint from upstream Nixpkgs `<1000`, normal users
    # `1000..9999`, Sandbox VMs `10000..19999`, App VMs `20000..20699`, and systemd `>=60000`).
    winVmUser            = "kikko-win";
    winVmUid             = 20999;
    # Prefix for per-VM isolated `nologin` system accounts (`<prefix><vmUid>`) and their
    # workspace traversal group (`<prefix>ws`) when `isolateVmUids = true`.
    vmUserPrefix         = "kikko-vm-";
    sshAuthorizedKeys = {
      admin = []; # e.g. [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI..." ]
      sftp  = [];
    };

    timeZone             = "America/New_York"; # `void-mklive` locale/tz equivalent
    locale               = "en_US.UTF-8";      # `void-mklive -l`
    gitPager             = "delta";            # CLI Git pager / diff renderer: "delta" | "comview" | "difftastic" | "diffr" | "diff-so-fancy" | "less"
    consoleKeyMap        = null;               # null = console.useXkbConfig (compiles xkb* via ckbcomp for Stage-1 initrd & VTs); or set a kbd keymap (e.g. "us")
    xkbLayout            = "us";               # XKB keyboard layout (shared by Stage-1 LUKS initrd, Linux VTs, Guest VMs & Hyprland)
    xkbVariant           = "";                 # Optional XKB variant (e.g. "dvorak", "colemak")
    xkbOptions           = "caps:backspace";   # XKB options (binds CapsLock -> Backspace everywhere from Stage-1 initrd/VTs to Hyprland)
    inetInterface        = "wlan0";            # Primary network interface for nftables
    enableWifi           = true;               # Set `false` on wired-only Hosts (strips `wpa_supplicant`, `iw`, Wi-Fi Kconfig & kernel modules)
    airgap                = false;             # Set `true` for permanently air-gapped Hosts (implies `enableWifi = false`, disables dhcpcd/chrony/dnscrypt, loopback-only nftables output)
    allowPrebuiltBinaries = false;             # Default `false` builds all open-source overlay tools (`kwt`, `comview`, `clj-pulse`, `zigdoc`, `let-go`) from source; set `true` for fast upstream release tarballs & opt-in closed-source `ante`
    allowUnfree           = false;             # Default `false` enforces strictly free/open-source Nixpkgs packages; set `true` to opt into unfree firmware (`enableAllFirmware`), Nvidia proprietary drivers, or `guests.app-antigravity`
    sshPort              = 22;
    sshAutoStart         = false;              # Default-closed airlock; open full SSH+SFTP (`kikko-ssh up`), strict SFTP-only dropbox (`kikko-sftp up`), or via `kikko-ctl`
    sshPasswordAuth      = false;
    useDoas              = false;              # Set true for OpenDoas instead of sudo
    enableDoasSudoShim   = true;               # Provide 'sudo' -> 'doas' wrapper when useDoas = true
    disableIpv6          = true;
    disableThunderbolt   = false;              # Thunderbolt/USB4 enabled by default (IOMMU strict isolation active); set `true` to compile out TB/USB4 DMA buses
    disableBluetooth     = true;
    randomizeMac         = true;               # Randomize Wi-Fi probe/assoc MAC (`wpa_supplicant`) & Ethernet MAC (`udev` link policy)
    blockVmLanEgress     = true;               # Drop Guest VM (UIDs 10000..20699) egress to RFC1918/link-local LAN (`10/8`, `172.16/12`, `192.168/16`, `169.254/16`) while keeping internet, loopback `dnscrypt-proxy`, and explicit `kikko-lan` ports working
    enableClassicIfnames = true;
    enableNftIncludes    = false;
    strictOvercommit     = false;
    # Static per-VM hypervisor UIDs (`<vmUserPrefix><uid>`, default `kikko-vm-<uid>`: 10000..19999 Sandbox, 20000..20699 App VMs).
    # Enabled by default for kernel DAC isolation between Host desktop, App VMs, and Sandboxes.
    isolateVmUids        = true;
    fileMax              = 2097152;
    sysrqMask            = 0;
    swappiness           = 100;
  };

  # 2b. Host PAM Stack & OpenSSH `UsePAM` Policy
  #     (`sshd-sftp.service` always runs `UsePAM no`; set `sshUsePam = true` only when you need
  #      headless `pam_systemd.so` `/run/user/<uid>` session activation, `pam_faillock`, or `pam_u2f` over SSH.)
  pam = {
    sshUsePam           = false;   # false = Voidvault `UsePAM no` in `/etc/ssh/sshd_config` (+ automatic NixOS `SetEnv PATH`); true = `UsePAM yes`
    denyRootConsole     = true;    # Enforce `/etc/securetty` (`pam_securetty.so noconsole`) + `/etc/security/access.conf` (`pam_access.so`)
    wheelOnlySu         = true;    # Restrict `su` strictly to `:wheel` (`pam_wheel.so`)
    faillockEnable      = true;    # Lock out consecutive failed logins via `pam_faillock.so` (`/etc/security/faillock.conf`)
    faillockDeny        = 5;       # Lock account after 5 failed attempts within `faillockIntervalSec`
    faillockIntervalSec = 900;     # 15-minute failure counting window
    faillockUnlockSec   = 900;     # 15-minute automatic unlock (set `0` to require `sudo faillock --user <u > --reset`)
    failDelayMicros     = 2000000; # 2-second delay after failed password authentication (`pam_faildelay.so`)
    umask               = "0027";     # Default session file-creation mask (`pam_umask.so` & `/etc/login.defs`)
    u2fEnable           = false;      # Enable hardware FIDO2/U2F token PAM auth (`pam_u2f.so`) on Host `login` / `sudo` / `hyprlock`
    u2fControl          = "required"; # "required" (2FA: password + FIDO2 touch) or "sufficient" (touch-only)
    passwordHash        = "yescrypt"; # `/etc/pam.d/passwd` & `/etc/login.defs` algorithm: "yescrypt" (default) | "sha512"
    passwordRounds      = null;       # Optional cost/rounds (`1..11` for yescrypt, `5000..10000000` for sha512, e.g. 700000)
    passwordMaxDays     = 99999;      # Maximum password age (`99999` = never expire by default)
    passwordMinDays     = 0;          # Minimum days between password changes (`PASS_MIN_DAYS`)
    passwordWarnAge     = 7;          # Days before expiry to warn (`PASS_WARN_AGE`)
    pwqualityEnable     = false;      # Opt-in `pam_pwquality.so` password length/entropy rules (`/etc/security/pwquality.conf`)
    pwquality = {
      minlen         = 14;            # Minimum password length
      minclass       = 3;             # Minimum character classes (0..4: lower/upper/digit/other)
      dcredit        = 0;             # Digit credit (< 0 requires at least |n| digits)
      ucredit        = 0;             # Uppercase credit
      lcredit        = 0;             # Lowercase credit
      ocredit        = 0;             # Symbol/other credit
      maxrepeat      = 3;             # Max consecutive identical characters (0 = disabled)
      difok          = 4;             # Min characters differing from previous password
      retry          = 3;             # Prompts before failing `passwd`
      enforceForRoot = true;          # Apply complexity policy to `root` password changes too
    };
  };

  # 2c. Physical / Emulated UART Serial Console Policy (Host and/or Guest VMs, or Neither)
  #     - `host = true`   : Enables GRUB2 `serial`, Host kernel `console=ttyS0,115200n8`, and `serial-getty@ttyS0`
  #     - `guests = true` : Enables emulated `ttyS0` UART (`ai-vm-ctl logs` + `serial-getty@ttyS0`) across Guest/App VMs
  #                         (overridable per-VM via `serialConsole = false` or `vmLib.mixins.{serialConsole,noSerialConsole}`;
  #                          VirtIO `hvc0`/`hvc1` `vmshell` consoles remain available even when `guests = false`.)
  serialConsole = {
    host     = false;
    guests   = true;
    hostPort = "ttyS0";
    hostBaud = 115200;
    hostUnit = 0;
  };

  # 2d. Opt-In Multilingual Desktop & Guest VM Language Support (Fonts, UTF-8 Locales, Wayland Fcitx5 IME & Spellcheck)
  #     Disabled by default to keep base closures lean; set `i18n = true;` to enable all packs,
  #     or toggle `enable = true`, `inputMethod = true`, and individual `packs.*` flags below.
  i18n = {
    enable      = false; # Install multilingual fonts, fontconfig fallbacks, glibc UTF-8 locales & Office Hunspell dicts
    inputMethod = false; # Run Host Hyprland Wayland `fcitx5` (`waylandFrontend = true`, `Ctrl+Space` toggle, proxied to Guest `waypipe` apps)
    packs = {
      cjk            = false; # Chinese (Simplified & Traditional), Japanese, Korean (Noto CJK, Sarasa Mono, Pinyin/Rime/Chewing, Mozc, Hangul)
      southeastAsian = false; # Thai, Burmese (Myanmar), Lao, Vietnamese, Bahasa Indonesia (Noto, Padauk, Unikey/Bamboo, m17n)
      tibetan        = false; # Tibetan (Noto Serif Tibetan, Tibetan Machine Uni, m17n Wylie/EWTS)
      southAsian     = false; # Hindi, Bengali/Bangla, Marathi, Sinhala, Tamil, Gujarati, Urdu, Kannada, Malayalam, Punjabi, Kashmiri, Nepali (Noto, Lohit, LKLUG, OpenBangla, m17n)
      hebrew         = false; # Hebrew RTL (Noto Hebrew, Culmus, XKB `il`, m17n, Hunspell `he_IL`)
      arabic         = false; # Arabic RTL (Noto Arabic/Nastaliq, Amiri, Scheherazade New, Vazir, XKB `ara`, m17n)
      russian        = false; # Russian Cyrillic (JetBrains Mono, IBM Plex, Noto, DejaVu, XKB `ru`, m17n, Hunspell `ru_RU`)
    };
    # Optional extra Fcitx5 input methods pre-populated in the default profile alongside `keyboard-<xkbLayout>`:
    # e.g. [ "mozc" "pinyin" "hangul" "bamboo" "openbangla" "keyboard-ru" "keyboard-il" "keyboard-ara" ]
    extraInputMethods = [];
  };

  # 3. Host Hypervisor Customization (Minimal Hyprland Desktop, Lean Default Footprint)
  #    Editors, LSP servers, and language toolchains are omitted from the Host by default
  #    for Qubes-style compartmentalization (not forbidden — add any Host package via `extraPackages`).
  #    For a stripped-down headless/TTY-only deployment, set `minimal = true`
  #    (or append `// vmLib.hostPresets.minimal` / `// vmLib.hostPresets.hypervisor` to this file).
  host = vmLib.defineHost {
    kernel            = "hardened-lts"; # "hardened-lts" (strict default) | "balanced" (KSPP + ftrace/kprobes/webcams) | "6.18" (stock cache.nixos.org LTS)
    kernelToolchain   = "gcc";          # "gcc" (default, max out-of-tree kmod compat) | "clang-cfi" (LLVM Clang + LLD + ThinLTO + CONFIG_CFI_CLANG KCFI)
    memoryAllocator   = "graphene-hardened-light"; # Host glibc allocator: "graphene-hardened-light" (default) | "graphene-hardened" | "scudo" | "libc"
    minimal           = false;          # `true` omits Hyprland, XWayland, PipeWire, seatd, fcitx5, extra shells, and desktop UX (also permits `vms = {}`)
    extraShells       = [];             # Opt-in extra interactive Host shells (`"nushell"`, `"elvish"`); `bash` + `fish` ship by default
    enableXwayland    = true;           # Set `false` for a pure-Wayland Host with zero X11 compatibility bridge (ignored when `minimal = true`)
    windowsKvm        = false;          # Set `true` to enable `kikko-win-vm` (licensed Windows 10/11 KVM + OVMF SecureBoot + swtpm TPM 2.0 + virtio-win.iso + loopback FreeRDP)
    disableSmt        = false;          # Opt-in SMT/Hyper-Threading disable (`nosmt=force`, `mds=full,nosmt`, `tsx_async_abort=full,nosmt`, `l1tf=full,force`)
    enableWebcam      = false;          # Opt-in Host USB UVC webcam (`MEDIA_SUPPORT`/`uvcvideo`) on `strict-hardened` without switching to `"balanced"`
    enableIntelMei    = false;          # Opt-in Intel Management Engine Interface (`INTEL_MEI`/`INTEL_MEI_ME`) for `fwupd` CSME updates & Intel 11th-15th gen S0ix residency
    enableKernelRust  = false;          # Opt-in Rust-in-kernel (`CONFIG_RUST=y`, unblocking `DRM_PANIC_SCREEN_QR_CODE`/`DRM_NOVA`/`NOVA_CORE`); default `false` omits rustc/bindgen from kernel builds
    usbGuard = {
      enable               = false;     # Opt-in Polkit-free USBGuard Host USB authorization daemon (`services.usbguard`, `dbus.enable = false`)
      presentDevicePolicy  = "allow";   # Boot-time policy for already-attached USB devices: "allow" | "block" | "reject" | "keep" | "apply-policy"
      implicitPolicyTarget = "block";   # Hotplug default for unrecognized USB devices: "block" | "reject" | "allow"
      rules                = "";        # Optional explicit USBGuard allow/block rules (`/etc/usbguard/rules.conf`)
    };
    dnscryptCache     = false;          # Opt-in in-memory DNS cache in `dnscrypt-proxy` (`false` = paranoid default)
    dnscryptForceTcp  = true;           # Force TCP for DNSCrypt/DoH upstream queries (`true` = paranoid default; `false` allows lower-latency UDP DNSCrypt)
    gpu = {
      driver                = "auto";   # "auto" | "modesetting" | "intel" | "amd" | "nvidia" | "nvidia-open" | "none"
      hardwareVideoAccel    = true;     # Wire VA-API / Intel media driver (`intel-media-driver`, `vpl-gpu-rt`) / AMD Mesa VA-API / Nvidia VA-API
      nvidiaPackage         = "stable"; # "stable" | "beta" | "production" (resolved under `boot.kernelPackages.nvidiaPackages`)
      nvidiaSettings        = false;    # X11 `nvidia-settings` GUI (default false on Wayland)
      nvidiaPowerManagement = false;    # Nvidia suspend/resume VRAM preservation
      prime = {
        enable      = false;
        mode        = "offload";        # "offload" | "sync" | "reverse-sync"
        nvidiaBusId = "";               # e.g. "PCI:1:0:0"
        intelBusId  = "";               # e.g. "PCI:0:2:0"
        amdgpuBusId = "";               # e.g. "PCI:5:0:0"
      };
    };
    kernelPatches     = [];
    extraKernelParams = [];
    extraSysctl       = {};
    extraPackages     = [];
    packagePatches    = {};
    provision         = [];
    env               = {};
    shellAliases      = {};
    bootScript        = "";
    userInitScript    = "";
  };

  # 4. `./rootfs` Rootfs Overlay Tree (`rsync -rlptDc` into `/` during NixOS activation)
  rootfs = {
    enable       = true;
    source       = ./rootfs;
    targets      = [ "host" ]; # Set `[ "host" "all-vms" ]`, `[ "sandbox.alpha" ]`, or `[ "systems" ]`
    rsyncFlags   = [ "-rlptDc" ];
    autoPatchelf = false;
    compileScdoc = true;
    build        = null;
    routes       = {};
  };

  inherit vmTemplate;

  # 5. Compartmentalized Desktop GUI App VMs (Wayland-Forwarded to Host Hyprland)
  #    Launch from Host via `kikko-app firefox`, `kikko-app libreoffice`, or Fuzzel (`Super+Space`).
  #    Optional App VMs (uncomment as needed):
  #      antigravity = guests.app-antigravity; # Google Antigravity Agentic IDE (requires `system.allowUnfree = true;`)
  #      obs         = guests.app-obs;         # OBS Studio + wlrobs/websocket + mediated audioMic
  #      kdenlive    = guests.app-kdenlive;    # Offline Kdenlive non-linear video editor + audio
  #      localsend   = guests.app-localsend;   # Isolated LAN LocalSend file drop (port 53317)
  #      syncthing   = guests.app-syncthing;   # Isolated P2P Syncthing daemon (127.0.0.1:8384)
  #      filen       = guests.app-filen;       # Isolated Filen E2EE cloud drive client
  #      obsidian    = guests.app-obsidian;    # Offline Obsidian Markdown vault
  #      pinta       = guests.app-pinta;       # Offline Pinta raster editor
  #      signal      = guests.app-signal;      # Signal Desktop messenger (explicit clipboard)
  appVms = {
    firefox     = guests.app-firefox;
    libreoffice = guests.app-libreoffice;
  };

  # 6. Polyglot Development & AI Coding Agent Sandbox VMs (`vms = { <name> = <spec>; }`)
  #    - `./guests/` provides self-contained Guest VM definitions (`guests.<name>`) and
  #      ready-made fleet presets (`guests.presets.<name>`).
  #    - Modeling `vms` as an unordered Nix attribute set (`attrsOf`) pins each VM's
  #      persistent disk (`/var/lib/ai-vms/<name>`), workspace (`/home/dev/workspaces/<name>`),
  #      systemd unit (`ai-vm@<name>.service`), guest hostname, and CLI target (`vmshell <name>`)
  #      directly to its explicit name.
  #    - Passing a list of sub-names (e.g. `sandbox = guests.sandbox [ "work" "agent" ];`) or
  #      nested attributes (`sandbox.work = ...; sandbox.agent = ...;`) expands under that key's
  #      dotted namespace (`sandbox.work`, `sandbox.agent`), so adding, removing, or customizing
  #      VMs never shifts another VM's disk or workspace.
  #
  #    Examples:
  #      vms = guests.presets.classic;             # { sandbox = guests.sandbox [ "alpha" .. "juliet" ]; }
  #      vms = guests.presets.lazy;                # { sandbox = guests.windows-gui [ "work" "agent" "scratch" ]; }
  #      vms = guests.presets.solo;                # { main = guests.sandbox; }
  #      vms = guests.presets.specialist;          # { systems = guests.systems [ "alpha" "bravo" ]; ... }
  #      vms = {
  #        sandbox = guests.sandbox vmTemplate [ "work" "agent" ]; # -> sandbox.work, sandbox.agent (1 SquashFS)
  #        clj     = guests.clojure;                               # -> Carp, ClojureDart, let-go, Clojure, CLJS
  #        web     = guests.webdev;                                # -> 23 vendored templates in /usr/share/kikko/templates/webdev
  #        sec     = guests.pentest;                               # -> VM-isolated DefCon pentesting & RE lab
  #        ai      = guests.ai;                                    # -> PyTorch, OpenCV, Gymnasium, ONNX, Ollama, llama.cpp
  #        robo    = guests.robotics;                              # -> MuJoCo, PyBullet, Eigen, PCL, URDF, Zenoh, MAVLink
  #        embed   = guests.embedded;                              # -> OpenOCD, probe-rs, esptool, picotool, Zephyr west, AVR/ARM/RISC-V
  #        dba     = guests.dba;                                   # -> PostgreSQL, MariaDB, Valkey, DuckDB, ClickHouse, usql, dbmate
  #        wine    = guests.wine-app;                              # -> Win32/.NET bottle (`wine-install`, ClearType, Audio)
  #        ux      = guests.ux-wine;                               # -> `guests.wine-app` + `domains.ux` (Lighthouse, Inkscape, FreeRDP)
  #        remote  = guests.remote;                                # -> Userspace Tailscale, Syncthing, LocalSend, Filen
  #        win     = guests.windows-dev;                           # -> MinGW + MSVC cargo-xwin + Wine Wayland
  #      };
  defaultVm = guests.sandbox;

  # Default single lean Sandbox VM (`vmshell sandbox`). Scale out anytime with
  # `sandbox = guests.sandbox [ "alpha" "bravo" ... ];` or `vms = guests.presets.classic;`.
  vms = {
    sandbox = guests.sandbox;
  };
}
