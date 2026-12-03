# modules/cli/vm-runtime.nix
# =============================================================================
# Kikko Per-VM `/etc/kikko/vms` Configs, QEMU Launcher & Licensed Windows KVM
# =============================================================================
/**
  Synthesizes declarative `/etc/kikko/vms/<id>.json` records, the static
  `start-ai-vm-instance` QEMU/KVM launcher for `ai-vm@.service` (with root
  ownership validation, `serial=kikko-ro-store` VirtIO drive tagging, and
  explicit `passt` `-t none` / `-u none` port-forward scoping), optional
  licensed Windows 10/11 QEMU/KVM + OVMF + `swtpm` (`kikko-win-vm`), and
  per-VM systemd drop-ins.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, vmLib
, devUser
, privCmd
, vmBaseStateDir
, devWorkspacesDir
, storagePlan
, normalizedVms
, uniqueVmProfiles
, kikkoCtlCli
, enableWindowsKvm
, vmCgroupCpuWeight
, vmCgroupMemoryHigh
, vmCgroupMemoryMax
, vmCgroupMemorySwapMax
, vmCgroupTasksMax
, disableIpv6 ? true
, isolateVmUids ? true
, winVmUser ? "kikko-win"
, ldPreloadSource ? null
, kikkoVirtiofsSupervisor
}:

let
  winRunUser  = if isolateVmUids then winVmUser else devUser;
  winRunGroup = if isolateVmUids then winVmUser else "kvm";
  vmRuntimeHelpers = import ../../lib/vm-runtime-helpers.nix { inherit lib; };

  /**
    Declarative `/etc/kikko/vms/<id>.json` entries decoupling Guest VM store
    paths and runtime topology from `ai-vm@.service` so `nixos-rebuild switch`
    stages updated VM profiles without restarting active sessions. Consumed
    directly by static-PIE `kikko-vm-cli` with zero Bash or `source`.

    # Type

    ```nix
    AttrSet
    ```
  */
  vmSlotEtcEntries = builtins.listToAttrs (map (vm:
    let
      prof             = uniqueVmProfiles.${vm.profileKey};
      storeBackend     = vm.storeBackend or "squashfs";
      workspaceBackend = vm.workspaceBackend or "virtiofs";
      clipMode         = vm.gui.clipboard or "shared";
      compiledNet  = vmRuntimeHelpers.compileVmNetAndShares {
        inherit vm;
        runDir = "/run/ai-vm-${vm.id}";
      };
      enabledLangList = builtins.filter (k: vm.languages.${k} or false) (builtins.attrNames vm.languages);
      enabledLspList =
        if (vm.lsp.enable or true) then
          builtins.filter (k: (vm.languages.${k} or false) && (vm.lsp.servers.${k} or false)) (builtins.attrNames vm.lsp.servers)
        else
          [];
      guiCapList =
        (lib.optional (vm.gui.enable or false) "Wayland (waypipe vsock)")
        ++ (lib.optional ((vm.gui.enable or false) && (vm.gui.x11Bridge or false)) "X11 Bridge (cage+Xwayland)")
        ++ (lib.optional (vm.gui.windows.enable or false) "Windows Wine PE/Wayland")
        ++ (lib.optional (vm.gui.headlessShot or false) "Headless Screenshot (cage+grim)");
      guiCsvList =
        (lib.optional (vm.gui.enable or false) "wayland")
        ++ (lib.optional ((vm.gui.enable or false) && (vm.gui.x11Bridge or false)) "x11")
        ++ (lib.optional (vm.gui.windows.enable or false) "wine")
        ++ (lib.optional (vm.gui.headlessShot or false) "headless-shot");
      crossTargetList =
        if (vm.cross.enable or false) then
          builtins.filter (k: vm.cross.targets.${k} or false) (builtins.attrNames vm.cross.targets)
        else
          [];
      portsList = map (f:
        if builtins.isString f then f else "${toString f.host}->${toString (f.guest or f.host)}"
      ) (vm.network.forwardPorts or []);
      needsVfs = workspaceBackend == "virtiofs" || storeBackend == "hardlink-virtiofs";
      vmmClosureInfo = pkgs.closureInfo {
        rootPaths =
          [
            startAiVmInstance
            acpiStopWinVm
            pkgs.kikko-ipc-helpers
            pkgs.coreutils
            pkgs.e2fsprogs
            pkgs.qemu_kvm
          ]
          ++ lib.optional (compiledNet.netMode == "passt") pkgs.passt
          ++ lib.optional (ldPreloadSource != null) ldPreloadSource;
      };
      vfsClosureInfo =
        if needsVfs then
          pkgs.closureInfo {
            rootPaths =
              [
                kikkoVirtiofsSupervisor
                pkgs.kikko-ipc-helpers
                pkgs.virtiofsd
              ]
              ++ lib.optional (ldPreloadSource != null) ldPreloadSource;
          }
        else
          null;
    in
    {
      name = "kikko/vms/${vm.id}.json";
      value = {
        mode = "0644";
        text = builtins.toJSON {
          schemaVersion     = 1;
          kind              = "sandbox";
          id                = vm.id;
          role              = vm.name;
          description       = vm.description;
          profileKey        = vm.profileKey;
          vmUid             = vm.vmUid;
          vmUser            = vm.vmUser;
          guestCid          = vm.guestCid;
          vsockPort         = vm.vsockPort;
          audioPort         = vm.audioVsockPort or 110001;
          fido2Port         = vm.fido2VsockPort or 210001;
          clipPort          = vm.clipboardVsockPort or 310001;
          devPreviewPort    = vm.devPreviewVsockPort or 410001;
          devPreviewPorts   = vm.network.devPreviewPorts or [];
          ephemeral         = vm.ephemeral or false;
          tapIface          = vm.network.tapIface or "";
          tapBridge         = vm.network.tapBridge or "";
          hwUsb             = (vm.hardware or {}).usb or [];
          hwSerial          = (vm.hardware or {}).serial or [];
          hwVfioPci         = (vm.hardware or {}).vfioPci or [];
          diskSizeGiB       = vm.diskSizeGiB;
          swapFileGiB       = vm.swapFileGiB;
          workspaceQuotaGiB = vm.workspaceQuotaGiB;
          maxCpuPercent     = vm.maxCpuPercent;
          maxRamPercent     = vm.maxRamPercent;
          inherit storeBackend workspaceBackend;
          clipboardMode     = clipMode;
          audioEnable       = vm.audio.enable or false;
          audioMic          = vm.audio.mic or false;
          fido2Enable       = vm.fido2.enable or false;
          fido2Confirm      = vm.fido2.confirmTouch or true;
          serialConsole     = vm.serialConsole or true;
          toplevel          = "${prof.guestToplevel}";
          kernel            = "${prof.guestKernel}";
          initrd            = "${prof.guestInitrd}";
          regInfo           = "${prof.guestClosureInfo}/registration";
          closurePaths      = "${prof.guestClosureInfo}/store-paths";
          vmmClosurePaths   = "${vmmClosureInfo}/store-paths";
          vfsClosurePaths   = if vfsClosureInfo != null then "${vfsClosureInfo}/store-paths" else "";
          storeImg          = "${prof.guestStoreImg}";
          netMode           = compiledNet.netMode;
          fwdTcp            = compiledNet.fwdTcpCsv;
          fwdUdp            = compiledNet.fwdUdpCsv;
          netArgs           = compiledNet.netArgsList;
          passtFwdArgs      = compiledNet.passtFwdArgsList;
          shareArgs         = compiledNet.extraShareArgsList;
          chShares          = compiledNet.chSharesList;
          kernelTag         = if builtins.isString (vm.kernel or "hardened-lts") then vm.kernel else "custom";
          portsStr          = if portsList == [] then "none" else lib.concatStringsSep ", " portsList;
          portsCsv          = if portsList == [] then "none" else lib.concatStringsSep "," portsList;
          guiCaps           = if guiCapList == [] then "none" else lib.concatStringsSep " + " guiCapList;
          guiCsv            = if guiCsvList == [] then "none" else lib.concatStringsSep "," guiCsvList;
          crossCaps         = if !(vm.cross.enable or false) then "disabled" else lib.concatStringsSep ", " crossTargetList;
          crossCsv          = if !(vm.cross.enable or false) then "off" else lib.concatStringsSep "," crossTargetList;
          langsStr          = lib.concatStringsSep ", " enabledLangList;
          langCsv           = lib.concatStringsSep "," enabledLangList;
          lspsStr           = if !(vm.lsp.enable or true) then "disabled" else lib.concatStringsSep ", " enabledLspList;
          lspCsv            = if !(vm.lsp.enable or true) then "none" else lib.concatStringsSep "," enabledLspList;
        } + "\n";
      };
    }
  ) normalizedVms);

  /**
    Static-PIE `musl` Rust QEMU/KVM launcher (`start-ai-vm-instance`) invoked
    by `ai-vm@.service`, validating root ownership on `/etc/kikko/vms/<instance>.json`
    via TOCTOU-free `open`+`fstat`, sizing guest resources via `sysinfo(2)`/`sysconf`,
    supervising `passt` helpers with `inotify(7)`, and connecting to per-VM
    `kikko-virtiofs-vm@` vhost-user sockets (zero Bash).

    # Type

    ```nix
    Derivation
    ```
  */
  startAiVmInstance = pkgs.runCommand "start-ai-vm-instance" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  ovmfWinSecBoot =
    if enableWindowsKvm then
      pkgs.OVMF.override {
        secureBoot     = true;
        tpmSupport     = true;
        msVarsTemplate = true;
      }
    else
      null;

  virtioWinIsoPath =
    if enableWindowsKvm then "${pkgs.virtio-win.src}" else "";

  winVmEtcRoot = "/var/lib/kikko/win-vms";

  /**
    Systemd launcher script (`start-kikko-win-vm-instance`) for `kikko-win-vm@<name>.service`,
    booting a licensed Windows 10/11 Guest VM under QEMU/KVM (`q35,accel=kvm,smm=on`),
    Microsoft-keyed UEFI SecureBoot (`OVMF`), software TPM 2.0 (`swtpm`), signed Red Hat
    `virtio-win.iso`, and unprivileged `passt` loopback-only RDP (`127.0.0.1:<rdpPort> -> 3389`,
    with optional post-activation internet air-gap) without Polkit or `libvirtd`.

    # Type

    ```nix
    Derivation
    ```
  */
  startWindowsKvmInstance =
    if !enableWindowsKvm then
      pkgs.writeShellScript "start-kikko-win-vm-instance" ''
        echo "kikko-win-vm: host.windowsKvm is false in /etc/nixos/kikko.nix." >&2
        exit 1
      ''
    else
      pkgs.writeShellScript "start-kikko-win-vm-instance" ''
        set -euo pipefail
        export PATH="${pkgs.coreutils}/bin"
        NAME="''${1:-}"
        if [ -z "$NAME" ] || ! printf '%s' "$NAME" | ${pkgs.gnugrep}/bin/grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || printf '%s' "$NAME" | ${pkgs.gnugrep}/bin/grep -Fq '..'; then
          echo "Error: Invalid Windows VM instance name '$NAME'." >&2
          exit 1
        fi

        STATE_DIR="${vmBaseStateDir}/win-''${NAME}"
        RUN_DIR="/run/kikko-win-''${NAME}"
        CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"
        DISK_IMG="''${STATE_DIR}/root.raw"
        VARS_FD="''${STATE_DIR}/OVMF_VARS.fd"
        TPM_DIR="''${STATE_DIR}/swtpm-state"
        TPM_SOCK="''${RUN_DIR}/swtpm.sock"
        QMP_SOCK="''${RUN_DIR}/qmp.sock"

        if [ ! -r "$CONF_FILE" ] || [ -L "$STATE_DIR" ] || [ ! -f "$DISK_IMG" ] || [ -L "$DISK_IMG" ]; then
          echo "Error: Windows VM '$NAME' is not initialized ($CONF_FILE or $DISK_IMG missing). Run 'kikko-win-vm init $NAME' first." >&2
          exit 1
        fi

        read_uint_kv() {
          local k="$1" def="$2" min="$3" max="$4" v dec
          v="$(${pkgs.gnused}/bin/sed -n "s/^''${k}=\\([0-9][0-9]*\\)\$/\\1/p" "$CONF_FILE" | ${pkgs.coreutils}/bin/tail -n 1)"
          if [ -z "$v" ]; then
            printf '%s' "$def"
            return 0
          fi
          dec=$(( 10#$v ))
          if [ "$dec" -lt "$min" ] || [ "$dec" -gt "$max" ]; then
            echo "Error: Out-of-range $k=$dec in $CONF_FILE (expected $min..$max)." >&2
            exit 1
          fi
          printf '%s' "$dec"
        }

        WIN_MAX_CPU_PCT="$(read_uint_kv WIN_MAX_CPU_PCT 75 10 100)"
        WIN_MAX_RAM_PCT="$(read_uint_kv WIN_MAX_RAM_PCT 50 10 95)"
        WIN_RDP_PORT="$(read_uint_kv WIN_RDP_PORT 13389 1024 65535)"
        WIN_VNC_PORT="$(read_uint_kv WIN_VNC_PORT 15901 5900 65535)"
        WIN_VNC_ENABLE="$(read_uint_kv WIN_VNC_ENABLE 1 0 1)"
        WIN_NET_RESTRICT="$(read_uint_kv WIN_NET_RESTRICT 0 0 1)"
        WIN_INSTALL_ISO="$(read_uint_kv WIN_INSTALL_ISO 0 0 1)"

        mkdir -p "$TPM_DIR"
        if [ -L "$VARS_FD" ]; then
          echo "Error: Refusing symlinked $VARS_FD" >&2
          exit 1
        fi
        if [ ! -f "$VARS_FD" ]; then
          ${pkgs.coreutils}/bin/install -m 0660 "${ovmfWinSecBoot.variablesMs}" "$VARS_FD"
        fi

        HOST_CPUS="$(${pkgs.coreutils}/bin/nproc)"
        GUEST_VCPUS=$(( (10#$HOST_CPUS * 10#$WIN_MAX_CPU_PCT + 99) / 100 ))
        if [ "$GUEST_VCPUS" -lt 2 ]; then GUEST_VCPUS=2; fi

        HOST_MEM_KIB="$(${pkgs.gawk}/bin/awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
        GUEST_MEM_MIB=$(( (10#$HOST_MEM_KIB * 10#$WIN_MAX_RAM_PCT) / (100 * 1024) ))
        if [ "$GUEST_MEM_MIB" -lt 4096 ]; then GUEST_MEM_MIB=4096; fi

        rm -f "$TPM_SOCK" "$QMP_SOCK" "''${RUN_DIR}/passt.sock"
        ${pkgs.swtpm}/bin/swtpm socket \
          --tpm2 \
          --tpmstate "dir=''${TPM_DIR},mode=0600" \
          --ctrl "type=unixio,path=''${TPM_SOCK},mode=0600" \
          --flags not-need-init &
        SWTPM_PID="$!"
        PASST_PID=""
        QEMU_PID=""
        cleanup_win_vm() {
          if [ -n "$QEMU_PID" ]; then
            kill -TERM "$QEMU_PID" 2>/dev/null || true
            for _ in $(seq 1 60); do
              kill -0 "$QEMU_PID" 2>/dev/null || break
              sleep 0.1
            done
          fi
          kill "$SWTPM_PID" 2>/dev/null || true
          [ -n "$PASST_PID" ] && kill "$PASST_PID" 2>/dev/null || true
        }
        trap 'cleanup_win_vm' EXIT INT TERM

        for _ in $(seq 1 80); do
          [ -S "$TPM_SOCK" ] && break
          sleep 0.05
        done
        if [ ! -S "$TPM_SOCK" ]; then
          echo "Error: swtpm failed to create $TPM_SOCK" >&2
          exit 1
        fi

        # Use unprivileged `passt` instead of QEMU SLIRP (`-nic user`) so compromised
        # Windows Guests can NEVER reach Host 127.0.0.1 via 10.0.2.2; in `WIN_NET_RESTRICT=1`
        # offline mode, omit default route & DNS (`--no-gw --no-dns`) alongside the per-instance
        # systemd cgroup-BPF drop-in (`IPAddressDeny=any` + `IPAddressAllow=127.0.0.1/32`) so
        # all WAN/LAN egress is severed while inbound 127.0.0.1:<rdpPort> -> :3389 stays alive.
        PASST_SOCK="''${RUN_DIR}/passt.sock"
        PASST_ARGS=(
          -f -q
          --no-map-gw
          --map-host-loopback none
          -4
          -t "127.0.0.1/''${WIN_RDP_PORT}:3389"
          -u none
          -s "$PASST_SOCK"
        )
        if [ "$WIN_NET_RESTRICT" = "1" ]; then
          PASST_ARGS+=(--no-dns --no-gw)
        else
          PASST_ARGS+=(--dns-forward 169.254.0.53)
        fi
        ${pkgs.passt}/bin/passt "''${PASST_ARGS[@]}" &
        PASST_PID="$!"
        for _ in $(seq 1 80); do
          [ -S "$PASST_SOCK" ] && break
          sleep 0.05
        done
        if [ ! -S "$PASST_SOCK" ]; then
          echo "Error: passt failed to create $PASST_SOCK" >&2
          exit 1
        fi

        CDROM_ARGS=(
          -device ich9-ahci,id=ahci0
          -drive "file=${virtioWinIsoPath},if=none,id=cd_virtio,media=cdrom,readonly=on"
          -device ide-cd,bus=ahci0.1,drive=cd_virtio
        )
        if [ "$WIN_INSTALL_ISO" = "1" ] && [ -f "''${STATE_DIR}/install.iso" ] && [ ! -L "''${STATE_DIR}/install.iso" ]; then
          CDROM_ARGS+=(
            -drive "file=''${STATE_DIR}/install.iso,if=none,id=cd_install,media=cdrom,readonly=on"
            -device ide-cd,bus=ahci0.0,drive=cd_install,bootindex=0
          )
        fi

        DISPLAY_ARGS=(-nographic -vga std)
        if [ "$WIN_VNC_ENABLE" = "1" ]; then
          VNC_SOCK="/run/kikko-win-''${NAME}/vnc.sock"
          rm -f "$VNC_SOCK"
          # Bind VNC strictly to a 0660 `<winVmUser>:<winVmUser>` Unix socket (zero TCP loopback exposure to Guests)
          DISPLAY_ARGS=(-display none -device virtio-vga -vnc "unix:''${VNC_SOCK}")
        fi

        ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 \
          -name "kikko-win-vm-''${NAME}" \
          -machine q35,accel=kvm,smm=on \
          -global driver=cfi.pflash01,property=secure,value=on \
          -global ICH9-LPC.disable_s3=1 \
          -cpu host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time,hv_synic,hv_stimer \
          -smp "$GUEST_VCPUS" \
          -m "''${GUEST_MEM_MIB}M" \
          -rtc base=localtime,clock=host \
          -nodefaults \
          -qmp "unix:''${QMP_SOCK},server=on,wait=off" \
          -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
          -drive "if=pflash,format=raw,unit=0,readonly=on,file=${ovmfWinSecBoot.firmware}" \
          -drive "if=pflash,format=raw,unit=1,file=''${VARS_FD}" \
          -chardev "socket,id=chrtpm,path=''${TPM_SOCK}" \
          -tpmdev emulator,id=tpm0,chardev=chrtpm \
          -device tpm-tis,tpmdev=tpm0 \
          -drive "file=''${DISK_IMG},if=none,id=drv_win,format=raw,cache=writeback,discard=unmap" \
          -device virtio-blk-pci,drive=drv_win,bootindex=1 \
          "''${CDROM_ARGS[@]}" \
          -device qemu-xhci,id=xhci0 \
          -device usb-tablet,bus=xhci0.0 \
          -device virtio-balloon-pci,deflate-on-oom=on \
          -netdev "stream,id=net0,server=off,addr.type=unix,addr.path=''${PASST_SOCK}" \
          -device "virtio-net-pci,netdev=net0" \
          "''${DISPLAY_ARGS[@]}" &
        QEMU_PID="$!"
        wait "$QEMU_PID"
      '';

  /**
    Polkit-free licensed Windows 10/11 QEMU/KVM lifecycle, OOBE installer, air-gap toggle,
    CoW checkpoint, and loopback Wayland FreeRDP client CLI (`kikko-win-vm`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoWinVmCli =
    if !enableWindowsKvm then
      pkgs.writeShellScriptBin "kikko-win-vm" ''
        set -euo pipefail
        if [ "''${1:-}" = "-h" ] || [ "''${1:-}" = "--help" ] || [ "''${1:-}" = "help" ]; then
          echo "Usage: kikko-win-vm {init|install|eject-iso|rdp|console|offline|online|checkpoint|start|stop|restart|status|list} [<name>]"
          echo "Note: Set 'windowsKvm = true;' under 'host = vmLib.defineHost { ... };' in /etc/nixos/kikko.nix first."
          exit 0
        fi
        echo "kikko-win-vm: Windows KVM subsystem is disabled by default to keep the Host store lean." >&2
        echo "Enable 'windowsKvm = true;' under 'host = vmLib.defineHost { ... };' in /etc/nixos/kikko.nix, then run:" >&2
        echo "  ${privCmd} nixos-rebuild switch --flake /etc/nixos#workstation" >&2
        exit 1
      ''
    else
      pkgs.writeShellScriptBin "kikko-win-vm" ''
        set -euo pipefail
        PRIV_BIN="/run/wrappers/bin/${privCmd}"
        [ -x "$PRIV_BIN" ] || PRIV_BIN="${privCmd}"

        run_priv() {
          if [ "$(id -u)" -eq 0 ]; then
            "$@"
          else
            "$PRIV_BIN" "$@"
          fi
        }

        as_dev_kvm() {
          ${pkgs.util-linux}/bin/setpriv --reuid=${winRunUser} --regid=${winRunGroup} --clear-groups "$@"
        }

        validate_name() {
          local n="$1"
          if [ -z "$n" ] || ! printf '%s' "$n" | ${pkgs.gnugrep}/bin/grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || printf '%s' "$n" | ${pkgs.gnugrep}/bin/grep -Fq '..'; then
            echo "kikko-win-vm: invalid identifier '$n' (start with [A-Za-z0-9] and use [A-Za-z0-9._-]+)" >&2
            exit 2
          fi
        }

        validate_uint_range() {
          local flag="$1" val="$2" min="$3" max="$4" dec
          if ! printf '%s' "$val" | ${pkgs.gnugrep}/bin/grep -Eq '^[1-9][0-9]*$'; then
            echo "kikko-win-vm: invalid numeric value '$val' for $flag (expected integer $min..$max)" >&2
            exit 2
          fi
          dec=$(( 10#$val ))
          if [ "$dec" -lt "$min" ] || [ "$dec" -gt "$max" ]; then
            echo "kikko-win-vm: out-of-range value '$dec' for $flag (expected $min..$max)" >&2
            exit 2
          fi
        }

        read_uint_kv() {
          local f="$1" k="$2" def="$3" min="$4" max="$5" v dec
          v="$(${pkgs.gnused}/bin/sed -n "s/^''${k}=\\([0-9][0-9]*\\)\$/\\1/p" "$f" 2>/dev/null | ${pkgs.coreutils}/bin/tail -n 1)"
          if [ -z "$v" ]; then
            printf '%s' "$def"
            return 0
          fi
          dec=$(( 10#$v ))
          if [ "$dec" -lt "$min" ] || [ "$dec" -gt "$max" ]; then
            printf '%s' "$def"
            return 0
          fi
          printf '%s' "$dec"
        }

        require_conf() {
          local n="$1" cf="${winVmEtcRoot}/''${1}.conf"
          if [ ! -f "$cf" ] || [ -L "$cf" ]; then
            echo "kikko-win-vm: '$n' is not initialized ($cf missing). Run 'kikko-win-vm init $n' first." >&2
            exit 1
          fi
        }

        wait_tcp_port() {
          local port="$1" tries="$2" sleep_s="$3" label="$4"
          local ok=0
          for _ in $(seq 1 "$tries"); do
            if ${pkgs.coreutils}/bin/timeout 1 ${pkgs.bash}/bin/bash -c "exec 3<>/dev/tcp/127.0.0.1/''${port}" 2>/dev/null; then
              ok=1
              break
            fi
            sleep "$sleep_s"
          done
          if [ "$ok" -ne 1 ]; then
            echo "kikko-win-vm: timed out waiting for $label on 127.0.0.1:''${port} (check 'kikko-win-vm status')" >&2
            exit 1
          fi
        }

        find_freerdp_bin() {
          local cand
          for cand in sdl-freerdp3 sdl-freerdp wlfreerdp xfreerdp3 xfreerdp; do
            if [ -x "${pkgs.freerdp}/bin/$cand" ]; then
              printf '%s' "${pkgs.freerdp}/bin/$cand"
              return 0
            fi
          done
          return 1
        }

        SUB="''${1:-list}"
        case "$SUB" in
          list)
            printf "%-16s %-10s %-14s %-10s %s\n" "WIN_VM" "STATE" "RDP_ENDPOINT" "NETWORK" "SUBVOLUME"
            printf "%-16s %-10s %-14s %-10s %s\n" "------" "-----" "------------" "-------" "---------"
            FOUND=0
            if [ -d "${winVmEtcRoot}" ]; then
              for cf in "${winVmEtcRoot}"/*.conf; do
                [ -f "$cf" ] || continue
                FOUND=1
                base="$(${pkgs.coreutils}/bin/basename "$cf")"
                name="''${base%.conf}"
                d="${vmBaseStateDir}/win-''${name}"
                st="$(systemctl is-active "kikko-win-vm@''${name}.service" 2>/dev/null || true)"
                [ -n "$st" ] || st="inactive"
                rdp="$(read_uint_kv "$cf" WIN_RDP_PORT 13389 1024 65535)"
                rest="$(read_uint_kv "$cf" WIN_NET_RESTRICT 0 0 1)"
                net_lbl="passt"
                [ "$rest" = "1" ] && net_lbl="offline"
                printf "%-16s %-10s %-14s %-10s %s\n" "$name" "$st" "127.0.0.1:''${rdp}" "$net_lbl" "$d"
              done
            fi
            if [ "$FOUND" -eq 0 ]; then
              echo "  (no Windows KVM instances yet — run 'kikko-win-vm init ux' to create one)"
            fi
            ;;

          init)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            shift 2 || shift || true
            DISK_GIB=96
            RDP_PORT=13389
            VNC_PORT=15901
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --disk)
                  [ "$#" -ge 2 ] || { echo "kikko-win-vm init: --disk requires a size (e.g. 96G)" >&2; exit 2; }
                  DISK_GIB="''${2%G}"
                  validate_uint_range "--disk" "$DISK_GIB" 16 16384
                  shift 2
                  ;;
                --rdp-port)
                  [ "$#" -ge 2 ] || { echo "kikko-win-vm init: --rdp-port requires a port (1024..65535)" >&2; exit 2; }
                  RDP_PORT="$2"
                  validate_uint_range "--rdp-port" "$RDP_PORT" 1024 65535
                  shift 2
                  ;;
                --vnc-port)
                  [ "$#" -ge 2 ] || { echo "kikko-win-vm init: --vnc-port requires a port (5900..65535)" >&2; exit 2; }
                  VNC_PORT="$2"
                  validate_uint_range "--vnc-port" "$VNC_PORT" 5900 65535
                  shift 2
                  ;;
                *)
                  echo "kikko-win-vm init: unknown option '$1'" >&2
                  exit 2
                  ;;
              esac
            done
            if [ "$(id -u)" -ne 0 ]; then
              exec "$PRIV_BIN" "$0" init "$NAME" --disk "$DISK_GIB" --rdp-port "$RDP_PORT" --vnc-port "$VNC_PORT"
            fi

            STATE_DIR="${vmBaseStateDir}/win-''${NAME}"
            WORK_DIR="${devWorkspacesDir}/win-''${NAME}"
            CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"

            if [ -L "$STATE_DIR" ] || [ -L "$WORK_DIR" ]; then
              echo "kikko-win-vm: refusing symlinked state/workspace directory ($STATE_DIR / $WORK_DIR)" >&2
              exit 1
            fi

            ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root "${winVmEtcRoot}"
            if [ ! -d "$STATE_DIR" ]; then
              ${if storagePlan.filesystem == "btrfs" || storagePlan.filesystem == "bcachefs" then ''
                ${kikkoCtlCli}/bin/kikko-ctl subvol create --fallback-mkdir "$STATE_DIR"
              '' else ''
                mkdir -p "$STATE_DIR"
              ''}
            fi
            chown -h ${winRunUser}:${winRunGroup} "$STATE_DIR"
            chmod 0750 "$STATE_DIR"
            ${lib.optionalString (storagePlan.filesystem == "btrfs") ''
              ${pkgs.e2fsprogs}/bin/chattr +C "$STATE_DIR" 2>/dev/null || true
            ''}
            ${lib.optionalString (storagePlan.filesystem == "bcachefs") ''
              ${pkgs.bcachefs-tools}/bin/bcachefs set-file-option \
                --compression=none \
                --background_compression=none \
                --data_checksum=none \
                "$STATE_DIR" 2>/dev/null || true
            ''}

            if [ ! -d "$WORK_DIR" ]; then
              mkdir -p "$WORK_DIR"
            fi
            chown -h ${devUser}:users "$WORK_DIR"
            chmod 0750 "$WORK_DIR"

            as_dev_kvm ${pkgs.bash}/bin/bash -euo pipefail -c '
              state_dir="$1"
              disk_gib="$2"
              vars_src="$3"
              mkdir -p "$state_dir/swtpm-state"
              chmod 0750 "$state_dir/swtpm-state"
              if [ -L "$state_dir/OVMF_VARS.fd" ] || [ -L "$state_dir/root.raw" ]; then
                echo "kikko-win-vm: refusing symlink inside $state_dir" >&2
                exit 1
              fi
              if [ ! -f "$state_dir/OVMF_VARS.fd" ]; then
                ${pkgs.coreutils}/bin/install -m 0660 "$vars_src" "$state_dir/OVMF_VARS.fd"
              fi
              if [ ! -f "$state_dir/root.raw" ]; then
                echo "[kikko-win-vm] Allocating sparse ''${disk_gib}G raw VirtIO disk ($state_dir/root.raw)..."
                ${pkgs.coreutils}/bin/truncate -s "''${disk_gib}G" "$state_dir/root.raw"
                chmod 0660 "$state_dir/root.raw"
              fi
            ' _ "$STATE_DIR" "$DISK_GIB" "${ovmfWinSecBoot.variablesMs}"

            if [ ! -f "$CONF_FILE" ] && [ ! -L "$CONF_FILE" ]; then
              ${pkgs.coreutils}/bin/install -m 0644 -o root -g root /dev/null "$CONF_FILE"
              cat > "$CONF_FILE" <<EOF
WIN_DISK_GIB=$(( 10#$DISK_GIB ))
WIN_MAX_CPU_PCT=75
WIN_MAX_RAM_PCT=50
WIN_RDP_PORT=$(( 10#$RDP_PORT ))
WIN_VNC_PORT=$(( 10#$VNC_PORT ))
WIN_VNC_ENABLE=1
WIN_NET_RESTRICT=0
WIN_INSTALL_ISO=0
EOF
            fi
            echo "[kikko-win-vm] Initialized Windows KVM instance '$NAME':"
            echo "  Root config     : $CONF_FILE (0644 root:root)"
            echo "  State directory : $STATE_DIR (${storagePlan.filesystem} + OVMF SecureBoot + TPM 2.0)"
            echo "  Shared workspace: $WORK_DIR (mapped as \\\\tsclient\\workspace over FreeRDP)"
            echo "  VirtIO ISO      : ${virtioWinIsoPath} (auto-attached during install & boot)"
            echo "Next step:"
            echo "  kikko-win-vm install $NAME /path/to/Win11.iso"
            ;;

          install)
            NAME="''${2:-}"
            ISO_SRC="''${3:-}"
            validate_name "$NAME"
            if [ -z "$ISO_SRC" ] || [ ! -f "$ISO_SRC" ]; then
              echo "Usage: kikko-win-vm install <name> /path/to/Windows11.iso" >&2
              exit 2
            fi
            ISO_ABS="$(${pkgs.coreutils}/bin/realpath "$ISO_SRC")"
            CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"
            STATE_DIR="${vmBaseStateDir}/win-''${NAME}"
            if [ "$(id -u)" -eq 0 ]; then
              [ -f "$CONF_FILE" ] || "$0" init "$NAME"
              if [ -L "$STATE_DIR" ] || [ ! -f "$ISO_ABS" ] || [ -L "$ISO_ABS" ]; then
                echo "kikko-win-vm: invalid ISO source or state directory" >&2
                exit 1
              fi
              echo "[kikko-win-vm] Staging installer ISO (${storagePlan.filesystem} CoW reflink if supported) into $STATE_DIR/install.iso..."
              exec 3< "$ISO_ABS"
              as_dev_kvm ${pkgs.bash}/bin/bash -euo pipefail -c '
                dst="$1"
                rm -f "$dst"
                ${pkgs.coreutils}/bin/cp --reflink=auto /dev/fd/3 "$dst"
                chmod 0640 "$dst"
              ' _ "$STATE_DIR/install.iso"
              exec 3<&-
              ${pkgs.gnused}/bin/sed -i 's/^WIN_INSTALL_ISO=.*/WIN_INSTALL_ISO=1/; s/^WIN_VNC_ENABLE=.*/WIN_VNC_ENABLE=1/' "$CONF_FILE"
              systemctl restart "kikko-win-vm@''${NAME}.service"
              exit 0
            fi
            run_priv "$0" install "$NAME" "$ISO_ABS"
            echo "[kikko-win-vm] Booted kikko-win-vm@''${NAME}.service with Win11 ISO + signed virtio-win.iso."
            echo "  1. In Windows Setup, click 'Load driver' -> browse the virtio-win CD -> amd64\\w11 (viostor) & NetKVM\\w11\\amd64."
            echo "  2. After OOBE finishes, enable Settings -> System -> Remote Desktop."
            echo "  3. Run 'kikko-win-vm eject-iso $NAME' and connect via 'kikko-win-vm rdp $NAME'."
            VNC_SOCK="/run/kikko-win-''${NAME}/vnc.sock"
            for _ in $(seq 1 60); do
              [ -S "$VNC_SOCK" ] && break
              sleep 0.25
            done
            if [ -n "''${WAYLAND_DISPLAY:-}" ] && [ -S "$VNC_SOCK" ]; then
              PORT_FILE="$(mktemp)"
              ${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli --mode=vnc-bridge --unix "$VNC_SOCK" --port-file "$PORT_FILE" &
              BRIDGE_PID=$!
              trap 'kill "$BRIDGE_PID" 2>/dev/null || true; rm -f "$PORT_FILE"' EXIT INT TERM
              for _ in $(seq 1 40); do
                [ -s "$PORT_FILE" ] && break
                sleep 0.05
              done
              EPH_PORT="$(cat "$PORT_FILE" 2>/dev/null || true)"
              if [ -n "$EPH_PORT" ]; then
                ${pkgs.wlvncc}/bin/wlvncc 127.0.0.1 "$EPH_PORT" || true
              fi
            fi
            ;;

          eject-iso)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            require_conf "$NAME"
            if [ "$(id -u)" -ne 0 ]; then
              exec "$PRIV_BIN" "$0" eject-iso "$NAME"
            fi
            STATE_DIR="${vmBaseStateDir}/win-''${NAME}"
            CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"
            as_dev_kvm ${pkgs.coreutils}/bin/rm -f "$STATE_DIR/install.iso"
            ${pkgs.gnused}/bin/sed -i 's/^WIN_INSTALL_ISO=.*/WIN_INSTALL_ISO=0/; s/^WIN_VNC_ENABLE=.*/WIN_VNC_ENABLE=0/' "$CONF_FILE"
            if systemctl is-active --quiet "kikko-win-vm@''${NAME}.service"; then
              systemctl restart "kikko-win-vm@''${NAME}.service"
            fi
            echo "[kikko-win-vm] Detached install.iso and disabled VNC on '$NAME' (headless loopback RDP active)."
            ;;

          console)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            require_conf "$NAME"
            if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
              echo "kikko-win-vm console: WAYLAND_DISPLAY is not set (run inside Hyprland)." >&2
              exit 1
            fi
            CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"
            VNC_EN="$(read_uint_kv "$CONF_FILE" WIN_VNC_ENABLE 1 0 1)"
            if [ "$VNC_EN" != "1" ]; then
              run_priv ${pkgs.gnused}/bin/sed -i 's/^WIN_VNC_ENABLE=.*/WIN_VNC_ENABLE=1/' "$CONF_FILE"
              run_priv systemctl restart "kikko-win-vm@''${NAME}.service"
            elif ! systemctl is-active --quiet "kikko-win-vm@''${NAME}.service"; then
              run_priv systemctl start "kikko-win-vm@''${NAME}.service"
            fi
            VNC_SOCK="/run/kikko-win-''${NAME}/vnc.sock"
            for _ in $(seq 1 60); do
              [ -S "$VNC_SOCK" ] && break
              sleep 0.25
            done
            if [ ! -S "$VNC_SOCK" ]; then
              echo "kikko-win-vm console: timed out waiting for $VNC_SOCK" >&2
              exit 1
            fi
            PORT_FILE="$(mktemp)"
            ${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli --mode=vnc-bridge --unix "$VNC_SOCK" --port-file "$PORT_FILE" &
            BRIDGE_PID=$!
            trap 'kill "$BRIDGE_PID" 2>/dev/null || true; rm -f "$PORT_FILE"' EXIT INT TERM
            for _ in $(seq 1 40); do
              [ -s "$PORT_FILE" ] && break
              sleep 0.05
            done
            EPH_PORT="$(cat "$PORT_FILE" 2>/dev/null || true)"
            if [ -z "$EPH_PORT" ]; then
              echo "kikko-win-vm console: ephemeral VNC bridge failed to start" >&2
              exit 1
            fi
            ${pkgs.wlvncc}/bin/wlvncc 127.0.0.1 "$EPH_PORT"
            ;;

          rdp)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            require_conf "$NAME"
            shift 2 || shift || true
            WIN_USER=""
            CLIP_FLAG="+clipboard"
            EXTRA_RDP=()
            while [ "$#" -gt 0 ]; do
              case "$1" in
                -u|--user)
                  [ "$#" -ge 2 ] || { echo "kikko-win-vm rdp: $1 requires a username" >&2; exit 2; }
                  WIN_USER="$2"
                  shift 2
                  ;;
                --no-clipboard)
                  CLIP_FLAG="-clipboard"
                  shift
                  ;;
                *)
                  EXTRA_RDP+=("$1")
                  shift
                  ;;
              esac
            done
            CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"
            WORK_DIR="${devWorkspacesDir}/win-''${NAME}"
            RDP_PORT="$(read_uint_kv "$CONF_FILE" WIN_RDP_PORT 13389 1024 65535)"
            if ! systemctl is-active --quiet "kikko-win-vm@''${NAME}.service"; then
              echo "[kikko-win-vm] Starting kikko-win-vm@''${NAME}.service..."
              run_priv systemctl start "kikko-win-vm@''${NAME}.service"
            fi
            echo "[kikko-win-vm] Waiting for Windows loopback RDP on 127.0.0.1:''${RDP_PORT}..."
            wait_tcp_port "$RDP_PORT" 120 0.5 "Windows Remote Desktop"
            FREERDP_BIN="$(find_freerdp_bin)" || {
              echo "kikko-win-vm: FreeRDP client binary not found in ${pkgs.freerdp}/bin" >&2
              exit 1
            }
            RDP_ARGS=(
              "/v:127.0.0.1:''${RDP_PORT}"
              "/dynamic-resolution"
              "/gfx"
              "/sound:sys:pulse"
              "/drive:workspace,''${WORK_DIR}"
              "/cert:tofu"
              "$CLIP_FLAG"
            )
            [ -n "$WIN_USER" ] && RDP_ARGS+=("/u:''${WIN_USER}")
            export SDL_VIDEODRIVER="''${SDL_VIDEODRIVER:-wayland}"
            exec "$FREERDP_BIN" "''${RDP_ARGS[@]}" "''${EXTRA_RDP[@]}"
            ;;

          offline|online)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            require_conf "$NAME"
            if [ "$(id -u)" -ne 0 ]; then
              exec "$PRIV_BIN" "$0" "$SUB" "$NAME"
            fi
            CONF_FILE="${winVmEtcRoot}/''${NAME}.conf"
            VAL="0"
            [ "$SUB" = "offline" ] && VAL="1"
            ${pkgs.gnused}/bin/sed -i "s/^WIN_NET_RESTRICT=.*/WIN_NET_RESTRICT=''${VAL}/" "$CONF_FILE"
            # Mirror the offline flag on `/` (`/etc/kikko/win-vm-offline/<name>`, outside
            # NixOS's read-only `/etc/systemd/system`) so `systemd.generators."kikko-win-vm-offline"`
            # can read it at Stage-2 generator time BEFORE separate `/var` mounts arrive.
            OFFLINE_DIR="/etc/kikko/win-vm-offline"
            if [ "$VAL" = "1" ]; then
              ${pkgs.coreutils}/bin/install -d -m 0755 "$OFFLINE_DIR"
              : > "$OFFLINE_DIR/''${NAME}"
            else
              ${pkgs.coreutils}/bin/rm -f "$OFFLINE_DIR/''${NAME}"
            fi
            systemctl daemon-reload
            if systemctl is-active --quiet "kikko-win-vm@''${NAME}.service"; then
              systemctl restart "kikko-win-vm@''${NAME}.service"
            fi
            if [ "$VAL" = "1" ]; then
              echo "[kikko-win-vm] '$NAME' is now OFFLINE (passt --no-dns --no-gw + cgroup-BPF IPAddressDeny=any: internet/LAN severed; loopback RDP & \\\\tsclient\\workspace remain active)."
            else
              echo "[kikko-win-vm] '$NAME' is now ONLINE (outbound passt user-mode NAT enabled for license activation/updates; Host loopback & LAN remain blocked)."
            fi
            ;;

          checkpoint)
            NAME="''${2:-ux}"
            LABEL="''${3:-activated}"
            validate_name "$NAME"
            validate_name "$LABEL"
            require_conf "$NAME"
            exec ${kikkoCtlCli}/bin/kikko-ctl win-checkpoint "$NAME" "$LABEL"
            ;;

          start|stop|restart)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            run_priv systemctl "$SUB" "kikko-win-vm@''${NAME}.service"
            ;;

          status)
            NAME="''${2:-ux}"
            validate_name "$NAME"
            exec systemctl status --no-pager "kikko-win-vm@''${NAME}.service"
            ;;

          *)
            cat <<'EOF'
