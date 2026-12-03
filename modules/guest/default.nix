# modules/guest/default.nix
# =============================================================================
# Kikko Sandbox Guest VM Synthesis Engine (`mkGuestVmProfile` & `uniqueVmProfiles`)
# =============================================================================
/**
  Kikko Sandbox Guest VM synthesis orchestrator (`mkGuestVmProfile`) and
  content-addressed SquashFS/EROFS deduplication map (`uniqueVmProfiles`),
  composing `./editors.nix`, `./toolchains.nix`, and `./brokers.nix` while
  enabling `services.envfs` for dynamic `/bin` & `/usr/bin` FHS compatibility.

  Exports `config.kikko.guest` (`options.kikko.guest`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ config, pkgs, lib, modulesPath, kikkoVars, hjem, ... }:

let
  basePkgs = pkgs;

  inherit (kikkoVars)
    adminUser
    devUser
    useDoas
    vmLib;

  inherit (config.kikko.kernel)
    resolveGuestKernelForSpec;

  inherit (config.kikko.host)
    normalizedVms
    vmRangeLabel
    resolvePackageListFor
    mkRootfsSyncBundle
    mkRenderedDotfilesDir
    mkKikkoDocsBundle
    mkHjemUserConfig
    commonUserXdgTmpfilesRules
    mkCommonPackages
    commonPackages
    mkGuestMinimalPackages
    mkGuestDevPackages
    commonMonochromeCliEnv
    i18nLocales
    i18nFontconfigDefaults
    mkI18nFonts
    mkI18nHunspellDicts;

  editorsLib = import ./editors.nix {
    inherit basePkgs lib mkRenderedDotfilesDir;
  };

  toolchainsLib = import ./toolchains.nix {
    inherit basePkgs lib kikkoVars;
  };

  brokersLib = import ./brokers.nix {
    inherit basePkgs lib vmLib devUser vmRangeLabel;
  };

  inherit (editorsLib)
    mkNvimPluginPack
    nvimPluginPack
    mkCompiledNvimConfig
    mkCompiledNvimConfigForVm
    mkRenderedHelixConfigForVm;

  inherit (toolchainsLib)
    hasPkg
    mkGuestToolchainPackages;

  inherit (brokersLib)
    mkGuestWinePkg
    guestWinePkg
    guiHeadlessShotCli
    mkGuestBrokersAndGui;

  baseGuestWinePkg       = guestWinePkg;
  baseNvimPluginPack     = nvimPluginPack;
  baseNvimPluginPackNoTs = mkNvimPluginPack { pkgsSet = basePkgs; enableTreesitter = false; };

  /**
    Synthesize a complete NixOS Guest VM closure and read-only SquashFS/EROFS
    `/nix/store` image (`guestToplevel`, `guestKernel`, `guestInitrd`,
    `guestClosureInfo`, `guestStoreImg`, and `guestDocsBundle`) from a normalized
    `vmSpec`.

    # Type

    ```nix
    AttrSet -> {
      guestConfig :: AttrSet,
      guestToplevel :: Derivation,
      guestKernel :: String,
      guestInitrd :: String,
      guestClosureInfo :: Derivation,
      guestStoreImg :: Derivation,
      guestDocsBundle :: Derivation,
    }
    ```
  */
  mkGuestVmProfile = vmSpec:
    let
      rawPackagePatches = vmSpec.packagePatches or {};
      hasPackagePatches = rawPackagePatches != {};
      pkgs =
        if hasPackagePatches then
          basePkgs.extend (vmLib.mkPackagePatchesOverlay rawPackagePatches)
        else
          basePkgs;
      isAppVm              = (vmSpec.isAppVm or false) || ((vmSpec.appCommand or "") != "");
      appCommand           = vmSpec.appCommand or "";
      # Compartmentalized App VMs (`isAppVm = true`) strip developer compilers,
      # debuggers, C headers, cross-compilers, LSPs, Neovim, Helix, AI agents,
      # nix-ld, envfs, gnupg-agent, and extra shells so browser/messenger VMs
      # remain lean while preserving explicit `domains.*` and `extraPackages`.
      languages            = if isAppVm then lib.mapAttrs (_: _: false) vmSpec.languages else vmSpec.languages;
      enableTreesitter     = (!isAppVm) && (vmSpec.lsp.treesitter or true);
      guestWinePkg = if hasPackagePatches then (mkGuestWinePkg pkgs) else baseGuestWinePkg;
      nvimPluginPack =
        if isAppVm || !enableTreesitter then
          (if hasPackagePatches then mkNvimPluginPack { pkgsSet = pkgs; enableTreesitter = false; } else baseNvimPluginPackNoTs)
        else
          mkNvimPluginPack {
            pkgsSet          = pkgs;
            enableTreesitter = true;
            vmLanguages      = languages;
          };
      profileCommonPackages =
        if isAppVm then
          mkGuestMinimalPackages pkgs
        else
          mkGuestDevPackages {
            pkgsSet     = pkgs;
            vmLanguages = languages;
            vmGitPager  = vmSpec.gitPager or null;
          };
      domains              = vmSpec.domains or vmLib.mkAllFalseDomains;
      remoteDomains        = domains.remote or {
        filen     = false;
        localsend = false;
        syncthing = false;
        tailscale = false;
      };
      lsp                  = if isAppVm then vmSpec.lsp // { enable = false; treesitter = false; } else vmSpec.lsp;
      helix                = vmSpec.helix or { enable = false; vimMode = false; };
      enableHelix          = !isAppVm && (helix.enable or false);
      aiCfg                = vmSpec.ai or { gemini = true; ante = false; };
      allowPrebuiltBinaries = kikkoVars.allowPrebuiltBinaries or false;
      gui                  = vmSpec.gui;
      guiAccel             = gui.accel or "waypipe";
      audioCfg             = vmSpec.audio or { enable = false; mic = false; };
      fido2Cfg             = vmSpec.fido2 or { enable = false; confirmTouch = true; };
      brokerCfg            = vmSpec.broker or { openUrls = true; clipboard = true; };
      storeBackend         = vmSpec.storeBackend or "squashfs";
      isCrosvmGpu          = (gui.enable or true) && guiAccel == "crosvm-gpu";
      enableGuestAudio     = audioCfg.enable or false;
      enableGuestFido2     = fido2Cfg.enable or false;
      enableGuestOpenUrls  = brokerCfg.openUrls or true;
      enableGuestClipboard = brokerCfg.clipboard or true;
      cross                = if isAppVm then vmSpec.cross // { enable = false; } else vmSpec.cross;
      vmSwapFileGiB        = vmSpec.swapFileGiB;
      vmDiskSizeMiB        = vmSpec.diskSizeGiB * 1024;
      profileTag           = "guest-${vmSpec.profileKey}";

      guestRootfsBundle = mkRootfsSyncBundle {
        targetLabel      = profileTag;
        targetTags       = lib.unique [ "all-vms" "vms" "all" vmSpec.id (vmSpec.groupKey or vmSpec.id) vmSpec.name ];
        directives       = vmSpec.provision or [];
        vmRootfsOverride = vmSpec.rootfs or null;
      };

      guestKernelSpec = vmSpec.kernel or "hardened-lts";
      guestKernelPackages =
        if lib.isFunction guestKernelSpec then
          guestKernelSpec pkgs
        else
          resolveGuestKernelForSpec vmSpec;
      guestKernelPatches = vmLib.normalizeKernelPatches (vmSpec.kernelPatches or []);
      isEphemeral        = vmSpec.ephemeral or false;
      isStrictGuest      = isAppVm || (vmSpec.strictGuestKernel or false);
      isReHardwareGuest  = guestKernelSpec == "re-hardware" || guestKernelSpec == "hardened-lts-guest-re-hardware";
      resolvedGuestMachineId =
        let m = kikkoVars.machineId or null; in
        if m == "whonix" then "b08dfa6083e7567a1921a715000001fb"
        else m;
      isHardenedGuestKernel =
        guestKernelSpec == "hardened-lts"
        || guestKernelSpec == "hardened-lts-guest"
        || guestKernelSpec == "hardened-lts-guest-can"
        || guestKernelSpec == "hardened-lts-guest-gpu"
        || guestKernelSpec == "hardened"
        || guestKernelSpec == "linux-hardened";

      guestExtraPackages = resolvePackageListFor pkgs (vmSpec.extraPackages or []);
      guestExtraShares   = vmSpec.extraShares or [];
      matchingProfileVms = builtins.filter (v: v.profileKey == vmSpec.profileKey) normalizedVms;
      enabledProfileLangs = builtins.attrNames (lib.filterAttrs (_k: v: v == true) languages);
      enabledProfileDomains =
        (builtins.attrNames (lib.filterAttrs (k: v: k != "remote" && v == true) domains))
        ++ (map (r: "remote.${r}") (builtins.attrNames (lib.filterAttrs (_k: v: v == true) remoteDomains)));
      enabledProfileLsps =
        if (lsp.enable or false) then
          map (k:
            let
              fam  = vmLib.lspProviderFamilyOf.${k} or k;
              prov = (lsp.providers or {}).${fam} or null;
            in
            if prov != null then "${k} (${prov})" else k
          ) (builtins.attrNames (
            lib.filterAttrs (k: v: v == true && ((languages.${k} or false) || (k == "css" && ((languages.javascript or false) || (languages.html or false))))) (lsp.servers or {})
          ))
        else
          [];
      enabledProfileCross =
        if (cross.enable or false) then
          builtins.attrNames (lib.filterAttrs (_k: v: v == true) (cross.targets or {}))
        else
          [];

      guestDocsBundle = mkKikkoDocsBundle {
        isHost = false;
        inherit profileTag;
        guestProfile = {
          inherit (vmSpec) profileKey diskSizeGiB swapFileGiB workspaceQuotaGiB;
          roleName = vmSpec.name or "sandbox";
          kernel = if builtins.isString guestKernelSpec then guestKernelSpec else "custom-kernel";
          matchingVmIdsCsv =
            if matchingProfileVms == [] then vmSpec.id
            else lib.concatStringsSep ", " (map (v: v.id) matchingProfileVms);
          networkModesCsv =
            if matchingProfileVms == [] then (vmSpec.network.mode or "passt")
            else lib.concatStringsSep ", " (lib.unique (map (v: v.network.mode or "passt") matchingProfileVms));
          guiEnable = gui.enable or true;
          windowsGui = gui.windows.enable or false;
          headlessShot = gui.headlessShot or true;
          crossEnable = cross.enable or false;
          enabledLanguagesCsv =
            if enabledProfileLangs == [] then "(none)" else lib.concatStringsSep ", " enabledProfileLangs;
          enabledDomainsCsv =
            if enabledProfileDomains == [] then "(none)" else lib.concatStringsSep ", " enabledProfileDomains;
          enabledLspServersCsv =
            if enabledProfileLsps == [] then "(LSP disabled or no language servers enabled)"
            else lib.concatStringsSep ", " enabledProfileLsps;
          enabledCrossTargetsCsv =
            if enabledProfileCross == [] then "(cross-compilation disabled)"
            else lib.concatStringsSep ", " enabledProfileCross;
          extraShares = map (
            s: "${s.hostPath} -> ${s.guestMountPoint} (${if (s.readOnly or true) then "ro" else "rw"})"
          ) guestExtraShares;
        };
      };

      guestHjemUserConfig = mkHjemUserConfig {
        isHost        = false;
        isDesktopUser = false;
        inherit isAppVm;
        pkgsSet       = pkgs;
        inherit profileTag;
        nvimPluginPack       = if isAppVm then null else nvimPluginPack;
        mkCompiledNvimConfig =
          if isAppVm then null
          else (args: mkCompiledNvimConfig (args // { pkgsSet = pkgs; }));
        vmLanguages = languages;
        vmLsp       = lsp;
        vmHelix     = helix // { enable = enableHelix; };
        vmGui       = gui;
        vmCross     = cross;
        vmGitPager  = vmSpec.gitPager or null;
      };

      guestCliCompletions = pkgs.runCommand "kikko-guest-cli-completions-${profileTag}" {} ''
        mkdir -p "$out/share/bash-completion/completions" "$out/share/fish/vendor_completions.d"

        cat > "$out/share/bash-completion/completions/kikko-docs" <<'EOF'
_kikko_docs_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "index README AGENTS vm-profiles languages-and-editor nix-and-hjem cross-compilation agentic-workflow lib guests modules --html --list --help" -- "$cur"))
}
complete -F _kikko_docs_complete kikko-docs
EOF
        cat > "$out/share/bash-completion/completions/kwt" <<'EOF'
