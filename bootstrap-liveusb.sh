#!/usr/bin/env bash
# bootstrap-liveusb.sh
# Prepares the selected filesystem kernel module/tools (`btrfs`, `bcachefs`, `zfs`, `xfs`, `ext4`)
# on a NixOS LiveUSB and generates `/tmp/luks.key` when initrd keyfile chaining is active.

set -euo pipefail

TARGET_DISK="${1:-/dev/nvme0n1}"
FILESYSTEM="${2:-btrfs}"
NEEDS_KEYFILE="${3:-1}"
ZFS_HOST_ID="${4:-8425e349}"

if [ "$FILESYSTEM" = "zfs" ] && ! [[ "$ZFS_HOST_ID" =~ ^[0-9a-fA-F]{8}$ ]]; then
  echo "ERROR: Invalid ZFS hostId '${ZFS_HOST_ID}' (expected exactly 8 hex characters)." >&2
  exit 1
fi

inject_live_import() {
  local mod_file="$1"
  if [ ! -f /etc/nixos/configuration.nix ]; then
    echo "ERROR: /etc/nixos/configuration.nix does not exist on this LiveISO; build Kikko's install-iso with 'nix build .#install-iso'." >&2
    exit 1
  fi
  if grep -qF "$mod_file" /etc/nixos/configuration.nix; then
    return 0
  fi
  if ! grep -qE 'imports[[:space:]]*=[[:space:]]*\[' /etc/nixos/configuration.nix; then
    echo "ERROR: /etc/nixos/configuration.nix has no 'imports = [' block to inject ${mod_file}; build Kikko's install-iso instead." >&2
    exit 1
  fi
  run_root sed -i -E "0,/imports[[:space:]]*=[[:space:]]*\[/s|imports[[:space:]]*=[[:space:]]*\[|imports = [ ${mod_file} |" /etc/nixos/configuration.nix
}

run_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  elif command -v doas >/dev/null 2>&1; then
    doas "$@"
  else
    "$@"
  fi
}

echo "==> [1/5] Checking LiveUSB kernel version: $(uname -r) (filesystem: ${FILESYSTEM})"
FS_MOD_SOURCE="builtin"

