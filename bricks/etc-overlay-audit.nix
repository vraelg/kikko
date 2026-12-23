# bricks/etc-overlay-audit.nix
/**
  Standalone Kikko foundation brick: NixOS 26.05 native EROFS + composefs `/etc`
  overlay (`system.etc.overlay.enable = true`) paired with `kikko-etc-diff`, a
  minimal stock-CLI drift helper emitting Chimera-style `A` (Added/Stray),
  `M` (Modified), and `D` (Deleted via OverlayFS `0:0` whiteout) lines against
  `/.rw-etc/upper`, unexpected top-level `/` entries, systemd linger traps, and
  `/root` dotfiles.

  Defaults to kernel-enforced read-only EROFS `/etc` (`mutable = false`) backed
  by `userborn`, bind-mounting `nixosConfigDir` (`/var/lib/kikko-nixos`) onto
  `/etc/nixos` and storing OpenSSH host keys under `sshHostKeyDir`
  (`/var/lib/kikko-ssh`). When composed with `ephemeral-root`, `/etc/nixos` and
  SSH host keys defer cleanly to `/persist/static/`.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.etc-overlay-audit ];
  kikko.bricks.etcOverlayAudit = {
    mutable = false; # Set true for mutable `/.rw-etc/upper` with `kikko-etc-diff` A/M/D tracking
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable         = true;                   # Enable NixOS EROFS + composefs `/etc` overlay & `kikko-etc-diff`
    mutable        = false;                  # False = kernel read-only `/etc`; true = runtime edits land in `/.rw-etc/upper`
    nixosConfigDir = "/var/lib/kikko-nixos"; # Persistent dir bind-mounted onto `/etc/nixos` (deferred when ephemeral-root is active)
    sshHostKeyDir  = "/var/lib/kikko-ssh";   # Persistent dir for SSH host keys when `/etc` is ro (deferred when ephemeral-root is active)
  };
  # --- /config.h ---

  cfg         = config.kikko.bricks.etcOverlayAudit;
  ephemeralOn = config.kikko.bricks.ephemeralRoot.enable or false;
  mkOpt       = type: default: description: lib.mkOption { inherit type default description; };
  toolPath    = lib.makeBinPath [ pkgs.coreutils pkgs.findutils pkgs.util-linux ];

  etcDiffBin = pkgs.writeShellScriptBin "kikko-etc-diff" ''
    set -euo pipefail
    export PATH="${toolPath}"
    EXPECT_RO=${if cfg.mutable then "0" else "1"}

    if [ "''${1:-}" = "-h" ] || [ "''${1:-}" = "--help" ]; then
      echo "Usage: kikko-etc-diff"
      echo "Verifies /etc overlay state and prints Chimera-style A (Added), M (Modified), D (Deleted) drift."
      exit 0
    fi
    [ "$#" -eq 0 ] || { echo "kikko-etc-diff: unexpected argument '$1'" >&2; exit 2; }

    DRIFT=0
    ETC_FSTYPE="$(findmnt -n -o FSTYPE /etc 2>/dev/null || echo unknown)"
    ETC_OPTS="$(findmnt -n -o OPTIONS /etc 2>/dev/null || echo "")"
    if [ "$ETC_FSTYPE" != "overlay" ]; then
      echo "M /etc (expected overlay, found $ETC_FSTYPE)"; DRIFT=1
    else
      case ",$ETC_OPTS," in
        *,ro,*) echo "# /etc: overlay ro (immutable EROFS)" ;;
        *)
          if [ "$EXPECT_RO" -eq 1 ]; then
            echo "M /etc (expected immutable ro overlay, mounted rw)"; DRIFT=1
          fi
          if [ -d /.rw-etc/upper ]; then
            while IFS= read -r -d "" entry; do
              rel="''${entry#/.rw-etc/upper/}"
              if [ -c "$entry" ] && [ "$(stat -c '%t:%T' "$entry" 2>/dev/null || echo "")" = "0:0" ]; then
                echo "D /etc/$rel"; DRIFT=1
              elif [ -d "$entry" ] && [ -d "/run/current-system/etc/$rel" ] && [ -n "$(find "$entry" -mindepth 1 -maxdepth 1 2>/dev/null | head -n 1)" ]; then
                continue
              elif [ -e "/run/current-system/etc/$rel" ] || [ -L "/run/current-system/etc/$rel" ]; then
                echo "M /etc/$rel"; DRIFT=1
              else
                echo "A /etc/$rel"; DRIFT=1
              fi
            done < <(LC_ALL=C find /.rw-etc/upper -mindepth 1 -print0 | LC_ALL=C sort -z)
          fi ;;
      esac
    fi

    while IFS= read -r -d "" top; do
      name="$(basename "$top")"
      case "$name" in
        bin|boot|dev|etc|home|lib|lib64|mnt|nix|opt|persist|proc|root|run|sbin|srv|sys|tmp|usr|var|.rw-etc|.snapshots|lost+found) ;;
        *) echo "A /$name"; DRIFT=1 ;;
      esac
    done < <(LC_ALL=C find / -maxdepth 1 -mindepth 1 -print0 | LC_ALL=C sort -z)

    if [ -d /var/lib/systemd/linger ]; then
      while IFS= read -r -d "" lg; do
        echo "A $lg"; DRIFT=1
      done < <(LC_ALL=C find /var/lib/systemd/linger -mindepth 1 -print0 | LC_ALL=C sort -z)
    fi
    if [ -d /root ]; then
      for rf in /root/.bashrc /root/.profile /root/.bash_profile /root/.zshrc /root/.ssh/authorized_keys; do
        if [ -e "$rf" ] || [ -L "$rf" ]; then echo "A $rf"; DRIFT=1; fi
      done
    fi

    [ "$DRIFT" -eq 0 ] || exit 1
    echo "kikko-etc-diff: CLEAN (zero stray, modified, or deleted entries)"
  '';
in
{
  options.kikko.bricks.etcOverlayAudit = {
    enable         = mkOpt lib.types.bool defaults.enable "Enable NixOS EROFS + composefs `/etc` overlay and `kikko-etc-diff`.";
    mutable        = mkOpt lib.types.bool defaults.mutable "False = kernel read-only `/etc`; true = runtime edits land in `/.rw-etc/upper` for `kikko-etc-diff` A/M/D auditing.";
    nixosConfigDir = mkOpt lib.types.str defaults.nixosConfigDir "Persistent directory bind-mounted onto `/etc/nixos` when `ephemeral-root` is inactive.";
    sshHostKeyDir  = mkOpt lib.types.str defaults.sshHostKeyDir "Persistent directory for OpenSSH host keys when `/etc` is read-only and `ephemeral-root` is inactive.";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      { assertion = config.boot.initrd.systemd.enable == true; message = "etcOverlayAudit requires boot.initrd.systemd.enable = true."; }
      { assertion = (!cfg.mutable) -> (config.services.userborn.enable || config.systemd.sysusers.enable); message = "etcOverlayAudit (ro) requires services.userborn.enable or systemd.sysusers.enable."; }
      { assertion = (!cfg.mutable) -> (config.users.mutableUsers == false); message = "etcOverlayAudit (ro) requires users.mutableUsers = false."; }
      { assertion = builtins.match "/var/lib/[A-Za-z0-9._-]+" cfg.nixosConfigDir != null && builtins.match "/var/lib/[A-Za-z0-9._-]+" cfg.sshHostKeyDir != null; message = "etcOverlayAudit nixosConfigDir and sshHostKeyDir must live under /var/lib/<name>."; }
    ];

    boot.initrd.systemd.enable = lib.mkDefault true;
    system.etc.overlay = { enable = true; mutable = cfg.mutable; };

    # Ensure mountpoints exist inside the read-only EROFS `/etc` image as real dirs/files
    # (NOT symlinks — systemd rejects bind mounts onto non-canonical symlink targets).
    environment.etc = {
      "nixos/.keep".text = "";
    } // lib.optionalAttrs (ephemeralOn && (config.kikko.bricks.ephemeralRoot.persistMachineId or false)) {
      "machine-id" = {
        text = lib.mkDefault "";
        mode = lib.mkDefault "0444";
      };
    };

    systemd.tmpfiles.rules = lib.mkIf (!ephemeralOn) [
      "d ${cfg.nixosConfigDir} 0755 root root -"
      "d ${cfg.sshHostKeyDir} 0700 root root -"
    ];
    systemd.services.kikko-etc-nixos-prep = lib.mkIf (!ephemeralOn) {
      wantedBy = [ "local-fs.target" ];
      after = [ "systemd-remount-fs.service" ];
      before = [ "etc-nixos.mount" "local-fs.target" ];
      unitConfig = { DefaultDependencies = false; RequiresMountsFor = [ "/var/lib" ]; };
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/mkdir -p ${cfg.nixosConfigDir}"; };
    };
    fileSystems."/etc/nixos" = lib.mkIf (!ephemeralOn) (lib.mkDefault {
      device = cfg.nixosConfigDir;
      fsType = "none";
      options = [ "bind" "nodev" "nosuid" "noexec" ];
    });

    services.openssh.hostKeys = lib.mkIf ((!cfg.mutable) && (!ephemeralOn) && (config.services.openssh.enable or false)) (lib.mkOverride 95 [
      { path = "${cfg.sshHostKeyDir}/ssh_host_ed25519_key"; type = "ed25519"; }
    ]);

    services.userborn.enable = lib.mkIf (!cfg.mutable) (lib.mkDefault true);
    users.mutableUsers       = lib.mkIf (!cfg.mutable) (lib.mkDefault false);

    environment.systemPackages = [ etcDiffBin ];
  };
}
