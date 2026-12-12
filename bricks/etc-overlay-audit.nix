# bricks/etc-overlay-audit.nix
/**
  Standalone Kikko foundation brick: NixOS 26.05 native EROFS + composefs `/etc`
  overlay (`system.etc.overlay.enable = true`) paired with `kikko-audit`, a small
  stock-CLI filesystem auditor emitting Chimera-style `A` (Added/Stray),
  `M` (Modified), and `D` (Deleted) reports plus chained out-of-band Declarative
  Rebuild Epoch Checkpoints (`bsdtar --format mtree` + `ssh-keygen -Y`).

  Bind-mounts persistent `nixosConfigDir` (`/var/lib/kikko-nixos`) onto
  `/etc/nixos` so the self-owned flake stays accessible even when `/etc` is
  kernel-enforced read-only EROFS (`mutable = false`), and moves OpenSSH host
  keys to `/var/lib/kikko-ssh` when `/etc` is immutable.
  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.etc-overlay-audit ];
  kikko.bricks.etcOverlayAudit = {
    mutable = false;
    enableZramSwap = true;
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable = true; # Enable EROFS+composefs /etc overlay & kikko-audit
    mutable = false; # False = read-only /etc; true = /.rw-etc/upper
    nixosConfigDir = "/var/lib/kikko-nixos"; # Persistent dir bind-mounted onto /etc/nixos
    sshHostKeyDir = "/var/lib/kikko-ssh"; # Persistent dir for SSH host keys when /etc is ro
    enableZramSwap = true; # Enable compressed zstd zram swap
    zramMemoryPercent = 25; # Max RAM % for zram swap (5..75)
    checkpointPrincipal = "kikko-operator"; # OpenSSH -Y principal
    checkpointNamespace = "kikko-checkpoint-v1"; # OpenSSH -Y namespace
  };
  # --- /config.h ---

  cfg      = config.kikko.bricks.etcOverlayAudit;
  mkOpt    = type: default: description: lib.mkOption { inherit type default description; };
  toolPath = lib.makeBinPath [ pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gnugrep pkgs.libarchive pkgs.nix pkgs.openssh pkgs.util-linux ];

  auditBin = pkgs.writeShellScriptBin "kikko-audit" ''
    set -euo pipefail
    export PATH="${toolPath}"
    NS=${lib.escapeShellArg cfg.checkpointNamespace}
    PRINCIPAL=${lib.escapeShellArg cfg.checkpointPrincipal}
    EXPECT_RO=${if cfg.mutable then "0" else "1"}
    MODE="" OUT_DIR="" CP_DIR="" SIGN_KEY="" ALLOWED_SIGNERS="" LUKS_DEV=""
    NIXOS_DIR="/etc/nixos" BOOT_DIR="/boot" CHECK_STORE=0

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --system) MODE="system"; shift ;;
        --checkpoint) MODE="checkpoint"; shift ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        --checkpoint-dir) CP_DIR="$2"; shift 2 ;;
        --sign-key) SIGN_KEY="$2"; shift 2 ;;
        --allowed-signers) ALLOWED_SIGNERS="$2"; shift 2 ;;
        --principal) PRINCIPAL="$2"; shift 2 ;;
        --nixos-dir) NIXOS_DIR="$2"; shift 2 ;;
        --boot-dir) BOOT_DIR="$2"; shift 2 ;;
        --luks-dev) LUKS_DEV="$2"; shift 2 ;;
        --store) CHECK_STORE=1; shift ;;
        -h|--help)
          echo "Usage: kikko-audit --system [--checkpoint-dir <dir>] [--allowed-signers <file>] [--luks-dev <dev>] [--store]"
          echo "       kikko-audit --checkpoint --out <dir> [--sign-key <key>] [--allowed-signers <file>] [--luks-dev <dev>]"
          exit 0 ;;
        *) echo "kikko-audit: unknown arg '$1'" >&2; exit 2 ;;
      esac
    done
    [ -n "$MODE" ] || { echo "kikko-audit: specify --system or --checkpoint" >&2; exit 2; }

    refuse_in_tree() {
      local rc rt
      rc="$(realpath -m "$1")" rt="$(realpath -m "$2")"
      if [ "$rt" = "/" ] || [ "$rc" = "$rt" ] || [[ "$rc" == "$rt/"* ]]; then
        echo "kikko-audit: refusing $3 '$rc' inside '$rt'" >&2; exit 1
      fi
    }
    refuse_symlink() { [ ! -L "$1" ] || { echo "kikko-audit: refusing symlink $2: $1" >&2; exit 1; }; }

    verify_cp_manifest() {
      local cdir="$1"
      [ -f "$cdir/CHECKPOINT.sha256" ] || { echo "kikko-audit: missing $cdir/CHECKPOINT.sha256" >&2; exit 1; }
      refuse_symlink "$cdir/CHECKPOINT.sha256" "CHECKPOINT.sha256"
      if [ -n "$ALLOWED_SIGNERS" ]; then
        refuse_in_tree "$ALLOWED_SIGNERS" "$NIXOS_DIR" "--allowed-signers"
        refuse_in_tree "$ALLOWED_SIGNERS" "$BOOT_DIR" "--allowed-signers"
        refuse_symlink "$ALLOWED_SIGNERS" "--allowed-signers"
        [ -f "$cdir/CHECKPOINT.sha256.sig" ] || { echo "kikko-audit: missing CHECKPOINT.sha256.sig" >&2; exit 1; }
        ssh-keygen -Y verify -f "$ALLOWED_SIGNERS" -I "$PRINCIPAL" -n "$NS" -s "$cdir/CHECKPOINT.sha256.sig" < "$cdir/CHECKPOINT.sha256" >/dev/null
      elif [ -f "$cdir/CHECKPOINT.sha256.sig" ]; then
        echo "kikko-audit: CHECKPOINT.sha256.sig exists — supply --allowed-signers" >&2; exit 1
      fi
      (cd "$cdir" && sha256sum -c --strict --quiet CHECKPOINT.sha256)
      grep -q '  EPOCH\.json$' "$cdir/CHECKPOINT.sha256" || { echo "kikko-audit: missing EPOCH.json in manifest" >&2; exit 1; }
      grep -q '  NIXOS\.mtree$' "$cdir/CHECKPOINT.sha256" || { echo "kikko-audit: missing NIXOS.mtree in manifest" >&2; exit 1; }
    }

    gen_mtree() {
      (cd "$1" && LC_ALL=C bsdtar --format mtree --options '!all,type,uid,gid,mode,link,sha256digest' -cf - . | LC_ALL=C sort) > "$2"
    }

    diff_mtree() {
      local root_dir="$1" sealed="$2" tmp_live rc=0
      tmp_live="$(mktemp)"
      if ! gen_mtree "$root_dir" "$tmp_live"; then rm -f "$tmp_live"; return 1; fi
      awk -v root="$root_dir" '
        function skip(line) { return (line ~ /^#/ || line ~ /^[[:space:]]*$/ || line ~ /^\.[[:space:]]/) }
        NR == FNR { if (!skip($0)) { p=$1; sub(/^\.\//, "", p); sealed[p]=$0 } next }
        { if (!skip($0)) { p=$1; sub(/^\.\//, "", p); live[p]=$0 } }
        END {
          bad=0
          for (p in live) {
            if (!(p in sealed)) { printf "A %s/%s\n", root, p; bad=1 }
            else if (live[p] != sealed[p]) { printf "M %s/%s\n", root, p; bad=1 }
          }
          for (p in sealed) { if (!(p in live)) { printf "D %s/%s\n", root, p; bad=1 } }
          exit bad
        }
      ' "$sealed" "$tmp_live" | LC_ALL=C sort || rc=$?
      rm -f "$tmp_live"
      return "$rc"
    }

    if [ "$MODE" = "checkpoint" ]; then
      [ -n "$OUT_DIR" ] || { echo "kikko-audit: --checkpoint requires --out <dir>" >&2; exit 2; }
      refuse_in_tree "$OUT_DIR" "$NIXOS_DIR" "--out"
      refuse_in_tree "$OUT_DIR" "$BOOT_DIR" "--out"
      refuse_symlink "$OUT_DIR" "--out"
      if [ -n "$SIGN_KEY" ]; then
        refuse_in_tree "$SIGN_KEY" "$NIXOS_DIR" "--sign-key"
        refuse_in_tree "$SIGN_KEY" "$BOOT_DIR" "--sign-key"
        refuse_symlink "$SIGN_KEY" "--sign-key"
      fi
      [ -d "$NIXOS_DIR" ] || { echo "kikko-audit: missing $NIXOS_DIR" >&2; exit 1; }
      mkdir -p "$OUT_DIR"
      PREV_EPOCH="0" PREV_HASH="genesis"
      if [ -f "$OUT_DIR/EPOCH.json" ]; then
        verify_cp_manifest "$OUT_DIR"
        PREV_EPOCH="$(awk -F'[:, ]+' '/"epoch"/ {print $3; exit}' "$OUT_DIR/EPOCH.json")"
        PREV_HASH="$(awk -F'"' '/"epochRootSha256"/ {print $4; exit}' "$OUT_DIR/EPOCH.json")"
        [[ "$PREV_EPOCH" =~ ^[0-9]+$ ]] || { echo "kikko-audit: corrupted prior epoch in $OUT_DIR/EPOCH.json" >&2; exit 1; }
        [[ "$PREV_HASH" =~ ^(genesis|[0-9a-f]{64})$ ]] || { echo "kikko-audit: corrupted prior epochRootSha256" >&2; exit 1; }
      fi
      EPOCH=$((10#$PREV_EPOCH + 1))

      STAGE="$(mktemp -d "$OUT_DIR/.kikko-cp-stage.XXXXXX")"
      trap 'rm -rf "$STAGE"' EXIT
      gen_mtree "$NIXOS_DIR" "$STAGE/NIXOS.mtree"
      NIXOS_SHA="$(sha256sum "$STAGE/NIXOS.mtree" | awk '{print $1}')"
      BOOT_SHA="none"
      LIST_FILES=("EPOCH.json" "NIXOS.mtree")
      if [ -d "$BOOT_DIR" ] && [ -n "$(find "$BOOT_DIR" -mindepth 1 -maxdepth 1 2>/dev/null | head -n 1)" ]; then
        gen_mtree "$BOOT_DIR" "$STAGE/BOOT.mtree"
        BOOT_SHA="$(sha256sum "$STAGE/BOOT.mtree" | awk '{print $1}')"
        LIST_FILES+=("BOOT.mtree")
      fi
      LUKS_SHA="none"
      if [ -n "$LUKS_DEV" ]; then
        LUKS_SHA="$(dd if="$LUKS_DEV" bs=1M count=16 status=none | sha256sum | awk '{print $1}')"
        printf '%s  %s\n' "$LUKS_SHA" "$LUKS_DEV" > "$STAGE/LUKS_HEADER.sha256"
        LIST_FILES+=("LUKS_HEADER.sha256")
      fi
      TOPLEVEL="$(readlink -f /run/current-system 2>/dev/null || echo unknown)"
      [[ "$TOPLEVEL" =~ ^((/[A-Za-z0-9._+-]+)+|unknown)$ ]] || { echo "kikko-audit: invalid toplevel path '$TOPLEVEL'" >&2; exit 1; }
      EPOCH_ROOT="$(printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$PREV_HASH" "$EPOCH" "$TOPLEVEL" "$NIXOS_SHA" "$BOOT_SHA" "$LUKS_SHA" | sha256sum | awk '{print $1}')"
      printf '{\n  "schemaVersion": 1,\n  "epoch": %s,\n  "prevEpochHash": "%s",\n  "toplevel": "%s",\n  "nixosMtreeSha256": "%s",\n  "bootMtreeSha256": "%s",\n  "luksHeaderSha256": "%s",\n  "epochRootSha256": "%s"\n}\n' \
        "$EPOCH" "$PREV_HASH" "$TOPLEVEL" "$NIXOS_SHA" "$BOOT_SHA" "$LUKS_SHA" "$EPOCH_ROOT" > "$STAGE/EPOCH.json"
      (cd "$STAGE" && sha256sum "''${LIST_FILES[@]}") > "$STAGE/CHECKPOINT.sha256"
      if [ -n "$SIGN_KEY" ]; then
        ssh-keygen -Y sign -f "$SIGN_KEY" -n "$NS" < "$STAGE/CHECKPOINT.sha256" > "$STAGE/CHECKPOINT.sha256.sig"
      fi
      for f in EPOCH.json NIXOS.mtree BOOT.mtree LUKS_HEADER.sha256 CHECKPOINT.sha256 CHECKPOINT.sha256.sig; do
        refuse_symlink "$OUT_DIR/$f" "$f"
        if [ -f "$STAGE/$f" ]; then mv -f "$STAGE/$f" "$OUT_DIR/$f"; else rm -f "$OUT_DIR/$f"; fi
      done
      echo "kikko-audit: checkpoint epoch=$EPOCH root=$EPOCH_ROOT out=$OUT_DIR"
      exit 0
    fi

    # --system audit: print Chimera-style A/M/D lines and fail closed on any drift.
    DRIFT=0
    ETC_FSTYPE="$(findmnt -n -o FSTYPE /etc 2>/dev/null || echo unknown)"
    ETC_OPTS="$(findmnt -n -o OPTIONS /etc 2>/dev/null || echo "")"
    if [ "$ETC_FSTYPE" != "overlay" ]; then
      echo "M /etc (expected overlayfs, found $ETC_FSTYPE)"; DRIFT=1
    else
      case ",$ETC_OPTS," in
        *,ro,*) echo "# /etc: overlay ro (immutable EROFS)" ;;
        *)
          if [ "$EXPECT_RO" -eq 1 ]; then echo "M /etc (expected immutable ro overlay, mounted rw)"; DRIFT=1; fi
          if [ -d /.rw-etc/upper ]; then
            while IFS= read -r -d "" entry; do
              rel="''${entry#/.rw-etc/upper/}"
              if [ -c "$entry" ] && [ "$(stat -c '%t:%T' "$entry" 2>/dev/null || echo "")" = "0:0" ]; then
                echo "D /etc/$rel"
              elif [ -e "/run/current-system/etc/$rel" ] || [ -L "/run/current-system/etc/$rel" ]; then
                echo "M /etc/$rel"
              else
                echo "A /etc/$rel"
              fi
              DRIFT=1
            done < <(find /.rw-etc/upper -mindepth 1 -print0)
          fi ;;
      esac
    fi

    while IFS= read -r -d "" top; do
      name="$(basename "$top")"
      case "$name" in
        bin|boot|dev|etc|home|lib|lib64|mnt|nix|opt|persist|proc|root|run|sbin|srv|sys|tmp|usr|var|.rw-etc|.snapshots|lost+found) ;;
        *) echo "A /$name"; DRIFT=1 ;;
      esac
    done < <(find / -maxdepth 1 -mindepth 1 -print0)

    if [ -d /var/lib/systemd/linger ]; then
      while IFS= read -r -d "" lg; do echo "A $lg"; DRIFT=1; done < <(find /var/lib/systemd/linger -mindepth 1 -print0)
    fi
    if [ -d /root ]; then
      for rf in /root/.bashrc /root/.profile /root/.bash_profile /root/.zshrc /root/.ssh/authorized_keys; do
        if [ -e "$rf" ] || [ -L "$rf" ]; then echo "A $rf"; DRIFT=1; fi
      done
    fi

    if [ -n "$CP_DIR" ]; then
      refuse_in_tree "$CP_DIR" "$NIXOS_DIR" "--checkpoint-dir"
      refuse_in_tree "$CP_DIR" "$BOOT_DIR" "--checkpoint-dir"
      refuse_symlink "$CP_DIR" "--checkpoint-dir"
      verify_cp_manifest "$CP_DIR"
      EXP_TOP="$(awk -F'"' '/"toplevel"/ {print $4; exit}' "$CP_DIR/EPOCH.json")"
      LIVE_TOP="$(readlink -f /run/current-system 2>/dev/null || echo unknown)"
      if [ -n "$EXP_TOP" ] && [ "$EXP_TOP" != "$LIVE_TOP" ]; then
        echo "M /run/current-system (expected $EXP_TOP, live $LIVE_TOP)"; DRIFT=1
      fi
      if [ -d "$NIXOS_DIR" ]; then diff_mtree "$NIXOS_DIR" "$CP_DIR/NIXOS.mtree" || DRIFT=1; else echo "D $NIXOS_DIR"; DRIFT=1; fi
      if [ -f "$CP_DIR/BOOT.mtree" ]; then
        if [ -d "$BOOT_DIR" ]; then diff_mtree "$BOOT_DIR" "$CP_DIR/BOOT.mtree" || DRIFT=1; else echo "D $BOOT_DIR"; DRIFT=1; fi
      fi
      if [ -f "$CP_DIR/LUKS_HEADER.sha256" ]; then
        [ -n "$LUKS_DEV" ] || { echo "kikko-audit: checkpoint seals LUKS_HEADER.sha256 — pass --luks-dev <dev>" >&2; exit 1; }
        EXP_LUKS="$(awk '{print $1; exit}' "$CP_DIR/LUKS_HEADER.sha256")"
        LIVE_LUKS="$(dd if="$LUKS_DEV" bs=1M count=16 status=none | sha256sum | awk '{print $1}')"
        if [ "$EXP_LUKS" != "$LIVE_LUKS" ]; then echo "M $LUKS_DEV (LUKS header mismatch)"; DRIFT=1; fi
      fi
    fi

    if [ "$CHECK_STORE" -eq 1 ]; then nix-store --verify --check-contents || DRIFT=1; fi
    [ "$DRIFT" -eq 0 ] || exit 1
    echo "kikko-audit: CLEAN (zero stray, modified, or deleted entries)"
  '';
in
{
  options.kikko.bricks.etcOverlayAudit = {
    enable = mkOpt lib.types.bool defaults.enable "Enable EROFS+composefs `/etc` overlay and `kikko-audit`.";
    mutable = mkOpt lib.types.bool defaults.mutable "False = ro `/etc`; true = changes in `/.rw-etc/upper`.";
    nixosConfigDir = mkOpt lib.types.str defaults.nixosConfigDir "Persistent dir bind-mounted onto `/etc/nixos`.";
    sshHostKeyDir = mkOpt lib.types.str defaults.sshHostKeyDir "Persistent dir for SSH host keys when `/etc` is ro.";
    enableZramSwap = mkOpt lib.types.bool defaults.enableZramSwap "Enable zstd zram swap.";
    zramMemoryPercent = mkOpt lib.types.int defaults.zramMemoryPercent "Max RAM % for zram swap (5..75).";
    checkpointPrincipal = mkOpt lib.types.str defaults.checkpointPrincipal "OpenSSH `-Y` principal.";
    checkpointNamespace = mkOpt lib.types.str defaults.checkpointNamespace "OpenSSH `-Y` namespace.";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      { assertion = config.boot.initrd.systemd.enable == true; message = "etcOverlayAudit requires boot.initrd.systemd.enable = true."; }
      { assertion = (!cfg.mutable) -> (config.services.userborn.enable || config.systemd.sysusers.enable); message = "etcOverlayAudit (ro) requires userborn or sysusers."; }
      { assertion = (!cfg.mutable) -> (config.users.mutableUsers == false); message = "etcOverlayAudit (ro) requires users.mutableUsers = false."; }
      { assertion = cfg.zramMemoryPercent >= 5 && cfg.zramMemoryPercent <= 75; message = "etcOverlayAudit.zramMemoryPercent must be in 5..75."; }
      { assertion = builtins.match "/var/lib/[A-Za-z0-9._-]+" cfg.nixosConfigDir != null && builtins.match "/var/lib/[A-Za-z0-9._-]+" cfg.sshHostKeyDir != null; message = "etcOverlayAudit dirs must live under /var/lib/<name>."; }
    ];

    boot.initrd.systemd.enable = lib.mkDefault true;
    system.etc.overlay = { enable = true; mutable = cfg.mutable; };

    # Create `/etc/nixos` mountpoint inside EROFS `/etc` & bind-mount `nixosConfigDir` over it.
    environment.etc."nixos/.keep".text = "";
    systemd.tmpfiles.rules = [ "d ${cfg.nixosConfigDir} 0755 root root -" "d ${cfg.sshHostKeyDir} 0700 root root -" ];
    systemd.services.kikko-etc-nixos-prep = {
      wantedBy = [ "local-fs.target" ];
      after = [ "systemd-remount-fs.service" ];
      before = [ "etc-nixos.mount" "local-fs.target" ];
      unitConfig = { DefaultDependencies = false; RequiresMountsFor = [ "/var/lib" ]; };
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/mkdir -p ${cfg.nixosConfigDir}"; };
    };
    fileSystems."/etc/nixos" = lib.mkDefault {
      device = cfg.nixosConfigDir;
      fsType = "none";
      options = [ "bind" "nodev" "nosuid" "noexec" ];
    };

    services.openssh.hostKeys = lib.mkIf ((!cfg.mutable) && (config.services.openssh.enable or false)) (lib.mkOverride 95 [
      { path = "${cfg.sshHostKeyDir}/ssh_host_ed25519_key"; type = "ed25519"; }
    ]);

    services.userborn.enable = lib.mkIf (!cfg.mutable) (lib.mkDefault true);
    users.mutableUsers       = lib.mkIf (!cfg.mutable) (lib.mkDefault false);

    zramSwap = lib.mkIf cfg.enableZramSwap {
      enable        = lib.mkDefault true;
      algorithm     = lib.mkDefault "zstd";
      memoryPercent = lib.mkDefault cfg.zramMemoryPercent;
    };

    environment.systemPackages = [ auditBin pkgs.libarchive pkgs.openssh ];
  };
}
