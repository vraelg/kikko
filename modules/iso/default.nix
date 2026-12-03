# modules/iso/default.nix
/**
  Self-contained Kikko LiveUSB / LiveISO NixOS module (`packages.x86_64-linux.install-iso`
  and `packages.x86_64-linux.install-iso-offline`).

  Builds a bootable BIOS + UEFI NixOS installer image pre-loaded with `bcachefs` kernel
  and userspace tools, locked `disko`, `grub2` (`grub-mkpasswd-pbkdf2`), `kikko-install`,
  universal `caps:backspace` XKB console keymap, all locked `flake.lock` input trees, a
  staged `/root/kikko` + `/home/nixos/kikko` working copy of this repository, and—when
  `kikkoIsoArgs.bakeWorkstationStore` is `true`—the complete Host + Guest VM SquashFS
  workstation `/nix/store` closure for 100% air-gapped field installation.

  # Type

  ```nix
  NixOSModule
  ```

  # Inputs

  `kikkoVars`
  : Normalized Single Source of Truth configuration set from `flake.nix`.

  `kikkoIsoArgs`
  : Attribute set providing `repoSrc`, `diskoPkg`, `kikkoInstaller`,
    `flakeInputStorePaths`, `bakeWorkstationStore`, and `workstationSystem`.
*/
{ lib, pkgs, modulesPath, kikkoVars, kikkoIsoArgs, ... }:
let
  /**
    Store-baking mode for this LiveISO: `"none"` (slim network ISO), `"phase1"`
    (compact ~1 GiB offline Phase-1 base closure), or `"full"` (complete Host +
    Guest VM air-gapped workstation closure).

    # Type

    ```nix
    String
    ```
  */
  bakeMode =
    if kikkoIsoArgs ? bakeMode then kikkoIsoArgs.bakeMode
    else if (kikkoIsoArgs.bakeWorkstationStore or false) then "full"
    else "none";

  /**
    Whether this ISO embeds the full pre-built Kikko Host + Guest VM workstation
    store closure (`true` for `install-iso-offline` or when
    `bootstrap.bakeIsoWorkstationStore = true` in `kikko.nix`).

    # Type

    ```nix
    Bool
    ```
  */
  bakeWorkstationStore = bakeMode == "full";

  /**
    Whether this ISO embeds the compact Phase-1 encrypted minimal base closure
    (`install-iso-phase1` or `bootstrap.bakeIsoPhase1Store = true`), enabling
    100% offline Phase-1 installation without internet access.

    # Type

    ```nix
    Bool
    ```
  */
  bakePhase1Store = bakeMode == "phase1";

  /**
    Clean Kikko repository source tree staged onto `/etc/kikko-src` and copied
    into writable `/root/kikko` and `/home/nixos/kikko` directories at boot.

    # Type

    ```nix
    Path | Derivation
    ```
  */
  repoSrc = kikkoIsoArgs.repoSrc;

  /**
    Pinned `disko` CLI package from `flake.lock` (`inputs.disko.packages.${system}.disko`).

    # Type

    ```nix
    Derivation
    ```
  */
  diskoPkg = kikkoIsoArgs.diskoPkg;

  /**
    Pre-built `kikko-install` CLI derivation (`nix run .#install` equivalent on `$PATH`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoInstaller = kikkoIsoArgs.kikkoInstaller;

  /**
    Optional pre-built `kikko-kernel` advisor & binary-cache publisher CLI.

    # Type

    ```nix
    Derivation | null
    ```
  */
  kikkoKernelPkg = kikkoIsoArgs.kikkoKernelPkg or null;

  /**
    Optional pre-built `kikko-sync-bundle` air-gapped sneakernet update CLI.

    # Type

    ```nix
    Derivation | null
    ```
  */
  kikkoSyncBundlePkg = kikkoIsoArgs.kikkoSyncBundlePkg or null;

  /**
    Optional pre-built `kikko-hydrate` Phase-2 NVMe hydration CLI.

    # Type

    ```nix
    Derivation | null
    ```
  */
  kikkoHydratePkg = kikkoIsoArgs.kikkoHydratePkg or null;

  /**
    Store paths for every locked flake input in `flake.lock`, embedded into the ISO
    SquashFS so `nix eval --offline` and `nix build --offline` never touch GitHub.

    # Type

    ```nix
    [Path | Derivation]
    ```
  */
  flakeInputStorePaths = kikkoIsoArgs.flakeInputStorePaths or [];

  /**
    Evaluated NixOS workstation configuration whose `toplevel` and `diskoScript`
    closures are baked into `isoImage.storeContents` when `bakeWorkstationStore` is `true`.

    # Type

    ```nix
    AttrSet | null
    ```
  */
  workstationSystem = kikkoIsoArgs.workstationSystem or null;

  /**
    Evaluated Phase-1 minimal base NixOS configuration whose compact `toplevel`
    and `diskoScript` closures are baked into `isoImage.storeContents` when
    `bakePhase1Store` is `true` (`packages.x86_64-linux.install-iso-phase1`).

    # Type

    ```nix
    AttrSet | null
    ```
  */
  phase1System = kikkoIsoArgs.phase1System or null;

  /**
    Compact top-level NixOS assembly tools embedded in `install-iso-phase1` so
    editing `kikko.nix` (`grubPasswordHash`, `targetDisk`, `hostName`) or probing
    `hardware-configuration.nix` on an air-gapped target re-links Phase-1 `initrd`,
    `etc`, and `toplevel` completely offline without dragging Guest build tools.

    # Type

    ```nix
    [Derivation]
    ```
  */
  phase1OfflineRebuildTools = [
    pkgs.stdenvNoCC
    pkgs.perl
    pkgs.cpio
    pkgs.zstd
    pkgs.gzip
    pkgs.xz
    pkgs.kmod
    pkgs.jq
    pkgs.janet
    pkgs.gomplate
    pkgs.findutils
    pkgs.limine
    pkgs.microcode-intel
    pkgs.microcode-amd
    pkgs.sbctl
    pkgs.makeInitrdNGTool
    pkgs.switch-to-configuration-ng
  ];

  /**
    Full offline assembly tools embedded alongside `install-iso-offline` so
    re-linking the full Host + Guest VM SquashFS/EROFS + docs + Fennel Neovim
    workstation closure works 100% air-gapped.

    # Type

    ```nix
    [Derivation]
    ```
  */
  fullOfflineRebuildTools =
    phase1OfflineRebuildTools
    ++ [
      pkgs.stdenv
      pkgs.squashfsTools
      pkgs.erofs-utils
      pkgs.scdoc
      pkgs.lowdown
      pkgs.luaPackages.fennel
    ];

  /**
    Additional Nix store closures embedded into the LiveISO SquashFS (`isoImage.storeContents`).

    # Type

    ```nix
    [Path | Derivation]
    ```
  */
  extraIsoStoreContents =
    flakeInputStorePaths
    ++ [
      diskoPkg
      kikkoInstaller
    ]
    ++ lib.optionals (bakePhase1Store && phase1System != null) (
      [
        phase1System.config.system.build.toplevel
        phase1System.config.system.build.diskoScript
      ]
      ++ lib.optional (phase1System.config.system.build ? destroyFormatMount)
        phase1System.config.system.build.destroyFormatMount
      ++ phase1OfflineRebuildTools
    )
    ++ lib.optionals (bakeWorkstationStore && workstationSystem != null) (
      [
        workstationSystem.config.system.build.toplevel
        workstationSystem.config.system.build.diskoScript
      ]
      ++ lib.optional (workstationSystem.config.system.build ? destroyFormatMount)
        workstationSystem.config.system.build.destroyFormatMount
      ++ fullOfflineRebuildTools
    );
  isoZfsHostId = ((kikkoVars.storage or {}).zfs or {}).hostId or "8425e349";
