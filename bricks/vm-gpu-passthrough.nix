# bricks/vm-gpu-passthrough.nix
/**
  Standalone Kikko isolation brick (Architecture A): Dual-GPU Studio & AI-GPU
  VFIO Passthrough VMs for heavy creative workloads (Blender, DaVinci Resolve,
  Krita, CAD, DAWs) and local AI inference (ComfyUI, llama.cpp, PyTorch) while
  keeping the Host desktop isolated on the integrated GPU (iGPU) with zero
  writable Host `/home/*` sharing.

  Security invariants enforced by construction:
  - **BDF-only `driver_override = "vfio-pci"`**: never uses wildcard
    `vfio-pci.ids=` so dual identical GPUs never collide or steal Host display.
  - **Fail-closed IOMMU group & reset preflight** (`kikko-vfio-preflight-*`):
    aborts before launching QEMU if any undeclared non-bridge sibling shares
    the IOMMU group, if `boot_vga == 1` (unless explicitly overridden), or if
    `/sys/bus/pci/devices/<BDF>/reset_method` lacks `flr`/`bus`/`pm`.
  - **Exclusive GPU lease groups (`Conflicts=`)**: multiple VMs (e.g.
    `studio-vm` and `comfyui-vm`) can safely share one physical dGPU with
    mutual exclusion and clean PCIe reset between handoffs.
  - **3-volume `virtio-blk` airlock** (`root`, `scratch`, optional RO
    `library`, and `deliver` + `kikko-vm-deliver` read-only extraction) with
    zero writable Host `sharedDir`, zero `virtio-balloon-pci`, and bounded
    `LimitMEMLOCK`.
  - **Direct DP/HDMI monitor output by default** (10-bit/HDR/zero shared
    memory); opt-in `displayMode = "looking-glass"` uses plain `ivshmem-plain`
    under a locked `kikko-lg-<uid>` user while hard-banning out-of-tree
    `kvmfr.ko`.
  - **Mandatory `specialisation.rescue-no-vfio`** boot entry stripping all VFIO
    bindings onto a plain TTY1 rescue console with a 6-line `/etc/issue` card.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.vm-gpu-passthrough ];
  kikko.bricks.vmGpuPassthrough = {
    users = [ "admin" ];
    vms.studio = {
      uid           = 10300;
      cid           = 300;
      pciBdfs       = [ "0000:01:00.0" "0000:01:00.1" ]; # dGPU + HDMI audio (+ optional PCIe xHCI BDF)
      gpuLeaseGroup = "dgpu-0";
      memoryMiB     = 16384;
      vcpus         = 8;
    };
  };
  ```
*/
{ config, options, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable                = true;             # Enable VFIO dual-GPU passthrough Studio / AI-GPU VMs
    users                 = [];               # Desktop operators permitted to start/stop/deliver GPU VMs (narrow sudo/doas)
    defaultOffline        = true;             # Air-gap GPU VMs by default (zero NIC; opt-in passt via `offline = false`)
    enableRescueBootEntry = true;             # Generate `specialisation.rescue-no-vfio` safe TTY1 boot entry
    allowLookingGlass     = false;            # Keep direct DP/HDMI monitor output default (zero shared memory; opt-in ivshmem-plain)
    allowUnsafeReset      = false;            # Fail closed if a GPU lacks PCIe FLR/Bus/PM reset_method
    stateDir              = "/var/lib/kikko-vms"; # Root-owned parent for per-VM raw block volumes
    userPrefix            = "kikko-vm-";      # Prefix for static locked per-VM POSIX accounts
  };
  # --- /config.h ---

  cfg      = config.kikko.bricks.vmGpuPassthrough;
  mkOpt    = type: default: description: lib.mkOption { inherit type default description; };
  hostPlat = pkgs.stdenv.hostPlatform;
  isArm    = hostPlat.isAarch64;
  qemuBin  = "${cfg.qemuPackage}/bin/qemu-system-${hostPlat.qemuArch}";
  ovmfCode =
    if isArm then "${pkgs.OVMF.fd}/FV/AAVMF_CODE.fd"
    else "${pkgs.OVMF.fd}/FV/OVMF_CODE.fd";
  ovmfVars =
    if isArm then "${pkgs.OVMF.fd}/FV/AAVMF_VARS.fd"
    else "${pkgs.OVMF.fd}/FV/OVMF_VARS.fd";

  bdfRegex = "^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\\.[0-7]$";
  isValidBdf = b: builtins.match bdfRegex b != null;

  vmSubmodule = lib.types.submodule ({ name, config, ... }: {
    options = {
      uid               = lib.mkOption { type = lib.types.int; description = "Static Host UID/GID (`>= 10000`)."; };
      cid               = lib.mkOption { type = lib.types.int; description = "Unique Guest `AF_VSOCK` CID (`3..999`)."; };
      pciBdfs           = lib.mkOption { type = lib.types.listOf lib.types.str; description = "Exact PCI BDF addresses (`0000:BB:DD.F`) bound via `driver_override = vfio-pci` (dGPU, HDMI audio, optional PCIe xHCI USB controller)."; };
      memoryMiB         = mkOpt lib.types.int 16384 "Guest RAM in MiB (DMA-pinned; `LimitMEMLOCK` sized to `memoryMiB + 512M`).";
      vcpus             = mkOpt lib.types.int 8 "Guest vCPU count.";
      offline           = mkOpt lib.types.bool defaults.defaultOffline "Air-gap VM with zero NIC (`PrivateNetwork = true`).";
      gpuLeaseGroup     = mkOpt (lib.types.nullOr lib.types.str) null "Optional exclusive lease tag (`Conflicts=` across sibling VMs sharing one physical dGPU).";
      displayMode       = mkOpt (lib.types.enum [ "direct" "looking-glass" ]) "direct" "`direct` outputs native DP/HDMI (zero shared memory); `looking-glass` uses plain `ivshmem-plain` (never `kvmfr.ko`).";
      ivshmemSizeMiB    = mkOpt lib.types.int 64 "Plain ivshmem framebuffer size in MiB (`16..512`, only when `displayMode = \"looking-glass\"`).";
      allowStealBootVga = mkOpt lib.types.bool false "Allow unbinding a GPU with `boot_vga == 1` (leave `false` on dual-GPU hosts to protect Host iGPU).";
      volumes = {
        rootGiB      = mkOpt lib.types.int 64 "Primary Guest OS `virtio-blk` raw volume size in GiB.";
        scratchGiB   = mkOpt lib.types.int 128 "Local NVMe-backed `virtio-blk` scratch disk for renders/checkpoints in GiB (0 disables).";
        libraryRoImg = mkOpt (lib.types.nullOr lib.types.str) null "Optional Host path to a read-only `virtio-blk` image for fonts/LUTs/assets/model weights.";
        deliverGiB   = mkOpt lib.types.int 32 "Dedicated export `virtio-blk` volume extracted read-only via `kikko-vm-deliver` (0 disables).";
      };
      extraQemuArgs     = mkOpt (lib.types.listOf lib.types.str) [] "Extra QEMU arguments appended to the generated VFIO runner.";
      execStart         = mkOpt (lib.types.nullOr lib.types.str) null "Optional custom QEMU command overriding the generated Q35/OVMF VFIO runner.";
    };
  });

  vmNames  = builtins.attrNames cfg.vms;
  vmList   = builtins.attrValues cfg.vms;
  uniqUsers = lib.unique cfg.users;

  # Detect BDF collisions between VMs that do NOT share the same non-null gpuLeaseGroup.
  bdfPairs = lib.concatMap (n:
    let v = cfg.vms.${n}; in
    map (b: { name = n; bdf = b; lease = v.gpuLeaseGroup; }) v.pciBdfs
  ) vmNames;
  hasUnsafeBdfConflict = builtins.any (a:
    builtins.any (b:
      a.name != b.name && a.bdf == b.bdf && (a.lease == null || a.lease != b.lease)
    ) bdfPairs
  ) bdfPairs;

  # Hardware preflight: verify BDF presence, boot_vga safety, IOMMU group purity, reset_method,
  # then bind strictly by BDF `driver_override = "vfio-pci"` and grant per-VM VFIO node ACL.
  mkPreflightScript = name: vm:
    let
      vmUser = "${cfg.userPrefix}${toString vm.uid}";
      bdfList = lib.escapeShellArgs vm.pciBdfs;
    in
    pkgs.writeShellScript "kikko-vfio-preflight-${name}" ''
      set -euo pipefail
      BDFS=(${bdfList})
      VM_USER=${lib.escapeShellArg vmUser}
      ALLOW_BOOT_VGA=${if vm.allowStealBootVga then "1" else "0"}
      ALLOW_UNSAFE_RESET=${if cfg.allowUnsafeReset then "1" else "0"}

      is_declared() {
        local cand="$1"
        for b in "''${BDFS[@]}"; do
          [ "$b" = "$cand" ] && return 0
        done
        return 1
      }

      ${pkgs.kmod}/bin/modprobe vfio-pci

      GROUPS=()
      for bdf in "''${BDFS[@]}"; do
        dev="/sys/bus/pci/devices/$bdf"
        [ -d "$dev" ] || { echo "kikko-vfio-preflight-${name}: missing PCI device $bdf" >&2; exit 1; }

        if [ "$ALLOW_BOOT_VGA" != "1" ] && [ -r "$dev/boot_vga" ]; then
          bv="$(cat "$dev/boot_vga")"
          if [ "$bv" = "1" ]; then
            echo "kikko-vfio-preflight-${name}: REFUSING to unbind Host boot_vga GPU $bdf (set allowStealBootVga=true only for sys-gui)" >&2
            exit 1
          fi
        fi

        [ -L "$dev/iommu_group" ] || { echo "kikko-vfio-preflight-${name}: $bdf has no IOMMU group (check BIOS VT-d/AMD-Vi and iommu=force)" >&2; exit 1; }
        grp_path="$(${pkgs.coreutils}/bin/readlink -f "$dev/iommu_group")"
        grp_num="$(${pkgs.coreutils}/bin/basename "$grp_path")"
        GROUPS+=("$grp_num")

        # Fail closed if any undeclared non-bridge device shares this IOMMU group.
        for sib_path in "$grp_path"/devices/*; do
          sib="$(${pkgs.coreutils}/bin/basename "$sib_path")"
          if is_declared "$sib"; then
            continue
          fi
          cls="$(cat "$sib_path/class" 2>/dev/null || echo "")"
          case "$cls" in
            0x0604*|0x0600*) continue ;; # PCIe root port / host bridge
          esac
          echo "kikko-vfio-preflight-${name}: UNSAFE IOMMU group $grp_num — undeclared non-bridge sibling $sib (class=$cls) shares group with $bdf!" >&2
          exit 1
        done

        # Fail closed if PCI device lacks a hardware reset method (prevents AMD reset-bug / zombie DMA).
        if [ "$ALLOW_UNSAFE_RESET" != "1" ]; then
          rmethod="$(cat "$dev/reset_method" 2>/dev/null || echo "")"
          if ! printf '%s' "$rmethod" | ${pkgs.gnugrep}/bin/grep -Eq '(flr|bus|pm)'; then
            echo "kikko-vfio-preflight-${name}: $bdf lacks flr/bus/pm reset_method ('$rmethod'); set allowUnsafeReset=true only after testing cold-reset stability" >&2
            exit 1
          fi
        fi
      done

      # Bind each declared BDF strictly via driver_override (never wildcard vfio-pci.ids).
      for bdf in "''${BDFS[@]}"; do
        dev="/sys/bus/pci/devices/$bdf"
        cur_drv=""
        if [ -L "$dev/driver" ]; then
          cur_drv="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/driver")")"
        fi
        if [ "$cur_drv" != "vfio-pci" ]; then
          printf 'vfio-pci' > "$dev/driver_override"
          if [ -n "$cur_drv" ] && [ -w "$dev/driver/unbind" ]; then
            printf '%s' "$bdf" > "$dev/driver/unbind"
          fi
          printf '%s' "$bdf" > /sys/bus/pci/drivers_probe
        fi
        final_drv="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/driver")")"
        [ "$final_drv" = "vfio-pci" ] || { echo "kikko-vfio-preflight-${name}: failed to bind $bdf to vfio-pci (got '$final_drv')" >&2; exit 1; }
      done

      # Grant least-privilege ownership on strictly this VM's VFIO group & cdev device nodes.
      for g in "''${GROUPS[@]}"; do
        if [ -c "/dev/vfio/$g" ]; then
          ${pkgs.coreutils}/bin/chown "$VM_USER:$VM_USER" "/dev/vfio/$g"
          ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/$g"
        fi
      done
      for bdf in "''${BDFS[@]}"; do
        for cdev in "/sys/bus/pci/devices/$bdf/vfio-dev"/vfio*; do
          [ -e "$cdev" ] || continue
          cname="$(${pkgs.coreutils}/bin/basename "$cdev")"
          if [ -c "/dev/vfio/devices/$cname" ]; then
            ${pkgs.coreutils}/bin/chown "$VM_USER:$VM_USER" "/dev/vfio/devices/$cname"
            ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/devices/$cname"
          fi
        done
      done
    '';

  mkResetScript = name: vm:
    let bdfList = lib.escapeShellArgs vm.pciBdfs; in
    pkgs.writeShellScript "kikko-vfio-reset-${name}" ''
      set -euo pipefail
      BDFS=(${bdfList})
      for bdf in "''${BDFS[@]}"; do
        dev="/sys/bus/pci/devices/$bdf"
        if [ -L "$dev/iommu_group" ]; then
          grp_num="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/iommu_group")")"
          if [ -c "/dev/vfio/$grp_num" ]; then
            ${pkgs.coreutils}/bin/chown root:root "/dev/vfio/$grp_num" || true
            ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/$grp_num" || true
          fi
        fi
        for cdev in "$dev/vfio-dev"/vfio*; do
          [ -e "$cdev" ] || continue
          cname="$(${pkgs.coreutils}/bin/basename "$cdev")"
          if [ -c "/dev/vfio/devices/$cname" ]; then
            ${pkgs.coreutils}/bin/chown root:root "/dev/vfio/devices/$cname" || true
            ${pkgs.coreutils}/bin/chmod 0600 "/dev/vfio/devices/$cname" || true
          fi
        done
        if [ -w "$dev/reset" ]; then
          printf '1\n' > "$dev/reset" || true
        fi
      done
    '';

  mkQemuRunner = name: vm:
    let
      vmDir      = "${cfg.stateDir}/gpu-${name}";
      rootImg    = "${vmDir}/root.raw";
      scratchImg = "${vmDir}/scratch.raw";
      deliverImg = "${vmDir}/deliver.raw";
      varsImg    = "${vmDir}/OVMF_VARS.fd";
      ivshmemPath = "/dev/shm/kikko-lg-${name}";
      passtSock  = "/run/kikko-gpu-passt-${name}/passt.sock";
      hasLg      = vm.displayMode == "looking-glass";
      mach       = if isArm then "virt,gic-version=max,accel=kvm" else "q35,accel=kvm,kernel_irqchip=on";
      qemuArgs = [
        qemuBin
        "-name" "kikko-gpu-${name}"
        "-machine" mach
        "-cpu" "host,kvm=off"
        "-m" (toString vm.memoryMiB)
        "-smp" (toString vm.vcpus)
        "-nodefaults"
        "-nographic"
        "-display" "none"
        "-vga" "none"
        "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
        "-drive" "if=pflash,format=raw,readonly=on,file=${ovmfCode}"
        "-drive" "if=pflash,format=raw,file=${varsImg}"
        "-drive" "file=${rootImg},if=none,id=drv_root,format=raw,cache=none,aio=threads,discard=unmap"
        "-device" "virtio-blk-pci,drive=drv_root,bootindex=1"
        "-device" "virtio-rng-pci"
        "-serial" "stdio"
      ]
      # NOTE: `virtio-balloon-pci` is INTENTIONALLY OMITTED — dynamic ballooning breaks VFIO DMA pinning.
      ++ lib.optionals (!vm.offline) [
        "-netdev" "stream,id=net0,server=off,addr.type=unix,addr.path=${passtSock}"
        "-device" "virtio-net-pci,netdev=net0"
      ]
      ++ lib.optionals (vm.volumes.scratchGiB > 0) [
        "-drive" "file=${scratchImg},if=none,id=drv_scratch,format=raw,cache=none,aio=threads,discard=unmap"
        "-device" "virtio-blk-pci,drive=drv_scratch,serial=kikko-scratch"
      ]
      ++ lib.optionals (vm.volumes.libraryRoImg != null) [
        "-drive" "file=${vm.volumes.libraryRoImg},if=none,id=drv_lib,format=raw,readonly=on"
        "-device" "virtio-blk-pci,drive=drv_lib,serial=kikko-library-ro"
      ]
      ++ lib.optionals (vm.volumes.deliverGiB > 0) [
        "-drive" "file=${deliverImg},if=none,id=drv_deliver,format=raw,cache=none,aio=threads,discard=unmap"
        "-device" "virtio-blk-pci,drive=drv_deliver,serial=kikko-deliver"
      ]
      ++ lib.optionals hasLg [
        "-object" "memory-backend-file,id=lgmem,mem-path=${ivshmemPath},size=${toString vm.ivshmemSizeMiB}M,share=on"
        "-device" "ivshmem-plain,memdev=lgmem"
      ]
      ++ lib.concatMap (bdf: [
        "-device" "vfio-pci,host=${bdf},x-vga=off"
      ]) vm.pciBdfs
      ++ vm.extraQemuArgs;
    in
    pkgs.writeShellScript "kikko-gpu-vm-run-${name}" ''
      set -euo pipefail
      VM_DIR=${lib.escapeShellArg vmDir}
      [ -f "$VM_DIR/OVMF_VARS.fd" ] || { ${pkgs.coreutils}/bin/cp ${lib.escapeShellArg ovmfVars} "$VM_DIR/OVMF_VARS.fd" && ${pkgs.coreutils}/bin/chmod 0644 "$VM_DIR/OVMF_VARS.fd"; }
      [ -f "$VM_DIR/root.raw" ] || ${pkgs.coreutils}/bin/truncate -s ${toString vm.volumes.rootGiB}G "$VM_DIR/root.raw"
      ${lib.optionalString (vm.volumes.scratchGiB > 0) ''
        [ -f "$VM_DIR/scratch.raw" ] || ${pkgs.coreutils}/bin/truncate -s ${toString vm.volumes.scratchGiB}G "$VM_DIR/scratch.raw"
      ''}
      ${lib.optionalString (vm.volumes.deliverGiB > 0) ''
        if [ ! -f "$VM_DIR/deliver.raw" ]; then
          ${pkgs.coreutils}/bin/truncate -s ${toString vm.volumes.deliverGiB}G "$VM_DIR/deliver.raw"
          ${pkgs.e2fsprogs}/bin/mkfs.ext4 -q -F -L kikko-deliver "$VM_DIR/deliver.raw"
        fi
      ''}
      exec ${lib.escapeShellArgs qemuArgs}
    '';

  # Read-only hardware audit helper (zero side effects): inspect GPUs, xHCI controllers, IOMMU groups & reset_method.
  vfioAuditCli = pkgs.writeShellScriptBin "kikko-vfio-audit" ''
    set -euo pipefail
    printf '%-14s %-8s %-6s %-10s %-18s %s\n' "BDF" "CLASS" "GROUP" "BOOT_VGA" "RESET_METHOD" "DRIVER"
    for dev in /sys/bus/pci/devices/*; do
      [ -d "$dev" ] || continue
      cls="$(cat "$dev/class" 2>/dev/null || echo "")"
      case "$cls" in
        0x0300*|0x0302*|0x0403*|0x0c03*) ;; # VGA/3D GPU, HDMI Audio, USB xHCI
        *) continue ;;
      esac
      bdf="$(${pkgs.coreutils}/bin/basename "$dev")"
      grp="-"
      [ -L "$dev/iommu_group" ] && grp="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/iommu_group")")"
      bv="$(cat "$dev/boot_vga" 2>/dev/null || echo "-")"
      rm="$(cat "$dev/reset_method" 2>/dev/null | ${pkgs.coreutils}/bin/tr '\n' ' ' || echo "-")"
      drv="-"
      [ -L "$dev/driver" ] && drv="$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$dev/driver")")"
      printf '%-14s %-8s %-6s %-10s %-18s %s\n' "$bdf" "''${cls:0:6}" "$grp" "$bv" "''${rm:-none}" "$drv"
    done
  '';

  # Host deliver airlock CLI: safely extracts finished renders from a stopped GPU VM's `deliver.raw`
  # Wait for a Unix socket created by a Type=simple helper daemon (avoids QEMU connect races).
  waitSockBin = pkgs.writeShellScript "kikko-gpu-wait-sock" ''
    set -euo pipefail
    SOCK="$1"
    for ((i = 0; i < 100; i++)); do
      [ -S "$SOCK" ] && exit 0
      ${pkgs.coreutils}/bin/sleep 0.05
    done
    echo "kikko-gpu-wait-sock: timed out waiting for $SOCK" >&2
    exit 1
  '';

  # Host deliver airlock CLI: extracts finished renders strictly in USERSPACE via `debugfs`
  # (ZERO ring-0 kernel ext4 mount!), into a fresh staging subdir inside `$REAL_DEST`
  # (never overwriting existing files/symlinks), allowing only regular non-dotfile paths.
  deliverCli = pkgs.writeShellScriptBin "kikko-vm-deliver" ''
    set -euo pipefail
    if [ "$#" -ne 2 ]; then
      echo "Usage: kikko-vm-deliver <gpu-vm-name> <dest-dir>" >&2
      exit 1
    fi
    VM="$1"; DEST="$2"
    case "$VM" in ""|*[!A-Za-z0-9._-]*) echo "kikko-vm-deliver: invalid VM name" >&2; exit 1 ;; esac
    UNIT="kikko-gpu-vm-''${VM}.service"
    if ${pkgs.systemd}/bin/systemctl is-active --quiet "$UNIT"; then
      echo "kikko-vm-deliver: stop $UNIT before extracting deliver.raw to avoid dirty filesystem reads" >&2
      exit 1
    fi
    IMG=${lib.escapeShellArg cfg.stateDir}"/gpu-''${VM}/deliver.raw"
    [ -f "$IMG" ] && [ ! -L "$IMG" ] || { echo "kikko-vm-deliver: missing $IMG" >&2; exit 1; }
    REAL_DEST="$(${pkgs.coreutils}/bin/realpath -m "$DEST")"
    case "$REAL_DEST" in
      /|/etc|/etc/*|/boot|/boot/*|/nix|/nix/*|/root|/root/*|/var|/var/*|/usr|/usr/*|/run|/run/*|*/.ssh|*/.ssh/*|*/.gnupg|*/.gnupg/*|*/.config|*/.config/*|*/.local|*/.local/*)
        echo "kikko-vm-deliver: refusing sensitive destination '$REAL_DEST'" >&2
        exit 1 ;;
    esac
    ${pkgs.coreutils}/bin/mkdir -p "$REAL_DEST"
    OUT_DIR="$(${pkgs.coreutils}/bin/mktemp -d "$REAL_DEST/kikko-deliver-''${VM}.XXXXXX")"
    COUNT=0

    # Walk ext4 image strictly in userspace via debugfs; reject all dotfiles, symlinks, devices, and lost+found.
    extract_dir() {
      local in_dir="$1" out_dir="$2" depth="$3"
      [ "$depth" -le 8 ] || return 0
      while IFS='/' read -r _empty _ino mode _uid _gid name _size _rest; do
        [ -n "$name" ] || continue
        [ "$name" = "." ] || [ "$name" = ".." ] || [ "$name" = "lost+found" ] && continue
        # Require leading alphanumeric char: structurally blocks all dotfiles (.bashrc/.git/.envrc/.ssh) & metachars.
        if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
          echo "kikko-vm-deliver: skipping disallowed entry '$in_dir/$name'" >&2
          continue
        fi
        local child_in
        if [ "$in_dir" = "/" ]; then child_in="/$name"; else child_in="$in_dir/$name"; fi
        case "$mode" in
          100*)
            ${pkgs.e2fsprogs}/bin/debugfs -R "dump $child_in $out_dir/$name" "$IMG" >/dev/null 2>&1
            ${pkgs.coreutils}/bin/chmod 0644 "$out_dir/$name"
            COUNT=$((COUNT + 1))
            ;;
          040*)
            ${pkgs.coreutils}/bin/mkdir -p "$out_dir/$name"
            ${pkgs.coreutils}/bin/chmod 0755 "$out_dir/$name"
            extract_dir "$child_in" "$out_dir/$name" $((depth + 1))
            ;;
          *)
            echo "kikko-vm-deliver: skipping non-regular entry '$child_in' (mode=$mode)" >&2
            ;;
        esac
      done < <(${pkgs.e2fsprogs}/bin/debugfs -R "ls -p $in_dir" "$IMG" 2>/dev/null)
    }

    extract_dir "/" "$OUT_DIR" 0
    echo "kikko-vm-deliver: extracted $COUNT regular file(s) in userspace from $IMG -> $OUT_DIR"
  '';

  leaseConflictsFor = name: vm:
    if vm.gpuLeaseGroup == null then []
    else lib.concatMap (other: [
      "kikko-gpu-vm-${other}.service"
      "kikko-vfio-preflight-${other}.service"
    ]) (
      builtins.filter (other: other != name && cfg.vms.${other}.gpuLeaseGroup == vm.gpuLeaseGroup) vmNames
    );

  useDoas   = config.security.doas.enable;
  useSudoRs = (!useDoas) && (config.security.sudo-rs.enable or false);
  useSudo   = (!useDoas) && (!useSudoRs) && config.security.sudo.enable;
  sudoGpuRules = lib.mkAfter [
    {
      users    = uniqUsers;
      runAs    = "root";
      commands = lib.concatMap (name:
        map (act: {
          command = "${pkgs.systemd}/bin/systemctl ${act} kikko-gpu-vm-${name}.service";
          options = [ "NOPASSWD" ];
        }) [ "start" "stop" "restart" ]
      ) vmNames;
    }
  ];

  rescueIssueText = ''
    === KIKKO VFIO RESCUE CONSOLE (rescue-no-vfio) ===
    All GPU VFIO bindings disabled; stock 6.18 kernel on plain TTY1.
    1. Inspect PCI BDFs & IOMMU groups: kikko-vfio-audit
    2. Inspect prior boot failures:     journalctl -b -1 -u 'kikko-vfio-*'
    3. Edit /etc/nixos/ & rebuild:      sudo nixos-rebuild switch --flake /etc/nixos
    4. Verify sealed config:            (cd /etc/nixos && sha256sum -c --strict SHA256SUMS)
  '';
in
{
  options.kikko.bricks.vmGpuPassthrough = {
    enable                = mkOpt lib.types.bool defaults.enable "Enable Dual-GPU VFIO Studio / AI-GPU passthrough VMs (Architecture A).";
    users                 = mkOpt (lib.types.listOf lib.types.str) defaults.users "Desktop operators allowed to start/stop declared GPU VMs without Polkit.";
    defaultOffline        = mkOpt lib.types.bool defaults.defaultOffline "Air-gap GPU VMs by default (`offline = true`).";
    enableRescueBootEntry = mkOpt lib.types.bool defaults.enableRescueBootEntry "Emit `specialisation.rescue-no-vfio` safe TTY1 recovery boot entry.";
    allowLookingGlass     = mkOpt lib.types.bool defaults.allowLookingGlass "Permit opt-in `displayMode = \"looking-glass\"` using plain `ivshmem-plain` (never `kvmfr.ko`).";
    allowUnsafeReset      = mkOpt lib.types.bool defaults.allowUnsafeReset "Allow GPUs without PCIe FLR/Bus/PM reset_method (not recommended for multi-VM leasing).";
    stateDir              = mkOpt lib.types.str defaults.stateDir "Root-owned parent directory for per-VM block volumes.";
    userPrefix            = mkOpt lib.types.str defaults.userPrefix "Prefix for static locked per-VM POSIX accounts.";
    qemuPackage           = mkOpt lib.types.package pkgs.qemu_kvm "QEMU package with full PCIe/VFIO/OVMF support.";
    vms                   = mkOpt (lib.types.attrsOf vmSubmodule) {} "Declarative GPU-passthrough Studio / AI-GPU VMs keyed by name.";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.all (n: builtins.match "[A-Za-z0-9._-]+" n != null) vmNames;
        message   = "kikko.bricks.vmGpuPassthrough.vms: VM names must match [A-Za-z0-9._-]+.";
      }
      {
        assertion = builtins.all (v: v.uid >= 10000 && v.uid <= 39999) vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: static VM UIDs must be in 10000..39999 (kept disjoint from 45000+cid Looking Glass UIDs).";
      }
      {
        assertion = builtins.length (lib.unique (map (v: v.uid) vmList)) == builtins.length vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: duplicate VM UIDs detected.";
      }
      {
        assertion = builtins.all (v: v.cid >= 3 && v.cid <= 999) vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: VM CIDs must be in 3..999.";
      }
      {
        assertion = builtins.length (lib.unique (map (v: v.cid) vmList)) == builtins.length vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: duplicate VM CIDs detected.";
      }
      {
        assertion = builtins.all (v: v.memoryMiB >= 512 && v.vcpus >= 1) vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: every VM requires memoryMiB >= 512 and vcpus >= 1.";
      }
      {
        assertion = builtins.all (v: v.pciBdfs != [] && builtins.all isValidBdf v.pciBdfs) vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: every VM requires non-empty pciBdfs matching 0000:BB:DD.F.";
      }
      {
        assertion = !hasUnsafeBdfConflict;
        message   = "kikko.bricks.vmGpuPassthrough.vms: two VMs share a PCI BDF without sharing the same non-null gpuLeaseGroup.";
      }
      {
        assertion = builtins.all (v: v.displayMode != "looking-glass" || cfg.allowLookingGlass) vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: displayMode = 'looking-glass' requires explicit kikko.bricks.vmGpuPassthrough.allowLookingGlass = true (default is direct DP/HDMI monitor output with zero shared memory).";
      }
      {
        assertion = builtins.all (v: v.displayMode != "looking-glass" || (v.ivshmemSizeMiB >= 16 && v.ivshmemSizeMiB <= 512)) vmList;
        message   = "kikko.bricks.vmGpuPassthrough.vms: ivshmemSizeMiB must be bounded in 16..512.";
      }
      {
        assertion = !(builtins.any (m: lib.hasInfix "kvmfr" (toString m)) ((config.boot.kernelModules or []) ++ (config.boot.extraModulePackages or [])));
        message   = "kikko.bricks.vmGpuPassthrough: out-of-tree kvmfr.ko is forbidden (use direct DP/HDMI or plain ivshmem-plain).";
      }
      {
        assertion = !(builtins.any (p: lib.hasInfix "pcie_acs_override" p || lib.hasInfix "allow_unsafe_interrupts" p || lib.hasInfix "vfio-pci.ids=" p) (config.boot.kernelParams or []));
        message   = "kikko.bricks.vmGpuPassthrough: pcie_acs_override, allow_unsafe_interrupts, and wildcard vfio-pci.ids= are forbidden (use BDF-only driver_override).";
      }
    ];

    boot.kernelModules = [ "vfio" "vfio_pci" "vfio_iommu_type1" ];
    boot.kernelParams = [ "iommu=force" "iommu.passthrough=0" "iommu.strict=1" ]
      ++ lib.optionals (!isArm) [ "intel_iommu=on" "amd_iommu=force_isolation" ];

    users.groups = builtins.listToAttrs (lib.concatMap (name:
      let
        vm = cfg.vms.${name};
        u  = "${cfg.userPrefix}${toString vm.uid}";
      in
      [ { name = u; value = { gid = vm.uid; }; } ]
      ++ lib.optional (vm.displayMode == "looking-glass") {
        name  = "kikko-lg-${toString vm.uid}";
        value = { gid = 45000 + vm.cid; };
      }
    ) vmNames);

    users.users = builtins.listToAttrs (lib.concatMap (name:
      let
        vm = cfg.vms.${name};
        u  = "${cfg.userPrefix}${toString vm.uid}";
      in
      [
        {
          name = u;
          value = {
            isSystemUser = true;
            uid          = vm.uid;
            group        = u;
            extraGroups  = [ "kvm" ];
            shell        = pkgs.shadow + "/bin/nologin";
          };
        }
      ] ++ lib.optional (vm.displayMode == "looking-glass") {
        name = "kikko-lg-${toString vm.uid}";
        value = {
          isSystemUser = true;
          uid          = 45000 + vm.cid;
          group        = "kikko-lg-${toString vm.uid}";
          shell        = pkgs.shadow + "/bin/nologin";
        };
      }
    ) vmNames);

    systemd.tmpfiles.rules =
      [ "d ${cfg.stateDir} 0755 root root -" ]
      ++ lib.concatMap (name:
        let
          vm = cfg.vms.${name};
          u  = "${cfg.userPrefix}${toString vm.uid}";
        in
        [ "d ${cfg.stateDir}/gpu-${name} 0700 ${u} ${u} -" ]
        ++ lib.optional (vm.displayMode == "looking-glass")
          "f /dev/shm/kikko-lg-${name} 0660 ${u} kikko-lg-${toString vm.uid} -"
      ) vmNames;

    systemd.services = builtins.listToAttrs (lib.concatMap (name:
      let
        vm       = cfg.vms.${name};
        u        = "${cfg.userPrefix}${toString vm.uid}";
        prefSvc  = "kikko-vfio-preflight-${name}";
        passtSvc = "kikko-gpu-passt-${name}";
        vmSvc    = "kikko-gpu-vm-${name}";
        leases   = leaseConflictsFor name vm;
        runner   = if vm.execStart != null then vm.execStart else "${mkQemuRunner name vm}";
      in
      [
        {
          name = prefSvc;
          value = {
            description = "Kikko Fail-Closed VFIO IOMMU/Reset Preflight & BDF Binding (${name})";
            conflicts   = leases;
            after       = leases;
            unitConfig = {
              PartOf           = [ "${vmSvc}.service" ];
              StopWhenUnneeded = true;
            };
            serviceConfig = {
              Type            = "oneshot";
              RemainAfterExit = true;
              ExecStart       = "${mkPreflightScript name vm}";
              ExecStop        = "${mkResetScript name vm}";
              PrivateNetwork  = true;
              ProtectHome     = true;
              LimitCORE       = 0;
            };
          };
        }
        {
          name = vmSvc;
          value = {
            description = "Kikko Isolated GPU-Passthrough VM (${name})";
            requires    = [ "${prefSvc}.service" ] ++ lib.optional (!vm.offline) "${passtSvc}.service";
            after       = [ "${prefSvc}.service" "local-fs.target" ] ++ lib.optional (!vm.offline) "${passtSvc}.service";
            conflicts   = leases;
            serviceConfig = {
              Type                    = "simple";
              User                    = u;
              Group                   = u;
              SupplementaryGroups     = [ "kvm" ] ++ lib.optional (vm.displayMode == "looking-glass") "kikko-lg-${toString vm.uid}";
              ExecStart               = runner;
              NoNewPrivileges         = true;
              PrivateTmp              = true;
              PrivatePIDs             = true;
              ProtectHome             = true;
              ProtectSystem           = "strict";
              ProtectKernelTunables   = true;
              ProtectKernelModules    = true;
              ProtectKernelLogs       = true;
              ProtectControlGroups    = true;
              ProtectProc             = "invisible";
              RestrictNamespaces      = true;
              RestrictSUIDSGID        = true;
              LockPersonality         = true;
              SystemCallArchitectures = "native";
              SystemCallFilter        = [ "@system-service" "~@mount" "~@privileged" "~@obsolete" "~@debug" "~@reboot" "~@swap" ];
              PrivateNetwork          = true;
              IPAddressDeny           = "any";
              RestrictAddressFamilies = [ "AF_UNIX" "AF_VSOCK" ];
              DevicePolicy            = "closed";
              DeviceAllow             = [ "/dev/kvm rw" "/dev/iommu rw" "/dev/vfio/vfio rw" "char-vfio-dev rw" "char-vfio rw" ];
              ReadWritePaths          = [ "${cfg.stateDir}/gpu-${name}" ]
                ++ lib.optional (vm.displayMode == "looking-glass") "/dev/shm/kikko-lg-${name}"
                ++ lib.optional (!vm.offline) "/run/kikko-gpu-passt-${name}";
              ReadOnlyPaths           = lib.optional (vm.volumes.libraryRoImg != null) vm.volumes.libraryRoImg;
              LimitMEMLOCK            = "${toString (vm.memoryMiB + 512)}M";
              LimitCORE               = 0;
            };
          };
        }
      ] ++ lib.optional (!vm.offline) {
        name = passtSvc;
        value = {
          description = "Kikko Rootless passt Network Proxy for GPU VM (${name})";
          after       = [ "network.target" ];
          unitConfig = {
            PartOf           = [ "${vmSvc}.service" ];
            StopWhenUnneeded = true;
          };
          serviceConfig = {
            Type                    = "simple";
            User                    = u;
            Group                   = u;
            RuntimeDirectory        = "kikko-gpu-passt-${name}";
            RuntimeDirectoryMode    = "0700";
            ExecStartPre            = "-${pkgs.coreutils}/bin/rm -f /run/kikko-gpu-passt-${name}/passt.sock";
            ExecStart               = "${pkgs.passt}/bin/passt -f -q --no-map-gw --map-host-loopback none --no-dhcp-search -4 --socket /run/kikko-gpu-passt-${name}/passt.sock";
            ExecStartPost           = "${waitSockBin} /run/kikko-gpu-passt-${name}/passt.sock";
            ExecStopPost            = "-${pkgs.coreutils}/bin/rm -f /run/kikko-gpu-passt-${name}/passt.sock";
            NoNewPrivileges         = true;
            PrivateTmp              = true;
            ProtectHome             = true;
            ProtectSystem           = "strict";
            ProtectKernelTunables   = true;
            ProtectKernelModules    = true;
            ProtectControlGroups    = true;
            DevicePolicy            = "closed";
            IPAddressDeny           = [
              "127.0.0.0/8" "0.0.0.0/8" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
              "169.254.0.0/16" "100.64.0.0/10" "198.18.0.0/15" "224.0.0.0/4" "240.0.0.0/4"
              "::1/128" "::ffff:0:0/96" "fc00::/7" "fe80::/10" "ff00::/8"
            ];
            RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_NETLINK" ];
            LimitCORE               = 0;
          };
        };
      }
    ) vmNames);

    security.sudo.extraRules    = lib.mkIf (useSudo   && uniqUsers != [] && vmNames != []) sudoGpuRules;
    security.sudo-rs.extraRules = lib.mkIf (useSudoRs && uniqUsers != [] && vmNames != []) sudoGpuRules;
    security.doas.extraRules    = lib.mkIf (useDoas   && uniqUsers != [] && vmNames != []) (
      lib.mkAfter (lib.concatMap (u:
        lib.concatMap (name:
          map (act: {
            users  = [ u ];
            runAs  = "root";
            noPass = true;
            cmd    = "${pkgs.systemd}/bin/systemctl";
            args   = [ act "kikko-gpu-vm-${name}.service" ];
          }) [ "start" "stop" "restart" ]
        ) vmNames
      ) uniqUsers)
    );

    # Mandatory recovery boot entry stripping all VFIO bindings onto plain TTY1 + stock 6.18 kernel.
    specialisation = lib.mkIf cfg.enableRescueBootEntry {
      rescue-no-vfio.configuration = lib.mkMerge [
        {
          kikko.bricks.vmGpuPassthrough.enable = lib.mkForce false;
          environment.etc."issue".text         = lib.mkForce rescueIssueText;
        }
        (lib.optionalAttrs (options.kikko.bricks ? kernelHardened) {
          kikko.bricks.kernelHardened.tier       = lib.mkForce "stock-6.18";
          kikko.bricks.kernelHardened.toolchain  = lib.mkForce "gcc";
          kikko.bricks.kernelHardened.enableVfio = lib.mkForce false;
        })
        (lib.optionalAttrs (options.kikko.bricks ? desktopHyprlandSeatd) {
          kikko.bricks.desktopHyprlandSeatd.displayManager = lib.mkForce "none";
        })
      ];
    };

    environment.systemPackages = [ vfioAuditCli deliverCli ];
  };
}
