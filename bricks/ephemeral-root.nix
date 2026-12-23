# bricks/ephemeral-root.nix
/**
  Standalone Kikko foundation brick: symlink-free, filesystem-agnostic ephemeral
  blank root (`tmpfs` `/`) using kernel bind mounts only, separating immutable
  identity (`/persist/static`, verifiable via `bsdtar --format mtree` +
  `sha256sum -c` + `ssh-keygen -Y verify`) from bounded operational state
  (`/persist/state`, mounted `nodev,nosuid,noexec`).

  Ships three stock-CLI admin helpers: `kikko-persist-audit` (4-stage seal
  verifier), `kikko-persist-diff` (shows volatile `tmpfs` `/` writes & new
  `/var/lib/*` dirs that will vanish on reboot), and `kikko-persist-passwd`
  (atomic yescrypt password update + manifest refresh).

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.ephemeral-root ];
  kikko.bricks.ephemeralRoot = {
    layout = "ext4";
    rootSize = "2G";
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable           = true;       # Mount `/` on bounded volatile RAM `tmpfs` and persist only allowlisted paths
    layout           = "btrfs";    # "btrfs" | "ext4" | "xfs" | "zfs" | "custom"
    rootSize         = "2G";       # Bounded `tmpfs` size cap for `/` (e.g. "2G", "50%")
    persistMount     = "/persist"; # Mountpoint for encrypted backing store (`neededForBoot = true`)
    persistDevice    = "";         # Backing device/dataset override (empty = auto-derive from `layout`)
    btrfsSubvol      = "@";        # Btrfs subvolume mounted at `persistMount` when `layout = "btrfs"`
    zfsPool          = "rpool";    # OpenZFS pool name for `requestEncryptionCredentials` when `layout = "zfs"`
    persistMachineId = true;       # True = persist `/etc/machine-id` under `/persist/static` (preserves `journalctl -b -1`)
    extraStateDirs   = [];         # Additional `/var/lib/...` state dirs bind-mounted from `/persist/state` (`nodev,nosuid,noexec`)
  };
  # --- /config.h ---

  cfg         = config.kikko.bricks.ephemeralRoot;
  mkOpt       = type: default: description: lib.mkOption { inherit type default description; };
  diskoMapper = config.kikko.disko.mapperName or "crypted-root";
  diskoVg     = config.kikko.disko.vgName or "vg0";
  diskoPool   = config.kikko.disko.poolName or cfg.zfsPool;

  effDevice =
    if cfg.persistDevice != "" then cfg.persistDevice
    else ({ btrfs = "/dev/mapper/${diskoMapper}"; ext4 = "/dev/mapper/${diskoMapper}"; xfs = "/dev/${diskoVg}/root"; zfs = "${diskoPool}/root"; }).${cfg.layout} or "";

  # Never allow persistence traps (surviving user daemons, predictable PRNG seed, mutable shadow).
  forbiddenStatePrefixes = [ "/var/lib/systemd/linger" "/var/lib/systemd/random-seed" "/var/lib/dhcpcd" "/var/lib/dbus" "/etc/shadow" "/root" ];

  isSafeStateDir = p:
    builtins.match "/var/lib/[A-Za-z0-9._/@-]+" p != null
    && !(lib.hasInfix ".." p)
    && !(builtins.any (bad: p == bad || lib.hasPrefix "${bad}/" p) forbiddenStatePrefixes);

  vmOn = (config.kikko.bricks.vmIsolatedHost.enable or false) || (config.kikko.bricks.vmAppGuests.enable or false)
      || (config.kikko.bricks.vmGpuPassthrough.enable or false) || (config.kikko.bricks.vmSysGui.enable or false);

  allStateDirs = lib.unique (
    [ "/var/lib/nixos" ]
    ++ lib.optional (config.networking.wireless.iwd.enable or false) "/var/lib/iwd"
    ++ lib.optional (config.services.chrony.enable or false) "/var/lib/chrony"
    ++ lib.optional vmOn "/var/lib/kikko-vms"
    ++ cfg.extraStateDirs
  );

  persistFs = ({
    btrfs = { device = effDevice; fsType = "btrfs"; options = [ "subvol=${cfg.btrfsSubvol}" "compress=zstd:3" "noatime" "nodev" "nosuid" ]; neededForBoot = true; };
    ext4  = { device = effDevice; fsType = "ext4";  options = [ "noatime" "nodev" "nosuid" ]; neededForBoot = true; };
    xfs   = { device = effDevice; fsType = "xfs";   options = [ "noatime" "nodev" "nosuid" ]; neededForBoot = true; };
    zfs   = { device = effDevice; fsType = "zfs";   options = [ "zfsutil" ]; neededForBoot = true; };
  }).${cfg.layout} or {};

  mkBind = dev: opts: extra: { device = dev; fsType = "none"; options = [ "bind" ] ++ opts; depends = [ cfg.persistMount ]; } // extra;

  ext4BindMounts = lib.optionalAttrs (cfg.layout == "ext4") {
    "/nix"     = mkBind "${cfg.persistMount}/nix"     [ "nodev" "nosuid" ] { neededForBoot = true; };
    "/home"    = mkBind "${cfg.persistMount}/home"    [ "nodev" "nosuid" ] {};
    "/var/log" = mkBind "${cfg.persistMount}/var/log" [ "nodev" "nosuid" "noexec" ] {};
  };

  stateBindMounts = builtins.listToAttrs (map (dir: {
    name  = dir;
    value = mkBind "${cfg.persistMount}/state${dir}" [ "nodev" "nosuid" "noexec" ] { neededForBoot = dir == "/var/lib/nixos"; };
  }) allStateDirs);

  toolPath = lib.makeBinPath [ pkgs.coreutils pkgs.diffutils pkgs.findutils pkgs.gnugrep pkgs.libarchive pkgs.mkpasswd pkgs.openssh pkgs.util-linux ];

  persistAuditBin = pkgs.writeShellScriptBin "kikko-persist-audit" ''
    set -euo pipefail
    export PATH="${toolPath}"
    P=${lib.escapeShellArg cfg.persistMount}
    N="$P/static/nixos"
    SIG="''${1:-}" ID="''${2:-kikko-operator}"
    [ "$(findmnt -n -o FSTYPE /)" = "tmpfs" ] || { echo "FAIL: / is not tmpfs" >&2; exit 1; }
    findmnt -n -o TARGET,FSTYPE,OPTIONS "$P"
    [ -f "$N/SHA256SUMS" ] || { echo "FAIL: missing $N/SHA256SUMS" >&2; exit 1; }
    if [ -n "$SIG" ]; then
      [ -f "$N/SHA256SUMS.sig" ] || { echo "FAIL: missing $N/SHA256SUMS.sig" >&2; exit 1; }
      ssh-keygen -Y verify -f "$SIG" -I "$ID" -n kikko-seal-v1 -s "$N/SHA256SUMS.sig" < "$N/SHA256SUMS"
    elif [ -f "$N/SHA256SUMS.sig" ]; then
      echo "FAIL: SHA256SUMS.sig exists — supply <allowed_signers> as arg 1" >&2; exit 1
    fi
    (cd "$N"; sha256sum -c --strict --quiet SHA256SUMS); echo "SHA256SUMS OK"
    if [ -f "$N/PERSIST-STATIC.mtree" ]; then
      T="$(mktemp)"; trap 'rm -f "$T"' EXIT
      (cd "$P/static"; LC_ALL=C bsdtar --format mtree --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort) > "$T"
      diff -u "$N/PERSIST-STATIC.mtree" "$T"; echo "PERSIST-STATIC.mtree OK"
    fi
    if [ -f "$N/BOOT.sha256" ]; then
      (cd /boot; sha256sum -c --strict --quiet "$N/BOOT.sha256"); echo "BOOT.sha256 OK"
    fi
    echo "kikko-persist-audit: ALL CHECKS PASSED"
  '';

  persistDiffBin = pkgs.writeShellScriptBin "kikko-persist-diff" ''
    set -euo pipefail
    export PATH="${toolPath}"
    ROOT_FS="$(findmnt -n -o FSTYPE /)"
    [ "$ROOT_FS" = "tmpfs" ] || { echo "kikko-persist-diff: / is '$ROOT_FS', expected tmpfs" >&2; exit 1; }

    echo "=== Ephemeral /var/lib/* directories (add to extraStateDirs to keep) ==="
    FOUND_VAR=0
    if [ -d /var/lib ]; then
      while IFS= read -r -d "" d; do
        mountpoint -q "$d" && continue
        case "$(basename "$d")" in systemd|private|machines|portables|nixos|empty|misc) continue ;; esac
        echo "  $d"; FOUND_VAR=1
      done < <(LC_ALL=C find /var/lib -maxdepth 1 -mindepth 1 -type d -print0 | LC_ALL=C sort -z)
    fi
    [ "$FOUND_VAR" -eq 1 ] || echo "  (none)"

    echo "=== Ephemeral files on tmpfs / (will vanish on reboot) ==="
    FOUND_FILES=0
    while IFS= read -r -d "" f; do
      case "$f" in
        /etc/*|/.rw-etc/*|/bin/sh|/usr/bin/env|/var/cache/*|/var/tmp/*|/var/run|/var/lock|/var/db/*|/var/lib/systemd/*|/var/lib/private/*|/var/lib/nixos/*) continue ;;
      esac
      echo "  $f"; FOUND_FILES=1
    done < <(LC_ALL=C find / -xdev -mindepth 1 -not -type d -print0 | LC_ALL=C sort -z)
    [ "$FOUND_FILES" -eq 1 ] || echo "  (none)"
  '';

  persistPasswdBin = pkgs.writeShellScriptBin "kikko-persist-passwd" ''
    set -euo pipefail
    export PATH="${toolPath}"
    PERSIST=${lib.escapeShellArg cfg.persistMount}
    PW_DIR="$PERSIST/static/passwords" NIXOS_DIR="$PERSIST/static/nixos"

    if [ "''${1:-}" = "-h" ] || [ "''${1:-}" = "--help" ]; then
      echo "Usage: sudo kikko-persist-passwd <username>"; exit 0
    fi
    [ "$(id -u)" -eq 0 ] || { echo "kikko-persist-passwd: must run as root" >&2; exit 1; }
    [ "$#" -eq 1 ] || { echo "Usage: sudo kikko-persist-passwd <username>" >&2; exit 2; }
    USER_NAME="$1"
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "kikko-persist-passwd: invalid user '$USER_NAME'" >&2; exit 2; }
    grep -q "^''${USER_NAME}:" /etc/passwd || { echo "kikko-persist-passwd: user '$USER_NAME' not in /etc/passwd" >&2; exit 1; }

    [ ! -L "$PW_DIR" ] || { echo "kikko-persist-passwd: refusing symlink $PW_DIR" >&2; exit 1; }
    mkdir -p "$PW_DIR"; chown root:root "$PW_DIR"; chmod 0700 "$PW_DIR"
    PW_DEST="$PW_DIR/$USER_NAME"
    [ ! -L "$PW_DEST" ] || { echo "kikko-persist-passwd: refusing symlink $PW_DEST" >&2; exit 1; }

    PW_TMP="" MTREE_TMP="" SUMS_TMP=""
    cleanup() { rm -f "''${PW_TMP:-}" "''${MTREE_TMP:-}" "''${SUMS_TMP:-}"; }
    trap cleanup EXIT

    if [ -t 0 ]; then
      while true; do
        read -r -s -p "New password for '$USER_NAME': " PW1; echo ""
        read -r -s -p "Confirm password for '$USER_NAME': " PW2; echo ""
        [ -n "$PW1" ] && [ "$PW1" = "$PW2" ] && break
        echo "Empty or mismatched password; try again." >&2
      done
    else
      IFS= read -r PW1 || true
      IFS= read -r PW2 || true
      [ -n "$PW1" ] && [ "$PW1" = "$PW2" ] || { echo "kikko-persist-passwd: empty or mismatched stdin passwords" >&2; exit 1; }
    fi

    PW_TMP="$(mktemp "$PW_DIR/.pw.XXXXXX")"
    chown root:root "$PW_TMP"; chmod 0400 "$PW_TMP"
    printf '%s\n' "$PW1" | mkpasswd -m yescrypt -s > "$PW_TMP"
    unset PW1 PW2
    [ -s "$PW_TMP" ] || { echo "kikko-persist-passwd: empty password hash" >&2; exit 1; }
    mv -f "$PW_TMP" "$PW_DEST"; PW_TMP=""

    if [ -d "$NIXOS_DIR" ] && [ ! -L "$NIXOS_DIR" ]; then
      MTREE_TMP="$(mktemp)"
      (cd "$PERSIST/static" && LC_ALL=C bsdtar --format mtree --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort) > "$MTREE_TMP"
      install -o root -g root -m 0644 "$MTREE_TMP" "$NIXOS_DIR/PERSIST-STATIC.mtree"
      rm -f "$MTREE_TMP"; MTREE_TMP=""
      if [ -f "$NIXOS_DIR/SHA256SUMS" ] && [ ! -L "$NIXOS_DIR/SHA256SUMS" ]; then
        SUMS_TMP="$(mktemp)"
        (cd "$NIXOS_DIR" && while IFS= read -r -d "" f; do sha256sum "''${f#./}"; done < <(LC_ALL=C find . -maxdepth 2 -type f ! -path './.git/*' ! -name 'SHA256SUMS*' ! -name 'run-hydrate.sh' -print0 | LC_ALL=C sort -z)) > "$SUMS_TMP"
        install -o root -g root -m 0644 "$SUMS_TMP" "$NIXOS_DIR/SHA256SUMS"
        rm -f "$SUMS_TMP"; SUMS_TMP=""
      fi
      if [ -f "$NIXOS_DIR/SHA256SUMS.sig" ]; then
        echo "NOTE: $NIXOS_DIR/SHA256SUMS changed; re-sign SHA256SUMS.sig before running kikko-persist-audit." >&2
      fi
    fi
    echo "kikko-persist-passwd: updated $PW_DEST & refreshed manifests (apply via 'sudo nixos-rebuild switch' or reboot)."
  '';

  prepDirs =
    [ "${cfg.persistMount}/static/nixos" "${cfg.persistMount}/static/passwords" "${cfg.persistMount}/static/ssh" ]
    ++ lib.optionals (cfg.layout == "ext4") [ "${cfg.persistMount}/nix" "${cfg.persistMount}/home" "${cfg.persistMount}/var/log" ]
    ++ map (d: "${cfg.persistMount}/state${d}") allStateDirs;
in
{
  options.kikko.bricks.ephemeralRoot = {
    enable           = mkOpt lib.types.bool defaults.enable "Mount `/` on bounded volatile RAM `tmpfs` and persist only allowlisted paths.";
    layout           = mkOpt (lib.types.enum [ "btrfs" "ext4" "xfs" "zfs" "custom" ]) defaults.layout "Underlying encrypted Disko filesystem layout mounted at `persistMount`.";
    rootSize         = mkOpt lib.types.str defaults.rootSize "Bounded `tmpfs` size cap for `/` (`^[0-9]+[MG%]$`).";
    persistMount     = mkOpt lib.types.str defaults.persistMount "Mountpoint for persistent encrypted backing store (`neededForBoot = true`).";
    persistDevice    = mkOpt lib.types.str defaults.persistDevice "Optional explicit device/dataset for `persistMount` (empty auto-derives from `layout`).";
    btrfsSubvol      = mkOpt lib.types.str defaults.btrfsSubvol "Btrfs subvolume mounted at `persistMount` when `layout = \"btrfs\"`.";
    zfsPool          = mkOpt lib.types.str defaults.zfsPool "OpenZFS pool name requested in initrd when `layout = \"zfs\"`.";
    persistMachineId = mkOpt lib.types.bool defaults.persistMachineId "Persist `/etc/machine-id` under `/persist/static/machine-id`.";
    extraStateDirs   = mkOpt (lib.types.listOf lib.types.str) defaults.extraStateDirs "Additional `/var/lib/...` mutable dirs persisted under `/persist/state` (`nodev,nosuid,noexec`).";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      { assertion = config.users.mutableUsers == false; message = "ephemeralRoot requires users.mutableUsers = false (with hashedPasswordFile under ${cfg.persistMount}/static/passwords/)."; }
      { assertion = config.boot.initrd.systemd.enable == true; message = "ephemeralRoot requires boot.initrd.systemd.enable = true."; }
      { assertion = builtins.match "[0-9]+[MG%]" cfg.rootSize != null; message = "ephemeralRoot.rootSize ('${cfg.rootSize}') must match [0-9]+[MG%]."; }
      { assertion = builtins.match "/[A-Za-z0-9._-]+" cfg.persistMount != null && !(lib.hasInfix ".." cfg.persistMount); message = "ephemeralRoot.persistMount ('${cfg.persistMount}') must be a single clean top-level absolute path."; }
      { assertion = builtins.all isSafeStateDir cfg.extraStateDirs; message = "ephemeralRoot.extraStateDirs contains a forbidden or invalid path."; }
    ];

    users.mutableUsers         = lib.mkDefault false;
    boot.initrd.systemd.enable = lib.mkDefault true;

    services.btrfs.autoScrub.fileSystems  = lib.mkIf (cfg.layout == "btrfs") (lib.mkForce [ cfg.persistMount ]);
    boot.zfs.requestEncryptionCredentials = lib.mkIf (cfg.layout == "zfs") (lib.mkDefault [ diskoPool ]);

    boot.initrd.systemd.services.kikko-persist-prep = {
      description = "Prepare Kikko Ephemeral-Root /persist Hierarchy";
      wantedBy    = [ "initrd-fs.target" ];
      before      = [ "initrd-fs.target" "sysroot-nix.mount" "sysroot-etc-nixos.mount" "sysroot-var-lib-nixos.mount" "sysroot-etc-machine\\x2did.mount" ];
      unitConfig  = { DefaultDependencies = false; RequiresMountsFor = [ "/sysroot${cfg.persistMount}" ]; };
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        set -euo pipefail
        DIRS=(${lib.escapeShellArgs (map (p: "/sysroot${p}") prepDirs)})
        for d in "''${DIRS[@]}"; do mkdir -p "$d"; done
        chmod 0700 "/sysroot${cfg.persistMount}/static/passwords" "/sysroot${cfg.persistMount}/static/ssh"
        if [ ! -f "/sysroot${cfg.persistMount}/static/nixos/flake.nix" ] && [ -f "/sysroot${cfg.persistMount}/etc/nixos/flake.nix" ]; then
          cp -a "/sysroot${cfg.persistMount}/etc/nixos/." "/sysroot${cfg.persistMount}/static/nixos/"
        fi
        if [ ! -f "/sysroot${cfg.persistMount}/state/var/lib/nixos/uid-map" ] && [ -d "/sysroot${cfg.persistMount}/var/lib/nixos" ]; then
          cp -an "/sysroot${cfg.persistMount}/var/lib/nixos/." "/sysroot${cfg.persistMount}/state/var/lib/nixos/" || true
        fi
        ${lib.optionalString cfg.persistMachineId ''
          MID="/sysroot${cfg.persistMount}/static/machine-id"
          if [ ! -s "$MID" ]; then
            head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$MID"
            printf '\n' >> "$MID"
            chmod 0444 "$MID"
          fi
        ''}
      '';
    };

    fileSystems = {
      "/" = lib.mkForce { device = "none"; fsType = "tmpfs"; options = [ "defaults" "size=${cfg.rootSize}" "mode=755" ]; };
      "/etc/nixos" = mkBind "${cfg.persistMount}/static/nixos" [ "nodev" "nosuid" "noexec" ] {};
    }
    // lib.optionalAttrs (cfg.layout != "custom") { ${cfg.persistMount} = persistFs; }
    // lib.optionalAttrs cfg.persistMachineId { "/etc/machine-id" = mkBind "${cfg.persistMount}/static/machine-id" [] { neededForBoot = true; }; }
    // ext4BindMounts
    // stateBindMounts;

    services.openssh.hostKeys = lib.mkIf (config.services.openssh.enable or false) (lib.mkOverride 90 [
      { path = "${cfg.persistMount}/static/ssh/ssh_host_ed25519_key"; type = "ed25519"; }
    ]);

    environment.systemPackages = [ persistAuditBin persistDiffBin persistPasswdBin pkgs.libarchive ];
  };
}