in
{
  imports = [
    "${modulesPath}/installer/cd-dvd/installation-cd-minimal.nix"
  ];

  networking = {
    hostName = "kikko-installer";
    hostId   = if isoZfsHostId != null && isoZfsHostId != "" then isoZfsHostId else "8425e349";
  };

  image.baseName = lib.mkForce (
    if bakeWorkstationStore
    then "kikko-installer-offline"
    else if bakePhase1Store
    then "kikko-installer-phase1"
    else "kikko-installer"
  );

  isoImage = {
    volumeID =
      if bakeWorkstationStore
      then "KIKKO_OFFLINE_X86_64"
      else if bakePhase1Store
      then "KIKKO_PHASE1_X86_64"
      else "KIKKO_INSTALL_X86_64";
    squashfsCompression = "zstd -Xcompression-level 6";
    storeContents = extraIsoStoreContents;
  };

  # Pin LiveISO kernel to Linux 6.18 LTS (supports both out-of-tree bcachefs and OpenZFS 2.4)
  boot.kernelPackages = pkgs.linuxPackages_6_18 or pkgs.linuxPackages_6_12;
  boot.supportedFilesystems = {
    btrfs    = true;
    bcachefs = true;
    xfs      = true;
    vfat     = true;
    ext4     = true;
    zfs      = lib.mkForce true;
  };
  boot.zfs.forceImportRoot = false;
  boot.kernelModules = [ "btrfs" "bcachefs" ];

  # Enable flakes & nix-command natively on the LiveISO
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Mirror Kikko's universal Spleen + CapsLock->Backspace keymap right on the LiveISO
  time.timeZone = kikkoVars.timeZone or "America/New_York";
  i18n.defaultLocale = kikkoVars.locale or "en_US.UTF-8";
  services.xserver.xkb = {
    layout  = kikkoVars.xkbLayout or "us";
    variant = kikkoVars.xkbVariant or "";
    options = kikkoVars.xkbOptions or "caps:backspace";
  };
  console = {
    earlySetup = true;
    useXkbConfig = (kikkoVars.consoleKeyMap or null) == null;
    packages = [ pkgs.spleen ];
    font = "spleen-16x32";
  } // lib.optionalAttrs ((kikkoVars.consoleKeyMap or null) != null) {
    keyMap = kikkoVars.consoleKeyMap;
  };

  environment.systemPackages = with pkgs; [
    kikkoInstaller
    diskoPkg
    btrfs-progs
    bcachefs-tools
    grub2
    limine
    cryptsetup
    nvme-cli
    parted
    gptfdisk
    dosfstools
    e2fsprogs
    xfsprogs
    lvm2
    thin-provisioning-tools
    keyutils
    linuxquota
    iw
    curl
    tmux
    git
    vim
    janet
    jq
    rsync
    nixos-facter
    sbctl
    zfs
  ]
  ++ lib.optional (kikkoKernelPkg != null) kikkoKernelPkg
  ++ lib.optional (kikkoSyncBundlePkg != null) kikkoSyncBundlePkg
  ++ lib.optional (kikkoHydratePkg != null) kikkoHydratePkg;

  # Pristine read-only reference tree at /etc/kikko-src + writable working copies on boot
  environment.etc."kikko-src".source = repoSrc;
  environment.etc."kikko-iso-bake-mode".text = "${bakeMode}\n";

  system.activationScripts.kikkoStageLiveRepo = lib.stringAfter [ "users" ] ''
    for dest in /root/kikko /home/nixos/kikko; do
      parent="$(dirname "$dest")"
      if [ -d "$parent" ] && [ ! -e "$dest" ]; then
        cp -r "${repoSrc}" "$dest"
        chmod -R u+w "$dest"
        if [ "$dest" = "/home/nixos/kikko" ] && id -u nixos >/dev/null 2>&1; then
          chown -R nixos:users "$dest" || true
        fi
      fi
    done
  '';

  services.getty.helpLine = ''

    Kikko LiveUSB Installer (${
      if bakeWorkstationStore then "FULL AIR-GAPPED CLOSURE PRE-BAKED"
      else if bakePhase1Store then "OFFLINE PHASE-1 BASE CLOSURE PRE-BAKED (~1 GiB)"
      else "TWO-PHASE NETWORK-RESILIENT + BCACHEFS/ZFS/XFS/EXT4 READY"
    }):
      cd ~/kikko
      grub-mkpasswd-pbkdf2   # paste hash into system.grubPasswordHash in kikko.nix (when boot.loader = "grub")
      vim kikko.nix          # verify storage.targetDisk & system.cpuVendor${
        if bakeWorkstationStore then " (note: changing filesystem/loader/Kconfig requires rebuilding install-iso-offline)"
        else if bakePhase1Store then " (Phase 1 boots to encrypted NVMe offline; then run `${kikkoVars.privCmd or "sudo"} kikko-hydrate` for Phase 2)"
        else ""
      }
      sudo kikko-install${
        if bakeWorkstationStore then " --single-phase --offline"
        else if bakePhase1Store then " --phase1 --offline"
        else ""
      }
  '';
}