_kwt_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "new list ls switch rm prune status --help" -- "$cur"))
}
complete -F _kwt_complete kwt
EOF

        cat > "$out/share/fish/vendor_completions.d/kikko-docs.fish" <<'EOF'
complete -c kikko-docs -f
complete -c kikko-docs -l html       -d "Browse static monochrome HTML handbook in chawan"
complete -c kikko-docs -s l -l list  -d "List installed offline documentation paths"
complete -c kikko-docs -s h -l help  -d "Show kikko-docs usage"
complete -c kikko-docs -a "index README AGENTS vm-profiles languages-and-editor nix-and-hjem cross-compilation agentic-workflow lib guests modules" -d "Offline manual section"
EOF
        cat > "$out/share/fish/vendor_completions.d/kwt.fish" <<'EOF'
complete -c kwt -f
complete -c kwt -n "__fish_use_subcommand" -a new    -d "Create an isolated Git worktree"
complete -c kwt -n "__fish_use_subcommand" -a list   -d "List active Git worktrees"
complete -c kwt -n "__fish_use_subcommand" -a switch -d "Switch into a Git worktree"
complete -c kwt -n "__fish_use_subcommand" -a rm     -d "Remove a Git worktree"
complete -c kwt -n "__fish_use_subcommand" -a prune  -d "Prune stale Git worktree metadata"
complete -c kwt -s h -l help                         -d "Show kwt usage"
EOF
        cat > "$out/share/fish/vendor_completions.d/herdr.fish" <<'EOF'
