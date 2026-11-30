#!/usr/bin/env bash
# resources/bin/kikko-install.sh
# =============================================================================
# Network-Resilient Nine-Phase Kikko LiveUSB Installer (`nix run .#install`)
# =============================================================================
set -euo pipefail

ORIG_ARGS=("$@")

TARGET_DISK="${KIKKO_DEFAULT_TARGET_DISK:-/dev/nvme0n1}"
BOOT_DISK_ARG=""
DISK_OVERRIDDEN=0
BOOT_DISK_OVERRIDDEN=0
FLAKE_DIR="$(pwd)"
SKIP_DISKO=0
MAX_RETRIES="${KIKKO_DEFAULT_MAX_RETRIES:-8}"
RETRY_INITIAL_DELAY="${KIKKO_DEFAULT_RETRY_INITIAL_DELAY:-3}"
RETRY_MAX_DELAY="${KIKKO_DEFAULT_RETRY_MAX_DELAY:-60}"
NET_PROBE_TIMEOUT_SEC="${KIKKO_DEFAULT_NET_PROBE_TIMEOUT_SEC:-90}"
NET_PROBE_URL="${KIKKO_DEFAULT_NET_PROBE_URL:-https://cache.nixos.org/nix-cache-info}"
NET_PROBE_URL_OVERRIDDEN=0
FILETRANSFER_RETRIES="${KIKKO_DEFAULT_FILETRANSFER_RETRIES:-6}"
STALLED_TIMEOUT="${KIKKO_DEFAULT_STALLED_TIMEOUT:-20}"
CONNECT_TIMEOUT="${KIKKO_DEFAULT_CONNECT_TIMEOUT:-5}"
FLAKY_NET="${KIKKO_DEFAULT_FLAKY_NET:-0}"
DISABLE_WIFI_POWERSAVE="${KIKKO_DEFAULT_DISABLE_WIFI_POWERSAVE:-1}"
PAUSE_ON_EXHAUSTION="${KIKKO_DEFAULT_PAUSE_ON_EXHAUSTION:-1}"
DISKO_BIN="${KIKKO_DISKO_BIN:-disko}"
OFFLINE_MODE=0
IGNORE_UPSTREAM_CACHES="${KIKKO_DEFAULT_IGNORE_UPSTREAM_CACHES:-0}"
ALLOW_UNSIGNED_CACHE="${KIKKO_DEFAULT_ALLOW_UNSIGNED_CACHE:-0}"
AUGMENT_MODE="${KIKKO_DEFAULT_AUGMENT:-0}"
PORTABLE_MODE="${KIKKO_DEFAULT_PORTABLE:-0}"
PORTABLE_OVERRIDDEN=0

RAW_EXTRA_CACHES=()
if [ -n "${KIKKO_DEFAULT_EXTRA_CACHES:-}" ]; then
  read -r -a RAW_EXTRA_CACHES <<< "$KIKKO_DEFAULT_EXTRA_CACHES"
fi
EXTRA_TRUSTED_KEYS=()
if [ -n "${KIKKO_DEFAULT_EXTRA_TRUSTED_KEYS:-}" ]; then
  read -r -a EXTRA_TRUSTED_KEYS <<< "$KIKKO_DEFAULT_EXTRA_TRUSTED_KEYS"
fi

require_arg() {
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
    echo "ERROR: Option '$1' requires an argument." >&2
    exit 1
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --disk|-d)
      require_arg "$1" "${2:-}"
      TARGET_DISK="$2"
      DISK_OVERRIDDEN=1
      shift 2
      ;;
    --boot-disk)
      require_arg "$1" "${2:-}"
      BOOT_DISK_ARG="$2"
      BOOT_DISK_OVERRIDDEN=1
      shift 2
      ;;
    --flake|-f)
      require_arg "$1" "${2:-}"
      FLAKE_DIR="$2"
      shift 2
      ;;
    --resume|--skip-disko)
      SKIP_DISKO=1
      shift
      ;;
    --retries)
      require_arg "$1" "${2:-}"
      case "$2" in
        infinite|inf) MAX_RETRIES="infinite" ;;
        *[!0-9]*|"")
          echo "ERROR: --retries expects a non-negative integer or 'infinite', got '$2'." >&2
          exit 1
          ;;
        *) MAX_RETRIES="$2" ;;
      esac
      shift 2
      ;;
    --retry-delay)
      require_arg "$1" "${2:-}"
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        echo "ERROR: --retry-delay expects non-negative seconds, got '$2'." >&2
        exit 1
      fi
      RETRY_INITIAL_DELAY="$2"
      shift 2
      ;;
    --retry-max-wait)
      require_arg "$1" "${2:-}"
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        echo "ERROR: --retry-max-wait expects non-negative seconds, got '$2'." >&2
        exit 1
      fi
      RETRY_MAX_DELAY="$2"
      shift 2
      ;;
    --net-wait-timeout)
      require_arg "$1" "${2:-}"
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        echo "ERROR: --net-wait-timeout expects non-negative seconds, got '$2'." >&2
        exit 1
      fi
      NET_PROBE_TIMEOUT_SEC="$2"
      shift 2
      ;;
    --probe-url)
      require_arg "$1" "${2:-}"
      NET_PROBE_URL="$2"
      NET_PROBE_URL_OVERRIDDEN=1
      shift 2
      ;;
    --flaky-net|--low-bandwidth)
      FLAKY_NET=1
      shift
      ;;
    --cache|--substituter)
      require_arg "$1" "${2:-}"
      RAW_EXTRA_CACHES+=("$2")
      shift 2
      ;;
    --trusted-public-key)
      require_arg "$1" "${2:-}"
      EXTRA_TRUSTED_KEYS+=("$2")
      shift 2
      ;;
    --ignore-upstream-caches|--ignore-conf-caches)
      IGNORE_UPSTREAM_CACHES=1
      shift
      ;;
    --allow-unsigned-cache)
      ALLOW_UNSIGNED_CACHE=1
      shift
      ;;
    --augment)
      AUGMENT_MODE=1
      shift
      ;;
    --portable)
      PORTABLE_MODE=1
      PORTABLE_OVERRIDDEN=1
      shift
      ;;
    --offline)
      OFFLINE_MODE=1
      shift
      ;;
    --no-pause|--non-interactive)
      PAUSE_ON_EXHAUSTION=0
      shift
      ;;
    --help|-h)
      cat <<'EOF'
Usage: sudo nix --experimental-features "nix-command flakes" run .#install [-- OPTIONS]

