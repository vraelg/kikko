#!/usr/bin/env bash
# scripts/kikko-plan-sandbox.sh
# =============================================================================
# Unprivileged Empty-Root Bubblewrap (bwrap) Cage for kikko-plan.janet
# =============================================================================
# Runs Stage-1 planning (`plan` / interactive / `--non-interactive`) or Stage-2
# auditing (`verify <dir>`) inside an empty `tmpfs` root with:
#   - ZERO block devices (`--dev /dev` has only null/zero/full/random/urandom/tty)
#   - ZERO network (`--unshare-all` creates an isolated loopback-only netns)
#   - ZERO `$HOME`, `/run`, D-Bus, Wayland, or `/nix/var/nix/daemon-socket` mounts
#   - ZERO repo mutation (`--ro-bind "$REPO_ROOT" /src`)
#   - ZERO TTY keystroke injection (`--new-session` calls setsid() -> blocks TIOCSTI)
#   - ZERO root privileges (unconditionally refuses UID/EUID 0 like makepkg/xbps-src)
#
# Portable across Linux distributions with `bubblewrap` and user namespaces
# (NixOS, Arch, Void, Alpine, Chimera, Gentoo, Debian). On `userns=0` kernels,
# use Landlock (`landrun`); on FreeBSD/OpenBSD, see docs/security-audit-guide.md.
# =============================================================================
set -euo pipefail

if [ "$(id -u)" -eq 0 ] || [ "$(id -ru)" -eq 0 ]; then
  echo "ERROR: kikko-plan-sandbox.sh refuses to run as root (UID/EUID 0; drop privileges first, e.g. runuser -u nixos -- ...)." >&2
  exit 1
fi

if ! command -v bwrap >/dev/null 2>&1; then
  echo "ERROR: 'bwrap' (bubblewrap) not found on PATH. Install bubblewrap or run inside an offline VM / Landlock cage." >&2
  exit 1
fi

usage() {
  cat <<'EOF'
Usage:
  ./scripts/kikko-plan-sandbox.sh --out <empty-dir> [kikko-plan flags...]
  ./scripts/kikko-plan-sandbox.sh --out <empty-dir> --non-interactive --spec <plan.json> [flags...]
  ./scripts/kikko-plan-sandbox.sh verify <staging-dir> [--ack-downgrade <brick>:<key>=<val> ...]
EOF
}

if [ "$#" -eq 0 ]; then
  usage >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

MODE="plan"
OUT_DIR=""
SPEC_FILE=""
VERIFY_DIR=""
PASS_ARGS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    verify)
      MODE="verify"
      shift
      if [ "$#" -eq 0 ] || [ -z "${1:-}" ]; then
        echo "ERROR: 'verify' requires a staging directory path." >&2
        exit 1
      fi
      VERIFY_DIR="$1"
      shift
      ;;
    --out)
      shift
      if [ "$#" -eq 0 ] || [ -z "${1:-}" ]; then
        echo "ERROR: '--out' requires a directory path." >&2
        exit 1
      fi
      OUT_DIR="$1"
      shift
      ;;
    --spec)
      shift
      if [ "$#" -eq 0 ] || [ -z "${1:-}" ]; then
        echo "ERROR: '--spec' requires a JSON file path." >&2
        exit 1
      fi
      SPEC_FILE="$1"
      shift
      ;;
    *)
      PASS_ARGS+=("$1")
      shift
      ;;
  esac
done