complete -c herdr -f
complete -c herdr -s h -l help -d "Show herdr AI coding session multiplexer usage"
EOF
        cat > "$out/share/fish/vendor_completions.d/ante.fish" <<'EOF'
complete -c ante -f
complete -c ante -s h -l help -d "Show ante terminal AI coding harness usage"
EOF
      '';

      toolchains = mkGuestToolchainPackages {
        inherit
          pkgs
          languages
          lsp
          domains
          remoteDomains
          cross
          gui
          enableHelix
          aiCfg
          isAppVm
          mkI18nHunspellDicts;
        vmGitPager = vmSpec.gitPager or null;
      };

      brokersAndGui = mkGuestBrokersAndGui {
        inherit
          pkgs
          vmSpec
          guestWinePkg
          guestExtraPackages
          gui
          cross
          domains
          remoteDomains
          isCrosvmGpu
          isAppVm
          appCommand
          enableGuestAudio
          enableGuestFido2
          enableGuestOpenUrls
          enableGuestClipboard;
      };

      inherit (toolchains)
        enableCrossElfBinfmt
        enableCrossMingw
        guestDevPackages
        guestLspPackages
        guestDomainPackages
        guestCrossToolchainPackages;

      inherit (brokersAndGui)
        enableGuestWine
        enableGuestWineBinfmt
        hasLocalBrowser
        guestGuiAndBrokerPackages;

      webdevTemplateTmpfilesRules = lib.optionals (domains.webdev or false) [
        "d /usr/share 0755 root root - -"
        "L+ /usr/share/kikko - - - - /run/current-system/sw/share/kikko"
      ];

      helixSteelPluginsPkg = pkgs.helixSteelPlugins;
      helixSteelCogNames   = helixSteelPluginsPkg.cogNames or [];
      helixSteelDylibNames = helixSteelPluginsPkg.dylibNames or [];

      helixSteelTmpfilesRules = lib.optionals enableHelix (
        [
          "d /home/${devUser}/.local 0755 ${devUser} users - -"
          "d /home/${devUser}/.local/share 0755 ${devUser} users - -"
          "d /home/${devUser}/.local/share/steel 0755 ${devUser} users - -"
          "d /home/${devUser}/.local/share/steel/cogs 0755 ${devUser} users - -"
          "d /home/${devUser}/.local/share/steel/native 0755 ${devUser} users - -"
          "d /home/${devUser}/.config/helix/steel 0755 ${devUser} users - -"
          "d /home/${devUser}/.config/helix/steel/plugins 0755 ${devUser} users - -"
        ]
        ++ map (cog: "L+ /home/${devUser}/.local/share/steel/cogs/${cog} - - - - ${helixSteelPluginsPkg}/cogs/${cog}") helixSteelCogNames
        ++ map (dylib: "L+ /home/${devUser}/.local/share/steel/native/${dylib} - - - - ${helixSteelPluginsPkg}/native/${dylib}") helixSteelDylibNames
      );

      isCloudHypervisor   = (vmSpec.hypervisor or "qemu-kvm") == "cloud-hypervisor";
      isCrosvm            = (vmSpec.hypervisor or "qemu-kvm") == "crosvm";
      # Default Guest VMs use sandboxed `virtiofs` (`workspaceBackend = "virtiofs"`) for
      # high-throughput POSIX workspace sharing; QEMU VMs may opt into legacy in-process
      # `virtio-9p` via `vmLib.mixins.ninepWorkspace` (CH/crosvm always require `virtiofs`).
      isVirtioFsGuest     = (vmSpec.workspaceBackend or "virtiofs") == "virtiofs" || isCloudHypervisor || isCrosvm;
      needsVirtioFsInitrd = isVirtioFsGuest || storeBackend == "hardlink-virtiofs";

      guestNixos = pkgs.nixos ({ config, lib, pkgs, ... }: {
        imports = [
          "${modulesPath}/virtualisation/qemu-vm.nix"
          hjem.nixosModules.default
        ];

        security.polkit.enable = lib.mkForce false;
        assertions = [
          {
            assertion = !config.security.polkit.enable;
            message = "Polkit is strictly forbidden inside guestNixos.";
          }
          {
            assertion = !config.virtualisation.mountHostNixStore;
            message = "Sharing the Host /nix/store into Guest VMs is strictly forbidden in Kikko.";
          }
          {
            assertion = !((!isAppVm) && (aiCfg.ante or false) && !allowPrebuiltBinaries);
            message = "VM '${vmSpec.id}' enabled `ai.ante = true`, which requires `system.allowPrebuiltBinaries = true` in kikko.nix (Ante is closed-source binary-only).";
          }
        ];

        # Dynamic FUSE-backed `/bin` & `/usr/bin` for developer Sandbox VMs; App VMs
        # run NixOS-packaged desktop apps directly without FUSE `envfs` overhead.
        services.envfs.enable = !isAppVm;

        networking.hostName = "ai-sandbox-guest";
        networking.useDHCP = true;
        networking.enableIPv6 = !(kikkoVars.disableIpv6 or true);
        networking.firewall = {
          enable = true;
          extraCommands = ''
            FWD_TCP="$(${pkgs.gnused}/bin/sed -n 's/.*kikko\.fwd_tcp=\([0-9,]*\).*/\1/p' /proc/cmdline 2>/dev/null || true)"
            if [ -n "$FWD_TCP" ]; then
              OLD_IFS="$IFS"; IFS=','
              for p in $FWD_TCP; do
                case "$p" in
                  ""|*[!0-9]*) ;;
                  *) iptables -w -A nixos-fw -p tcp --dport "$p" -j nixos-fw-accept ;;
                esac
              done
              IFS="$OLD_IFS"
            fi
            FWD_UDP="$(${pkgs.gnused}/bin/sed -n 's/.*kikko\.fwd_udp=\([0-9,]*\).*/\1/p' /proc/cmdline 2>/dev/null || true)"
            if [ -n "$FWD_UDP" ]; then
              OLD_IFS="$IFS"; IFS=','
              for p in $FWD_UDP; do
                case "$p" in
                  ""|*[!0-9]*) ;;
                  *) iptables -w -A nixos-fw -p udp --dport "$p" -j nixos-fw-accept ;;
                esac
              done
              IFS="$OLD_IFS"
            fi
          '';
        };

        boot.kernelPackages = guestKernelPackages;
        boot.kernelPatches  = guestKernelPatches;
        # Ship redistributable hardware firmware blobs inside opt-in `re-hardware` pentest/RE VMs
        # so passed-through USB Wi-Fi/SDR/NIC hardware brings up cleanly inside the isolated Guest.
        hardware.enableRedistributableFirmware = lib.mkIf isReHardwareGuest (lib.mkForce true);
        boot.kernelParams =
          (lib.optionals (isHardenedGuestKernel && isStrictGuest) [
            "slab_nomerge"
            "init_on_free=1"
            "page_alloc.shuffle=1"
            "pti=on"
            "randomize_kstack_offset=on"
            "vsyscall=none"
            "lockdown=confidentiality"
          ])
          ++ (lib.optionals (isHardenedGuestKernel && !isStrictGuest) [
            "vsyscall=none"
            "lockdown=integrity"
          ])
          ++ (lib.optional isReHardwareGuest "vsyscall=none")
          ++ lib.optional (kikkoVars.disableIpv6 or true) "ipv6.disable=1"
          ++ (vmSpec.extraKernelParams or []);
        boot.kernel.sysctl =
          (lib.mapAttrs (_: lib.mkOverride 950) (lib.optionalAttrs isReHardwareGuest {
            "kernel.kptr_restrict"         = 0;
            "kernel.perf_event_paranoid"   = 1;
            "kernel.yama.ptrace_scope"     = 0;
            "vm.unprivileged_userfaultfd"  = 1;
          }))
          // (vmSpec.extraSysctl or {});
        boot.initrd.systemd =
          {
            enable = true;
            emergencyAccess = false;
          }
          // lib.optionalAttrs (resolvedGuestMachineId != null) {
            contents."/etc/machine-id".text = "${resolvedGuestMachineId}\n";
          }
          // lib.optionalAttrs isEphemeral {
            services.kikko-ephemeral-rw-store = {
              description = "Create overlayfs upper/work directories in RAM tmpfs for DispVM";
              wantedBy = [ "sysroot-nix-store.mount" ];
              before = [ "sysroot-nix-store.mount" ];
              requires = [ "sysroot-nix-.rw\\x2dstore.mount" ];
              after = [ "sysroot-nix-.rw\\x2dstore.mount" ];
              unitConfig.DefaultDependencies = false;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = "mkdir -p /sysroot/nix/.rw-store/upper /sysroot/nix/.rw-store/work";
            };
          };
        boot.initrd.availableKernelModules =
          [
            "virtio_blk" "virtio_pci" "virtio_mmio" "virtio_balloon" "vmw_vsock_virtio_transport"
            "ext4" "overlay"
          ]
          ++ lib.optional (storeBackend == "squashfs") "squashfs"
          ++ lib.optional (storeBackend == "erofs") "erofs"
          ++ lib.optional isCrosvmGpu "virtio_gpu"
          ++ lib.optionals needsVirtioFsInitrd [ "fuse" "virtiofs" ]
          ++ lib.optionals (!isVirtioFsGuest) [ "9p" "9pnet_virtio" ];
        boot.initrd.kernelModules = lib.mkForce (
          [
            "virtio_blk" "virtio_pci" "virtio_mmio" "virtio_balloon" "virtio_console" "virtio_rng"
            "vmw_vsock_virtio_transport" "ext4" "overlay"
          ]
          ++ lib.optional (storeBackend == "squashfs") "squashfs"
          ++ lib.optional (storeBackend == "erofs") "erofs"
          ++ lib.optional isCrosvmGpu "virtio_gpu"
          ++ lib.optionals needsVirtioFsInitrd [ "fuse" "virtiofs" ]
          ++ lib.optionals (!isVirtioFsGuest) [ "9p" "9pnet_virtio" ]
        );
        boot.kernelModules =
          lib.optional isCrosvmGpu "virtio_gpu"
          ++ lib.optional enableGuestFido2 "uhid";

        time.timeZone = kikkoVars.timeZone or "America/New_York";
        i18n = {
          defaultLocale = kikkoVars.locale or "en_US.UTF-8";
          # Retain UTF-8 locales on GUI App VMs (Firefox, LibreOffice, Signal, Obsidian)
          # so multilingual collation & formatting work alongside installed fonts/Hunspell dicts.
          extraLocales  = if (isAppVm && !(gui.enable or false)) then [] else i18nLocales;
        };
        services.xserver.xkb = {
          layout  = kikkoVars.xkbLayout or "us";
          variant = kikkoVars.xkbVariant or "";
          options = kikkoVars.xkbOptions or "caps:backspace";
        };
        console = {
          earlySetup = true;
          useXkbConfig = (kikkoVars.consoleKeyMap or null) == null;
          packages = [ pkgs.spleen ];
        } // lib.optionalAttrs ((kikkoVars.consoleKeyMap or null) != null) {
          keyMap = kikkoVars.consoleKeyMap;
        };
        fonts.packages =
          lib.optionals ((gui.enable or true) || (gui.headlessShot or true)) (
            [
              pkgs.spleen
              pkgs.jetbrains-mono
              pkgs.nerd-fonts.jetbrains-mono
              pkgs.ibm-plex
            ]
            ++ mkI18nFonts pkgs
          );
        fonts.fontconfig = {
          defaultFonts = i18nFontconfigDefaults;
          localConf = ''
            <?xml version="1.0"?>
            <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
            <fontconfig>
              <dir>/usr/local/share/fonts</dir>
              <dir>/usr/share/fonts</dir>
            </fontconfig>
          '';
        };

        boot.binfmt = lib.mkIf (enableCrossElfBinfmt || enableGuestWineBinfmt) {
          preferStaticEmulators = true;
          emulatedSystems = lib.optionals enableCrossElfBinfmt (
               lib.optionals cross.targets.aarch64 [ "aarch64-linux" ]
            ++ lib.optionals cross.targets.riscv64 [ "riscv64-linux" ]
            ++ lib.optionals cross.targets.arm     [ "armv7l-linux" "armv6l-linux" ]
            ++ lib.optionals cross.targets.ppc64le [ "powerpc64le-linux" ]
            ++ lib.optionals cross.targets.s390x   [ "s390x-linux" ]
            ++ lib.optionals cross.targets.mipsel  [ "mipsel-linux" ]
          );
          registrations = lib.optionalAttrs enableGuestWineBinfmt {
            windows-pe = {
              recognitionType = "magic";
              magicOrExtension = "MZ";
              interpreter = "${guestWinePkg}/bin/wine";
            };
          };
        };

        virtualisation = {
          useNixStoreImage = false;
          writableStore = true;
          mountHostNixStore = false;
          fileSystems = lib.mkForce {};
          diskSize = vmDiskSizeMiB;
          graphics = false;
        };

        zramSwap = {
          enable = true;
          algorithm = "zstd";
          memoryPercent = 50;
          priority = 100;
        };
        swapDevices = lib.optionals (!isEphemeral && vmSwapFileGiB > 0) [
          {
            device = "/var/swapfile";
            size = vmSwapFileGiB * 1024;
            priority = 10;
            discardPolicy = "both";
          }
        ];

        services.earlyoom = {
          enable = true;
          freeMemThreshold = 4;
          freeSwapThreshold = 10;
          enableNotifications = false;
          extraArgs = [
            "-g"
            "--avoid" "(^|/)(systemd|agetty|bash|tmux|zellij|nvim|hx|vim|gemini|ante|herdr|kwt|sshd)$"
            "--prefer" "(^|/)(cc1plus|cc1|clang\\+\\+|lld|ld\\.lld|ld|rustc|rust-analyzer|java|node|python3)$"
          ];
        };

        # Must use `lib.mkVMOverride` (priority 10) because `services.envfs` sets
        # `fileSystems = lib.mkVMOverride mounts` whenever `config.virtualisation ? qemu`,
        # which would otherwise discard priority-100 `fileSystems` definitions.
        fileSystems = lib.mkVMOverride ({
          "/" =
            if isEphemeral then {
              device = "tmpfs";
              fsType = "tmpfs";
              options = [ "mode=0755" "size=50%" ];
              neededForBoot = true;
            } else {
              device = "/dev/disk/by-label/nixos";
              fsType = "ext4";
              neededForBoot = true;
            };
          "/nix/store" = {
            overlay = {
              lowerdir = [ "/nix/.ro-store" ];
              upperdir = "/nix/.rw-store/upper";
              workdir  = "/nix/.rw-store/work";
            };
            neededForBoot = true;
          };
          "/nix/.ro-store" =
            if storeBackend == "hardlink-virtiofs" then {
              device = "kikko_ro_store";
              fsType = "virtiofs";
              options = [ "ro" ];
              noCheck = true;
              neededForBoot = true;
            } else if storeBackend == "erofs" then {
              device = "/dev/disk/by-id/virtio-kikko-ro-store";
              fsType = "erofs";
              options = [ "ro" ];
              noCheck = true;
              neededForBoot = true;
            } else {
              device = "/dev/disk/by-id/virtio-kikko-ro-store";
              fsType = "squashfs";
              options = [ "ro" ];
              noCheck = true;
              neededForBoot = true;
            };
          "/home/${devUser}/workspace" =
            if isVirtioFsGuest then {
              device = "workspace";
              fsType = "virtiofs";
              options = [ "nofail" ];
            } else {
              device = "workspace";
              fsType = "9p";
              options = [
                "trans=virtio"
                "version=9p2000.L"
                "msize=104857600"
                "nofail"
              ];
            };
        } // lib.optionalAttrs isEphemeral {
          "/nix/.rw-store" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [ "mode=0755" "size=25%" ];
            neededForBoot = true;
          };
        } // builtins.listToAttrs (lib.imap0 (idx: share: {
          name = share.guestMountPoint;
          value =
            if isVirtioFsGuest then {
              device = "kikko_share_${toString idx}";
              fsType = "virtiofs";
              options = [ "nofail" ] ++ lib.optional (share.readOnly or true) "ro";
            } else {
              device = "kikko_share_${toString idx}";
              fsType = "9p";
              options = [
                "trans=virtio"
                "version=9p2000.L"
                "msize=104857600"
                "nofail"
              ] ++ lib.optional (share.readOnly or true) "ro";
            };
        }) guestExtraShares));

        environment.etc =
          guestRootfsBundle.etcEntries
          // brokersAndGui.guestBrokerEtcEntries
          // lib.optionalAttrs (resolvedGuestMachineId != null) {
            "machine-id".text = "${resolvedGuestMachineId}\n";
          }
          // {
            # Keep `/etc/hosts` a writable regular file (0644) rather than a `/nix/store`
            # symlink so `kikko-guest-hostname` updates it cleanly without touching overlayfs store.
            hosts.mode = "0644";
          };

        environment.localBinInPath = true;
        environment.extraOutputsToInstall = if isAppVm then [ "out" ] else [ "dev" "out" "man" ];
        environment.pathsToLink = [
          "/include"
          "/lib"
          "/share/pkgconfig"
          "/lib/pkgconfig"
          "/share/doc/kikko"
          "/share/kikko"
          "/share/wayland"
          "/share/wayland-protocols"
          "/share/kikko-sysroots"
          "/lib/qt-6/qml"
          "/lib/qt-6/plugins"
        ];
        environment.sessionVariables = commonMonochromeCliEnv // {
          PKG_CONFIG_PATH = "/usr/local/lib/pkgconfig:/usr/local/share/pkgconfig:/run/current-system/sw/lib/pkgconfig:/run/current-system/sw/share/pkgconfig";
          C_INCLUDE_PATH = "/usr/local/include:/run/current-system/sw/include";
          CPLUS_INCLUDE_PATH = "/usr/local/include:/run/current-system/sw/include";
          LIBRARY_PATH = "/usr/local/lib:/run/current-system/sw/lib";
          CARGO_HOME = "$HOME/.local/share/cargo";
          RUSTUP_HOME = "$HOME/.local/share/rustup";
          GOPATH = "$HOME/.local/share/go";
          GOMODCACHE = "$HOME/.cache/go/mod";
          PYTHON_HISTORY = "$HOME/.local/state/python/history";
          NODE_REPL_HISTORY = "$HOME/.local/state/node/repl_history";
          NPM_CONFIG_USERCONFIG = "$HOME/.config/npm/npmrc";
          NPM_CONFIG_CACHE = "$HOME/.cache/npm";
          EDITOR = if isAppVm then "vim" else "nvim";
          VISUAL = if isAppVm then "vim" else "nvim";
          AI_AGENT =
            if (aiCfg.gemini or true) then "gemini"
            else if ((aiCfg.ante or false) && allowPrebuiltBinaries) then "ante"
            else "herdr";
          ANTE_HOME = "$HOME/.config/ante";
          XKB_DEFAULT_LAYOUT = kikkoVars.xkbLayout or "us";
          XKB_DEFAULT_VARIANT = kikkoVars.xkbVariant or "";
          XKB_DEFAULT_OPTIONS = kikkoVars.xkbOptions or "caps:backspace";
        } // lib.optionalAttrs (gui.enable or true) {
          NIXOS_OZONE_WL              = "1";
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
          MOZ_ENABLE_WAYLAND          = "1";
          QT_QPA_PLATFORM             = "wayland;xcb";
          SDL_VIDEODRIVER             = "wayland";
        } // lib.optionalAttrs enableHelix {
          STEEL_HOME = "$HOME/.local/share/steel";
        } // lib.optionalAttrs enableGuestAudio {
          PULSE_SERVER = "unix:/run/kikko-audio/pulse.sock";
        } // lib.optionalAttrs (enableGuestOpenUrls && !hasLocalBrowser) {
          BROWSER = "kikko-open";
        } // lib.optionalAttrs isCrosvmGpu {
          WAYLAND_DISPLAY = "/run/kikko-wayland/wayland-0";
        } // lib.optionalAttrs (languages.janet && (hasPkg pkgs "janet-spork") && (hasPkg pkgs "nrepl-janet")) {
          JANET_PATH = "${pkgs.nrepl-janet}/lib/janet:${pkgs.janet-spork}/lib/janet";
        } // lib.optionalAttrs languages.hyprland {
          QML2_IMPORT_PATH = "/run/current-system/sw/lib/qt-6/qml";
          QT_PLUGIN_PATH = "/run/current-system/sw/lib/qt-6/plugins";
        } // lib.optionalAttrs enableGuestWine {
          WINEDEBUG = "-all";
          WINEDLLOVERRIDES = "mscoree,mshtml=";
        } // lib.optionalAttrs enableCrossMingw {
          NIX_CFLAGS_COMPILE_x86_64_w64_mingw32 = "-idirafter /run/current-system/sw/share/kikko-sysroots/x86_64-w64-mingw32/include";
          NIX_LDFLAGS_x86_64_w64_mingw32 = "-L/run/current-system/sw/share/kikko-sysroots/x86_64-w64-mingw32/lib";
          NIX_CFLAGS_COMPILE_i686_w64_mingw32 = "-idirafter /run/current-system/sw/share/kikko-sysroots/i686-w64-mingw32/include";
          NIX_LDFLAGS_i686_w64_mingw32 = "-L/run/current-system/sw/share/kikko-sysroots/i686-w64-mingw32/lib";
          CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER = "x86_64-w64-mingw32-gcc";
          CARGO_TARGET_X86_64_PC_WINDOWS_GNU_RUSTFLAGS = "-L native=/run/current-system/sw/share/kikko-sysroots/x86_64-w64-mingw32/lib";
          CARGO_TARGET_I686_PC_WINDOWS_GNU_LINKER = "i686-w64-mingw32-gcc";
          CARGO_TARGET_I686_PC_WINDOWS_GNU_RUSTFLAGS = "-L native=/run/current-system/sw/share/kikko-sysroots/i686-w64-mingw32/lib";
        } // lib.optionalAttrs (enableGuestWine && enableCrossMingw) {
          WINEPATH = "/run/current-system/sw/share/kikko-sysroots/x86_64-w64-mingw32/bin;/run/current-system/sw/share/kikko-sysroots/x86_64-w64-mingw32/lib;/run/current-system/sw/share/kikko-sysroots/i686-w64-mingw32/bin;/run/current-system/sw/share/kikko-sysroots/i686-w64-mingw32/lib";
        } // lib.optionalAttrs (domains.webdev or false) {
          KIKKO_WEBDEV_TEMPLATES = "/usr/share/kikko/templates/webdev";
        } // lib.optionalAttrs (((domains.qa or false) || (domains.ux or false)) && (hasPkg pkgs "playwright-driver") && (hasPkg pkgs.playwright-driver "browsers")) {
          PLAYWRIGHT_BROWSERS_PATH = "${pkgs.playwright-driver.browsers}";
          PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "true";
        } // (vmSpec.env or {});

        environment.shellAliases = vmSpec.shellAliases or {};
        documentation.dev.enable = !isAppVm;

        programs.nix-ld = {
          enable = !isAppVm;
          libraries = lib.optionals (!isAppVm) (
            (with pkgs; [
              blas
              bzip2
              curl
              glib
              glibc
              gmp
              icu
              lapack
              libev
              libevent
              libffi
              libgit2
              libmpc
              libuv
              libxml2
              libxslt
              libyaml
              lz4
              mpfr
              ncurses
              oniguruma
              openssl
              pcre2
              readline
              sqlite
              stdenv.cc.cc
              xz
              zlib
              zstd
            ]) ++ lib.optionals languages.hyprland (with pkgs; [
              aquamarine
              cairo
              hyprcursor
              hyprgraphics
              hyprlang
              hyprutils
              libdisplay-info
              libdrm
              libGL
              libglvnd
              libinput
              libliftoff
              libxkbcommon
              mesa
              pango
              pixman
              qt6.qtbase
              qt6.qtdeclarative
              qt6.qtwayland
              seatd
              udev
              vulkan-loader
              wayland
              libxcb
            ])
          );
        };

        systemd.tmpfiles.rules =
          lib.optional (!isAppVm)
            "L+ /usr/share/doc/kikko - - - - /run/current-system/sw/share/doc/kikko"
          ++ webdevTemplateTmpfilesRules
          ++ helixSteelTmpfilesRules
          ++ guestRootfsBundle.tmpfilesRules;

        system.activationScripts.kikkoHelixSteelHome = lib.mkIf enableHelix (
          lib.stringAfter [ "users" "groups" "etc" ] ''
            for spec in "/home/${devUser}:${devUser}:users" "/home/${adminUser}:${adminUser}:users" "/root:root:root"; do
              uhome="''${spec%%:*}"
              rest="''${spec#*:}"
              uowner="''${rest%%:*}"
              ugroup="''${rest#*:}"
              if [ -d "$uhome" ]; then
                ${pkgs.coreutils}/bin/install -d -m 0755 -o "$uowner" -g "$ugroup" \
                  "$uhome/.local" \
                  "$uhome/.local/share" \
                  "$uhome/.local/share/steel" \
                  "$uhome/.local/share/steel/cogs" \
                  "$uhome/.local/share/steel/native" \
                  "$uhome/.config" \
                  "$uhome/.config/helix" \
                  "$uhome/.config/helix/steel" \
                  "$uhome/.config/helix/steel/plugins"
                for sub in cogs native; do
                  for src_root in "${pkgs.steel-helix}/lib/steel/$sub" "${helixSteelPluginsPkg}/$sub"; do
                    if [ -d "$src_root" ]; then
                      for item in "$src_root"/*; do
                        [ -e "$item" ] || continue
                        ${pkgs.coreutils}/bin/ln -sfn "$item" "$uhome/.local/share/steel/$sub/$(${pkgs.coreutils}/bin/basename "$item")"
                      done
                    fi
                  done
                done
              fi
            done
          ''
        );

        system.activationScripts.kikkoRootfs = lib.stringAfter [ "users" "groups" "etc" ] guestRootfsBundle.syncScript;

        services.udev.extraRules = lib.mkIf (enableGuestFido2 || isCrosvmGpu) (
          lib.optionalString enableGuestFido2 ''
            KERNEL=="uhid", GROUP="fido", MODE="0660", OPTIONS+="static_node=uhid"
            KERNEL=="hidraw*", SUBSYSTEM=="hidraw", GROUP="fido", MODE="0660"
          ''
          + lib.optionalString isCrosvmGpu ''
            SUBSYSTEM=="drm", KERNEL=="card*|renderD*", GROUP="render", MODE="0660"
          ''
        );

        users.groups.fido = lib.mkIf enableGuestFido2 {};
        users.groups.tailscaled = lib.mkIf (remoteDomains.tailscale or false) {};
        users.users.tailscaled = lib.mkIf (remoteDomains.tailscale or false) {
          isSystemUser = true;
          group = "tailscaled";
          description = "Unprivileged Kikko Guest Tailscale Userspace Daemon";
        };

        systemd.services =
          brokersAndGui.systemdServices
          // {
            "serial-getty@ttyS0".enable = vmSpec.serialConsole or true;

            "serial-getty@hvc0" = {
              enable = true;
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                ExecStart = [
                  ""
                  "${pkgs.util-linux}/sbin/agetty --autologin ${devUser} --noclear --keep-baud hvc0 115200,38400,9600 xterm-256color"
                ];
                Restart = "always";
              };
            };

            "serial-getty@hvc1" = {
              enable = true;
              wantedBy = [ "multi-user.target" ];
              unitConfig.ConditionPathExists = "/dev/hvc1";
              serviceConfig = {
                ExecStart = [
                  ""
                  "${pkgs.util-linux}/sbin/agetty --autologin ${adminUser} --noclear --keep-baud hvc1 115200,38400,9600 xterm-256color"
                ];
                Restart = "always";
              };
            };
          };

        programs.gnupg.agent = {
          enable = !isAppVm;
          enableSSHSupport = !isAppVm;
          pinentryPackage = pkgs.pinentry-tty;
        };

        users.defaultUserShell = pkgs.bashInteractive;
        programs.zsh.enable = false;
        programs.bash.completion.enable = !isAppVm;
        programs.fish.enable = !isAppVm;
        documentation.man.cache.enable = false;
        environment.shells = if isAppVm then [] else [ pkgs.fish pkgs.nushell pkgs.elvish ];
        programs.bash.interactiveShellInit = ''
          if [ -r "''${XDG_CONFIG_HOME:-$HOME/.config}/bash/bashrc" ]; then
            . "''${XDG_CONFIG_HOME:-$HOME/.config}/bash/bashrc"
          fi
        '';

        users.users.root = {
          shell = pkgs.bashInteractive;
        };

        users.users.${adminUser} = {
          isNormalUser = true;
          uid = 1000;
          description = "Guest Administrator";
          extraGroups =
            [ "wheel" ]
            ++ lib.optional enableGuestFido2 "fido"
            ++ lib.optionals isCrosvmGpu [ "video" "render" ];
          shell = pkgs.bashInteractive;
        };

        users.users.${devUser} = {
          isNormalUser = true;
          uid = 1001;
          description = "Sandboxed Guest Developer";
          extraGroups =
            lib.optional (!isAppVm) "wheel"
            ++ lib.optional enableGuestFido2 "fido"
            ++ lib.optionals isCrosvmGpu [ "video" "render" ];
          shell = pkgs.bashInteractive;
        };

        security.pam.loginLimits = [
          { domain = "*"; type = "soft"; item = "memlock"; value = "65536"; }
          { domain = "*"; type = "hard"; item = "memlock"; value = "65536"; }
        ];

        security.sudo = {
          enable = !useDoas;
          wheelNeedsPassword = false;
        };
        security.doas = {
          enable = useDoas;
          wheelNeedsPassword = false;
        };

        hjem = {
          clobberByDefault = true;
          users = {
            root         = guestHjemUserConfig;
            ${adminUser} = guestHjemUserConfig;
            ${devUser}   = guestHjemUserConfig;
          };
        };

        systemd.user.tmpfiles.rules =
          commonUserXdgTmpfilesRules
          ++ lib.optionals (!isAppVm) [
            "d %h/.config/nvim-local 0700 - - -"
            "d %h/.config/nvim-local/lua 0700 - - -"
          ];

        environment.interactiveShellInit = ''
          ${lib.optionalString enableHelix ''
            export STEEL_HOME="$HOME/.local/share/steel"
          ''}
          if [ -n "''${PS1:-}" ]; then
            PS1="''${PS1//\\h/\\H}"
          fi
          if [ -d "$HOME/workspace" ] && [ "$PWD" = "$HOME" ]; then
            cd "$HOME/workspace"
          fi
        '';

        environment.systemPackages =
          profileCommonPackages
          ++ lib.optionals (!isAppVm) [ guestDocsBundle guestCliCompletions ]
          ++ guestDevPackages
          ++ guestLspPackages
          ++ guestDomainPackages
          ++ guestGuiAndBrokerPackages
          ++ guestCrossToolchainPackages
          ++ guestExtraPackages;

        system.stateVersion = "26.05";
      });

      guestToplevel = guestNixos.config.system.build.toplevel;
      guestKernel   = "${guestToplevel}/kernel";
      guestInitrd   = "${guestToplevel}/initrd";

      guestClosureInfo = pkgs.closureInfo {
        rootPaths = [ guestToplevel ];
      };

      guestStoreImg =
        if storeBackend == "hardlink-virtiofs" then
          pkgs.writeText "kikko-guest-store-${vmSpec.profileKey}.closure-manifest" "${guestClosureInfo}\n"
        else if storeBackend == "erofs" then
          pkgs.runCommand "kikko-guest-store-${vmSpec.profileKey}.erofs.img" {
            __structuredAttrs = true;
            unsafeDiscardReferences.out = true;
          } ''
            set -euo pipefail
            cp "${guestClosureInfo}/registration" nix-path-registration
            (
              printf '%s\n' "nix-path-registration"
              cat "${guestClosureInfo}/store-paths"
            ) > manifest.txt
            ${pkgs.gnutar}/bin/tar --create \
              --absolute-names \
              --verbatim-files-from \
              --transform 'flags=rSh;s|^/nix/store/||' \
              --transform 'flags=rSh;s|~nix~case~hack~[[:digit:]]\+||g' \
              --files-from manifest.txt \
              | ${pkgs.erofs-utils}/bin/mkfs.erofs \
                --quiet \
                --force-uid=0 \
                --force-gid=0 \
                -zlz4hc \
                -T 0 \
                --hard-dereference \
                --tar=f \
                "$out" -
          ''
        else
          pkgs.callPackage "${modulesPath}/../lib/make-squashfs.nix" {
            storeContents = [ guestToplevel ];
            comp = "zstd -Xcompression-level 3";
          };
    in
    {
      guestConfig = guestNixos.config;
      inherit
        guestToplevel
        guestKernel
        guestInitrd
        guestClosureInfo
        guestStoreImg
        guestDocsBundle;
    };

  /**
    Content-addressed attribute set mapping each distinct `vmSpec.profileKey` in
    `normalizedVms` to its synthesized `mkGuestVmProfile` artifacts so identical
    Guest VMs evaluate NixOS and build SquashFS only once.

    # Type

    ```nix
    AttrSet
    ```
  */
  uniqueVmProfiles = builtins.foldl' (
    acc: vmSpec:
      if acc ? ${vmSpec.profileKey} then acc
      else acc // { ${vmSpec.profileKey} = mkGuestVmProfile vmSpec; }
  ) {} normalizedVms;
in
{
  kikko.guest = {
    inherit
      mkGuestVmProfile
      uniqueVmProfiles
      mkNvimPluginPack
      nvimPluginPack
      mkCompiledNvimConfig
      mkCompiledNvimConfigForVm
      mkRenderedHelixConfigForVm
      guestWinePkg
      guiHeadlessShotCli;
  };
}
