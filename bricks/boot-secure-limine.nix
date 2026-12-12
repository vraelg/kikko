# bricks/boot-secure-limine.nix
/**
  Standalone Kikko foundation brick: replaces unsigned GRUB2 on plaintext FAT32
  `/boot` with NixOS 26.05's hardened `boot.loader.limine` bootloader enforcing
  config/kernel/initrd checksum verification (`validateChecksums = true`,
  `panicOnChecksumMismatch = true`, `enrollConfig = true`), disabled boot-time
  cmdline editing (`enableEditor = false`), `sbctl` Secure Boot signing, and
  optional `tpm2-tools` / `tpm2-totp` / `systemd-cryptenroll` pre-passphrase
  Measured Boot helpers (`kikko-boot-enroll`).

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.boot-secure-limine ];
  kikko.bricks.bootSecureLimine = {
    secureBoot = true;
    panicOnChecksumMismatch = true;
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable                  = true;    # Replace GRUB2 with hardened Limine EFI bootloader
    secureBoot              = true;    # Sign Limine EFI binary with `sbctl` (enroll keys in UEFI Setup Mode)
    panicOnChecksumMismatch = true;    # Halt boot immediately if kernel, initrd, or limine.conf checksum fails
    enableEditor            = false;   # Disable interactive kernel cmdline editor (`init=/bin/sh` / `lockdown=none`)
    maxGenerations          = 10;      # Cap generations stored on ESP to prevent `/boot` exhaustion
    efiSysMountPoint        = "/boot"; # ESP mountpoint (2G FAT32 recommended for Limine)
    enableTpm2Tools         = true;    # Install `sbctl`, `tpm2-tools`, and `tpm2-totp` for pre-passphrase Measured Boot
    tpm2Pcrs                = "0+2+7"; # Default TPM2 PCR bank set bound by `kikko-boot-enroll --enroll-tpm2-pin`
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.bootSecureLimine;
  mkOpt = type: default: description: lib.mkOption { inherit type default description; };

  bootEnrollBin = pkgs.writeShellScriptBin "kikko-boot-enroll" ''
    set -euo pipefail
    PCRS=${lib.escapeShellArg cfg.tpm2Pcrs}
    CMD="''${1:-status}"
    case "$CMD" in
      status|--status)
        echo "==> UEFI Secure Boot status (sbctl)"
        ${pkgs.sbctl}/bin/sbctl status || true
        echo "==> TPM2 device presence"
        if [ -e /dev/tpmrm0 ]; then
          echo "TPM2 resource manager present: /dev/tpmrm0"
        else
          echo "No /dev/tpmrm0 detected on this system."
        fi ;;
      create-keys|--create-keys)
        [ "$(${pkgs.coreutils}/bin/id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
        ${pkgs.sbctl}/bin/sbctl create-keys ;;
      enroll-sbctl|--enroll-sbctl)
        [ "$(${pkgs.coreutils}/bin/id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
        echo "Enrolling owner-only Secure Boot keys (omits --microsoft so third-party shims cannot unseal TPM2 PCR 7)..."
        ${pkgs.sbctl}/bin/sbctl enroll-keys --firmware-builtin
        echo "NEXT STEP (REQUIRED BEFORE ENABLING SECURE BOOT IN UEFI): run 'sudo nixos-rebuild boot' to sign Limine EFI!" ;;
      enroll-sbctl-microsoft|--enroll-sbctl-microsoft)
        [ "$(${pkgs.coreutils}/bin/id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
        echo "Enrolling Secure Boot keys WITH Microsoft Option-ROM compatibility (note: weakens PCR 7 TPM2 sealing)..."
        ${pkgs.sbctl}/bin/sbctl enroll-keys --microsoft --firmware-builtin
        echo "NEXT STEP (REQUIRED BEFORE ENABLING SECURE BOOT IN UEFI): run 'sudo nixos-rebuild boot' to sign Limine EFI!" ;;
      enroll-tpm2-pin|--enroll-tpm2-pin)
        [ "$(${pkgs.coreutils}/bin/id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
        DEV="''${2:-}"
        [ -n "$DEV" ] || { echo "Usage: kikko-boot-enroll --enroll-tpm2-pin /dev/disk/by-partlabel/disk-main-root" >&2; exit 2; }
        ${pkgs.systemd}/bin/systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs="$PCRS" --tpm2-with-pin=yes -- "$DEV" ;;
      init-tpm2-totp|--init-tpm2-totp)
        [ "$(${pkgs.coreutils}/bin/id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
        # tpm2-totp requires comma-separated PCR indices (e.g. "0,2,7"), unlike systemd-cryptenroll's "+".
        TOTP_PCRS="''${PCRS//+/,}"
        ${pkgs.tpm2-totp}/bin/tpm2-totp init --pcrs="$TOTP_PCRS" ;;
      -h|--help)
        echo "Usage: kikko-boot-enroll [--status | --create-keys | --enroll-sbctl | --enroll-sbctl-microsoft | --enroll-tpm2-pin <dev> | --init-tpm2-totp]" ;;
      *)
        echo "kikko-boot-enroll: unknown subcommand '$CMD'" >&2
        exit 2 ;;
    esac
  '';
in
{
  options.kikko.bricks.bootSecureLimine = {
    enable                  = mkOpt lib.types.bool defaults.enable "Replace GRUB2 with hardened Limine EFI bootloader + checksum/Secure Boot enforcement.";
    secureBoot              = mkOpt lib.types.bool defaults.secureBoot "Sign Limine EFI binary via `sbctl` (enroll keys first with `kikko-boot-enroll`).";
    panicOnChecksumMismatch = mkOpt lib.types.bool defaults.panicOnChecksumMismatch "Halt boot on any kernel, initrd, or `limine.conf` checksum mismatch.";
    enableEditor            = mkOpt lib.types.bool defaults.enableEditor "Allow editing kernel cmdline at boot (keep `false` to prevent `init=/bin/sh` bypass).";
    maxGenerations          = mkOpt lib.types.int defaults.maxGenerations "Maximum NixOS generations retained on the ESP (2..50).";
    efiSysMountPoint        = mkOpt lib.types.str defaults.efiSysMountPoint "EFI System Partition mountpoint (`/boot`).";
    enableTpm2Tools         = mkOpt lib.types.bool defaults.enableTpm2Tools "Install `sbctl`, `tpm2-tools`, `tpm2-totp`, and `kikko-boot-enroll`.";
    tpm2Pcrs                = mkOpt lib.types.str defaults.tpm2Pcrs "TPM2 PCR list bound by `kikko-boot-enroll` (e.g. `0+2+7`).";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.maxGenerations >= 2 && cfg.maxGenerations <= 50;
        message   = "kikko.bricks.bootSecureLimine.maxGenerations must be within 2..50.";
      }
      {
        assertion = builtins.match "^([0-9]|1[0-9]|2[0-3])(\\+([0-9]|1[0-9]|2[0-3]))*$" cfg.tpm2Pcrs != null;
        message   = "kikko.bricks.bootSecureLimine.tpm2Pcrs ('${cfg.tpm2Pcrs}') must be '+'-separated PCR indices in 0..23 (e.g. '0+2+7').";
      }
      {
        assertion = (!cfg.secureBoot) || cfg.panicOnChecksumMismatch;
        message   = "kikko.bricks.bootSecureLimine: secureBoot = true requires panicOnChecksumMismatch = true (enrollConfig).";
      }
    ];

    boot.loader = {
      grub.enable         = lib.mkForce false;
      systemd-boot.enable = lib.mkForce false;
      efi = {
        efiSysMountPoint     = lib.mkDefault cfg.efiSysMountPoint;
        canTouchEfiVariables = lib.mkDefault true;
      };
      limine = {
        enable                  = true;
        efiSupport              = true;
        biosSupport             = false;
        enableEditor            = cfg.enableEditor;
        maxGenerations          = cfg.maxGenerations;
        validateChecksums       = true;
        panicOnChecksumMismatch = cfg.panicOnChecksumMismatch;
        enrollConfig            = cfg.panicOnChecksumMismatch;
        secureBoot.enable       = cfg.secureBoot;
      };
    };

    security.tpm2 = lib.mkIf cfg.enableTpm2Tools {
      enable = lib.mkDefault true;
    };

    environment.systemPackages =
      [ pkgs.sbctl bootEnrollBin ]
      ++ lib.optionals cfg.enableTpm2Tools [
        pkgs.tpm2-tools
        pkgs.tpm2-totp
      ];
  };
}
