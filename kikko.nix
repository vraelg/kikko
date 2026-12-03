# kikko.nix — Single Source of Truth for your Kikko Workstation
/**
  User-facing Single Source of Truth configuration function for the Kikko NixOS
  Workstation (`storage`, `bootstrap`, `system`, `pam`, `serialConsole`, `i18n`,
  `host`, `rootfs`, `appVms`, and `vms`).

  All omitted keys inherit Kikko's hardened defaults from `lib/storage.nix`,
  `lib/engine.nix`, `flake.nix`, and `modules/options/default.nix` — see
  `docs/` or `man 7 kikko` for the full option catalog.

  # Type

  ```nix
  { lib :: AttrSet, pkgs :: AttrSet, vmLib :: AttrSet, guests :: AttrSet, ... } -> AttrSet
  ```
*/
{ lib, pkgs, vmLib, guests, ... }:
{
  # 1. Storage Topology, Encryption & Bootloader (`lib/storage.nix`)
  storage = {
    targetDisk = "/dev/nvme0n1"; # DESTROYED by `nix run .#install` — verify with `lsblk`
    filesystem = "btrfs";        # "btrfs" (default, in-tree + Lockdown + KCFI) | "bcachefs" | "zfs" | "xfs" | "ext4"
    encryption = {
      mode        = "luks";      # "luks" (default, 4K LUKS2 Argon2id) | "none" | "native" | "luks+native"
      luksVersion = "luks2";
    };
    boot = {
      loader     = "grub";       # "grub" (default) | "limine" (`split` + `encryption = "none"`, 2G FAT32 `/boot`)
      layout     = "split";      # "split" (separate `/boot`) | "unified" (`/boot` inside root LUKS on ext4/xfs)
      encryption = "grub-luks1"; # "grub-luks1" (default) | "grub-luks2" | "none"
    };
    unlock = {
      policy = "two-prompts";    # "two-prompts" (default) | "single-prompt" | "cryptenroll" (TPM2/FIDO2) | "none"
    };
  };

  # 2. Workstation Identity, Locale, Keymap & Network Posture (`flake.nix`)
  system = {
    hostName         = "kikko";
    cpuVendor        = "intel";           # "intel" | "amd" | "auto"
    # Generate GRUB2 hash locally (`grub-mkpasswd-pbkdf2`, required for `loader = "grub"`):
    grubUser         = "grub";
    grubPasswordHash = "";
    adminUser        = "admin";
    devUser          = "dev";
    sftpUser         = "sftp";
    timeZone         = "America/New_York";
    locale           = "en_US.UTF-8";
    xkbLayout        = "us";
    xkbOptions       = "caps:backspace";  # Universal CapsLock -> Backspace from LUKS prompt to Hyprland
    inetInterface    = "wlan0";
    enableWifi       = true;              # Set `false` on wired-only hosts
    sshAutoStart     = false;             # Closed by default; open on demand via `kikko-ssh` / `kikko-sftp`
    # Optional policy switches (all default-safe):
    #   allowPrebuiltBinaries = false;    # `true` permits upstream prebuilt release binaries & `ante`
    #   allowUnfree           = false;    # `true` permits unfree firmware, Nvidia, `burpsuite`, `app-antigravity`
    #   useDoas               = false;    # `true` replaces `sudo` with OpenDoas
  };

  # 3. Host Hypervisor & Minimal Monochrome Hyprland Desktop (`lib/engine.nix`)
  host = vmLib.defineHost {
    kernel = "hardened-lts";              # "hardened-lts" (default) | "balanced" | "6.18" (stock LTS)
    # Optional Host overrides: `kernelToolchain = "clang-cfi"`, `minimal = true`,
    # `windowsKvm = true`, `enableWebcam = true`, `usbGuard.enable = true`, `extraPackages = []`
  };

  # 4. `./rootfs` Declarative Overlay (`rsync -rlptDc` during activation)
  rootfs = {
    enable  = true;
    source  = ./rootfs;
    targets = [ "host" ];
  };

  # 5. Compartmentalized Wayland GUI App VMs (`kikko-app <name>`)
  appVms = {
    firefox     = guests.app-firefox;
    libreoffice = guests.app-libreoffice;
    # Optional: `antigravity = guests.app-antigravity;` (requires `system.allowUnfree = true;`),
    # `obs`, `kdenlive`, `localsend`, `syncthing`, `filen`, `obsidian`, `pinta`, `signal`
  };

  # 6. Polyglot Development & AI Coding Agent Sandbox VMs (`vmshell <name>`)
  #    Compose fleets with `./guests/<name>` + `vmLib.mixins.*` (see `docs/vm-profiles.md`).
  defaultVm = guests.sandbox;
  vms = {
    sandbox = guests.sandbox;
  };
}
