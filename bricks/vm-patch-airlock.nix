# bricks/vm-patch-airlock.nix
/**
  Standalone Kikko utility brick: pure-data Git & unified-diff code airlock
  eliminating writable Host `sharedDir` mounts across KVM App VMs.

  Replaces Guest-writable Host `$HOME` directories (which permit trivial
  `.git/hooks`, `.git/config`, `.envrc`, and `flake.nix` Host RCE) with two
  explicit pull-only operator tools over authenticated `vhost-user` vsock:

  - `kikko-vm-export-patch <vm> <repo> [base] [--apply] [--allow-exec-mode]`:
    pulls a pure-text `git format-patch` / unified diff from the Guest's
    isolated `/home/<guestUser>/repos/<repo>` over `kikko-vsock-gate`, enforces
    the linear static-PIE Rust `--validate-patch` gate (hard-rejecting symlinks
    `120000`, submodules `160000`, C-quoted paths, `.git*`/`.envrc`/`.vscode`/
    `.nvim.lua`/`.exrc` segments, `GIT binary patch`, renames, preambles, hunk
    count mismatches, and CR/ANSI/BiDi/Unicode-Tag bytes), renders the diff
    through an env-isolated XDG viewer (`delta --no-gitconfig --paging=never` /
    `diffr` / `diff -u`), and optionally applies onto a quarantine Git branch
    with hooks/symlinks/fsmonitor disabled.
  - `kikko-vm-git-fetch <vm> <repo> <bare-dest.git>`:
    pulls immutable Git objects into a verified **bare** repository via
    `git-upload-pack` over `AF_VSOCK` with `transfer.fsckObjects = true` and
    `fetch.fsckObjects = true` (refusing non-bare working trees).

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.vm-patch-airlock ];
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable            = true;   # Install pure-data Guest->Host patch & bare-Git airlock CLIs
    defaultDiffViewer = "auto"; # "auto" | "delta" | "diffr" | "diff" (overridable via $XDG_CONFIG_HOME/kikko/config)
    allowExecMode     = false;  # Deny mode 100755 executable additions in patches unless explicitly passed
    patchPortOffset   = 9500;   # Guest AF_VSOCK port offset (patchPort = patchPortOffset + cid)
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.vmPatchAirlock;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  hasLocalIpc = builtins.pathExists ../pkgs/ipc-helpers.nix;
  localIpc =
    if hasLocalIpc then
      let base = { inherit (pkgs) stdenvNoCC pkgsStatic buildPackages runCommand; }; in
      lib.fix (self: base // (import ../pkgs/ipc-helpers.nix { repoRoot = ./..; } self pkgs))
    else
      {};

  gateBin = "${cfg.packages.vsockGate}/bin/kikko-vsock-gate";

  exportPatchCli = pkgs.writeShellScriptBin "kikko-vm-export-patch" ''
    set -euo pipefail
    APPLY=0
    ALLOW_EXEC="${if cfg.allowExecMode then "1" else "0"}"
    ARGS=()
    for a in "$@"; do
      case "$a" in
        --apply) APPLY=1 ;;
        --allow-exec-mode) ALLOW_EXEC=1 ;;
        -h|--help)
          echo "Usage: kikko-vm-export-patch <vm> <repo> [base-ref] [--apply] [--allow-exec-mode]" >&2
          exit 0 ;;
        *) ARGS+=("$a") ;;
      esac
    done
    if [ "''${#ARGS[@]}" -lt 2 ] || [ "''${#ARGS[@]}" -gt 3 ]; then
      echo "Usage: kikko-vm-export-patch <vm> <repo> [base-ref] [--apply] [--allow-exec-mode]" >&2
      exit 1
    fi
    VM="''${ARGS[0]}"
    REPO="''${ARGS[1]}"
    BASE="''${ARGS[2]:-HEAD~1}"
    case "$VM"   in ""|*[!A-Za-z0-9._-]*) echo "kikko-vm-export-patch: invalid VM name" >&2; exit 1 ;; esac
    case "$REPO" in ""|.|..|*/*|*[!A-Za-z0-9._-]*) echo "kikko-vm-export-patch: invalid repo name" >&2; exit 1 ;; esac
    case "$BASE" in ""|-*|*[!A-Za-z0-9._/~^-]*) echo "kikko-vm-export-patch: invalid base ref" >&2; exit 1 ;; esac

    ROW="$(${pkgs.gawk}/bin/awk -F '\t' -v n="$VM" '$1 == n { print; exit }' /etc/kikko/gui-bridges.tsv 2>/dev/null || true)"
    [ -n "$ROW" ] || { echo "kikko-vm-export-patch: unknown VM '$VM' in /etc/kikko/gui-bridges.tsv" >&2; exit 1; }
    IFS=$'\t' read -r _NAME CID _CLIP_PORT VSOCK_UDS PEER_UID <<< "$ROW"
    PATCH_PORT=$(( ${toString cfg.patchPortOffset} + CID ))

    TMP_DIR="$(${pkgs.coreutils}/bin/mktemp -d)"
    trap '${pkgs.coreutils}/bin/rm -rf "$TMP_DIR"' EXIT
    PATCH_FILE="$TMP_DIR/validated.patch"

    VFLAGS=(--validate-patch)
    [ "$ALLOW_EXEC" = "1" ] && VFLAGS+=(--allow-exec-mode)

    set +e
    if [ "$VSOCK_UDS" != "-" ] && [ -n "$VSOCK_UDS" ]; then
      printf 'PATCH %s %s\n' "$REPO" "$BASE" \
        | ${gateBin} --ch-connect "$VSOCK_UDS" "$PATCH_PORT" --upstream-uid "$PEER_UID" --timeout-ms 15000 --max-bytes 4194304 \
        | ${gateBin} "''${VFLAGS[@]}" > "$PATCH_FILE"
    else
      printf 'PATCH %s %s\n' "$REPO" "$BASE" \
        | ${gateBin} --connect "$CID" "$PATCH_PORT" --timeout-ms 15000 --max-bytes 4194304 \
        | ${gateBin} "''${VFLAGS[@]}" > "$PATCH_FILE"
    fi
    ps=("''${PIPESTATUS[@]}")
    set -e
    if [ "''${ps[1]:-1}" -ne 0 ] || [ "''${ps[2]:-1}" -ne 0 ] || [ ! -s "$PATCH_FILE" ]; then
      echo "kikko-vm-export-patch: Guest export failed or rejected by --validate-patch (gate=''${ps[1]:-1} val=''${ps[2]:-1})" >&2
      exit 1
    fi

    # Resolve allowlisted diff viewer from operator XDG config (never from target repo!)
    VIEWER="${cfg.defaultDiffViewer}"
    XDG_CFG="''${XDG_CONFIG_HOME:-$HOME/.config}/kikko/config"
    if [ -f "$XDG_CFG" ] && [ ! -L "$XDG_CFG" ]; then
      PERM="$(${pkgs.coreutils}/bin/stat -c '%a' "$XDG_CFG" 2>/dev/null || echo 777)"
      OWNER="$(${pkgs.coreutils}/bin/stat -c '%u' "$XDG_CFG" 2>/dev/null || echo -1)"
      if [ "$OWNER" = "$(${pkgs.coreutils}/bin/id -u)" ] && [[ "$PERM" =~ ^[0-7]{3,4}$ ]] && (( (8#$PERM & 0022) == 0 )); then
        CFG_V="$(${pkgs.gawk}/bin/awk -F '=' '/^[[:space:]]*diff-viewer[[:space:]]*=/ { gsub(/[[:space:]"]/, "", $2); print $2; exit }' "$XDG_CFG")"
        case "$CFG_V" in auto|delta|diffr|diff) VIEWER="$CFG_V" ;; esac
      fi
    fi

    render_patch() {
      local v="$VIEWER"
      if [ "$v" = "auto" ]; then
        if command -v delta >/dev/null 2>&1; then v="delta"
        elif command -v diffr >/dev/null 2>&1; then v="diffr"
        else v="diff"
        fi
      fi
      case "$v" in
        delta)
          env -i PATH="$PATH" TERM="''${TERM:-xterm-256color}" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1 DELTA_PAGER=cat PAGER=cat LESSSECURE=1 LESSOPEN="" \
            delta --no-gitconfig --paging=never < "$PATCH_FILE"
          ;;
        diffr)
          env -i PATH="$PATH" TERM="''${TERM:-xterm-256color}" LESSSECURE=1 LESSOPEN="" diffr < "$PATCH_FILE"
          ;;
        *)
          ${pkgs.coreutils}/bin/cat "$PATCH_FILE"
          ;;
      esac
    }

    render_patch

    if [ "$APPLY" = "1" ]; then
      ${pkgs.git}/bin/git -c core.hooksPath=/dev/null -c core.symlinks=false -c core.fsmonitor=false -c protocol.allow=never apply --index --check "$PATCH_FILE"
      BRANCH="kikko/''${VM}-$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)"
      ${pkgs.git}/bin/git -c core.hooksPath=/dev/null -c core.symlinks=false -c core.fsmonitor=false -c protocol.allow=never checkout -b "$BRANCH"
      ${pkgs.git}/bin/git -c core.hooksPath=/dev/null -c core.symlinks=false -c core.fsmonitor=false -c protocol.allow=never apply --index "$PATCH_FILE"
      echo "kikko-vm-export-patch: staged validated diff on quarantine branch '$BRANCH' (review with git diff --cached before commit)." >&2
    fi
  '';

  gitFetchCli = pkgs.writeShellScriptBin "kikko-vm-git-fetch" ''
    set -euo pipefail
    if [ "$#" -ne 3 ]; then
      echo "Usage: kikko-vm-git-fetch <vm> <repo> <bare-dest.git>" >&2
      exit 1
    fi
    VM="$1"
    REPO="$2"
    BARE="$(${pkgs.coreutils}/bin/realpath -e "$3" 2>/dev/null || echo "")"
    case "$VM"   in ""|*[!A-Za-z0-9._-]*) echo "kikko-vm-git-fetch: invalid VM name" >&2; exit 1 ;; esac
    case "$REPO" in ""|.|..|*/*|*[!A-Za-z0-9._-]*) echo "kikko-vm-git-fetch: invalid repo name" >&2; exit 1 ;; esac
    if [ -z "$BARE" ] || [ ! -d "$BARE" ] || [ "$(${pkgs.git}/bin/git --git-dir="$BARE" rev-parse --is-bare-repository 2>/dev/null || echo false)" != "true" ]; then
      echo "kikko-vm-git-fetch: refusing non-bare destination '$BARE' (initialize with: git init --bare <dest.git>)" >&2
      exit 1
    fi
    ROW="$(${pkgs.gawk}/bin/awk -F '\t' -v n="$VM" '$1 == n { print; exit }' /etc/kikko/gui-bridges.tsv 2>/dev/null || true)"
    [ -n "$ROW" ] || { echo "kikko-vm-git-fetch: unknown VM '$VM' in /etc/kikko/gui-bridges.tsv" >&2; exit 1; }
    IFS=$'\t' read -r _NAME CID _CLIP_PORT VSOCK_UDS PEER_UID <<< "$ROW"
    PATCH_PORT=$(( ${toString cfg.patchPortOffset} + CID ))

    TMP_DIR="$(${pkgs.coreutils}/bin/mktemp -d)"
    trap '${pkgs.coreutils}/bin/rm -rf "$TMP_DIR"' EXIT
    UPLOAD_WRAP="$TMP_DIR/upload-pack.sh"
    cat > "$UPLOAD_WRAP" <<EOF
#!${pkgs.bash}/bin/bash
set -euo pipefail
{
  printf 'UPLOAD_PACK %s\n' "$REPO"
  ${pkgs.coreutils}/bin/cat
} | ${gateBin} $(if [ "$VSOCK_UDS" != "-" ] && [ -n "$VSOCK_UDS" ]; then printf -- '--ch-connect %q %q --upstream-uid %q' "$VSOCK_UDS" "$PATCH_PORT" "$PEER_UID"; else printf -- '--connect %q %q' "$CID" "$PATCH_PORT"; fi) --timeout-ms 60000
EOF
    ${pkgs.coreutils}/bin/chmod 0700 "$UPLOAD_WRAP"
    ${pkgs.git}/bin/git --git-dir="$BARE" \
      -c transfer.fsckObjects=true \
      -c fetch.fsckObjects=true \
      -c core.hooksPath=/dev/null \
      -c core.symlinks=false \
      -c core.fsmonitor=false \
      -c protocol.allow=user \
      fetch --no-tags --upload-pack="$UPLOAD_WRAP" "file://$BARE" "refs/heads/*:refs/kikko/$VM/*"
  '';
in
{
  options.kikko.bricks.vmPatchAirlock = {
    enable            = mkOpt lib.types.bool "enable" "Install pure-data Guest->Host patch & bare-Git airlock CLIs.";
    defaultDiffViewer = mkOpt (lib.types.enum [ "auto" "delta" "diffr" "diff" ]) "defaultDiffViewer" "Default diff viewer when `$XDG_CONFIG_HOME/kikko/config` does not specify `diff-viewer`.";
    allowExecMode     = mkOpt lib.types.bool "allowExecMode" "Permit mode `100755` executable file additions in patches by default (false = fail closed).";
    patchPortOffset   = mkOpt lib.types.int "patchPortOffset" "Base AF_VSOCK port offset for Guest patch/git-upload-pack listeners (`patchPortOffset + cid`).";
    packages.vsockGate = lib.mkOption {
      type        = lib.types.package;
      default     = localIpc.kikko-vsock-gate or (throw "kikko.bricks.vmPatchAirlock.packages.vsockGate: pass `kikko.packages.<system>.kikko-vsock-gate`.");
      description = "Static-PIE `kikko-vsock-gate` package providing `--validate-patch` and `--ch-connect`.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      cfg.packages.vsockGate
      exportPatchCli
      gitFetchCli
    ];
  };
}