case "$FILESYSTEM" in
  bcachefs)
    FS_MOD_SOURCE="preloaded"
    if ! grep -qw bcachefs /proc/filesystems; then
      echo "==> [2/5] bcachefs not yet active in kernel. Trying modprobe first..."
      if ! run_root modprobe bcachefs 2>/dev/null; then
        FS_MOD_SOURCE="out-of-tree"
        if [ -f /etc/nixos/configuration.nix ]; then
          echo "    In-tree bcachefs.ko not present (Linux 6.17+)."
          echo "    Activating out-of-tree bcachefs module + bcachefs-tools via LiveUSB nixos-rebuild test..."
          run_root mkdir -p /etc/nixos
          cat << 'EOF' | run_root tee /etc/nixos/bcachefs-live.nix >/dev/null
{ config, lib, pkgs, ... }:
{
  boot.supportedFilesystems = [ "bcachefs" ];
  boot.extraModulePackages = lib.optional (config.boot.kernelPackages ? bcachefs) config.boot.kernelPackages.bcachefs;
  environment.systemPackages = with pkgs; [ bcachefs-tools e2fsprogs linuxquota nvme-cli parted ];
}
EOF
          inject_live_import "./bcachefs-live.nix"
          run_root nixos-rebuild test
          run_root modprobe bcachefs
        else
          echo "ERROR: bcachefs kernel module unavailable on this LiveISO (build Kikko's install-iso with 'nix build .#install-iso')." >&2
          exit 1
        fi
      else
        FS_MOD_SOURCE="in-tree"
      fi
    else
      echo "==> [2/5] bcachefs kernel module is already loaded."
    fi
    if ! grep -qw bcachefs /proc/filesystems; then
      echo "ERROR: bcachefs still not listed in /proc/filesystems!" >&2
      exit 1
    fi
    ;;

  zfs)
    FS_MOD_SOURCE="preloaded"
    if ! grep -qw zfs /proc/filesystems; then
      echo "==> [2/5] zfs not yet active in kernel. Trying modprobe first..."
      if ! run_root modprobe zfs 2>/dev/null; then
        FS_MOD_SOURCE="out-of-tree"
        if [ -f /etc/nixos/configuration.nix ]; then
          echo "    Activating OpenZFS module + zfs userspace via LiveUSB nixos-rebuild test..."
          run_root mkdir -p /etc/nixos
          cat << EOF | run_root tee /etc/nixos/zfs-live.nix >/dev/null
{ pkgs, ... }:
{
  boot.supportedFilesystems = [ "zfs" ];
  networking.hostId = "${ZFS_HOST_ID}";
  environment.systemPackages = with pkgs; [ zfs e2fsprogs nvme-cli parted ];
}
EOF
          inject_live_import "./zfs-live.nix"
          run_root nixos-rebuild test
          run_root modprobe zfs
        else
          echo "ERROR: zfs kernel module unavailable on this LiveISO (set storage.filesystem = \"zfs\" in kikko.nix and build 'nix build .#install-iso')." >&2
          exit 1
        fi
      else
        FS_MOD_SOURCE="kmod"
      fi
    fi
    if ! grep -qw zfs /proc/filesystems; then
      echo "ERROR: zfs still not listed in /proc/filesystems!" >&2
      exit 1
    fi
    if command -v zgenhostid >/dev/null 2>&1; then
      run_root rm -f /etc/hostid
      run_root zgenhostid -f "$ZFS_HOST_ID"
    fi
    ;;

  btrfs|xfs|ext4)
    FS_MOD_SOURCE="in-tree"
    run_root modprobe "$FILESYSTEM" 2>/dev/null || true
    run_root modprobe dm-mod 2>/dev/null || true
    run_root modprobe dm-crypt 2>/dev/null || true
    run_root modprobe dm-thin-pool 2>/dev/null || true
    run_root modprobe dm-snapshot 2>/dev/null || true
    echo "==> [2/5] Kernel driver ready for ${FILESYSTEM}."
    ;;

  *)
    echo "ERROR: Unsupported filesystem '${FILESYSTEM}' (expected btrfs, bcachefs, zfs, xfs, or ext4)." >&2
    exit 1
    ;;
esac

(
  umask 0077
  printf '%s\n' "$FS_MOD_SOURCE" > /tmp/kikko-bcachefs-mode
)
chmod 0600 /tmp/kikko-bcachefs-mode
echo "==> [3/5] Verified: ${FILESYSTEM} (${FS_MOD_SOURCE}) is active in kernel $(uname -r)."

if [ "$NEEDS_KEYFILE" = "1" ] || [ "$NEEDS_KEYFILE" = "true" ]; then
  if [ ! -f /tmp/luks.key ]; then
    echo "==> [4/5] Generating 4096-byte random /tmp/luks.key for LUKS keyslot chaining..."
    (
      umask 0377
      tmp_key="$(mktemp /tmp/luks.key.XXXXXX)"
      dd if=/dev/urandom of="$tmp_key" bs=4096 count=1 status=none
      chmod 0400 "$tmp_key"
      mv -n "$tmp_key" /tmp/luks.key
      rm -f "$tmp_key"
    )
  else
    echo "==> [4/5] /tmp/luks.key already exists (mode $(stat -c '%a' /tmp/luks.key))."
  fi
else
  rm -f /tmp/luks.key
  echo "==> [4/5] Initrd LUKS keyfile not required by selected unlock policy; skipping /tmp/luks.key."
fi

if [ -b "$TARGET_DISK" ]; then
  echo "==> [5/5] Inspecting sector alignment & LBA format on $TARGET_DISK..."
  echo "    Logical sector : $(run_root blockdev --getss "$TARGET_DISK")B"
  echo "    Physical sector: $(run_root blockdev --getpbsz "$TARGET_DISK")B"
  if [[ "$TARGET_DISK" == /dev/nvme* ]] && command -v nvme >/dev/null 2>&1; then
    run_root nvme id-ns -H "$TARGET_DISK" | grep -E "LBA Format|in use" || true
  fi
fi

echo "==> Ready! You can now run pinned Disko from this flake:"
echo "    sudo nix --experimental-features 'nix-command flakes' run .#disko -- --mode destroy,format,mount --flake path:.#workstation"