# Build a clean sandbox PATH by resolving symlinks (e.g. NixOS /run/current-system/sw/bin
# -> /nix/store/...) so `/run` and `$HOME` never need to be mounted inside the cage.
SANDBOX_PATH=""
IFS=':' read -r -a HOST_PATH_DIRS <<< "${PATH:-/usr/bin:/bin}"
for d in "${HOST_PATH_DIRS[@]}"; do
  [ -d "$d" ] || continue
  real_d="$(realpath -e "$d" 2>/dev/null || true)"
  case "$real_d" in
    /nix/store/*|/usr/bin|/usr/sbin|/usr/local/bin|/bin|/sbin|/opt/*)
      case ":$SANDBOX_PATH:" in
        *":$real_d:"*) ;;
        *) SANDBOX_PATH="${SANDBOX_PATH:+$SANDBOX_PATH:}$real_d" ;;
      esac
      ;;
  esac
done
[ -n "$SANDBOX_PATH" ] || SANDBOX_PATH="/usr/bin:/bin"

SCRATCH_DIR="$(mktemp -d /tmp/kikko-bwrap-scratch.XXXXXX)"
chmod 0700 "$SCRATCH_DIR"
cleanup() { rm -rf "$SCRATCH_DIR"; }
trap cleanup EXIT

BWRAP_ARGS=(
  --unshare-all
  --die-with-parent
  --new-session
  --clearenv
  --setenv PATH "$SANDBOX_PATH"
  --setenv HOME /tmp/scratch
  --setenv TMPDIR /tmp/scratch
  --setenv TERM "${TERM:-xterm-256color}"
  --setenv LANG "${LANG:-C.UTF-8}"
  --setenv LC_ALL C
  --tmpfs /
  --dev /dev
  --proc /proc
  --tmpfs /tmp
  --ro-bind-try /nix/store /nix/store
  --ro-bind-try /usr /usr
  --ro-bind-try /bin /bin
  --ro-bind-try /sbin /sbin
  --ro-bind-try /lib /lib
  --ro-bind-try /lib64 /lib64
  --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache
  --ro-bind-try /etc/alternatives /etc/alternatives
  --ro-bind "$REPO_ROOT" /src
  --chdir /src
  --bind "$SCRATCH_DIR" /tmp/scratch
)

INNER_CMD=(janet ./scripts/kikko-plan.janet)

if [ "$MODE" = "verify" ]; then
  if [ -L "$VERIFY_DIR" ] || [ ! -d "$VERIFY_DIR" ]; then
    echo "ERROR: verify target must be an existing non-symlink directory: $VERIFY_DIR" >&2
    exit 1
  fi
  VERIFY_ABS="$(cd "$VERIFY_DIR" && pwd -P)"
  # Stage-2 verify gets STRICTLY read-only access to the staging directory!
  BWRAP_ARGS+=(--ro-bind "$VERIFY_ABS" /stage)
  INNER_CMD+=(verify /stage)
else
  if [ -z "$OUT_DIR" ]; then
    echo "ERROR: Stage-1 sandbox requires explicit --out <empty-dir> so only that directory is writable." >&2
    exit 1
  fi
  if [ -L "$OUT_DIR" ]; then
    echo "ERROR: refusing symlink --out path: $OUT_DIR" >&2
    exit 1
  fi
  mkdir -p "$OUT_DIR"
  chmod 0700 "$OUT_DIR"
  OUT_ABS="$(cd "$OUT_DIR" && pwd -P)"
  BWRAP_ARGS+=(--bind "$OUT_ABS" /out)
  INNER_CMD+=(--out /out)
  if [ -n "$SPEC_FILE" ]; then
    if [ -L "$SPEC_FILE" ] || [ ! -f "$SPEC_FILE" ]; then
      echo "ERROR: --spec must be an existing regular non-symlink file: $SPEC_FILE" >&2
      exit 1
    fi
    SPEC_ABS="$(realpath "$SPEC_FILE")"
    BWRAP_ARGS+=(--ro-bind "$SPEC_ABS" /tmp/spec.json)
    INNER_CMD+=(--spec /tmp/spec.json)
  fi
fi

if [ "${#PASS_ARGS[@]}" -gt 0 ]; then
  INNER_CMD+=("${PASS_ARGS[@]}")
fi

bwrap "${BWRAP_ARGS[@]}" -- "${INNER_CMD[@]}"
