# lib/kernels.nix
# =============================================================================
# Kikko Pure-Nix Kernel Tier Catalog, Kconfig Diff Engine & Cache Matrix Planner
# =============================================================================
/**
  Pure-Nix kernel hardening tier catalog, Kconfig option pitch registry,
  algorithmic Kconfig diff engine, canonical `packages.x86_64-linux.kernel-*`
  binary-cache matrix specification, and `kikko.nix` kernel advisor
  (`import ./lib/kernels.nix { inherit lib; }`).

  Shares a single `mkWhittledHardenedLtsPackages` derivation builder with
  `modules/kernel/default.nix` so lazy top-level `packages.x86_64-linux.kernel-*`
  outputs and `nixosConfigurations.workstation` produce byte-identical `.drvPath`
  hashes for guaranteed Nix binary-cache hits.

  # Type

  ```nix
  { lib :: AttrSet } -> AttrSet
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`pkgs.lib`).
*/
{ lib }:

let
  kconfig = import ../modules/kernel/kconfig.nix { inherit lib; };

  /**
    Safe attribute lookup returning `null` when an attribute is absent or evaluates
    to a Nixpkgs deprecation `throw` stub.

    # Type

    ```nix
    tryAttr :: AttrSet -> String -> Any
    ```
  */
  tryAttr = set: attr:
    if builtins.isAttrs set && (set ? ${attr}) then
      let r = builtins.tryEval set.${attr}; in
      if r.success then r.value else null
    else
      null;

  /**
    Concise technical rationale dictionary keyed by Linux Kconfig symbol name,
    surfaced by `kikko-kernel recommend` and `kikko-kernel diff`.

    # Type

    ```nix
    optionPitches :: AttrSet
    ```
  */
  optionPitches = {
    # Slab & Page Allocator Hardening
    RUST                            = "Disabled (`option no`) to omit `rustc-unwrapped` and `rust-bindgen-unwrapped` from kernel build closures.";
    SLAB_MERGE_DEFAULT              = "Prevents cross-cache slab aliasing so heap overflows in one kernel object type cannot corrupt adjacent caches.";
    SLAB_FREELIST_RANDOM            = "Randomizes initial SLUB freelist order per page to defeat deterministic heap-feng-shui grooming.";
    SLAB_FREELIST_HARDENED          = "XOR-obfuscates SLUB freelist pointers with a per-cache secret to catch use-after-free and double-free corruption.";
    SHUFFLE_PAGE_ALLOCATOR          = "Randomizes buddy page-allocator freelists to hinder cross-page heap spraying and side-channel locality.";
    INIT_ON_ALLOC_DEFAULT_ON        = "Zero-initializes newly allocated heap/page memory by default to eliminate uninitialized-memory infoleaks.";
    INIT_ON_FREE_DEFAULT_ON         = "Zeroes freed heap/page memory immediately to mitigate use-after-free reads and cold-boot data remnants.";
    PAGE_POISONING                  = "Supports poisoning freed pages so stale page references trigger predictable faults.";
    HARDENED_USERCOPY               = "Enforces slab object and stack bounds checks during copy_to_user/copy_from_user transfers.";
    FORTIFY_SOURCE                  = "Enables compile-time and runtime buffer-overflow checks across kernel string/memcpy helpers.";
    ZERO_CALL_USED_REGS             = "Clears caller-saved CPU registers before function return to reduce ROP gadgets and transient register leaks.";

    # Stack, KASLR & Control-Flow Integrity
    STACKPROTECTOR                  = "Inserts stack canaries to detect kernel stack buffer overflows before returning.";
    STACKPROTECTOR_STRONG           = "Extends stack canaries to functions with local arrays or address-taken locals.";
    VMAP_STACK                      = "Allocates kernel stacks in virtually mapped memory with unmapped guard pages to stop stack overflows cleanly.";
    RANDOMIZE_KSTACK_OFFSET         = "Supports per-syscall random kernel stack offsets to break fixed-offset stack exploits.";
    RANDOMIZE_KSTACK_OFFSET_DEFAULT = "Enables per-syscall kernel stack offset randomization unconditionally at boot.";
    STRICT_KERNEL_RWX               = "Enforces W^X page permissions across core kernel text and read-only data sections.";
    STRICT_MODULE_RWX               = "Enforces W^X page permissions on every loaded kernel module (.ko).";
    PAGE_TABLE_ISOLATION            = "Isolates user/kernel page tables (KPTI) to mitigate Meltdown-class rogue data cache loads (pre-6.9 symbol name).";
    MITIGATION_PAGE_TABLE_ISOLATION = "Isolates user/kernel page tables (KPTI) to mitigate Meltdown-class rogue data cache loads (Linux 6.9+ symbol name).";
    RANDOMIZE_BASE                  = "Randomizes kernel image physical/virtual base address (KASLR) on every boot.";
    RANDOMIZE_MEMORY                = "Randomizes kernel direct-map, vmalloc, and vmemmap virtual base addresses.";
    LIST_HARDENED                   = "Validates linked-list prev/next pointers during insertion/deletion to catch heap corruption.";
    BUG_ON_DATA_CORRUPTION          = "Immediately traps corrupted kernel data structures rather than continuing in an exploited state.";
    X86_USER_SHADOW_STACK           = "Enables Intel CET / AMD hardware Shadow Stack ROP protection for userspace processes.";
    LTO_CLANG_THIN                  = "Compiles custom kernels with Clang ThinLTO (enabled via host.kernelToolchain = \"clang-cfi\").";
    CFI                             = "Enables Linux 6.18 Clang Kernel Control-Flow Integrity (KCFI) indirect-call signature validation (host.kernelToolchain = \"clang-cfi\").";
    CFI_CLANG                       = "Transitional Kconfig alias for Clang Kernel Control-Flow Integrity (KCFI) indirect-call signature validation (host.kernelToolchain = \"clang-cfi\").";
    EDAC                            = "Retains ECC RAM Error Detection and Correction reporting and CECC page offlining.";
    IOSCHED_BFQ                     = "Retains BFQ I/O scheduler so rotational HDD / SD-MMC udev rules (`ATTR{queue/scheduler}=\"bfq\"`) apply cleanly without EINVAL.";
    NET_SCH_FQ                      = "Fair Queue packet scheduler paired with TCP BBR pacing.";

    # Confidentiality Lockdown & Syscall Surface
    MODULE_SIG                      = "Selected unconditionally by SECURITY_LOCKDOWN_LSM in Linux 6.18+; in-tree .ko modules are auto-signed (MODULE_SIG_ALL=y), while MODULE_SIG_FORCE=n allows out-of-tree Host modules before kikko-kernel-lockdown.service latches lockdown.";
    MODULE_SIG_FORCE                = "Disabled so out-of-tree NixOS .ko modules (bcachefs/zfs/nvidia from immutable /nix/store) load cleanly before kikko-kernel-lockdown.service latches lockdown.";
    SECURITY_YAMA                   = "Enables Yama LSM ptrace_scope restrictions blocking sibling-process memory inspection.";
    SECURITY_LOCKDOWN_LSM           = "Compiles in the Linux Lockdown LSM protecting kernel memory and runtime image integrity from root.";
    SECURITY_LOCKDOWN_LSM_EARLY     = "Activates Lockdown LSM early in boot before userspace starts.";
    LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = "Forces strict confidentiality lockdown from early boot on kernels without out-of-tree modules (Guests & in-tree ext4/xfs Hosts).";
    LOCK_DOWN_KERNEL_FORCE_NONE     = "Defers lockdown latch to kikko-kernel-lockdown.service on Hosts with out-of-tree kmods (bcachefs/zfs/nvidia) so Stage-1 initrd can load them.";
    KEXEC                           = "Removed to block hot-replacing the running signed/verified kernel image in memory.";
    KEXEC_FILE                      = "Removed alongside KEXEC to close the file-descriptor kernel replacement vector.";
    KEXEC_HANDOVER                  = "Removed so Linux 6.18 KHO never re-selects KEXEC_FILE or DEBUG_FS.";
    CRASH_DUMP                      = "Removed so crash-dump machinery never re-selects KEXEC_FILE.";
    AFS_FS                          = "Removed so Andrew File System never re-selects AF_RXRPC.";
    X86_PLATFORM_DEVICES            = "Stripped from VirtIO-only Guest VMs (removes physical laptop WMI/backlight/LED platform drivers).";
    HIBERNATION                     = "Removed so encrypted RAM contents and LUKS keys are never written out to unverified swap images.";
    DEVMEM                          = "Removes /dev/mem physical memory interface.";
    DEVKMEM                         = "Removes /dev/kmem virtual kernel memory interface.";
    PROC_KCORE                      = "Removes /proc/kcore ELF core view of live kernel memory.";
    COMPAT_VDSO                     = "Removes legacy fixed-address 32-bit vDSO mapping.";
    LEGACY_VSYSCALL_NONE            = "Removes fixed-address legacy vsyscall page (classic ROP target).";
    MODIFY_LDT_SYSCALL              = "Removes legacy x86 modify_ldt(2) syscall unless explicitly enabled for 16-bit/legacy Wine Guest bottles.";
    USERFAULTFD                     = "Removes userfaultfd(2), frequently abused to widen kernel race-condition exploit windows.";
    LEGACY_PTYS                     = "Removes legacy BSD static PTYs in favor of modern Unix98 /dev/pts.";
    MAGIC_SYSRQ                     = "Disables kernel Magic SysRq console triggers in strict tier; re-enabled in balanced tier for emergency console recovery.";
    ACPI_CUSTOM_METHOD              = "Blocks runtime injection of arbitrary ACPI AML methods into kernel space.";
    ACPI_TABLE_UPGRADE              = "Blocks initrd ACPI table overrides.";

    # Debug / Tracing / Profiling (Strict vs Balanced pivot)
    DEBUG_FS                        = "Stripped in strict-hardened (large unhardened attack surface); enabled in balanced for hardware/driver diagnostics.";
    KPROBES                         = "Stripped in strict-hardened (blocks dynamic kernel instrumentation/pwru); enabled in balanced for eBPF/kprobe profiling.";
    UPROBES                         = "Stripped in strict-hardened; enabled in balanced for userspace dynamic tracing.";
    FTRACE                          = "Stripped in strict-hardened; enabled in balanced for kernel function latency tracing.";
    FUNCTION_TRACER                 = "Stripped in strict-hardened; enabled in balanced alongside FTRACE.";
    STACK_TRACER                    = "Stripped to avoid runtime stack tracing overhead and symbol leakage.";
    KALLSYMS_ALL                    = "Stripped in strict-hardened to reduce kernel symbol exposure; enabled in balanced for profiling symbolization.";
    PROFILING                       = "Stripped in strict-hardened; enabled in balanced for perf/oprofile workflows.";
    KGDB                            = "Removes kernel remote debugger stub.";
    LKDTM                           = "Removes Linux Kernel Dump Test Module (deliberate crash/fault triggers).";

    # Hypervisor / Hardware / Radio / Media
    VIRTUALIZATION                  = "Enables hardware virtualization subsystem on the Host hypervisor.";
    KVM                             = "Provides Linux KVM hypervisor support for isolated Guest & App VMs.";
    KVM_INTEL                       = "Intel VT-x KVM hardware acceleration module.";
    KVM_AMD                         = "AMD-V KVM hardware acceleration module.";
    VHOST_VSOCK                     = "Kernel AF_VSOCK host transport backing Kikko's zero-network clipboard, URL, FIDO2, and waypipe relays.";
    VHOST_NET                       = "Kernel vhost-net acceleration for VM virtual NICs.";
    IOMMU_SUPPORT                   = "Enables hardware IOMMU DMA remapping protecting Host RAM from rogue PCIe devices.";
    INTEL_IOMMU                     = "Intel VT-d DMA isolation driver.";
    INTEL_IOMMU_DEFAULT_ON          = "Forces Intel VT-d DMA remapping on by default from early boot.";
    AMD_IOMMU                       = "AMD-Vi DMA isolation driver.";
    WLAN                            = "Wireless LAN subsystem (compiled out when system.enableWifi = false or system.airgap = true).";
    WIRELESS                        = "Generic wireless extensions stack (compiled out on wired-only / air-gapped Hosts).";
    CFG80211                        = "802.11 wireless configuration API (compiled out on wired-only / air-gapped Hosts).";
    MAC80211                        = "Software 802.11 MAC stack (compiled out on wired-only / air-gapped Hosts).";
    BT                              = "Bluetooth stack (stripped by default; re-enabled when system.disableBluetooth = false).";
    THUNDERBOLT                     = "Thunderbolt PCIe-tunneling DMA stack (stripped by default; re-enabled when system.disableThunderbolt = false).";
    USB4                            = "USB4 PCIe-tunneling DMA stack (stripped by default alongside THUNDERBOLT).";
    MEDIA_SUPPORT                   = "V4L2 webcam/capture subsystem (stripped in strict-hardened Host; enabled as module in balanced tier for USB webcams).";
    USB_VIDEO_CLASS                 = "USB UVC webcam driver (stripped in strict-hardened Host; enabled as module in balanced tier).";
    INTEL_MEI                       = "Strips Intel CSME Management Engine Interface driver from Host.";
    INTEL_MEI_ME                    = "Strips Intel MEI PCI transport driver from Host.";

    # Filesystems & Block Encryption
    BTRFS_FS                        = "Kikko default 100% in-tree Linux 6.18 copy-on-write checksummed root filesystem (subvolumes, simple quotas, early-boot Confidentiality Lockdown & Clang-KCFI ready).";
    BTRFS_FS_POSIX_ACL              = "Enables POSIX ACLs on Btrfs workspaces (required for per-VM UID isolation).";
    CRYPTO_XXHASH                   = "64-bit hardware-accelerated xxhash checksums for Btrfs data & metadata.";
    BCACHEFS_FS                     = "Optional copy-on-write checksummed root filesystem (option yes for in-tree <6.17 or out-of-tree kmod on 6.18+).";
    MD                              = "Enables kernel MD/closures support required by out-of-tree bcachefs.ko on Linux 6.18+.";
    BCACHE                          = "Selects promptless CONFIG_CLOSURES library symbols required by out-of-tree bcachefs.ko.";
    BLK_DEV_INTEGRITY               = "Selects CONFIG_CRC64 library symbols required by out-of-tree bcachefs.ko.";
    EXT4_FS                         = "Ext4 filesystem support (used for /boot on split GRUB and ext4 root profiles).";
    FS_ENCRYPTION                   = "Native Linux fscrypt directory-level encryption for ext4 roots.";
    XFS_FS                          = "XFS filesystem support with FICLONE reflinks for instant VM checkpoints.";
    BLK_DEV_DM                      = "Device-mapper core required for dm-crypt LUKS and LVM2.";
    DM_CRYPT                        = "Kernel dm-crypt target backing 4K-sector LUKS2 / LUKS1 disk encryption.";
    DM_SNAPSHOT                     = "Device-mapper snapshot target for LVM thin/snapshot volumes.";
    DM_THIN_PROVISIONING            = "Device-mapper dm-thin pool target for thin-provisioned LVM ai-vms storage.";
    TCG_TPM                         = "TPM 2.0 core driver enabled when storage.unlock.policy = \"cryptenroll\".";

    # Guest VirtIO & Capabilities
    HYPERVISOR_GUEST                = "Enables Linux paravirtualized guest support inside Kikko VMs.";
    KVM_GUEST                       = "Enables KVM paravirtualized clock, spinlocks, and hypercalls inside Guest VMs.";
    VIRTIO_PCI                      = "VirtIO PCI transport for QEMU/crosvm/cloud-hypervisor virtual devices.";
    VIRTIO_BLK                      = "VirtIO paravirtual block device driver for Guest VM root disks.";
    VIRTIO_NET                      = "VirtIO paravirtual network interface driver.";
    VIRTIO_VSOCKETS                 = "Guest-side AF_VSOCK transport for Kikko's host-guest brokers.";
    VIRTIO_FS                       = "VirtIO-FS shared store/workspace driver for hardlink-virtiofs, cloud-hypervisor, and crosvm Guests.";
    SQUASHFS                        = "Read-only compressed SquashFS driver for isolated Guest /nix/.ro-store images.";
    EROFS_FS                        = "High-throughput read-only EROFS driver for opt-in EROFS Guest /nix/.ro-store images.";
    OVERLAY_FS                      = "OverlayFS combining read-only Guest /nix/.ro-store with writable /nix/.rw-store.";
    CAN                             = "SocketCAN subsystem (stripped from default Guests; enabled as module in kernel-guest-can for domains.robotics).";
    CAN_VCAN                        = "Virtual CAN interface (vcan) for robotics simulation inside kernel-guest-can.";
    CAN_RAW                         = "Raw SocketCAN protocol for robotics VMs inside kernel-guest-can.";
    DRM                             = "Direct Rendering Manager (stripped from headless/waypipe Guests; enabled as module in kernel-guest-gpu for crosvm-gpu).";
    DRM_VIRTIO_GPU                  = "VirtIO-GPU KMS/3D driver for cross-domain Wayland App VMs (kernel-guest-gpu).";
    UDMABUF                         = "Userspace DMA-BUF zero-copy buffer sharing for crosvm-gpu App VMs.";
    USB_SUPPORT                     = "Physical USB host controller stack (stripped from Guest VMs; FIDO2 uses virtual uhid over AF_VSOCK).";
    UHID                            = "Userspace HID driver powering Kikko's mediated FIDO2/WebAuthn AF_VSOCK virtual security key inside Guests.";
    BLK_DEV_NVME                    = "Physical NVMe block driver (built into Host; stripped from VirtIO-only Guest VMs).";
    FIREWIRE                        = "High-risk physical DMA bus stripped at compile time across all hardened profiles.";
  };

  /**
    Convert a `lib.kernel` structured Kconfig value (`yes`, `no`, `module`,
    `option yes`, or `lib.mkForce ...`) into a canonical short string (`"y"`,
    `"m"`, `"n"`, `"opt-y"`, `"opt-m"`, `"opt-n"`).

    # Type

    ```nix
    serializeKconfigValue :: Any -> String
    ```
  */
  serializeKconfigValue = raw:
    let
      unwrapped =
        if builtins.isAttrs raw && (raw._type or null) == "override" then
          raw.content
        else
          raw;
      tristate =
        if builtins.isAttrs unwrapped && (unwrapped ? tristate) then
          unwrapped.tristate
        else if builtins.isAttrs unwrapped && (unwrapped ? freeform) then
          unwrapped.freeform
        else if builtins.isString unwrapped then
          unwrapped
        else
          toString unwrapped;
      isOpt = builtins.isAttrs unwrapped && (unwrapped.optional or false);
    in
    if tristate == null then null
    else if isOpt then "opt-${tristate}"
    else tristate;

  /**
    Serialize a structured `lib.kernel` Kconfig attribute set into a flat
    JSON-safe `{ <SYMBOL> = "y" | "m" | "n" | "opt-y"; }` attribute set
    (filtering out internal `lib.kernel.unset` entries).

    # Type

    ```nix
    serializeKconfig :: AttrSet -> AttrSet
    ```
  */
  serializeKconfig = cfg:
    lib.filterAttrs (_: v: v != null) (lib.mapAttrs (_: serializeKconfigValue) cfg);

  /**
    Compute a deterministic, sorted algorithmic diff between two structured or
    serialized Kconfig attribute sets (`fromCfg` -> `toCfg`), attaching concise
    technical pitches from `optionPitches` to every added, removed, or changed symbol.

    # Type

    ```nix
    diffKconfigs :: AttrSet -> AttrSet -> {
      added :: [AttrSet],
      removed :: [AttrSet],
      changed :: [AttrSet],
      unchangedCount :: Int,
    }
    ```
  */
  diffKconfigs = fromCfg: toCfg:
    let
      a = serializeKconfig fromCfg;
      b = serializeKconfig toCfg;
      allKeys = builtins.sort builtins.lessThan (lib.unique ((builtins.attrNames a) ++ (builtins.attrNames b)));
      pitchFor = k: optionPitches.${k} or "Kernel compile-time Kconfig toggle (`CONFIG_${k}`).";
      added = builtins.concatMap (k:
        if !(a ? ${k}) && (b ? ${k}) then
          [ { symbol = k; from = null; to = b.${k}; pitch = pitchFor k; } ]
        else []
      ) allKeys;
      removed = builtins.concatMap (k:
        if (a ? ${k}) && !(b ? ${k}) then
          [ { symbol = k; from = a.${k}; to = null; pitch = pitchFor k; } ]
        else []
      ) allKeys;
      changed = builtins.concatMap (k:
        if (a ? ${k}) && (b ? ${k}) && a.${k} != b.${k} then
          [ { symbol = k; from = a.${k}; to = b.${k}; pitch = pitchFor k; } ]
        else []
      ) allKeys;
      unchangedCount = (builtins.length allKeys) - (builtins.length added) - (builtins.length removed) - (builtins.length changed);
    in
    {
      inherit added removed changed unchangedCount;
    };

  /**
    Pinned upstream `anthraxx/linux-hardened` patchset catalog keyed by exact
    mainline Linux LTS version string (`pkgs.linuxPackages_6_18.kernel.version`).

    Upstream Nixpkgs removed `linuxPackages_hardened` on 2026-03-18, while
    `anthraxx/linux-hardened` remains actively maintained on 6.18 LTS. Pinning
    the exact unified patch by SRI SHA-256 hash lets Kikko apply all ~54 out-of-tree
    `linux-hardened` source mitigations (`SLAB_CANARY`, constructor-slab zeroing,
    `SLAB_SANITIZE_VERIFY`, `PAGE_SANITIZE_VERIFY`, `__ro_after_init` on
    `softirq_vec`/`kmem_cache`/PTE masks, PaX CR4 shadow check, stack/brk/argv ASLR,
    `perf_event_paranoid=3`, `unprivileged_userns_clone`, `deny_new_usb`,
    `OVERLAY_FS_UNPRIVILEGED=n`, `TCP_SIMULT_CONNECT_DEFAULT_ON=n`) cleanly atop
    Nixpkgs' `linux_6_18`, while failing closed with an actionable message if a
    `nixpkgs` bump advances past the pinned point release (with `host.enableHardenedPatchset = false`
    available as an explicit escape hatch).

    # Type

    ```nix
    hardenedPatchCatalog :: AttrSet
    ```
  */
  hardenedPatchCatalog = {
    "6.18.63" = {
      name        = "linux-hardened-v6.18.63-hardened1";
      tag         = "v6.18.63-hardened1";
      extraSuffix = "-hardened1";
      url         = "https://github.com/anthraxx/linux-hardened/releases/download/v6.18.63-hardened1/linux-hardened-v6.18.63-hardened1.patch";
      sigUrl      = "https://github.com/anthraxx/linux-hardened/releases/download/v6.18.63-hardened1/linux-hardened-v6.18.63-hardened1.patch.sig";
      hash        = "sha256-BvZ1Q4TNkaMqsxM3aHVDMDWOVDJeVilSO+uHLhMzgUQ=";
    };
  };

  /**
    Resolve the pinned `anthraxx/linux-hardened` patch entry and `fetchurl`
    derivation for a given base Linux version string (`"6.18.63"`), or `null`
    when no exact version match is pinned in `hardenedPatchCatalog`.

    # Type

    ```nix
    resolveHardenedPatch :: AttrSet -> String -> (AttrSet | null)
    ```
  */
  resolveHardenedPatch = pkgs: baseVer:
    if hardenedPatchCatalog ? ${baseVer} then
      let
        meta = hardenedPatchCatalog.${baseVer};
      in
      meta // {
        patch = pkgs.fetchurl {
          inherit (meta) url hash;
        };
      }
    else
      null;

  /**
    Resolve the base Linux 6.18 LTS kernel package set from `pkgs`.

    Note: Upstream Nixpkgs removed `linuxPackages_hardened` and all `linux_*_hardened`
    patchset derivations on 2026-03-18 due to lack of maintenance (they now evaluate to
    `throw`). This resolver still probes `linux_6_18_hardened` first via `tryEval` in
    case an overlay supplies a pre-patched 6.18 LTS kernel, and otherwise resolves to
    `pkgs.linuxPackages_6_18` (`6.18.63`), onto which `mkWhittledHardenedLtsPackagesEx`
    applies Kikko's pinned `anthraxx/linux-hardened` patchset (`v6.18.63-hardened1`)
    and PlagueOS/KSPP `structuredExtraConfig` whittling.

    Shared between `modules/kernel/default.nix` and `flake.nix` so published
    `packages.x86_64-linux.kernel-*` derivations match workstation builds 1:1.

    # Type

    ```nix
    resolveBaseHardenedLtsPackages :: AttrSet -> AttrSet
    ```
  */
  resolveBaseHardenedLtsPackages = pkgs:
    let
      kPkgs = if pkgs ? linuxKernel then tryAttr pkgs.linuxKernel "packages" else null;
      c0    = if kPkgs != null then tryAttr kPkgs "linux_6_18_hardened" else null;
      c618  = tryAttr pkgs "linuxPackages_6_18";
      c1    = if kPkgs != null then tryAttr kPkgs "linux_6_12_hardened" else null;
      c2    = tryAttr pkgs "linuxPackages_6_12_hardened";
      c3    = tryAttr pkgs "linuxPackages_hardened";
    in
    if c0 != null then c0
    else if c618 != null then c618
    else if c1 != null then c1
    else if c2 != null then c2
    else if c3 != null then c3
    else pkgs.linuxPackages_6_12;

  /**
    Construct a `linuxPackagesFor` set atop `resolveBaseHardenedLtsPackages pkgs`
    with explicit control over `toolchain` (`"gcc"` or `"clang-cfi"`),
    `enableHardenedPatchset` (default `true`: applies pinned `anthraxx/linux-hardened`
    patchset + `kconfig.linuxHardenedPatchKconfig` + `patchKconfigOverrides`, preserving
    existing `bridge_stp_helper`/`request_key_helper` patches and updating `version` &
    `modDirVersion` to `${baseVer}-hardened1`), and `structuredExtraConfig`.

    # Type

    ```nix
    mkWhittledHardenedLtsPackagesEx :: { pkgs :: AttrSet, toolchain ? String, structuredExtraConfig :: AttrSet, enableHardenedPatchset ? Bool, patchKconfigOverrides ? AttrSet, extraKernelPatches ? [ AttrSet ] } -> AttrSet
    ```
  */
  mkWhittledHardenedLtsPackagesEx =
    { pkgs
    , toolchain ? "gcc"
    , structuredExtraConfig
    , enableHardenedPatchset ? true
    , patchKconfigOverrides ? {}
    , extraKernelPatches ? []
    }:
    let
      basePkgs        = resolveBaseHardenedLtsPackages pkgs;
      baseKernel      = basePkgs.kernel;
      baseVer         = baseKernel.version or "";
      baseModDirVer   = baseKernel.modDirVersion or baseVer;
      alreadyHardened = (builtins.match ".*-hardened.*" baseVer) != null;
      applyPatchset   = enableHardenedPatchset && !alreadyHardened;
      lhEntry         = if applyPatchset then resolveHardenedPatch pkgs baseVer else null;
      _checkPatch     =
        if applyPatchset && lhEntry == null then
          throw "Kikko hardened-lts: no pinned anthraxx/linux-hardened patch found for Linux '${baseVer}' in lib/kernels.nix (hardenedPatchCatalog). Add the pinned v${baseVer}-hardened1 entry from https://github.com/anthraxx/linux-hardened/releases, or set host.enableHardenedPatchset = false temporarily."
        else
          true;
      useClangCfi = toolchain == "clang-cfi";
      patchCfg    =
        if enableHardenedPatchset then
          kconfig.linuxHardenedPatchKconfig // patchKconfigOverrides
        else
          {};
      mergedCfg   =
        structuredExtraConfig
        // patchCfg
        // lib.optionalAttrs useClangCfi kconfig.clangCfiKconfig;
      llvmStdenv  =
        let
          llvmCc = pkgs.llvmPackages.clang.override { bintools = pkgs.llvmPackages.bintools; };
        in
        pkgs.stdenvAdapters.overrideCC pkgs.llvmPackages.stdenv llvmCc;
      addedPatches =
        lib.optional applyPatchset { inherit (lhEntry) name patch; }
        ++ extraKernelPatches;
      whittledKernel = builtins.seq _checkPatch (baseKernel.override (
        {
          structuredExtraConfig = lib.mapAttrs (
            _: v:
              if builtins.isAttrs v && (v._type or null) == "override" then v else lib.mkForce v
          ) mergedCfg;
          ignoreConfigErrors = false;
        }
        // lib.optionalAttrs (addedPatches != []) {
          kernelPatches = (baseKernel.kernelPatches or []) ++ addedPatches;
        }
        // lib.optionalAttrs applyPatchset {
          argsOverride = {
            version       = "${baseVer}${lhEntry.extraSuffix}";
            modDirVersion = "${baseModDirVer}${lhEntry.extraSuffix}";
          };
        }
        // lib.optionalAttrs useClangCfi {
          stdenv         = llvmStdenv;
          extraMakeFlags = [ "LLVM=1" "LLVM_IAS=1" ];
        }
      ));
    in
    pkgs.linuxPackagesFor whittledKernel;

  /**
    Construct a `linuxPackagesFor` set atop `resolveBaseHardenedLtsPackages pkgs`
    overridden with the given `structuredExtraConfig` Kconfig attribute set,
    pinned `anthraxx/linux-hardened` patchset, and compiler toolchain (`"gcc"`
    default, or `"clang-cfi"` for LLVM Clang + LLD + ThinLTO + `CONFIG_CFI_CLANG` KCFI).

    # Type

    ```nix
    mkWhittledHardenedLtsPackagesWithToolchain :: AttrSet -> String -> AttrSet -> AttrSet
    ```
  */
  mkWhittledHardenedLtsPackagesWithToolchain = pkgs: toolchain: structuredExtraConfig:
    mkWhittledHardenedLtsPackagesEx {
      inherit pkgs toolchain structuredExtraConfig;
    };

  /**
    Construct a `linuxPackagesFor` set atop `resolveBaseHardenedLtsPackages pkgs`
    overridden with the given `structuredExtraConfig` Kconfig attribute set
    using the default GCC kernel toolchain (`mkWhittledHardenedLtsPackagesWithToolchain pkgs "gcc"`).

    # Type

    ```nix
    mkWhittledHardenedLtsPackages :: AttrSet -> AttrSet -> AttrSet
    ```
  */
  mkWhittledHardenedLtsPackages = pkgs:
    mkWhittledHardenedLtsPackagesWithToolchain pkgs "gcc";

  /**
    Kikko Host Kconfig tier catalog (`strict-hardened`, `balanced`, `stock-6.18`)
    consumed by `kikko-kernel recommend` and `kikko-kernel diff`.

    # Type

    ```nix
    hostTierCatalog :: AttrSet
    ```
  */
  hostTierCatalog = {
    strict-hardened = {
      id             = "strict-hardened";
      hostKernelValue = "hardened-lts";
      title          = "Strict Hardened (Linux 6.18.63 LTS + anthraxx/linux-hardened + PlagueOS/KSPP Whittling — Kikko Default)";
      summary        = "Applies Kikko's pinned upstream anthraxx/linux-hardened patchset (v6.18.63-hardened1: SLAB_CANARY, constructor-slab zeroing, SLAB/PAGE_SANITIZE_VERIFY, __ro_after_init hardening, PaX CR4 shadow check, stack/brk/argv ASLR, perf_event_paranoid=3, OVERLAY_FS_UNPRIVILEGED=n, deny_new_usb) atop Linux 6.18 LTS alongside PlagueOS/KSPP compile-time driver/subsystem whittling and early Confidentiality Lockdown.";
      cacheNote      = "Phase-1 & Stage-2a automatically use stock 6.18 from cache.nixos.org; final workstation substitutes this kernel from a self-hosted cache (`kikko-kernel publish-matrix`) or compiles once locally on NVMe.";
      kconfig        = serializeKconfig (kconfig.hostHardenedKconfig // kconfig.linuxHardenedPatchKconfig);
    };
    balanced = {
      id             = "balanced";
      hostKernelValue = "balanced";
      title          = "Balanced Hardened (linux-hardened + KSPP + Integrity Lockdown + Tracing/Profiling & USB Webcams)";
      summary        = "Keeps anthraxx/linux-hardened SLUB/page/ASLR/integrity mitigations, integrity lockdown, and legacy protocol/FS/DMA stripping while retaining debugfs, ftrace, kprobes, perf profiling, Magic SysRq, and UVC webcams.";
      cacheNote      = "Custom compiled once (select `host.kernel = \"balanced\"` in `kikko.nix` or pre-build `packages.x86_64-linux.kernel-host-balanced-btrfs`).";
      kconfig        = serializeKconfig (kconfig.balancedHostKconfig // kconfig.linuxHardenedPatchKconfig // kconfig.linuxHardenedPatchBalancedOverrides);
    };
    stock-6-18 = {
      id             = "stock-6.18";
      hostKernelValue = "6.18";
      title          = "Stock Nixpkgs Linux 6.18 LTS (100% cache.nixos.org Hit — Zero Local Kernel Compile)";
      summary        = "Unmodified upstream Nixpkgs Linux 6.18 LTS kernel relying on Kikko's runtime sysctls and modprobe blacklists (no custom kernel compilation; note upstream Nixpkgs 6.18 disables CONFIG_SECURITY_LOCKDOWN_LSM — choose hardened-lts or balanced for Lockdown LSM).";
      cacheNote      = "Pre-cached on https://cache.nixos.org (fastest bootstrap when no custom kernel binary cache is available).";
      kconfig        = {};
    };
  };

  /**
    Canonical "average-case" `packages.x86_64-linux.kernel-*` binary-cache matrix
    definitions exported lazily by `flake.nix` and buildable by both end users
    and Kikko project CI via `kikko-kernel publish-matrix`.

    # Type

    ```nix
    kernelMatrixSpecs :: AttrSet
    ```
  */
  kernelMatrixSpecs = {
    kernel-host-btrfs = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "btrfs";
      lvm         = false;
      enableWifi  = true;
      description = "Host strict-hardened LTS kernel for default in-tree Btrfs + 4K LUKS2 + Wi-Fi workstations (early-boot Confidentiality Lockdown)";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "btrfs";
        enableWifi = true;
      };
      extraKmods  = [];
    };
    kernel-host-btrfs-nowifi = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "btrfs";
      lvm         = false;
      enableWifi  = false;
      description = "Host strict-hardened LTS kernel for wired-only / air-gapped Btrfs (Wi-Fi radio stack compiled out)";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "btrfs";
        enableWifi = false;
      };
      extraKmods  = [];
    };
    kernel-host-balanced-btrfs = {
      role        = "host";
      tier        = "balanced";
      filesystem  = "btrfs";
      lvm         = false;
      enableWifi  = true;
      description = "Host balanced KSPP LTS kernel for default in-tree Btrfs (retains debugfs/ftrace/kprobes/perf/webcams)";
      kconfigAttr = kconfig.mkHostBalancedKconfig {
        filesystem = "btrfs";
        enableWifi = true;
      };
      extraKmods  = [];
    };
    kernel-host-bcachefs = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "bcachefs";
      lvm         = false;
      enableWifi  = true;
      description = "Host strict-hardened LTS kernel for opt-in bcachefs + 4K LUKS2 + Wi-Fi workstations";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "bcachefs";
        enableWifi = true;
      };
      extraKmods  = [ "bcachefs" ];
    };
    kernel-host-bcachefs-nowifi = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "bcachefs";
      lvm         = false;
      enableWifi  = false;
      description = "Host strict-hardened LTS kernel for wired-only / air-gapped bcachefs (Wi-Fi radio stack compiled out)";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "bcachefs";
        enableWifi = false;
      };
      extraKmods  = [ "bcachefs" ];
    };
    kernel-host-ext4 = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "ext4";
      lvm         = false;
      enableWifi  = true;
      description = "Host strict-hardened LTS kernel for Ext4 + LUKS2 (+ fscrypt) workstations";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "ext4";
        enableWifi = true;
      };
      extraKmods  = [];
    };
    kernel-host-ext4-lvm = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "ext4";
      lvm         = true;
      enableWifi  = true;
      description = "Host strict-hardened LTS kernel for Ext4 + LVM2 (+ dm-thin) workstations";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "ext4";
        lvm        = { enable = true; thinPool = true; };
        enableWifi = true;
      };
      extraKmods  = [];
    };
    kernel-host-xfs = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "xfs";
      lvm         = false;
      enableWifi  = true;
      description = "Host strict-hardened LTS kernel for XFS + LUKS2 workstations";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "xfs";
        enableWifi = true;
      };
      extraKmods  = [];
    };
    kernel-host-xfs-lvm = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "xfs";
      lvm         = true;
      enableWifi  = true;
      description = "Host strict-hardened LTS kernel for XFS + LVM2 (+ dm-thin) workstations";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "xfs";
        lvm        = { enable = true; thinPool = true; };
        enableWifi = true;
      };
      extraKmods  = [];
    };
    kernel-host-zfs = {
      role        = "host";
      tier        = "strict-hardened";
      filesystem  = "zfs";
      lvm         = false;
      enableWifi  = true;
      description = "Host OpenZFS-compatible LTS kernel (falls back cleanly to stock 6.18 LTS if nixpkgs marks ZFS broken on hardened)";
      kconfigAttr = kconfig.mkHostHardenedKconfig {
        filesystem = "zfs";
        enableWifi = true;
      };
      extraKmods  = [ "zfs" ];
      zfsFallback = true;
    };
    kernel-host-balanced-bcachefs = {
      role        = "host";
      tier        = "balanced";
      filesystem  = "bcachefs";
      lvm         = false;
      enableWifi  = true;
      description = "Host balanced KSPP LTS kernel for bcachefs (retains debugfs/ftrace/kprobes/perf/webcams)";
      kconfigAttr = kconfig.mkHostBalancedKconfig {
        filesystem = "bcachefs";
        enableWifi = true;
      };
      extraKmods  = [ "bcachefs" ];
    };
    kernel-guest = {
      role        = "guest";
      tier        = "strict-hardened";
      filesystem  = "ext4";
      lvm         = false;
      enableWifi  = false;
      description = "Guest App VM whittled VirtIO-only strict-hardened LTS kernel (zero physical GPU/USB/radio/NVMe drivers)";
      kconfigAttr = kconfig.guestVirtioHardenedKconfig;
      extraKmods  = [];
    };
    kernel-guest-dev-fast = {
      role        = "guest-dev-fast";
      tier        = "dev-fast";
      filesystem  = "ext4";
      lvm         = false;
      enableWifi  = false;
      description = "Guest Sandbox VM lean dev-fast VirtIO-only LTS kernel (KVM isolation + VirtIO-only + KASLR/W^X/SLAB_FREELIST_HARDENED without per-alloc/per-call tax)";
      kconfigAttr = kconfig.guestVirtioDevFastKconfig;
      extraKmods  = [];
    };
    kernel-guest-can = {
      role        = "guest-can";
      tier        = "strict-hardened";
      filesystem  = "ext4";
      lvm         = false;
      enableWifi  = false;
      description = "Guest VM whittled VirtIO + virtual SocketCAN (vcan/can_raw) kernel for domains.robotics / guests.omni";
      kconfigAttr = kconfig.guestVirtioCanHardenedKconfig;
      extraKmods  = [];
    };
    kernel-guest-gpu = {
      role        = "guest-gpu";
      tier        = "strict-hardened";
      filesystem  = "ext4";
      lvm         = false;
      enableWifi  = false;
      description = "Guest App VM whittled VirtIO-GPU + udmabuf kernel for gui.accel = \"crosvm-gpu\"";
      kconfigAttr = kconfig.guestVirtioGpuHardenedKconfig;
      extraKmods  = [];
    };
    kernel-guest-wine = {
      role        = "guest-wine";
      tier        = "strict-hardened";
      filesystem  = "ext4";
      lvm         = false;
      enableWifi  = false;
      description = "Guest VM whittled VirtIO + MODIFY_LDT_SYSCALL kernel for legacy Wine bottles (gui.windows.enable = true)";
      kconfigAttr = kconfig.mkGuestVirtioHardenedKconfig { enableWineLdt = true; };
      extraKmods  = [];
    };
    kernel-guest-can-wine = {
      role           = "guest-can-wine";
      tier           = "strict-hardened";
      filesystem     = "ext4";
      lvm            = false;
      enableWifi     = false;
      defaultPublish = false;
      description    = "Guest VM whittled VirtIO + SocketCAN + Wine LDT kernel (exact match for guests.omni / robotics + Windows Wine)";
      kconfigAttr    = kconfig.mkGuestVirtioHardenedKconfig { enableCan = true; enableWineLdt = true; };
      extraKmods     = [];
    };
    kernel-guest-can-gpu = {
      role           = "guest-can-gpu";
      tier           = "strict-hardened";
      filesystem     = "ext4";
      lvm            = false;
      enableWifi     = false;
      defaultPublish = false;
      description    = "Guest VM whittled VirtIO + SocketCAN + VirtIO-GPU kernel (domains.robotics + gui.accel = \"crosvm-gpu\")";
      kconfigAttr    = kconfig.mkGuestVirtioHardenedKconfig { enableCan = true; enableGpu = true; };
      extraKmods     = [];
    };
    kernel-guest-gpu-wine = {
      role           = "guest-gpu-wine";
      tier           = "strict-hardened";
      filesystem     = "ext4";
      lvm            = false;
      enableWifi     = false;
      defaultPublish = false;
      description    = "Guest VM whittled VirtIO + VirtIO-GPU + Wine LDT kernel (gui.accel = \"crosvm-gpu\" + gui.windows.enable = true)";
      kconfigAttr    = kconfig.mkGuestVirtioHardenedKconfig { enableGpu = true; enableWineLdt = true; };
      extraKmods     = [];
    };
    kernel-guest-can-gpu-wine = {
      role           = "guest-can-gpu-wine";
      tier           = "strict-hardened";
      filesystem     = "ext4";
      lvm            = false;
      enableWifi     = false;
      defaultPublish = false;
      description    = "Guest VM whittled VirtIO + SocketCAN + VirtIO-GPU + Wine LDT kernel (all 3 Guest capability bits enabled)";
      kconfigAttr    = kconfig.mkGuestVirtioHardenedKconfig { enableCan = true; enableGpu = true; enableWineLdt = true; };
      extraKmods     = [];
    };
    kernel-guest-re-hardware = {
      role           = "guest-re-hardware";
      tier           = "re-hardware";
      filesystem     = "ext4";
      lvm            = false;
      enableWifi     = false;
      defaultPublish = false;
      description    = "Opt-in Guest VM hardware hacking & RE kernel (USB xHCI/serial, Ethernet, mac80211, CAN, kprobes, ftrace, debugfs, userfaultfd, lockdown=none)";
      kconfigAttr    = kconfig.guestReHardwareKconfig;
      extraKmods     = [];
    };
  };

  /**
    JSON-safe metadata catalog for every `packages.x86_64-linux.kernel-*` entry,
    including serialized Kconfigs for algorithmic `kikko-kernel diff` lookups.

    # Type

    ```nix
    kernelMatrixMetadata :: AttrSet
    ```
  */
  kernelMatrixMetadata = lib.mapAttrs (name: spec: {
    inherit name;
    inherit (spec) role tier filesystem lvm enableWifi description extraKmods;
    defaultPublish = spec.defaultPublish or true;
    kconfig = serializeKconfig spec.kconfigAttr;
  }) kernelMatrixSpecs;

  /**
    Build lazy `linuxPackages` sets for every entry in `kernelMatrixSpecs` against `pkgs`.

    # Type

    ```nix
    mkKernelMatrixPackageSets :: AttrSet -> AttrSet
    ```
  */
  mkKernelMatrixPackageSets = pkgs:
    let
      zfsKmodAttr =
        let z = tryAttr pkgs "zfs"; in
        if builtins.isAttrs z && builtins.isString (z.kernelModuleAttribute or null) then
          z.kernelModuleAttribute
        else
          "zfs_2_4";
    in
    lib.mapAttrs (_name: spec:
      let
        patchOverrides =
          if spec.tier == "balanced" then kconfig.linuxHardenedPatchBalancedOverrides
          else if spec.tier == "dev-fast" then kconfig.linuxHardenedPatchGuestDevFastOverrides
          else if spec.tier == "re-hardware" then kconfig.linuxHardenedPatchGuestReHardwareOverrides
          else if lib.hasPrefix "guest" spec.role then kconfig.linuxHardenedPatchGuestStrictOverrides
          else {};
        rawSet = mkWhittledHardenedLtsPackagesEx {
          inherit pkgs;
          structuredExtraConfig  = spec.kconfigAttr;
          enableHardenedPatchset = true;
          patchKconfigOverrides  = patchOverrides;
        };
        zfsCand =
          if (spec.zfsFallback or false) then
            let c1 = tryAttr rawSet zfsKmodAttr; in
            if c1 != null then c1 else tryAttr rawSet "zfs"
          else
            null;
        needsZfsFallback =
          (spec.zfsFallback or false)
          && (zfsCand == null || ((zfsCand.meta or {}).broken or false));
      in
      if needsZfsFallback then
        (pkgs.linuxPackages_6_18 or pkgs.linuxPackages_6_12)
      else
        rawSet
    ) kernelMatrixSpecs;

  /**
    Construct lazy top-level `packages.x86_64-linux.kernel-*` kernel derivations
    from `pkgs` (exact `kPkgs.kernel` derivations guaranteeing byte-identical
    `.drvPath` cache hits with `nixosConfigurations.workstation`).

    # Type

    ```nix
    mkKernelMatrixPackages :: AttrSet -> AttrSet
    ```
  */
  mkKernelMatrixPackages = pkgs:
    lib.mapAttrs (_name: kPkgs: kPkgs.kernel) (mkKernelMatrixPackageSets pkgs);

  /**
    Construct lazy cache-bundle derivations (`packages.x86_64-linux.kernel-bundle-*`
    or `lib.kernels.mkKernelMatrixBundles pkgs`) grouping each matrix kernel with its
    matching out-of-tree kernel modules (`bcachefs.ko` / `zfs.ko`) so a single
    `nix copy` caches both the kernel image and out-of-tree rootfs drivers.

    # Type

    ```nix
    mkKernelMatrixBundles :: AttrSet -> AttrSet
    ```
  */
  mkKernelMatrixBundles = pkgs:
    let
      sets = mkKernelMatrixPackageSets pkgs;
      zfsKmodAttr =
        let z = tryAttr pkgs "zfs"; in
        if builtins.isAttrs z && builtins.isString (z.kernelModuleAttribute or null) then
          z.kernelModuleAttribute
        else
          "zfs_2_4";
    in
    lib.mapAttrs (name: spec:
      let
        kPkgs = sets.${name};
        kmodPaths = builtins.concatMap (m:
          let
            attrName = if m == "zfs" then zfsKmodAttr else m;
            c1 = tryAttr kPkgs attrName;
            cand = if c1 != null then c1 else (if m == "zfs" then tryAttr kPkgs "zfs" else null);
          in
          if cand != null && !((cand.meta or {}).broken or false) then [ cand ] else []
        ) (spec.extraKmods or []);
      in
      pkgs.runCommand "kikko-${name}-bundle" {} ''
        mkdir -p "$out"
        ln -s "${kPkgs.kernel}" "$out/kernel"
        ${lib.concatImapStringsSep "\n" (idx: mod: ''
          ln -s "${mod}" "$out/kmod-${toString idx}"
        '') kmodPaths}
      ''
    ) kernelMatrixSpecs;

  /**
    Inspect a normalized `kikkoVars` record (as constructed from `kikko.nix`) and
    emit a JSON-serializable recommendation report for `kikko-kernel recommend`,
    identifying exact Host & Guest kernel targets, tier options, Kconfig diffs,
    and per-option technical pitches.

    # Type

    ```nix
    recommendForConfig :: AttrSet -> AttrSet
    ```

    # Inputs

    `kikkoVars`
    : Normalized Kikko Single Source of Truth configuration set.
  */
  recommendForConfig = kikkoVars:
    let
      sp             = kikkoVars.storagePlan or {};
      fs             = sp.filesystem or (kikkoVars.filesystem or "btrfs");
      lvmEnable      = (sp.lvm or {}).enable or false;
      lvmThin        = (sp.lvm or {}).thinPool or false;
      hasLuks        = (sp.encryption or {}).hasLuks or true;
      hasGrubLuks    = (sp.boot or {}).hasGrubLuks or true;
      isUnified      = (sp.boot or {}).isUnified or false;
      isLimine       = (sp.boot or {}).isLimine or false;
      usesCryptenroll = (sp.unlock or {}).usesCryptenroll or false;
      airgap         = kikkoVars.airgap or false;
      enableWifi     = (kikkoVars.enableWifi or true) && !airgap;
      disableBt      = kikkoVars.disableBluetooth or true;
      disableTb      = kikkoVars.disableThunderbolt or false;
      hostCfg        = kikkoVars.host or {};
      hostKernelSpec = hostCfg.kernel or "hardened-lts";
      hostPatches    = hostCfg.kernelPatches or [];
      enableWebcam     = hostCfg.enableWebcam or false;
      enableIntelMei   = hostCfg.enableIntelMei or false;
      enableKernelRust = hostCfg.enableKernelRust or false;
      enableHardenedPatchset = hostCfg.enableHardenedPatchset or true;
      sysrqMask        = kikkoVars.sysrqMask or 0;
      hostHasNvidiaOutOfTree =
        builtins.elem ((hostCfg.gpu or {}).driver or "auto") [ "nvidia" "nvidia-open" ];
      hasOutOfTreeKmods =
        fs == "bcachefs"
        || fs == "zfs"
        || hostHasNvidiaOutOfTree;
      hasVfioPassthrough = lib.any
        (v: ((v.hardware or {}).vfioPci or []) != [])
        ((kikkoVars.normalizedVms or []) ++ (kikkoVars.normalizedAppVms or []));

      isBalancedSpec = hostKernelSpec == "balanced" || hostKernelSpec == "hardened-balanced";
      isStrictSpec   = hostKernelSpec == null || hostKernelSpec == "hardened-lts" || hostKernelSpec == "hardened-lts-host" || hostKernelSpec == "default";
      isStockSpec    = builtins.elem hostKernelSpec [ "6.18" "lts" "6.12" "latest" "mainline" "zen" "xanmod" "rt" ];

      # Determine whether Host Kconfig matches one of the canonical matrix targets 1:1
      hasCustomHostFlags =
        (!disableBt)
        || disableTb
        || enableWebcam
        || enableIntelMei
        || enableKernelRust
        || hasVfioPassthrough
        || (hostHasNvidiaOutOfTree && fs != "bcachefs" && fs != "zfs")
        || (sysrqMask != 0)
        || ((hostCfg.kernelToolchain or "gcc") != "gcc")
        || (!enableHardenedPatchset)
        || usesCryptenroll
        || (hostPatches != [])
        || (!hasLuks)
        || (!hasGrubLuks && !isLimine)
        || isUnified
        || isLimine
        || (lvmEnable && !lvmThin);

      matchedHostMatrixTarget =
        if isStockSpec || hasCustomHostFlags then
          null
        else if isBalancedSpec && fs == "btrfs" && enableWifi then
          "kernel-host-balanced-btrfs"
        else if isBalancedSpec && fs == "bcachefs" && enableWifi then
          "kernel-host-balanced-bcachefs"
        else if !isStrictSpec then
          null
        else if fs == "btrfs" && enableWifi then
          "kernel-host-btrfs"
        else if fs == "btrfs" && !enableWifi then
          "kernel-host-btrfs-nowifi"
        else if fs == "bcachefs" && enableWifi then
          "kernel-host-bcachefs"
        else if fs == "bcachefs" && !enableWifi then
          "kernel-host-bcachefs-nowifi"
        else if fs == "ext4" && !lvmEnable && enableWifi then
          "kernel-host-ext4"
        else if fs == "ext4" && lvmEnable && lvmThin && enableWifi then
          "kernel-host-ext4-lvm"
        else if fs == "xfs" && !lvmEnable && enableWifi then
          "kernel-host-xfs"
        else if fs == "xfs" && lvmEnable && lvmThin && enableWifi then
          "kernel-host-xfs-lvm"
        else if fs == "zfs" && enableWifi then
          "kernel-host-zfs"
        else
          null;

      hostKconfigInput = (sp // {
        disableBluetooth   = disableBt;
        disableThunderbolt = disableTb;
        inherit
          enableWifi
          enableWebcam
          enableIntelMei
          enableKernelRust
          hasVfioPassthrough
          sysrqMask
          hasOutOfTreeKmods;
      });
      activeHostKconfig =
        (if isBalancedSpec then kconfig.mkHostBalancedKconfig hostKconfigInput
         else kconfig.mkHostHardenedKconfig hostKconfigInput)
        // lib.optionalAttrs ((hostCfg.kernelToolchain or "gcc") == "clang-cfi") kconfig.clangCfiKconfig;

      sandboxVms = kikkoVars.normalizedVms or [];
      appVmsList = kikkoVars.normalizedAppVms or [];
      classifyGuestVm = isApp: vm:
        let
          ks = vm.kernel or "hardened-lts";
          vmPatches = vm.kernelPatches or [];
          can = (vm.domains or {}).robotics or false;
          gpu = ((vm.gui or {}).accel or "waypipe") == "crosvm-gpu";
          wineLdt = ((vm.gui or {}).windows or {}).enable or false;
          strictGuest = isApp || (vm.strictGuestKernel or false);
          isFunc = builtins.isFunction ks;
          isReHardware = !isFunc && (ks == "re-hardware" || ks == "hardened-lts-guest-re-hardware");
          usesWhittled = !isFunc && (ks == null || ks == "hardened-lts" || ks == "default");
          isStockGuest = !isFunc && builtins.elem ks [ "6.18" "lts" "6.12" "latest" "mainline" "zen" "xanmod" "rt" "hardened" "linux-hardened" ];
          hasPatches = vmPatches != [];
          matrixTarget =
            if hasPatches then null
            else if isReHardware then "kernel-guest-re-hardware"
            else if !usesWhittled then null
            else if !strictGuest && !can && !gpu && !wineLdt then "kernel-guest-dev-fast"
            else if !strictGuest then null
            else if !can && !gpu && !wineLdt then "kernel-guest"
            else if can && !gpu && !wineLdt then "kernel-guest-can"
            else if !can && gpu && !wineLdt then "kernel-guest-gpu"
            else if !can && !gpu && wineLdt then "kernel-guest-wine"
            else if can && !gpu && wineLdt then "kernel-guest-can-wine"
            else if can && gpu && !wineLdt then "kernel-guest-can-gpu"
            else if !can && gpu && wineLdt then "kernel-guest-gpu-wine"
            else "kernel-guest-can-gpu-wine";
          needsExactBuild = hasPatches || isFunc || (usesWhittled && matrixTarget == null) || (!usesWhittled && !isReHardware && !isStockGuest);
          profileKey = vm.profileKey or "";
          exactFlakeRef =
            if needsExactBuild && profileKey != "" then
              if isApp then
                "nixosConfigurations.workstation.config.kikko.microvm.appVmProfiles.${profileKey}.guestConfig.boot.kernelPackages.kernel"
              else
                "nixosConfigurations.workstation.config.kikko.guest.uniqueVmProfiles.${profileKey}.guestConfig.boot.kernelPackages.kernel"
            else
              null;
        in
        {
          id = vm.appKey or vm.id;
          inherit isApp profileKey can gpu wineLdt hasPatches;
          kernelSpec = if isFunc then "custom-fn" else if ks == null then "hardened-lts" else toString ks;
          target = matrixTarget;
          inherit exactFlakeRef;
        };

      guestVmEntries = (map (classifyGuestVm false) sandboxVms) ++ (map (classifyGuestVm true) appVmsList);
      guestTargets = lib.unique (builtins.filter (t: t != null) (map (g: g.target) guestVmEntries));
      exactGuestFlakeRefs = lib.unique (builtins.filter (r: r != null) (map (g: g.exactFlakeRef) guestVmEntries));
      hasCustomGuest = exactGuestFlakeRefs != [];

      strictHostSer   = serializeKconfig (kconfig.mkHostHardenedKconfig hostKconfigInput);
      balancedHostSer = serializeKconfig (kconfig.mkHostBalancedKconfig hostKconfigInput);
      guestBaseSer    = serializeKconfig kconfig.guestVirtioHardenedKconfig;

      recommendedTargets =
        (lib.optional (matchedHostMatrixTarget != null) matchedHostMatrixTarget)
        ++ guestTargets;

      allowPrebuiltBinaries  = kikkoVars.allowPrebuiltBinaries or false;
      fallbackBinaryFriendly = ((kikkoVars.bootstrap or {}).fallbackBinaryFriendly or false) == true;
      hostMinimal            = hostCfg.minimal or false;
      allActiveVms           = sandboxVms ++ appVmsList;
      hasSandboxVms          = sandboxVms != [];
      anyHelixEnabled        = builtins.any (v: ((v.helix or {}).enable or false)) sandboxVms;
      anyCarpEnabled         = builtins.any (v: ((v.languages or {}).carp or false)) sandboxVms;
      hasPatchedPkgs =
        (!fallbackBinaryFriendly)
        && (
          ((hostCfg.packagePatches or {}) != {})
          || builtins.any (v: ((v.packagePatches or {}) != {})) allActiveVms
        );

      recommendedSourceTargets =
        lib.optional (!fallbackBinaryFriendly && anyHelixEnabled) "guest-source-bundle"
        ++ lib.optional (!allowPrebuiltBinaries && !fallbackBinaryFriendly && (hasSandboxVms || !hostMinimal)) "source-overlay-bundle"
        ++ lib.optional (!fallbackBinaryFriendly && anyCarpEnabled) "carp-source";
    in
    {
      schemaVersion = 1;
      host = {
        hostName        = kikkoVars.hostName or "kikko";
        filesystem      = fs;
        lvmEnable       = lvmEnable;
        lvmThin         = lvmThin;
        enableWifi      = enableWifi;
        airgap          = airgap;
        kernelSpec      = if hostKernelSpec == null then "hardened-lts" else toString hostKernelSpec;
        activeTier      = if isStockSpec then "stock-6.18" else if isBalancedSpec then "balanced" else "strict-hardened";
        matrixTarget    = matchedHostMatrixTarget;
        needsExactWorkstationBuild = (!isStockSpec) && (matchedHostMatrixTarget == null);
        activeKconfig   = if isStockSpec then {} else serializeKconfig activeHostKconfig;
      };
      guests = {
        vmCount         = builtins.length guestVmEntries;
        matrixTargets   = guestTargets;
        exactFlakeRefs  = exactGuestFlakeRefs;
        hasCustomGuest  = hasCustomGuest;
        vms             = guestVmEntries;
      };
      sourceBuilds = {
        allowPrebuiltBinaries  = allowPrebuiltBinaries;
        fallbackBinaryFriendly = fallbackBinaryFriendly;
        hasPatchedPackages     = hasPatchedPkgs;
        recommendedTargets     = recommendedSourceTargets;
        hasHeavySources        = recommendedSourceTargets != [] || hasPatchedPkgs;
      };
      recommendedTargets = recommendedTargets;
      tiers = [
        (hostTierCatalog.strict-hardened // { kconfig = strictHostSer; })
        (hostTierCatalog.balanced        // { kconfig = balancedHostSer; })
        hostTierCatalog.stock-6-18
      ];
      diffs = {
        strictToBalanced = diffKconfigs strictHostSer balancedHostSer;
        hostToGuest      = diffKconfigs strictHostSer guestBaseSer;
      };
      matrix = kernelMatrixMetadata;
      inherit optionPitches;
    };
in
{
  inherit
    optionPitches
    serializeKconfigValue
    serializeKconfig
    diffKconfigs
    hardenedPatchCatalog
    resolveHardenedPatch
    resolveBaseHardenedLtsPackages
    mkWhittledHardenedLtsPackagesEx
    mkWhittledHardenedLtsPackagesWithToolchain
    mkWhittledHardenedLtsPackages
    hostTierCatalog
    kernelMatrixSpecs
    kernelMatrixMetadata
    mkKernelMatrixPackageSets
    mkKernelMatrixPackages
    mkKernelMatrixBundles
    recommendForConfig;
}
