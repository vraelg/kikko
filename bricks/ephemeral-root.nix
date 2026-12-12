# bricks/ephemeral-root.nix
/**
  Standalone Kikko foundation brick: filesystem-agnostic ephemeral blank root
  (`tmpfs` `/`) with strict separation between immutable identity
  (`/persist/static`, cryptographically verifiable with stock `bsdtar --format
  mtree` + `sha256sum -c` + `ssh-keygen -Y verify`) and bounded operational
  state (`/persist/state`, mounted `nodev,nosuid,noexec`).

  Works across all 4 Kikko Disko layouts (`btrfs`, `ext4`, `xfs`, `zfs`) and
  custom partition tables with zero repartitioning: `/` is wiped to a clean
  bounded RAM `tmpfs` on every reboot while the underlying encrypted root
  store mounts at `/persist` (`neededForBoot = true`).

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
    extraStateDirs   = [];         # Additional `/var/lib/...` state directories bind-mounted from `/persist/state` (`nodev,nosuid,noexec`)
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.ephemeralRoot;
  mkOpt = type: default: description: lib.mkOption { inherit type default description; };

  diskoMapper = config.kikko.disko.mapperName or "crypted-root";
  diskoVg     = config.kikko.disko.vgName or "vg0";
  diskoPool   = config.kikko.disko.poolName or cfg.zfsPool;

  effDevice =
    if cfg.persistDevice != "" then cfg.persistDevice
    else if cfg.layout == "btrfs" then "/dev/mapper/${diskoMapper}"
    else if cfg.layout == "ext4" then "/dev/mapper/${diskoMapper}"
    else if cfg.layout == "xfs" then "/dev/${diskoVg}/root"
    else if cfg.layout == "zfs" then "${diskoPool}/root"
    else "";

  # Never allow security-critical persistence traps (surviving user daemons, predictable PRNG seed, mutable shadow).
  forbiddenStatePrefixes = [
    "/var/lib/systemd/linger"
    "/var/lib/systemd/random-seed"
    "/var/lib/dhcpcd"
    "/var/lib/dbus"
    "/etc/shadow"
    "/root"
  ];

  # Strictly allowlist `/var/lib/<subpath>` for mutable runtime state (never `/etc`, `/nix`, `/home`, or `/root`).
  isSafeStateDir = p:
    builtins.match "/var/lib/[A-Za-z0-9._/@-]+" p != null
    && !(lib.hasInfix ".." p)
    && !(builtins.any (bad: p == bad || lib.hasPrefix "${bad}/" p) forbiddenStatePrefixes);

  baseStateDirs =
    [ "/var/lib/nixos" ]
    ++ lib.optional (config.networking.wireless.iwd.enable or false) "/var/lib/iwd"
    ++ lib.optional (config.services.chrony.enable or false) "/var/lib/chrony"
    ++ lib.optional ((config.kikko.bricks.vmIsolatedHost.enable or false)
                     || (config.kikko.bricks.vmAppGuests.enable or false)
                     || (config.kikko.bricks.vmGpuPassthrough.enable or false)
                     || (config.kikko.bricks.vmSysGui.enable or false)) "/var/lib/kikko-vms";

  allStateDirs = lib.unique (baseStateDirs ++ cfg.extraStateDirs);

  persistFs =
    if cfg.layout == "btrfs" then {
      device        = effDevice;
      fsType        = "btrfs";
      options       = [ "subvol=${cfg.btrfsSubvol}" "compress=zstd:3" "noatime" "nodev" "nosuid" ];
      neededForBoot = true;
    } else if cfg.layout == "ext4" then {
      device        = effDevice;
      fsType        = "ext4";
      options       = [ "noatime" "nodev" "nosuid" ];
      neededForBoot = true;
    } else if cfg.layout == "xfs" then {
      device        = effDevice;
      fsType        = "xfs";
      options       = [ "noatime" "nodev" "nosuid" ];
      neededForBoot = true;
    } else if cfg.layout == "zfs" then {
      device        = effDevice;
      fsType        = "zfs";
      options       = [ "zfsutil" ];
      neededForBoot = true;
    } else {};

  ext4BindMounts = lib.optionalAttrs (cfg.layout == "ext4") {
    "/nix" = {
      device        = "${cfg.persistMount}/nix";
      fsType        = "none";
      options       = [ "bind" "nodev" "nosuid" ];
      depends       = [ cfg.persistMount ];
      neededForBoot = true;
    };
    "/home" = {
      device  = "${cfg.persistMount}/home";
      fsType  = "none";
      options = [ "bind" "nodev" "nosuid" ];
      depends = [ cfg.persistMount ];
    };
    "/var/log" = {
      device  = "${cfg.persistMount}/var/log";
      fsType  = "none";
      options = [ "bind" "nodev" "nosuid" "noexec" ];
      depends = [ cfg.persistMount ];
    };
  };

  stateBindMounts = builtins.listToAttrs (map (dir: {
    name = dir;
    value = {
      device        = "${cfg.persistMount}/state${dir}";
      fsType        = "none";
      options       = [ "bind" "nodev" "nosuid" "noexec" ];
      depends       = [ cfg.persistMount ];
      neededForBoot = dir == "/var/lib/nixos";
    };
  }) allStateDirs);

  # Zero-Kikko-code audit helper invoking ONLY well-understood stock CLI utilities:
  # `findmnt`, `ssh-keygen -Y verify`, `sha256sum -c`, `bsdtar --format mtree`, and `diff -u`.
  persistAuditBin = pkgs.writeShellScriptBin "kikko-persist-audit" ''
    set -euo pipefail
    PERSIST=${lib.escapeShellArg cfg.persistMount}
    NIXOS_DIR="$PERSIST/static/nixos"
    ALLOWED_SIGNERS="''${1:-}"
    PRINCIPAL="''${2:-kikko-operator}"

    echo "==> 1. Checking ephemeral tmpfs root and /persist mount"
    ROOT_FS="$(${pkgs.util-linux}/bin/findmnt -n -o FSTYPE /)"
    [ "$ROOT_FS" = "tmpfs" ] || { echo "FAIL: / is '$ROOT_FS', expected tmpfs" >&2; exit 1; }
    ${pkgs.util-linux}/bin/findmnt -n -o TARGET,FSTYPE,OPTIONS "$PERSIST"

    [ -f "$NIXOS_DIR/SHA256SUMS" ] || { echo "FAIL: missing sealed $NIXOS_DIR/SHA256SUMS (run kikko-brick.janet seal first)" >&2; exit 1; }
    echo "==> 2. Verifying SHA256SUMS (stock sha256sum -c)"
    if [ -n "$ALLOWED_SIGNERS" ]; then
      [ -f "$NIXOS_DIR/SHA256SUMS.sig" ] || { echo "FAIL: --allowed-signers supplied but $NIXOS_DIR/SHA256SUMS.sig is missing!" >&2; exit 1; }
      ${pkgs.openssh}/bin/ssh-keygen -Y verify -f "$ALLOWED_SIGNERS" -I "$PRINCIPAL" -n kikko-seal-v1 -s "$NIXOS_DIR/SHA256SUMS.sig" < "$NIXOS_DIR/SHA256SUMS"
    elif [ -f "$NIXOS_DIR/SHA256SUMS.sig" ]; then
      echo "FAIL: $NIXOS_DIR/SHA256SUMS.sig exists — supply <allowed_signers> as arg 1 to verify signature!" >&2
      exit 1
    fi
    (cd "$NIXOS_DIR" && ${pkgs.coreutils}/bin/sha256sum -c --strict --quiet SHA256SUMS)
    echo "    SHA256SUMS OK"

    if [ -f "$NIXOS_DIR/PERSIST-STATIC.mtree" ]; then
      echo "==> 3. Comparing live $PERSIST/static (excl. ./nixos) against sealed PERSIST-STATIC.mtree (stock bsdtar)"
      TMP_MTREE="$(${pkgs.coreutils}/bin/mktemp)"
      trap '${pkgs.coreutils}/bin/rm -f "$TMP_MTREE"' EXIT
      (cd "$PERSIST/static" && LC_ALL=C ${pkgs.libarchive}/bin/bsdtar --format mtree --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C ${pkgs.coreutils}/bin/sort) > "$TMP_MTREE"
      ${pkgs.diffutils}/bin/diff -u "$NIXOS_DIR/PERSIST-STATIC.mtree" "$TMP_MTREE"
      echo "    PERSIST-STATIC.mtree OK"
    fi

    if [ -f "$NIXOS_DIR/BOOT.sha256" ]; then
      echo "==> 4. Verifying /boot assets against BOOT.sha256 (stock sha256sum -c)"
      (cd /boot && ${pkgs.coreutils}/bin/sha256sum -c --strict --quiet "$NIXOS_DIR/BOOT.sha256")
      echo "    BOOT.sha256 OK"
    fi
    echo "kikko-persist-audit: ALL CHECKS PASSED"
  '';

  prepDirs =
    [
      "${cfg.persistMount}/static/nixos"
      "${cfg.persistMount}/static/passwords"
      "${cfg.persistMount}/static/ssh"
    ]
    ++ lib.optionals (cfg.layout == "ext4") [
      "${cfg.persistMount}/nix"
      "${cfg.persistMount}/home"
      "${cfg.persistMount}/var/log"
    ]
    ++ map (d: "${cfg.persistMount}/state${d}") allStateDirs;
in
{
  options.kikko.bricks.ephemeralRoot = {
    enable           = mkOpt lib.types.bool defaults.enable "Mount `/` on bounded volatile RAM `tmpfs` and persist only explicitly allowlisted paths.";
    layout           = mkOpt (lib.types.enum [ "btrfs" "ext4" "xfs" "zfs" "custom" ]) defaults.layout "Underlying encrypted Disko filesystem layout mounted at `persistMount`.";
    rootSize         = mkOpt lib.types.str defaults.rootSize "Bounded `tmpfs` size cap for `/` (must match `^[0-9]+[MG%]$`).";
    persistMount     = mkOpt lib.types.str defaults.persistMount "Mountpoint for persistent encrypted backing store (`neededForBoot = true`).";
    persistDevice    = mkOpt lib.types.str defaults.persistDevice "Optional explicit device/dataset for `persistMount` (empty auto-derives from `layout`).";
    btrfsSubvol      = mkOpt lib.types.str defaults.btrfsSubvol "Btrfs subvolume mounted at `persistMount` when `layout = \"btrfs\"`.";
    zfsPool          = mkOpt lib.types.str defaults.zfsPool "OpenZFS pool name requested in initrd when `layout = \"zfs\"`.";
    persistMachineId = mkOpt lib.types.bool defaults.persistMachineId "Persist `/etc/machine-id` under `/persist/static/machine-id` instead of generating a fresh ephemeral ID per boot.";
    extraStateDirs   = mkOpt (lib.types.listOf lib.types.str) defaults.extraStateDirs "Additional `/var/lib/...` mutable directories persisted under `/persist/state` (`nodev,nosuid,noexec`).";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.users.mutableUsers == false;
        message   = "kikko.bricks.ephemeralRoot requires users.mutableUsers = false (with hashedPassword / hashedPasswordFile under ${cfg.persistMount}/static/passwords/) so volatile tmpfs / cannot wipe /etc/shadow on reboot.";
      }
      {
        assertion = config.boot.initrd.systemd.enable == true;
        message   = "kikko.bricks.ephemeralRoot requires boot.initrd.systemd.enable = true for deterministic Stage-1 /persist mount ordering.";
      }
      {
        assertion = builtins.match "[0-9]+[MG%]" cfg.rootSize != null;
        message   = "kikko.bricks.ephemeralRoot.rootSize ('${cfg.rootSize}') must be bounded (e.g. '2G' or '50%').";
      }
      {
        assertion = builtins.match "/[A-Za-z0-9._-]+" cfg.persistMount != null && !(lib.hasInfix ".." cfg.persistMount);
        message   = "kikko.bricks.ephemeralRoot.persistMount ('${cfg.persistMount}') must be a single clean top-level absolute path.";
      }
      {
        assertion = builtins.all isSafeStateDir cfg.extraStateDirs;
        message   = "kikko.bricks.ephemeralRoot.extraStateDirs contains a forbidden or invalid path (linger, random-seed, dhcpcd, dbus, /etc/shadow, and /root are forbidden).";
      }
    ];

    users.mutableUsers        = lib.mkDefault false;
    boot.initrd.systemd.enable = lib.mkDefault true;

    # Ensure Btrfs autoScrub targets `/persist` instead of tmpfs `/` and ZFS prompts in initrd.
    services.btrfs.autoScrub.fileSystems = lib.mkIf (cfg.layout == "btrfs") (lib.mkForce [ cfg.persistMount ]);
    boot.zfs.requestEncryptionCredentials = lib.mkIf (cfg.layout == "zfs") (lib.mkDefault [ diskoPool ]);

    # Prepare allowlisted static/state backing directories inside initrd immediately after `/sysroot/persist` mounts.
    boot.initrd.systemd.services.kikko-persist-prep = {
      description = "Prepare Kikko Ephemeral-Root /persist Directory Hierarchy";
      wantedBy    = [ "initrd-fs.target" ];
      before      = [ "initrd-fs.target" "sysroot-nix.mount" "sysroot-etc-nixos.mount" "sysroot-var-lib-nixos.mount" "sysroot-etc-machine\\x2did.mount" ];
      unitConfig = {
        DefaultDependencies = false;
        RequiresMountsFor   = [ "/sysroot${cfg.persistMount}" ];
      };
      serviceConfig = {
        Type            = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        DIRS=(${lib.escapeShellArgs (map (p: "/sysroot${p}") prepDirs)})
        for d in "''${DIRS[@]}"; do
          mkdir -p "$d"
        done
        chmod 0700 "/sysroot${cfg.persistMount}/static/passwords" "/sysroot${cfg.persistMount}/static/ssh"
        # First-boot migration safeguard when Disko/nixos-install populated /mnt/etc/nixos or /mnt/var/lib/nixos directly.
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
      "/" = lib.mkForce {
        device  = "none";
        fsType  = "tmpfs";
        options = [ "defaults" "size=${cfg.rootSize}" "mode=755" ];
      };
      "/etc/nixos" = {
        device  = "${cfg.persistMount}/static/nixos";
        fsType  = "none";
        options = [ "bind" "nodev" "nosuid" "noexec" ];
        depends = [ cfg.persistMount ];
      };
    }
    // lib.optionalAttrs (cfg.layout != "custom") {
      ${cfg.persistMount} = persistFs;
    }
    // lib.optionalAttrs cfg.persistMachineId {
      "/etc/machine-id" = {
        device        = "${cfg.persistMount}/static/machine-id";
        fsType        = "none";
        options       = [ "bind" ];
        depends       = [ cfg.persistMount ];
        neededForBoot = true;
      };
    }
    // ext4BindMounts
    // stateBindMounts;

    services.openssh.hostKeys = lib.mkIf (config.services.openssh.enable or false) (lib.mkOverride 90 [
      { path = "${cfg.persistMount}/static/ssh/ssh_host_ed25519_key"; type = "ed25519"; }
    ]);

    environment.systemPackages = [
      persistAuditBin
      pkgs.libarchive # provides stock `bsdtar --format mtree`
    ];
  };
}
