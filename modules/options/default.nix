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
      enableWifi            = mkReadOnlyOpt types.bool "Whether Host Wi-Fi (`wpa_supplicant`, `iw`, wireless Kconfig/modules) is enabled.";
      airgap                = mkReadOnlyOpt types.bool "Whether the Host operates in permanently air-gapped mode (loopback-only nftables output, no dhcpcd/chrony/dnscrypt/Wi-Fi, `nix.settings.substitute = false`).";
      allowPrebuiltBinaries = mkReadOnlyOpt types.bool "Whether prebuilt release overlay binaries (`ante`, `kwt`, `comview`, `clj-pulse`, `zigdoc`, `let-go`) are allowed (`false` builds all open-source tools from source and omits closed-source `ante`).";
      enableClassicIfnames  = mkReadOnlyOpt types.bool "Whether classic `eth0`/`wlan0` interface names are used.";
      enableNftIncludes     = mkReadOnlyOpt types.bool "Whether dynamic `/etc/nftables/includes/*` globs are enabled.";
      strictOvercommit      = mkReadOnlyOpt types.bool "Whether `vm.overcommit_memory = 2` is enforced.";
      isolateVmUids         = mkReadOnlyOpt types.bool "Whether each Sandbox and App VM runs under a dedicated deterministic static system UID (`kikko-vm-<uid>`).";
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
        "Complete `gomplate` JSON context passed to `./resources/etc` (`renderedEtcDir`).";
      mkDotfilesGomplateContext = mkReadOnlyOpt types.raw
        "Constructor returning the complete `gomplate` JSON context for `./resources/dotfiles`.";
      mkDocsGomplateContext = mkReadOnlyOpt types.raw
        "Constructor returning the complete `gomplate` JSON context for `./resources/docs`.";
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
        "Idempotent `bcachefs` CoW/hardlink isolated store closure staging helper (`kikko-prepare-vm-closure`).";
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
        "Constructor for the shared Host/Guest CLI & scripting quartet package list.";
      commonPackages = mkReadOnlyOpt (types.listOf types.package)
        "Shared Host/Guest CLI & scripting quartet packages resolved against Host `pkgs`.";
      minimalHostPackages = mkReadOnlyOpt (types.listOf types.package)
        "Stripped-down minimal Host CLI package set active when `host.minimal = true`.";
      hostFhsBinFarm = mkReadOnlyOpt types.package
        "Immutable `/bin` and `/usr/bin` symlink farm derivation synced onto the FUSE-free Host.";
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