Usage:
  kikko-win-vm init <name> [--disk 96G] [--rdp-port 13389]   Create VM state, OVMF SecureBoot & TPM 2.0 state
  kikko-win-vm install <name> /path/to/Windows11.iso         Boot Win11 ISO + signed virtio-win.iso & open Wayland VNC
  kikko-win-vm eject-iso <name>                              Detach install ISO & switch to headless loopback RDP mode
  kikko-win-vm rdp <name> [-u <user>] [--no-clipboard]       Connect via native Wayland FreeRDP (+ \\tsclient\workspace)
  kikko-win-vm console <name>                                Attach Wayland VNC (wlvncc) for OOBE / recovery
  kikko-win-vm offline <name> | online <name>                Toggle passt + cgroup-BPF offline air-gap after activation
  kikko-win-vm checkpoint <name> [label]                     Create VM checkpoint snapshot
  kikko-win-vm start|stop|restart|status|list [<name>]       Manage kikko-win-vm@<name>.service lifecycle
EOF
            exit 0
            ;;
        esac
      '';

  acpiStopWinVm = pkgs.runCommand "kikko-acpi-stop" {} ''
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out"
  '';

  winVmmClosureInfo =
    if enableWindowsKvm then
      pkgs.closureInfo {
        rootPaths =
          [
            startWindowsKvmInstance
            acpiStopWinVm
          ]
          ++ lib.optional (ldPreloadSource != null) ldPreloadSource;
      }
    else
      null;

  /**
    Systemd generator (`kikko-win-vm-offline`) translating offline markers in
    `/etc/kikko/win-vm-offline/<name>` (on `/` so it is mounted before Stage-2
    generators run, even when `/var` is a separate subvolume/LV/dataset) into
    persistent runtime cgroup-BPF drop-ins (`IPAddressDeny=any` +
    `IPAddressAllow=127.0.0.1/32`) without mutating NixOS's read-only
    `/etc/systemd/system`.

    # Type

    ```nix
    AttrSet
    ```
  */
  systemdGenerators = lib.optionalAttrs enableWindowsKvm {
    "kikko-win-vm-offline" = pkgs.writeShellScript "kikko-win-vm-offline-generator" ''
      set -eu
      OUT_DIR="''${1:-}"
      [ -n "$OUT_DIR" ] || exit 0
      emit_dropin() {
        local name="$1"
        case "$name" in
          ""|*/*|*..*) return 0 ;;
        esac
        local dir="$OUT_DIR/kikko-win-vm@''${name}.service.d"
        ${pkgs.coreutils}/bin/mkdir -p "$dir"
        printf '[Service]\nIPAddressDeny=any\nIPAddressAllow=127.0.0.1/32\n' > "$dir/offline.conf"
      }
      if [ -d /etc/kikko/win-vm-offline ]; then
        for flag in /etc/kikko/win-vm-offline/*; do
          [ -f "$flag" ] && [ ! -L "$flag" ] || continue
          emit_dropin "''${flag##*/}"
        done
      fi
      # Also scan `${winVmEtcRoot}/*.conf` when `/var` is already mounted (e.g., live `daemon-reload`).
      CONF_DIR="${winVmEtcRoot}"
      if [ -d "$CONF_DIR" ]; then
        for conf in "$CONF_DIR"/*.conf; do
          [ -f "$conf" ] && [ ! -L "$conf" ] || continue
          base="''${conf##*/}"
          name="''${base%.conf}"
          if ${pkgs.gnugrep}/bin/grep -Eq '^WIN_NET_RESTRICT=1$' "$conf"; then
            emit_dropin "$name"
          fi
        done
      fi
    '';
  };

  systemdServices =
    {
      "kikko-win-vm@" = lib.mkIf enableWindowsKvm {
        description = "Hardened Polkit-Free Licensed Windows 10/11 QEMU/KVM Instance (%i)";
        after = [ "local-fs.target" "kikko-storage-init.service" "kikko-kvm-autoload.service" "kikko-kernel-lockdown.service" ];
        restartIfChanged = false;

        serviceConfig = {
          Type = "simple";
          Slice = "ai-sandbox.slice";
          User = winRunUser;
          Group = winRunGroup;
          SupplementaryGroups = if isolateVmUids then [ "kvm" ] else [ "users" ];
          UMask = "0007";

          RuntimeDirectory = "kikko-win-%i";
          RuntimeDirectoryMode = "0750";
          ExecStartPre = "+${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli --mode=prepare-win-vmm-store %i ${winVmmClosureInfo}/store-paths";
          ExecStart = "${startWindowsKvmInstance} %i";
          ExecStop = "${acpiStopWinVm} win %i";
          TimeoutStopSec = 35;
          KillMode = "mixed";
          Restart = "on-failure";

          CPUAccounting = true;
          CPUWeight = vmCgroupCpuWeight;
          MemoryAccounting = true;
          MemoryHigh = vmCgroupMemoryHigh;
          MemoryMax = vmCgroupMemoryMax;
          MemorySwapMax = vmCgroupMemorySwapMax;
          TasksAccounting = true;
          TasksMax = vmCgroupTasksMax;
          IOAccounting = true;
          OOMPolicy = "kill";
          OOMScoreAdjust = 500;

          NoNewPrivileges = true;
          PrivateTmp = true;
          PrivatePIDs = true;
          ProtectSystem = "strict";
          ProtectHome = "tmpfs";
          TemporaryFileSystem = "/run:mode=0755";
          ProtectProc = "invisible";
          DevicePolicy = "closed";
          DeviceAllow = [ "/dev/kvm rw" ];
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectHostname = true;
          ProtectClock = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          # `passt` requires mount-namespace `pivot_root` (`@mount`)
          SystemCallFilter = [
            "~@clock"
            "~@cpu-emulation"
            "~@debug"
            "~@module"
            "~@obsolete"
            "~@raw-io"
            "~@reboot"
            "~@swap"
            "~io_uring_setup"
            "~io_uring_enter"
            "~io_uring_register"
          ];
          BindPaths = [
            "/run/kikko-win-%i"
            "-${vmBaseStateDir}/win-%i"
          ];
          BindReadOnlyPaths = [
            "/nix/.kikko-vmm-stores/win-%i:/nix/store"
            "-${winVmEtcRoot}"
          ];
        };
      };
    }
    // builtins.listToAttrs (
      lib.concatMap (vm:
        let
          rwShares = map (s: "-${s.hostPath}") (builtins.filter (s: !(s.readOnly or true)) (vm.extraShares or []));
          roShares = map (s: "-${s.hostPath}") (builtins.filter (s: s.readOnly or true) (vm.extraShares or []));
          hw       = vm.hardware or { usb = []; serial = []; vfioPci = []; };
          hwUsb    = hw.usb or [];
          hwSerial = hw.serial or [];
          hwVfio   = hw.vfioPci or [];
          isTap     = (vm.network.mode or "passt") == "tap";
          isOffline = builtins.elem (vm.network.mode or "passt") [ "offline" "airgap" "none" ];
          useVfsWs  = (vm.workspaceBackend or "virtiofs") == "virtiofs";
          useVfsSt = (vm.storeBackend or "squashfs") == "hardlink-virtiofs";
          needsVfs = useVfsWs || useVfsSt;
          needsMountNs = (vm.network.mode or "passt") == "passt";
          hwDeviceAllow =
            lib.optional isTap "/dev/net/tun rw"
            ++ lib.optional (hwUsb != []) "char-usb_device rw"
            ++ map (p: "${p} rw") hwSerial
            ++ lib.optionals (hwVfio != []) [ "/dev/vfio/vfio rw" "char-vfio rw" ];
          hwBindPaths =
            lib.optional (hwUsb != []) "-/dev/bus/usb"
            ++ map (p: "-${p}") hwSerial
            ++ lib.optional (hwVfio != []) "-/dev/vfio";
          # When `virtiofs` is active, workspace & extraShares stay strictly inside
          # `kikko-virtiofs-vm@<id>.service` (QEMU receives only the vhost-user socket dir).
          allRwBindPaths =
            lib.optional needsVfs "/run/kikko-vfs-vm-${vm.id}"
            ++ lib.optionals (!useVfsWs) ([ "-${devWorkspacesDir}/${vm.id}" ] ++ rwShares)
            ++ hwBindPaths;
          allRoBindPaths =
            [ "/nix/.kikko-vmm-stores/sandbox-${vm.id}:/nix/store" ]
            ++ lib.optionals (!useVfsWs) roShares;
          vfsRwBindPaths =
            lib.optionals useVfsWs ([ "-${devWorkspacesDir}/${vm.id}" ] ++ rwShares);
          vfsRoBindPaths =
            [ "/nix/.kikko-vmm-stores/vfs-sandbox-${vm.id}:/nix/store" ]
            ++ lib.optional useVfsSt "-/nix/.kikko-vm-closures/${vm.profileKey}"
            ++ lib.optionals useVfsWs roShares;
        in
        [
          {
            name  = "ai-vm@${vm.id}";
            value = {
              overrideStrategy = "asDropin";
              serviceConfig =
                {
                  BindReadOnlyPaths = allRoBindPaths;
                }
                // (lib.optionalAttrs isolateVmUids {
                  User = vm.vmUser;
                  Group = vm.vmUser;
                })
                // (lib.optionalAttrs (!needsMountNs) {
                  SystemCallFilter = [ "~@mount" ];
                })
                // (lib.optionalAttrs isOffline {
                  IPAddressDeny = "any";
                  RestrictAddressFamilies = [ "AF_UNIX" "AF_VSOCK" ];
                })
                // (lib.optionalAttrs (allRwBindPaths != []) { BindPaths = allRwBindPaths; })
                // (lib.optionalAttrs (hwDeviceAllow != []) { DeviceAllow = hwDeviceAllow; })
                // (lib.optionalAttrs (hwVfio != []) { LimitMEMLOCK = "infinity"; });
            } // (lib.optionalAttrs needsVfs {
              # Use `requires` + `after` (never `bindsTo`) so clean `0` EOF exits of single-accept
              # `virtiofsd` on a VMM crash never cancel `ai-vm@`'s `Restart=on-failure` timer;
              # unexpected non-zero `virtiofsd` crashes trigger `kikko-virtiofs-fail-vm@%i`.
              requires = [ "kikko-virtiofs-vm@${vm.id}.service" ];
              after    = [ "kikko-virtiofs-vm@${vm.id}.service" ];
            });
          }
        ]
        ++ lib.optional needsVfs {
          name  = "kikko-virtiofs-vm@${vm.id}";
          value = {
            overrideStrategy = "asDropin";
            serviceConfig =
              {
                BindReadOnlyPaths = vfsRoBindPaths;
              }
              // (lib.optionalAttrs isolateVmUids {
                User = vm.vmUser;
                Group = vm.vmUser;
              })
              // (lib.optionalAttrs (vfsRwBindPaths != []) { BindPaths = vfsRwBindPaths; });
          };
        }
      ) normalizedVms
    );
in
{
  inherit
    vmSlotEtcEntries
    startAiVmInstance
    startWindowsKvmInstance
    kikkoWinVmCli
    systemdServices
    systemdGenerators;
}
