# tests/flake-matrix.nix
/**
  Offline real-Nixpkgs `.drvPath` topology matrix evaluator for Kikko (`verify.janet --flake`).

  Evaluates full `nixosConfigurations` `.drvPath` closures against the locked `flake.lock`
  inputs (`nixpkgs`, `disko`, `hjem`) across all 6 canonical Kikko storage, bootloader,
  encryption, and Guest/App VM topologies—plus `install-iso`, `nvim-config`, and `helix-config`—
  guaranteeing `tests/eval.nix` mock coverage and real NixOS module evaluation never drift apart.

  # Type

  ```nix
  { flake ? AttrSet } -> AttrSet
  ```

  # Inputs

  `args`
  : Optional `flake` override (defaults to `builtins.getFlake ("path:" + toString ./..)`).
*/
{ flake ? builtins.getFlake ("path:" + toString ./..) }:
let
  vmLib  = flake.lib.vms;
  guests = vmLib.guests;
  mixins = vmLib.mixins;

  testGrubHash = "grub.pbkdf2.sha512.10000.00.00";
in
{
  bcachefsGrub =
    (flake.lib.mkWorkstation {
      system.grubPasswordHash = testGrubHash;
    }).config.system.build.toplevel.drvPath;

  limineSecBoot =
    (flake.lib.mkWorkstation {
      storage = {
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
          limine.secureBoot = true;
        };
        unlock.policy = "single-prompt";
      };
    }).config.system.build.toplevel.drvPath;

  zfsNative =
    (flake.lib.mkWorkstation {
      storage = {
        filesystem      = "zfs";
        encryption.mode = "native";
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock.policy = "single-prompt";
        zfs = {
          poolName = "rpool";
          hostId   = "8425e349";
          ashift   = 12;
        };
      };
    }).config.system.build.toplevel.drvPath;

  xfsThinLvmCryptenroll =
    (flake.lib.mkWorkstation {
      storage = {
        filesystem = "xfs";
        lvm = {
          enable   = true;
          vgName   = "vg0";
          thinPool = true;
        };
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock = {
          policy = "cryptenroll";
          cryptenroll = {
            method   = "tpm2+pin";
            tpm2Pcrs = "0+7";
          };
        };
      };
    }).config.system.build.toplevel.drvPath;

  detachedHeaderDualDisk =
    (flake.lib.mkWorkstation {
      system.grubPasswordHash = testGrubHash;
      storage = {
        targetDisk     = "/dev/nvme0n1";
        bootDisk       = "/dev/sda";
        detachedHeader = true;
      };
    }).config.system.build.toplevel.drvPath;

  omniRoboticsAndCrosvmGpu =
    (flake.lib.mkWorkstation {
      system = {
        isolateVmUids = true;
        gitPager      = "comview";
      };
      storage = {
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock.policy = "single-prompt";
      };
      vms = {
        omni     = guests.omni {
          lsp.providers = {
            c          = "ccls";
            clojure    = "clojure-lsp";
            csharp     = "roslyn";
            elixir     = "expert";
            html       = "superhtml";
            javascript = "tsgo";
            lua        = "emmylua-ls";
            nim        = "nimlsp";
            perl       = "perl-languageserver";
            php        = "intelephense";
            python     = "ty";
            ruby       = "solargraph";
          };
        };
        robotics = guests.robotics [ mixins.gitPagerDifftastic ];
      };
      appVms = {
        firefox = guests.app-firefox [ mixins.crosvmGpu mixins.erofsStore ];
        office  = guests.app-libreoffice mixins.hardlinkVirtiofsStore;
      };
    }).config.system.build.toplevel.drvPath;

  ext4LvmDoasPamWindowsKvm =
    (flake.lib.mkWorkstation {
      system = {
        useDoas          = true;
        disableIpv6      = false;
        grubPasswordHash = testGrubHash;
      };
      pam = {
        sshUsePam = true;
      };
      serialConsole = {
        host = true;
      };
      host = {
        windowsKvm = true;
      };
      storage = {
        filesystem = "ext4";
        lvm = {
          enable   = true;
          vgName   = "vg0";
          thinPool = false;
        };
        encryption = {
          mode        = "luks";
          luksVersion = "luks1";
        };
        boot = {
          loader     = "grub";
          layout     = "unified";
          encryption = "grub-luks1";
        };
        unlock.policy = "single-prompt";
      };
    }).config.system.build.toplevel.drvPath;

  lanAppVms =
    (flake.lib.mkWorkstation {
      storage = {
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock.policy = "single-prompt";
      };
      vms = {
        remote = guests.remote;
        win    = guests.windows-gui;
      };
      appVms = {
        localsend = guests.app-localsend;
        syncthing = guests.app-syncthing;
      };
    }).config.system.build.toplevel.drvPath;

  installIso =
    flake.packages.x86_64-linux.install-iso.drvPath;

  installIsoOffline =
    flake.packages.x86_64-linux.install-iso-offline.drvPath;

  kikkoInstaller =
    flake.packages.x86_64-linux.install.drvPath;

  disko =
    flake.packages.x86_64-linux.disko.drvPath;

  nvimConfigCheck =
    flake.checks.x86_64-linux.nvim-config.drvPath;

  helixConfigCheck =
    flake.checks.x86_64-linux.helix-config.drvPath;

  devToolsX86 =
    flake.packages.x86_64-linux.dev-tools.drvPath;

  verifyToolsX86 =
    flake.packages.x86_64-linux.verify-tools.drvPath;

  devToolsAarch64 =
    flake.packages.aarch64-linux.dev-tools.drvPath;

  verifyToolsAarch64 =
    flake.packages.aarch64-linux.verify-tools.drvPath;

  devShellX86 =
    flake.devShells.x86_64-linux.default.drvPath;

  verifyShellX86 =
    flake.devShells.x86_64-linux.verify.drvPath;

  devShellAarch64 =
    flake.devShells.aarch64-linux.default.drvPath;

  verifyShellAarch64 =
    flake.devShells.aarch64-linux.verify.drvPath;

  defaultWorkstationGuard =
    let
      wCfg = flake.nixosConfigurations.workstation.config;
      needsGrubHash =
        wCfg.kikko.vars.storagePlan.boot.loader == "grub"
        && (wCfg.kikko.vars.grubPasswordHash or "") == "";
    in
    if needsGrubHash then
      if !(builtins.tryEval wCfg.system.build.toplevel.drvPath).success
      then testGrubHash
      else throw "Expected nixosConfigurations.workstation to reject empty grubPasswordHash!"
    else
      wCfg.system.build.toplevel.drvPath;
}