Options:
  --disk, -d <dev>             Override storage.targetDisk (e.g. /dev/nvme0n1)
  --boot-disk <dev>            Override storage.bootDisk (e.g. /dev/sda for detached header / split USB /boot)
  --flake, -f <dir>            Path to cloned Kikko repository (default: pwd)
  --resume, --skip-disko       Reuse already-formatted & mounted /mnt (skip Steps [1-3/9])
  --retries <N|infinite>       Outer supervisor retries per network step (default from kikko.nix)
  --retry-delay <sec>          Initial exponential-backoff delay in seconds
  --retry-max-wait <sec>       Maximum exponential-backoff cap in seconds
  --net-wait-timeout <sec>     Max seconds to wait for L3/DNS/TLS reachability before retrying
  --probe-url <url>            HTTPS reachability probe URL (default: cache.nixos.org/nix-cache-info)
  --flaky-net, --low-bandwidth Throttle Nix to 4 HTTP/1.1 connections & 4 substitution jobs
  --cache <url|path>           Prepend local USB store (/mnt/usb-cache or file:///...) or LAN cache
                               (repeatable; local file:// stores are trusted at priority=10)
  --trusted-public-key <key>   Add trusted binary-cache public key for signed LAN caches (repeatable)
  --ignore-upstream-caches     Drop https://cache.nixos.org & its key (use ONLY configured --cache sources)
  --allow-unsigned-cache       Allow unsigned HTTP LAN substituters (sets require-sigs = false)
  --augment                    Drop into interactive root chroot (`nixos-enter --root /mnt`) before finishing
  --portable                   Portable removable-media install (universal x86_64 initrd, Intel+AMD microcode, skip host probe & Wi-Fi copy)
  --offline                    100% air-gapped install using LiveISO /nix/store + local --cache only
  --no-pause                   Exit on retry exhaustion instead of prompting interactively on TTY

Bootstrap Phases:
  0.   Preflight-evaluates full NixOS workstation + Guest VM closure & assertions BEFORE touching disk
  1.   Loads filesystem/LVM kernel modules & generates /tmp/luks.key (skipped with --resume)
  2.   Probes hardware-probed.nix (stripping DMA modules) & re-verifies closure
  3a.  Realizes pinned Disko script in /nix/store under network retry supervisor (zero unpinned fetches)
  3b.  Runs Disko interactively to partition, format, and mount /mnt
  4.   Copies /tmp/luks.key -> /mnt/etc/secrets/initrd/luks.key (0400 root:root) & enrolls tokens
  5.   Writes 4096-byte storage & superblock audit to /mnt/var/log/kikko-install/storage-audit.txt
  6.   Copies the flake to /mnt/etc/nixos and preserves Wi-Fi in /mnt/etc/wpa_supplicant/imperative.conf
  7a.  Pure network/cache store sync into /mnt/nix/store (--keep-going + link-aware retry supervisor)
  7b.  100% offline nixos-install --no-root-passwd --no-channel-copy --option substitute false --system
  8.   Records /mnt/var/log/kikko-install/install-manifest.json, /mnt/var/backups/etc-nixos-install-baseline & /.snapshots/install-baseline
  9.   Prompts to set passwords for 'admin', 'dev', and 'sftp'
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1 (pass --help for usage)" >&2
      exit 1
      ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Please run with sudo:" >&2
  echo "  sudo nix --experimental-features \"nix-command flakes\" run .#install" >&2
  exit 1
fi

if [ "${KIKKO_INHIBITED:-0}" = "0" ] && command -v systemd-inhibit >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  export KIKKO_INHIBITED=1
  exec systemd-inhibit --what=sleep:idle --who="kikko-install" --why="Provisioning Kikko Workstation" \
    "$0" "${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}"
fi

if [ ! -f "$FLAKE_DIR/kikko.nix" ] || [ ! -f "$FLAKE_DIR/flake.nix" ]; then
  echo "ERROR: Run 'nix run .#install' from inside your cloned Kikko repository directory ($FLAKE_DIR)." >&2
  exit 1
fi
FLAKE_DIR="$(realpath "$FLAKE_DIR")"

INSTALL_TS="$(date -u +%Y%m%dT%H%M%SZ)"
LIVE_LOG="/tmp/kikko-install-${INSTALL_TS}.log"
install -m 0600 /dev/null "$LIVE_LOG"
ACTIVE_LOG_FILE="$LIVE_LOG"
CLEANUP_TMP_PATHS=()
cleanup_install_tmps() {
  local p
  for p in "${CLEANUP_TMP_PATHS[@]+"${CLEANUP_TMP_PATHS[@]}"}"; do
    [ -n "$p" ] && rm -rf "$p" 2>/dev/null || true
  done
  if [ -f /mnt/etc/secrets/initrd/luks.key ] && [ -f /tmp/luks.key ]; then
    rm -f /tmp/luks.key 2>/dev/null || true
  fi
}
trap cleanup_install_tmps EXIT

log_msg() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$ACTIVE_LOG_FILE" >&2
}

normalize_cache_uri() {
  local raw="$1"
  local uri="$raw"
  local sep="?"
  if [[ "$raw" == /* || "$raw" == ./* || "$raw" == ../* ]]; then
    local abs
    abs="$(realpath -m "$raw")"
    if [ ! -d "$abs" ]; then
      log_msg "WARNING: Local --cache directory '$abs' does not currently exist."
    fi
    uri="file://${abs}"
  fi
  if [[ "$uri" == *"?"* ]]; then
    sep="&"
  fi
  if [[ "$uri" != *"priority="* ]]; then
    uri="${uri}${sep}priority=10"
    sep="&"
  fi
  if [[ "$uri" == file://* && "$uri" != *"trusted="* ]]; then
    uri="${uri}${sep}trusted=1"
  fi
  printf '%s' "$uri"
}

EXTRA_CACHES=()
for raw_c in "${RAW_EXTRA_CACHES[@]+"${RAW_EXTRA_CACHES[@]}"}"; do
  if [ -n "$raw_c" ]; then
    EXTRA_CACHES+=("$(normalize_cache_uri "$raw_c")")
  fi
done

INITIAL_NIX_CONFIG="${NIX_CONFIG:-}"
HAS_FILETRANSFER_RETRY=0
if nix --experimental-features "nix-command" --offline config show 2>/dev/null | grep -q '^filetransfer-retry-attempts'; then
  HAS_FILETRANSFER_RETRY=1
fi

NIX_OFFLINE_ARGS=()
refresh_nix_config() {
  local subs="auto?priority=5&trusted=1"
  local c
  for c in "${EXTRA_CACHES[@]+"${EXTRA_CACHES[@]}"}"; do
    subs="${subs} ${c}"
  done

  if [ "$IGNORE_UPSTREAM_CACHES" -eq 1 ]; then
    if [ "${#EXTRA_CACHES[@]}" -eq 0 ] && [ "$OFFLINE_MODE" -eq 0 ]; then
      echo "ERROR: --ignore-upstream-caches (bootstrap.ignoreUpstreamSubstituters = true) requires at least one --cache / bootstrap.extraSubstituters source." >&2
      exit 1
    fi
    if [ "$NET_PROBE_URL_OVERRIDDEN" -eq 0 ] && [ "$NET_PROBE_URL" = "https://cache.nixos.org/nix-cache-info" ]; then
      local derived_probe=""
      for c in "${EXTRA_CACHES[@]+"${EXTRA_CACHES[@]}"}"; do
        if [[ "$c" == http://* || "$c" == https://* ]]; then
          derived_probe="${c%%\?*}"
          derived_probe="${derived_probe%/}/nix-cache-info"
          break
        fi
      done
      if [ -n "$derived_probe" ]; then
        NET_PROBE_URL="$derived_probe"
      else
        NET_PROBE_TIMEOUT_SEC=0
      fi
    fi
  fi

  local cfg="${INITIAL_NIX_CONFIG}
keep-going = true
narinfo-cache-negative-ttl = 0
fallback = false
connect-timeout = ${CONNECT_TIMEOUT}
stalled-download-timeout = ${STALLED_TIMEOUT}"

  if [ "$IGNORE_UPSTREAM_CACHES" -eq 1 ]; then
    cfg="${cfg}
substituters = ${subs}"
  else
    cfg="${cfg}
extra-substituters = ${subs}"
  fi

  if [ "$HAS_FILETRANSFER_RETRY" -eq 1 ]; then
    cfg="${cfg}
filetransfer-retry-attempts = ${FILETRANSFER_RETRIES}
filetransfer-retry-delay = 1000
filetransfer-retry-max-delay = 30000
filetransfer-retry-jitter = true"
  else
    cfg="${cfg}
download-attempts = ${FILETRANSFER_RETRIES}"
  fi

  if [ "${#EXTRA_TRUSTED_KEYS[@]}" -gt 0 ]; then
    if [ "$IGNORE_UPSTREAM_CACHES" -eq 1 ]; then
      cfg="${cfg}
trusted-public-keys = ${EXTRA_TRUSTED_KEYS[*]}"
    else
      cfg="${cfg}
extra-trusted-public-keys = ${EXTRA_TRUSTED_KEYS[*]}"
    fi
  fi

  if [ "$ALLOW_UNSIGNED_CACHE" -eq 1 ]; then
    cfg="${cfg}
require-sigs = false"
  fi

  if [ "$FLAKY_NET" -eq 1 ]; then
    cfg="${cfg}
http-connections = 4
max-substitution-jobs = 4
http2 = false"
  fi

  if [ "$OFFLINE_MODE" -eq 1 ]; then
    cfg="${cfg}
offline = true"
    NIX_OFFLINE_ARGS=(--offline)
  else
    NIX_OFFLINE_ARGS=()
  fi

  export NIX_CONFIG="$cfg"
}

disable_wifi_powersave() {
  if [ "$DISABLE_WIFI_POWERSAVE" -eq 1 ] && [ "$OFFLINE_MODE" -eq 0 ] && command -v iw >/dev/null 2>&1; then
    local wdev
    while IFS= read -r wdev; do
      if [ -n "$wdev" ]; then
        if iw dev "$wdev" set power_save off 2>/dev/null; then
          log_msg "          Disabled Wi-Fi power_save on interface '$wdev'."
        fi
      fi
    done < <(iw dev 2>/dev/null | awk '$1=="Interface"{print $2}')
  fi
}

wait_for_network() {
  if [ "$OFFLINE_MODE" -eq 1 ] || [ "$NET_PROBE_TIMEOUT_SEC" -eq 0 ]; then
    return 0
  fi
  local elapsed=0
  local step=3
  local nudged=0
  while [ "$elapsed" -lt "$NET_PROBE_TIMEOUT_SEC" ]; do
    if curl --silent --show-error --fail --location --connect-timeout 5 --max-time 8 "$NET_PROBE_URL" >/dev/null 2>&1; then
      return 0
    fi
    if [ "$elapsed" -eq 0 ]; then
      log_msg "          Waiting up to ${NET_PROBE_TIMEOUT_SEC}s for network/DNS/TLS reachability ($NET_PROBE_URL)..."
    fi
    if [ "$nudged" -eq 0 ] && [ "$elapsed" -ge 6 ]; then
      nudged=1
      if command -v wpa_cli >/dev/null 2>&1 && systemctl is-active --quiet wpa_supplicant 2>/dev/null; then
        log_msg "          Nudging wpa_supplicant ('wpa_cli reconfigure')..."
        wpa_cli reconfigure >/dev/null 2>&1 || true
      fi
      disable_wifi_powersave
    fi
    sleep "$step"
    elapsed=$((elapsed + step))
  done
  log_msg "          WARNING: Reachability probe timed out after ${NET_PROBE_TIMEOUT_SEC}s; attempting step anyway (local/LAN cache may satisfy)."
  return 0
}

supervise_net_cmd() {
  local capture_file="$1"
  local phase_label="$2"
  shift 2

  local retry_num=0
  local delay="$RETRY_INITIAL_DELAY"
  if [ "$delay" -lt 1 ]; then
    delay=1
  fi

  while true; do
    local err_snip
    err_snip="$(mktemp /tmp/kikko-step-err.XXXXXX)"
    CLEANUP_TMP_PATHS+=("$err_snip")
    local rc=0

    if [ -n "$capture_file" ]; then
      if { "$@" 3>&1 1>"$capture_file" 2>&3 3>&- | tee -a "$ACTIVE_LOG_FILE" "$err_snip" >&2; }; then
        rm -f "$err_snip"
        return 0
      else
        rc=$?
      fi
    else
      if { "$@" 2>&1 | tee -a "$ACTIVE_LOG_FILE" "$err_snip" >&2; }; then
        rm -f "$err_snip"
        return 0
      else
        rc=$?
      fi
    fi

    if grep -qE "Failed assertions:|Kikko:|error: syntax error|error: undefined variable" "$err_snip" 2>/dev/null; then
      rm -f "$err_snip"
      log_msg "ERROR: Deterministic configuration/assertion failure in $phase_label (exit $rc); aborting without retry."
      return "$rc"
    fi
    rm -f "$err_snip"

    retry_num=$((retry_num + 1))

    if [ "$MAX_RETRIES" = "infinite" ] || [ "$retry_num" -le "$MAX_RETRIES" ]; then
      if [ "$retry_num" -ge 2 ] && [ "$FLAKY_NET" -eq 0 ] && [ "$OFFLINE_MODE" -eq 0 ]; then
        FLAKY_NET=1
        refresh_nix_config
        log_msg "          Auto-enabled --flaky-net concurrency throttling (4 HTTP/1.1 connections, 4 jobs) after retry #$retry_num."
      fi
      log_msg "WARNING: $phase_label failed (exit $rc). Retry ${retry_num}/${MAX_RETRIES} in ${delay}s..."
      sleep "$delay"
      delay=$((delay * 2))
      if [ "$RETRY_MAX_DELAY" -gt 0 ] && [ "$delay" -gt "$RETRY_MAX_DELAY" ]; then
        delay="$RETRY_MAX_DELAY"
      fi
      wait_for_network
      continue
    fi

    if [ "$PAUSE_ON_EXHAUSTION" -eq 1 ] && [ -t 0 ] && [ -t 2 ]; then
      while true; do
        cat >&2 <<PAUSE_EOF

==> [NETWORK PAUSE] $phase_label failed after $MAX_RETRIES retries (last exit: $rc).
    Bootstrap is PAUSED — progress in /nix/store and /mnt/nix/store is preserved.
      [r] Retry another batch of attempts
      [f] Enable --flaky-net low-bandwidth HTTP/1.1 mode & retry
      [c] Add local USB / LAN --cache URL or path & retry
      [o] Switch to --offline mode (LiveISO / local --cache only) & retry
      [s] Open interactive shell (fix Wi-Fi / mount USB cache, then 'exit' to retry)
      [a] Abort cleanly (re-run later with '-- --resume')
PAUSE_EOF
        printf '    Select action [r/f/c/o/s/a]: ' >&2
        local choice=""
        read -r choice </dev/tty || choice="a"
        case "$choice" in
          r|R|"")
            retry_num=0
            delay="$RETRY_INITIAL_DELAY"
            [ "$delay" -lt 1 ] && delay=1
            wait_for_network
            break
            ;;
          f|F)
            FLAKY_NET=1
            OFFLINE_MODE=0
            refresh_nix_config
            log_msg "          Enabled --flaky-net mode interactively."
            retry_num=0
            delay="$RETRY_INITIAL_DELAY"
            [ "$delay" -lt 1 ] && delay=1
            wait_for_network
            break
            ;;
          c|C)
            printf '    Enter local cache path or URL (e.g. /mnt/usb-cache or http://192.168.1.10:5000): ' >&2
            local new_cache=""
            read -r new_cache </dev/tty || new_cache=""
            if [ -n "$new_cache" ]; then
              EXTRA_CACHES+=("$(normalize_cache_uri "$new_cache")")
              refresh_nix_config
              log_msg "          Added extra substituter: $new_cache"
            fi
            retry_num=0
            delay="$RETRY_INITIAL_DELAY"
            [ "$delay" -lt 1 ] && delay=1
            wait_for_network
            break
            ;;
          o|O)
            OFFLINE_MODE=1
            refresh_nix_config
            log_msg "          Switched to --offline mode interactively."
            retry_num=0
            break
            ;;
          s|S)
            log_msg "          Dropping into interactive recovery shell; type 'exit' when ready to resume $phase_label..."
            "${SHELL:-bash}" </dev/tty >/dev/tty 2>&1 || true
            refresh_nix_config
            disable_wifi_powersave
            retry_num=0
            delay="$RETRY_INITIAL_DELAY"
            [ "$delay" -lt 1 ] && delay=1
            wait_for_network
            break
            ;;
          a|A)
            log_msg "ERROR: Aborted by operator during $phase_label (exit $rc)."
            return "$rc"
            ;;
          *)
            echo "    Please enter r, f, c, o, s, or a." >&2
            ;;
        esac
      done
      continue
    fi

    log_msg "ERROR: $phase_label failed after $MAX_RETRIES retries (exit $rc)."
    return "$rc"
  done
}

refresh_nix_config
disable_wifi_powersave

# Capture clean Git provenance BEFORE generating local bootstrap/hardware probe files
GIT_HEAD="untracked"
GIT_DIRTY="false"
PRE_INSTALL_DIFF=""
if command -v git >/dev/null 2>&1 && git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  GIT_HEAD="$(git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" rev-parse HEAD 2>/dev/null || echo 'no-head')"
  if [ -n "$(git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" status --porcelain 2>/dev/null || true)" ]; then
    GIT_DIRTY="true"
    PRE_INSTALL_DIFF="$(git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" diff HEAD 2>/dev/null || true)"
  fi
fi

if [ "$DISK_OVERRIDDEN" -eq 1 ] || [ "$BOOT_DISK_OVERRIDDEN" -eq 1 ] || [ "$PORTABLE_OVERRIDDEN" -eq 1 ]; then
  if [ ! -w "$FLAKE_DIR" ]; then
    log_msg "ERROR: --disk/--boot-disk/--portable passed, but flake directory '$FLAKE_DIR' is read-only (copy $FLAKE_DIR to a writable directory first so kikko-bootstrap.json can pin overrides)."
    rm -f "$LIVE_LOG"
    exit 1
  fi
  BOOTSTRAP_JSON="$FLAKE_DIR/kikko-bootstrap.json"
  BOOTSTRAP_TMP="$(mktemp /tmp/kikko-bootstrap-json.XXXXXX)"
  CLEANUP_TMP_PATHS+=("$BOOTSTRAP_TMP")
  if [ -f "$BOOTSTRAP_JSON" ]; then
    cp -f "$BOOTSTRAP_JSON" "$BOOTSTRAP_TMP"
  else
    printf '{}\n' > "$BOOTSTRAP_TMP"
  fi
  if [ "$DISK_OVERRIDDEN" -eq 1 ]; then
    jq --arg disk "$TARGET_DISK" '.storage = ((.storage // {}) + {targetDisk: $disk})' "$BOOTSTRAP_TMP" > "${BOOTSTRAP_TMP}.next"
    mv -f "${BOOTSTRAP_TMP}.next" "$BOOTSTRAP_TMP"
  fi
  if [ "$BOOT_DISK_OVERRIDDEN" -eq 1 ]; then
    jq --arg bdisk "$BOOT_DISK_ARG" '.storage = ((.storage // {}) + {bootDisk: $bdisk})' "$BOOTSTRAP_TMP" > "${BOOTSTRAP_TMP}.next"
    mv -f "${BOOTSTRAP_TMP}.next" "$BOOTSTRAP_TMP"
  fi
  if [ "$PORTABLE_OVERRIDDEN" -eq 1 ]; then
    jq '.storage = ((.storage // {}) + {portable: true}) | .system = ((.system // {}) + {cpuVendor: "auto"})' "$BOOTSTRAP_TMP" > "${BOOTSTRAP_TMP}.next"
    mv -f "${BOOTSTRAP_TMP}.next" "$BOOTSTRAP_TMP"
  fi
  mv -f "$BOOTSTRAP_TMP" "$BOOTSTRAP_JSON"
  chmod 0644 "$BOOTSTRAP_JSON"
  if [ -e "$FLAKE_DIR/.git" ]; then
    git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" add -f --intent-to-add kikko-bootstrap.json 2>/dev/null || true
  fi
  log_msg "          Pinned bootstrap overrides in $BOOTSTRAP_JSON for Disko & workstation closure."
fi

log_msg "==> [0/9] Preflight-validating kikko.nix & full NixOS workstation closure before disk mutation..."
PREFLIGHT_OUT="$(mktemp /tmp/kikko-preflight.XXXXXX)"
CLEANUP_TMP_PATHS+=("$PREFLIGHT_OUT")
supervise_net_cmd "$PREFLIGHT_OUT" "Step [0/9] Preflight flake evaluation" \
  nix --experimental-features "nix-command flakes" "${NIX_OFFLINE_ARGS[@]+"${NIX_OFFLINE_ARGS[@]}"}" \
  eval --json "path:$FLAKE_DIR#nixosConfigurations.workstation" \
  --apply 'ws: let kv = ws.config.kikko.vars; sp = ws.config.kikko.host.storagePlan; in { drvPath = ws.config.system.build.toplevel.drvPath; targetDisk = sp.targetDisk; bootDisk = if sp.usesSeparateBootDisk then sp.bootDisk else ""; portable = sp.portable or false; enableWifi = (kv.enableWifi or true) && !(kv.airgap or false); airgap = kv.airgap or false; filesystem = sp.filesystem; lvmEnable = sp.lvm.enable; lvmThin = sp.lvm.thinPool; encMode = sp.encryption.mode; bootLoader = sp.boot.loader; bootLayout = sp.boot.layout; bootEncryption = sp.boot.encryption; unlockPolicy = sp.unlock.policy; limineSecBoot = sp.boot.isLimine && sp.boot.limine.secureBoot; minDiskMiB = sp.minDiskMiB; minBootDiskMiB = sp.minBootDiskMiB; needsInitrdKeyfile = sp.unlock.needsInitrdKeyfile; usesCryptenroll = sp.unlock.usesCryptenroll; cryptenrollMethod = sp.unlock.cryptenroll.method; cryptenrollPcrs = sp.unlock.cryptenroll.tpm2Pcrs; detachedHeader = sp.detachedHeader; headerPathOnBoot = sp.headerPathOnBoot; bootMapper = sp.luksBoot.mapperName or "crypted-boot"; rootMapper = sp.luksRoot.mapperName or "crypted-root"; zfsPoolName = sp.zfs.poolName; zfsHostId = if sp.zfs.hostId != null then sp.zfs.hostId else "8425e349"; warnings = sp.warnings; hostName = kv.hostName; luksBootType = sp.luksBootType; luksRootSectorSize = sp.luksRootSectorSize; luksRootPayloadOffset = sp.luksRootPayloadOffset; avoidDoublePassword = sp.avoidDoublePassword; vmIds = kv.vmIds; adminUser = kv.adminUser; devUser = kv.devUser; sftpUser = kv.sftpUser; hasAdminHash = (kv.adminPasswordHash or null) != null; hasDevHash = (kv.devPasswordHash or null) != null; hasSftpHash = (kv.sftpPasswordHash or null) != null; }'
PREFLIGHT_DRV="$(jq -r '.drvPath' "$PREFLIGHT_OUT")"
CFG_TARGET_DISK="$(jq -r '.targetDisk' "$PREFLIGHT_OUT")"
CFG_BOOT_DISK="$(jq -r '.bootDisk' "$PREFLIGHT_OUT")"
LIVE_PORTABLE="$(jq -c '.portable' "$PREFLIGHT_OUT")"
LIVE_ENABLE_WIFI="$(jq -c '.enableWifi' "$PREFLIGHT_OUT")"
LIVE_AIRGAP="$(jq -c '.airgap' "$PREFLIGHT_OUT")"
LIVE_FILESYSTEM="$(jq -r '.filesystem' "$PREFLIGHT_OUT")"
LIVE_LVM_ENABLE="$(jq -c '.lvmEnable' "$PREFLIGHT_OUT")"
LIVE_LVM_THIN="$(jq -c '.lvmThin' "$PREFLIGHT_OUT")"
LIVE_ENC_MODE="$(jq -r '.encMode' "$PREFLIGHT_OUT")"
LIVE_BOOT_LOADER="$(jq -r '.bootLoader' "$PREFLIGHT_OUT")"
LIVE_BOOT_LAYOUT="$(jq -r '.bootLayout' "$PREFLIGHT_OUT")"
LIVE_BOOT_ENC="$(jq -r '.bootEncryption' "$PREFLIGHT_OUT")"
LIVE_UNLOCK_POLICY="$(jq -r '.unlockPolicy' "$PREFLIGHT_OUT")"
LIVE_LIMINE_SECBOOT="$(jq -r '.limineSecBoot' "$PREFLIGHT_OUT")"
LIVE_MIN_DISK_MIB="$(jq -r '.minDiskMiB' "$PREFLIGHT_OUT")"
LIVE_MIN_BOOT_DISK_MIB="$(jq -r '.minBootDiskMiB' "$PREFLIGHT_OUT")"
LIVE_NEEDS_KEYFILE="$(jq -r '.needsInitrdKeyfile' "$PREFLIGHT_OUT")"
LIVE_USES_CRYPTENROLL="$(jq -r '.usesCryptenroll' "$PREFLIGHT_OUT")"
LIVE_CRYPTENROLL_METHOD="$(jq -r '.cryptenrollMethod' "$PREFLIGHT_OUT")"
LIVE_CRYPTENROLL_PCRS="$(jq -r '.cryptenrollPcrs' "$PREFLIGHT_OUT")"
LIVE_DETACHED_HDR="$(jq -r '.detachedHeader' "$PREFLIGHT_OUT")"
LIVE_HDR_PATH_ON_BOOT="$(jq -r '.headerPathOnBoot' "$PREFLIGHT_OUT")"
LIVE_BOOT_MAPPER="$(jq -r '.bootMapper' "$PREFLIGHT_OUT")"
LIVE_ROOT_MAPPER="$(jq -r '.rootMapper' "$PREFLIGHT_OUT")"
LIVE_ZFS_POOL="$(jq -r '.zfsPoolName' "$PREFLIGHT_OUT")"
LIVE_ZFS_HOST_ID="$(jq -r '.zfsHostId' "$PREFLIGHT_OUT")"
LIVE_WARNINGS="$(jq -r '.warnings[]?' "$PREFLIGHT_OUT")"
LIVE_HOST_NAME="$(jq -r '.hostName' "$PREFLIGHT_OUT")"
LIVE_LUKS_BOOT_TYPE="$(jq -r '.luksBootType' "$PREFLIGHT_OUT")"
LIVE_LUKS_ROOT_SEC="$(jq -c '.luksRootSectorSize' "$PREFLIGHT_OUT")"
LIVE_LUKS_ROOT_OFF="$(jq -c '.luksRootPayloadOffset' "$PREFLIGHT_OUT")"
LIVE_AVOID_DOUBLE="$(jq -c '.avoidDoublePassword' "$PREFLIGHT_OUT")"
LIVE_VM_IDS_JSON="$(jq -c '.vmIds' "$PREFLIGHT_OUT")"
LIVE_ADMIN_USER="$(jq -r '.adminUser' "$PREFLIGHT_OUT")"
LIVE_DEV_USER="$(jq -r '.devUser' "$PREFLIGHT_OUT")"
LIVE_SFTP_USER="$(jq -r '.sftpUser' "$PREFLIGHT_OUT")"
LIVE_HAS_ADMIN_HASH="$(jq -r '.hasAdminHash' "$PREFLIGHT_OUT")"
LIVE_HAS_DEV_HASH="$(jq -r '.hasDevHash' "$PREFLIGHT_OUT")"
LIVE_HAS_SFTP_HASH="$(jq -r '.hasSftpHash' "$PREFLIGHT_OUT")"
rm -f "$PREFLIGHT_OUT"

if [ -n "$LIVE_WARNINGS" ]; then
  while IFS= read -r wline; do
    [ -n "$wline" ] && log_msg "STORAGE ADVISORY: $wline"
  done <<< "$LIVE_WARNINGS"
fi

if [ "$DISK_OVERRIDDEN" -eq 0 ]; then
  TARGET_DISK="$CFG_TARGET_DISK"
elif [ "$TARGET_DISK" != "$CFG_TARGET_DISK" ]; then
  log_msg "ERROR: --disk '$TARGET_DISK' failed to override storage.targetDisk (evaluated '$CFG_TARGET_DISK'); refusing to run Disko on mismatched block device."
  rm -f "$LIVE_LOG"
  exit 1
fi

if [ "$BOOT_DISK_OVERRIDDEN" -eq 1 ] && [ "$BOOT_DISK_ARG" != "$CFG_BOOT_DISK" ]; then
  log_msg "ERROR: --boot-disk '$BOOT_DISK_ARG' failed to override storage.bootDisk (evaluated '$CFG_BOOT_DISK'); refusing to run Disko on mismatched boot device."
  rm -f "$LIVE_LOG"
  exit 1
fi

if [ "$SKIP_DISKO" -eq 0 ]; then
  if [ ! -w "$FLAKE_DIR" ]; then
    log_msg "ERROR: Flake directory '$FLAKE_DIR' is not writable (needed for hardware-probed.nix). Copy the repo to a writable directory first."
    rm -f "$LIVE_LOG"
    exit 1
  fi
  if [ ! -b "$TARGET_DISK" ]; then
    log_msg "ERROR: Target block device '$TARGET_DISK' does not exist!"
    lsblk >&2 || true
    rm -f "$LIVE_LOG"
    exit 1
  fi
  if [ -n "$CFG_BOOT_DISK" ]; then
    if [ ! -b "$CFG_BOOT_DISK" ]; then
      log_msg "ERROR: Configured storage.bootDisk '$CFG_BOOT_DISK' does not exist!"
      lsblk >&2 || true
      rm -f "$LIVE_LOG"
      exit 1
    fi
    BOOT_DISK_BYTES="$(blockdev --getsize64 "$CFG_BOOT_DISK" 2>/dev/null || echo 0)"
    BOOT_DISK_MIB="$(( BOOT_DISK_BYTES / 1048576 ))"
    if [ "$BOOT_DISK_MIB" -gt 0 ] && [ "$BOOT_DISK_MIB" -lt "$LIVE_MIN_BOOT_DISK_MIB" ]; then
      log_msg "ERROR: Boot disk '$CFG_BOOT_DISK' is ${BOOT_DISK_MIB} MiB, below the ${LIVE_MIN_BOOT_DISK_MIB} MiB minimum required for BIOS + ESP + /boot (+ detached LUKS header)."
      rm -f "$LIVE_LOG"
      exit 1
    fi
  fi
  for cand_disk in "$TARGET_DISK" ${CFG_BOOT_DISK:+"$CFG_BOOT_DISK"}; do
    cand_real="$(readlink -f "$cand_disk" 2>/dev/null || echo "$cand_disk")"
    if lsblk -rno MOUNTPOINTS "$cand_real" 2>/dev/null | grep -Eq '^(/|/iso|/nix/\.ro-store)$' \
      || awk -v dev="$cand_real" '$1 == dev || ($1 ~ ("^" dev "(p?[0-9]+)$")) { print $2 }' /proc/mounts | grep -Eq '^(/|/iso|/nix/\.ro-store)$'; then
      log_msg "ERROR: Refusing to wipe '$cand_disk' because it backs the running LiveUSB/host root filesystem!"
      rm -f "$LIVE_LOG"
      exit 1
    fi
  done
  DISK_BYTES="$(blockdev --getsize64 "$TARGET_DISK" 2>/dev/null || echo 0)"
  DISK_MIB="$(( DISK_BYTES / 1048576 ))"
  if [ "$DISK_MIB" -gt 0 ] && [ "$DISK_MIB" -lt "$LIVE_MIN_DISK_MIB" ]; then
    log_msg "ERROR: Target disk '$TARGET_DISK' is ${DISK_MIB} MiB, below the ${LIVE_MIN_DISK_MIB} MiB minimum required by your partition/LVM sizing in kikko.nix."
    rm -f "$LIVE_LOG"
    exit 1
  fi
fi

log_msg "          Preflight evaluation passed ($LIVE_HOST_NAME [$LIVE_FILESYSTEM] -> $TARGET_DISK): $PREFLIGHT_DRV"

if [ "$SKIP_DISKO" -eq 0 ]; then
  log_msg "==> [1/9] Bootstrapping LiveUSB $LIVE_FILESYSTEM driver & keyfile policy for $TARGET_DISK..."
  supervise_net_cmd "" "Step [1/9] LiveUSB $LIVE_FILESYSTEM bootstrap" \
    bash "$FLAKE_DIR/bootstrap-liveusb.sh" "$TARGET_DISK" "$LIVE_FILESYSTEM" "$LIVE_NEEDS_KEYFILE" "$LIVE_ZFS_HOST_ID"

  if [ "$PORTABLE_MODE" -eq 1 ] || [ "$LIVE_PORTABLE" = "true" ]; then
    log_msg "==> [2/9] Portable mode active: skipping booted-host PCI probe & emitting empty hardware-probed.nix..."
    cat <<'PORTABLE_HWEOF' > "$FLAKE_DIR/hardware-probed.nix"
# Portable removable-media build: host-specific PCI probing intentionally skipped.
/**
  Empty portable hardware stub generated during `storage.portable = true` / `--portable`
  installation so booted build-host PCI modules never leak onto removable media.

  # Type

  ```nix
  NixOSModule
  ```
*/
{ ... }: {}
PORTABLE_HWEOF
    rm -f "$FLAKE_DIR/hardware-facter.json"
    if [ -e "$FLAKE_DIR/.git" ]; then
      git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" add -f --intent-to-add hardware-probed.nix 2>/dev/null || true
    fi
  else
    log_msg "==> [2/9] Probing hardware-probed.nix (stripping DMA modules) & optional nixos-facter report..."
    HW_TMP="$(mktemp -d)"
    CLEANUP_TMP_PATHS+=("$HW_TMP")
    nixos-generate-config --no-filesystems --dir "$HW_TMP"
    {
      cat <<'HWEOF'
# Generated by 'nixos-generate-config --no-filesystems' during Kikko bootstrap (DMA modules stripped).
/**
  Probed Host hardware configuration generated during LiveUSB installation (`x86_64-linux`,
  with Thunderbolt/USB4/FireWire DMA modules stripped per Kikko kernel/DMA policy).

  # Type

  ```nix
  NixOSModule
  ```
*/
HWEOF
      sed -e 's/"thunderbolt"//g' -e 's/"usb4"//g' -e 's/"firewire_ohci"//g' -e 's/"firewire-ohci"//g' "$HW_TMP/hardware-configuration.nix"
    } > "$FLAKE_DIR/hardware-probed.nix"
    rm -rf "$HW_TMP"
    if command -v nixos-facter >/dev/null 2>&1; then
      if nixos-facter -o "$FLAKE_DIR/hardware-facter.json" 2>/dev/null; then
        chmod 0644 "$FLAKE_DIR/hardware-facter.json"
        log_msg "          Captured structured nixos-facter report in $FLAKE_DIR/hardware-facter.json."
      else
        rm -f "$FLAKE_DIR/hardware-facter.json"
        log_msg "          WARNING: nixos-facter probe skipped (non-fatal); continuing with hardware-probed.nix."
      fi
    fi
    if [ -e "$FLAKE_DIR/.git" ]; then
      git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" add -f --intent-to-add hardware-probed.nix 2>/dev/null || true
      if [ -f "$FLAKE_DIR/hardware-facter.json" ]; then
        git -c safe.directory="$FLAKE_DIR" -C "$FLAKE_DIR" add -f --intent-to-add hardware-facter.json 2>/dev/null || true
      fi
    fi
  fi

  HW_CHECK_OUT="$(mktemp /tmp/kikko-hwcheck.XXXXXX)"
  CLEANUP_TMP_PATHS+=("$HW_CHECK_OUT")
  supervise_net_cmd "$HW_CHECK_OUT" "Step [2/9] Post-hardware-probe closure validation" \
    nix --experimental-features "nix-command flakes" "${NIX_OFFLINE_ARGS[@]+"${NIX_OFFLINE_ARGS[@]}"}" \
    eval --raw "path:$FLAKE_DIR#nixosConfigurations.workstation.config.system.build.toplevel.drvPath"
  rm -f "$HW_CHECK_OUT"

  log_msg "==> [3a/9] Realizing pinned Disko script in /nix/store before touching $TARGET_DISK..."
  DISKO_DRY_OUT="$(mktemp /tmp/kikko-disko-cmd.XXXXXX)"
  CLEANUP_TMP_PATHS+=("$DISKO_DRY_OUT")
  supervise_net_cmd "$DISKO_DRY_OUT" "Step [3a/9] Pinned Disko script realization" \
    "$DISKO_BIN" --dry-run --mode destroy,format,mount --flake "path:$FLAKE_DIR#workstation"
  DISKO_SCRIPT_CMD="$(tail -n 1 "$DISKO_DRY_OUT")"
  rm -f "$DISKO_DRY_OUT"
  if [ -z "$DISKO_SCRIPT_CMD" ] || [ ! -x "$DISKO_SCRIPT_CMD" ]; then
    log_msg "ERROR: Pinned disko --dry-run returned invalid script path: '$DISKO_SCRIPT_CMD'"
    exit 1
  fi

  log_msg "==> [3b/9] Running Disko (destroy, format, mount) on $TARGET_DISK${CFG_BOOT_DISK:+ and bootDisk $CFG_BOOT_DISK}..."
  # USB-hub / removable-media resilience (Voidvault parity): force kernel partition-table
  # re-read and udev settle before Disko touches target block devices, and settle again after.
  for pt_dev in "$TARGET_DISK" ${CFG_BOOT_DISK:+"$CFG_BOOT_DISK"}; do
    if [ -b "$pt_dev" ]; then
      blockdev --rereadpt "$pt_dev" 2>/dev/null || true
    fi
  done
  udevadm settle --timeout=15 2>/dev/null || true
  if [ "$LIVE_ENC_MODE" != "none" ]; then
    echo "          (Enter your encryption passphrase when prompted by Disko)" >&2
  fi
  "$DISKO_SCRIPT_CMD"
  udevadm settle --timeout=15 2>/dev/null || true
  printf '[%s] Disko destroy,format,mount completed on %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$TARGET_DISK" >> "$LIVE_LOG"
else
  if ! mountpoint -q /mnt; then
    echo "ERROR: --resume was passed, but /mnt is not currently mounted." >&2
    exit 1
  fi
  log_msg "==> [1-3/9] --resume active: reusing already-formatted & mounted /mnt..."
fi

install -d -m 0700 -o root -g root /mnt/var/log/kikko-install /mnt/var/backups
TARGET_LOG="/mnt/var/log/kikko-install/install-${INSTALL_TS}.log"
install -m 0600 -o root -g root "$LIVE_LOG" "$TARGET_LOG"
ln -sfn "install-${INSTALL_TS}.log" /mnt/var/log/kikko-install/latest.log
rm -f "$LIVE_LOG"
ACTIVE_LOG_FILE="$TARGET_LOG"

if [ "$LIVE_NEEDS_KEYFILE" = "true" ]; then
  if [ -f /tmp/luks.key ]; then
    log_msg "==> [4/9] Installing /tmp/luks.key to /mnt/etc/secrets/initrd/luks.key (0400)..."
    mkdir -p /mnt/etc/secrets/initrd
    cp /tmp/luks.key /mnt/etc/secrets/initrd/luks.key
    chown -R root:root /mnt/etc/secrets
    chmod 0700 /mnt/etc/secrets /mnt/etc/secrets/initrd
    chmod 0400 /mnt/etc/secrets/initrd/luks.key
  elif [ -f /mnt/etc/secrets/initrd/luks.key ]; then
    log_msg "==> [4/9] Existing /mnt/etc/secrets/initrd/luks.key preserved (--resume)."
  else
    log_msg "ERROR: /tmp/luks.key and /mnt/etc/secrets/initrd/luks.key are both missing!"
    exit 1
  fi
else
  log_msg "==> [4/9] Initrd keyfile chaining disabled by storage.unlock.policy; skipping /mnt/etc/secrets/initrd/luks.key."
fi

if [ "$LIVE_USES_CRYPTENROLL" = "true" ] && [ "$SKIP_DISKO" -eq 0 ]; then
  if ! command -v systemd-cryptenroll >/dev/null 2>&1; then
    log_msg "ERROR: storage.unlock.policy = 'cryptenroll' requested, but systemd-cryptenroll is unavailable in PATH!"
    exit 1
  fi
  LUKS2_ENROLL_DEV="/dev/disk/by-partlabel/disk-main-luks_root"
  if [ "$LIVE_DETACHED_HDR" = "true" ]; then
    LUKS2_ENROLL_DEV="/mnt${LIVE_HDR_PATH_ON_BOOT}"
  fi
  if [ ! -e "$LUKS2_ENROLL_DEV" ]; then
    log_msg "ERROR: systemd-cryptenroll target '$LUKS2_ENROLL_DEV' not found after Disko mount!"
    exit 1
  fi
  log_msg "==> [4b/9] Enrolling systemd-cryptenroll token ($LIVE_CRYPTENROLL_METHOD) into $LUKS2_ENROLL_DEV..."
  case "$LIVE_CRYPTENROLL_METHOD" in
    tpm2)
      systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs="$LIVE_CRYPTENROLL_PCRS" "$LUKS2_ENROLL_DEV"
      ;;
    tpm2+pin)
      systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs="$LIVE_CRYPTENROLL_PCRS" --tpm2-with-pin=yes "$LUKS2_ENROLL_DEV"
      ;;
    fido2)
      systemd-cryptenroll --wipe-slot=fido2 --fido2-device=auto "$LUKS2_ENROLL_DEV"
      ;;
  esac
fi

log_msg "==> [5/9] Recording 4096-byte alignment & superblock audit to /mnt/var/log/kikko-install/storage-audit.txt..."
AUDIT_FILE="/mnt/var/log/kikko-install/storage-audit.txt"
install -m 0600 -o root -g root /dev/null "$AUDIT_FILE"
{
  echo "# Kikko Pre-First-Boot Storage & 4096B Alignment Audit"
  echo "# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ) on LiveUSB $(uname -r)"
  echo "# Target Disk: $TARGET_DISK${CFG_BOOT_DISK:+ | Boot Disk: $CFG_BOOT_DISK}"
  echo
  echo "## 1. Block Device Topology & Queue Limits (lsblk)"
  lsblk -o NAME,TYPE,SIZE,ALIGNMENT,MIN-IO,OPT-IO,PHY-SEC,LOG-SEC,FSTYPE,PARTLABEL,PARTUUID,MOUNTPOINTS "$TARGET_DISK" ${CFG_BOOT_DISK:+"$CFG_BOOT_DISK"} 2>&1 || true
  echo
  echo "## 2. Raw Sector Geometry (blockdev)"
  for dev in "$TARGET_DISK" ${CFG_BOOT_DISK:+"$CFG_BOOT_DISK"} "/dev/mapper/${LIVE_BOOT_MAPPER}" "/dev/mapper/${LIVE_ROOT_MAPPER}" /dev/mapper/*; do
    if [ -b "$dev" ]; then
      printf '%s: logical=%sB physical=%sB min_io=%sB align_offset=%sB\n' \
        "$dev" \
        "$(blockdev --getss "$dev" 2>/dev/null || echo '?')" \
        "$(blockdev --getpbsz "$dev" 2>/dev/null || echo '?')" \
        "$(blockdev --getiomin "$dev" 2>/dev/null || echo '?')" \
        "$(blockdev --getalignoff "$dev" 2>/dev/null || echo '?')"
    fi
  done
  for ndev in "$TARGET_DISK" ${CFG_BOOT_DISK:+"$CFG_BOOT_DISK"}; do
    if [[ "$ndev" == /dev/nvme* ]] && command -v nvme >/dev/null 2>&1; then
      echo
      echo "## 3. NVMe Namespace LBA Format ($ndev)"
      nvme id-ns -H "$ndev" 2>&1 | grep -E "LBA Format|in use|Namespace" || true
    fi
  done
  if command -v parted >/dev/null 2>&1; then
    echo
    echo "## 4. GPT Partition Sector Table (parted unit s)"
    for pdev in "$TARGET_DISK" ${CFG_BOOT_DISK:+"$CFG_BOOT_DISK"}; do
      parted -s "$pdev" unit s print 2>&1 || true
    done
  fi
  echo
  echo "## 5. LUKS Keyslot & Sector Metadata (cryptsetup luksDump — no master keys)"
  for part in /dev/disk/by-partlabel/disk-main-luks_boot /dev/disk/by-partlabel/disk-boot-luks_boot /dev/disk/by-partlabel/disk-main-luks_root "/mnt${LIVE_HDR_PATH_ON_BOOT}"; do
    if [ -e "$part" ]; then
      echo "--- $part ---"
      cryptsetup luksDump "$part" 2>&1 || true
    fi
  done
  if [ "$LIVE_FILESYSTEM" = "bcachefs" ] && command -v bcachefs >/dev/null 2>&1; then
    echo
    echo "## 6. bcachefs Superblock & Initial Usage"
    bcachefs fs usage /mnt 2>&1 || true
  elif [ "$LIVE_FILESYSTEM" = "zfs" ] && command -v zpool >/dev/null 2>&1; then
    echo
    echo "## 6. ZFS Pool Status"
    zpool status "${LIVE_ZFS_POOL}" 2>&1 || true
  fi
  echo
  echo "## 7. Mounted Root statfs"
  stat -fc 'mount=/mnt fstype=%T block_size=%s fundamental_block_size=%S' /mnt 2>&1 || true
} >> "$AUDIT_FILE"
chmod 0600 "$AUDIT_FILE"

log_msg "==> [6/9] Copying Kikko flake to /mnt/etc/nixos & preserving Wi-Fi credentials..."
mkdir -p /mnt/etc/nixos
if [ "$(realpath -m "$FLAKE_DIR")" != "/mnt/etc/nixos" ]; then
  tar -C "$FLAKE_DIR" --exclude='./result' --exclude='./result-*' -cf - . | tar -C /mnt/etc/nixos --overwrite -xf -
fi
for untracked_gen in kikko-bootstrap.json hardware-probed.nix hardware-facter.json; do
  if [ -f "/mnt/etc/nixos/$untracked_gen" ] && [ -e /mnt/etc/nixos/.git ]; then
    git -c safe.directory=/mnt/etc/nixos -C /mnt/etc/nixos add -f --intent-to-add "$untracked_gen" 2>/dev/null || true
  fi
done
if [ "$PORTABLE_MODE" -eq 1 ] || [ "$LIVE_PORTABLE" = "true" ] || [ "$LIVE_AIRGAP" = "true" ] || [ "$LIVE_ENABLE_WIFI" = "false" ]; then
  log_msg "          Portable/airgap/no-WiFi mode active: skipping LiveUSB Wi-Fi credential copy."
elif [ -f /etc/wpa_supplicant/imperative.conf ]; then
  install -d -m 0750 /mnt/etc/wpa_supplicant
  cp /etc/wpa_supplicant/imperative.conf /mnt/etc/wpa_supplicant/imperative.conf
  chmod 0660 /mnt/etc/wpa_supplicant/imperative.conf
elif [ -f /etc/wpa_supplicant.conf ]; then
  install -d -m 0750 /mnt/etc/wpa_supplicant
  cp /etc/wpa_supplicant.conf /mnt/etc/wpa_supplicant/imperative.conf
  chmod 0660 /mnt/etc/wpa_supplicant/imperative.conf
fi

log_msg "==> [7a/9] Realizing full Kikko Host + Guest VM store closure into /mnt/nix/store (resumable, --keep-going)..."
CLOSURE_OUT="$(mktemp /tmp/kikko-closure.XXXXXX)"
CLEANUP_TMP_PATHS+=("$CLOSURE_OUT")
supervise_net_cmd "$CLOSURE_OUT" "Step [7a/9] /mnt/nix/store closure realization" \
  nix --experimental-features "nix-command flakes" "${NIX_OFFLINE_ARGS[@]+"${NIX_OFFLINE_ARGS[@]}"}" \
  build --store /mnt --keep-going --no-link --print-out-paths \
  "path:/mnt/etc/nixos#nixosConfigurations.workstation.config.system.build.toplevel"
BUILT_CLOSURE="$(tail -n 1 "$CLOSURE_OUT")"
rm -f "$CLOSURE_OUT"
if [ -z "$BUILT_CLOSURE" ] || [ ! -d "/mnt${BUILT_CLOSURE}" ]; then
  log_msg "ERROR: Realized system closure '$BUILT_CLOSURE' not found under /mnt/nix/store!"
  exit 1
fi
log_msg "          Store closure ready on NVMe: $BUILT_CLOSURE"

if [ "$LIVE_LIMINE_SECBOOT" = "true" ] && [ ! -d /mnt/var/lib/sbctl/keys ] && [ -d /var/lib/sbctl/keys ]; then
  log_msg "          Staging existing LiveUSB /var/lib/sbctl Secure Boot keys into /mnt/var/lib/sbctl..."
  install -d -m 0700 -o root -g root /mnt/var/lib/sbctl
  cp -a /var/lib/sbctl/. /mnt/var/lib/sbctl/
  chmod -R go-rwx /mnt/var/lib/sbctl
fi

log_msg "==> [7b/9] Activating system profile & installing $LIVE_BOOT_LOADER/initrd 100% offline (--option substitute false)..."
nixos-install \
  --no-root-passwd \
  --no-channel-copy \
  --option substitute false \
  --system "$BUILT_CLOSURE" 2>&1 | tee -a "$TARGET_LOG" >&2

log_msg "==> [8/9] Writing provenance manifest & capturing factory-fresh $LIVE_FILESYSTEM baseline..."
FS_MOD_SOURCE="in-tree"
if [ -f /tmp/kikko-bcachefs-mode ]; then
  FS_MOD_SOURCE="$(cat /tmp/kikko-bcachefs-mode)"
fi
if [ "$GIT_DIRTY" = "true" ] && [ -n "$PRE_INSTALL_DIFF" ]; then
  printf '%s\n' "$PRE_INSTALL_DIFF" > /mnt/var/log/kikko-install/uncommitted.patch
  chmod 0600 /mnt/var/log/kikko-install/uncommitted.patch 2>/dev/null || true
fi
FLAKE_LOCK_SHA256="absent"
if [ -f "$FLAKE_DIR/flake.lock" ]; then
  FLAKE_LOCK_SHA256="$(sha256sum "$FLAKE_DIR/flake.lock" | awk '{print $1}')"
fi
SYSTEM_CLOSURE="$(readlink -f /mnt/nix/var/nix/profiles/system 2>/dev/null || echo "$BUILT_CLOSURE")"

LUKS_BOOT_JSON="null"
LUKS_SEC_JSON="null"
LUKS_OFF_JSON="null"
if [ "$LIVE_ENC_MODE" = "luks" ] || [ "$LIVE_ENC_MODE" = "luks+native" ]; then
  LUKS_BOOT_JSON="$(jq -Rn --arg v "$LIVE_LUKS_BOOT_TYPE" '$v')"
  LUKS_SEC_JSON="$LIVE_LUKS_ROOT_SEC"
  LUKS_OFF_JSON="$LIVE_LUKS_ROOT_OFF"
fi

CACHES_JSON="$(printf '%s\n' "${EXTRA_CACHES[@]+"${EXTRA_CACHES[@]}"}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
MANIFEST_FILE="/mnt/var/log/kikko-install/install-manifest.json"
jq -n \
  --arg installedAtUtc "$INSTALL_TS" \
  --arg hostName "$LIVE_HOST_NAME" \
  --arg targetDisk "$TARGET_DISK" \
  --arg liveKernel "$(uname -r)" \
  --arg liveUname "$(uname -a)" \
  --arg fsModuleSource "$FS_MOD_SOURCE" \
  --arg nixVersion "$(nix --version 2>/dev/null || echo 'unknown')" \
  --arg gitHead "$GIT_HEAD" \
  --argjson gitDirty "$GIT_DIRTY" \
  --arg flakeLockSha256 "$FLAKE_LOCK_SHA256" \
  --arg systemClosure "$SYSTEM_CLOSURE" \
  --arg filesystem "$LIVE_FILESYSTEM" \
  --argjson lvmEnable "$LIVE_LVM_ENABLE" \
  --argjson lvmThin "$LIVE_LVM_THIN" \
  --arg encryptionMode "$LIVE_ENC_MODE" \
  --arg bootDisk "$CFG_BOOT_DISK" \
  --arg bootLoader "$LIVE_BOOT_LOADER" \
  --arg bootLayout "$LIVE_BOOT_LAYOUT" \
  --arg bootEncryption "$LIVE_BOOT_ENC" \
  --arg unlockPolicy "$LIVE_UNLOCK_POLICY" \
  --argjson detachedHeader "$LIVE_DETACHED_HDR" \
  --argjson portable "$LIVE_PORTABLE" \
  --argjson luksBootType "$LUKS_BOOT_JSON" \
  --argjson luksRootSectorSize "$LUKS_SEC_JSON" \
  --argjson luksRootPayloadOffset "$LUKS_OFF_JSON" \
  --argjson avoidDoublePassword "$LIVE_AVOID_DOUBLE" \
  --argjson offlineMode "$( [ "$OFFLINE_MODE" -eq 1 ] && echo true || echo false )" \
  --argjson flakyNet "$( [ "$FLAKY_NET" -eq 1 ] && echo true || echo false )" \
  --argjson extraCaches "$CACHES_JSON" \
  --argjson configuredVmIds "$LIVE_VM_IDS_JSON" \
  '{
    installedAtUtc: $installedAtUtc,
    hostName: $hostName,
    targetDisk: $targetDisk,
    liveKernel: $liveKernel,
    liveUname: $liveUname,
    fsModuleSource: $fsModuleSource,
    nixVersion: $nixVersion,
    gitHead: $gitHead,
    gitDirty: $gitDirty,
    flakeLockSha256: $flakeLockSha256,
    systemClosure: $systemClosure,
    bootstrap: {
      offlineMode: $offlineMode,
      flakyNet: $flakyNet,
      extraCaches: $extraCaches
    },
    storage: {
      filesystem: $filesystem,
      lvmEnable: $lvmEnable,
      lvmThin: $lvmThin,
      encryptionMode: $encryptionMode,
      detachedHeader: $detachedHeader,
      portable: $portable,
      bootDisk: $bootDisk,
      bootLoader: $bootLoader,
      bootLayout: $bootLayout,
      bootEncryption: $bootEncryption,
      unlockPolicy: $unlockPolicy,
      luksBootType: $luksBootType,
      luksRootSectorSize: $luksRootSectorSize,
      luksRootPayloadOffset: $luksRootPayloadOffset,
      avoidDoublePassword: $avoidDoublePassword
    },
    configuredVmIds: $configuredVmIds
  }' > "$MANIFEST_FILE"
chmod 0600 "$MANIFEST_FILE"

install -d -m 0700 -o root -g root /mnt/.snapshots /mnt/var/backups
if [ "$LIVE_FILESYSTEM" = "bcachefs" ] && command -v bcachefs >/dev/null 2>&1 && [ ! -e /mnt/.snapshots/install-baseline ]; then
  bcachefs subvolume snapshot -r /mnt /mnt/.snapshots/install-baseline 2>/dev/null \
    || bcachefs subvolume snapshot /mnt /mnt/.snapshots/install-baseline 2>/dev/null \
    || true
elif [ "$LIVE_FILESYSTEM" = "zfs" ] && command -v zfs >/dev/null 2>&1; then
  zfs snapshot "${LIVE_ZFS_POOL}/root@install-baseline" 2>/dev/null || true
fi
# Store factory /etc/nixos baseline in /var/backups (0700 root:root) so /.snapshots
# on bcachefs contains strictly genuine subvolumes and /var/log holds only logs.
rm -rf /mnt/var/backups/etc-nixos-install-baseline
cp -a --reflink=auto /mnt/etc/nixos /mnt/var/backups/etc-nixos-install-baseline
chown -R root:root /mnt/var/backups/etc-nixos-install-baseline
chmod 0700 /mnt/var/backups/etc-nixos-install-baseline

log_msg "==> [9/9] Configuring account passwords for '$LIVE_ADMIN_USER', '$LIVE_DEV_USER', and '$LIVE_SFTP_USER'..."
for pair in "$LIVE_ADMIN_USER:$LIVE_HAS_ADMIN_HASH" "$LIVE_DEV_USER:$LIVE_HAS_DEV_HASH" "$LIVE_SFTP_USER:$LIVE_HAS_SFTP_HASH"; do
  usr="${pair%%:*}"
  has_hash="${pair##*:}"
  if [ "$has_hash" = "true" ]; then
    log_msg "          Account '$usr' already provisioned declaratively via system.*PasswordHash in kikko.nix; skipping interactive passwd."
  else
    echo "--- Password for user: $usr ---" >&2
    until nixos-enter --root /mnt -- passwd "$usr"; do
      echo "Password setup failed for '$usr'; please try again..." >&2
    done
  fi
done

if [ "$AUGMENT_MODE" -eq 1 ]; then
  log_msg "==> [AUGMENT] Dropping into interactive root chroot inside /mnt ('nixos-enter --root /mnt')..."
  echo "          Target filesystem is fully mounted and decrypted at /mnt." >&2
  echo "          Populate custom files or run root commands; type 'exit' to finish bootstrap." >&2
  if [ -t 0 ] && [ -t 1 ]; then
    nixos-enter --root /mnt || true
  elif [ -r /dev/tty ] && [ -w /dev/tty ]; then
    nixos-enter --root /mnt </dev/tty >/dev/tty 2>&1 || true
  else
    log_msg "WARNING: --augment requested, but no interactive TTY is attached; skipping chroot shell."
  fi
fi

log_msg "==> Kikko installation complete! System closure: $SYSTEM_CLOSURE"
chmod 0600 "$TARGET_LOG"
rm -f /tmp/luks.key /tmp/kikko-bcachefs-mode
if [ "$LIVE_FILESYSTEM" = "zfs" ]; then
  echo "==> Kikko installation complete! Run 'umount -R /mnt && zpool export ${LIVE_ZFS_POOL} && reboot'."
else
  echo "==> Kikko installation complete! You may now run 'umount -R /mnt && reboot'."
fi
