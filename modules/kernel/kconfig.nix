# modules/kernel/kconfig.nix
# =============================================================================
# PlagueOS & KSPP-Inspired Whittled Linux Kconfig (`hardened-lts`)
# =============================================================================
# Inspired by PlagueOS (https://0xacab.org/optout/plagueos), the Kernel Self
# Protection Project (KSPP), and grapheneos/linux-hardened:
#   1. `commonHardenedKconfig`      : Shared memory/slab/stack/lockdown hardening
#                                     + compile-time removal of debugfs, kprobes,
#                                     ftrace, kexec, and legacy network/FS modules
#                                     (IPv6 stays compiled in so `table inet` works
#                                     and `disableIpv6` switches purely at runtime).
#   2. `hostHardenedKconfig`        : Whittled Host hypervisor Kconfig (retains KVM,
#                                     vhost-vsock, dm-crypt/LUKS2, NVMe, DRM/KMS & Wi-Fi;
#                                     strips guest paravirt & legacy media/capture buses).
#   3. `guestVirtioHardenedKconfig` : Whittled `virtio`-only Guest VM Kconfig (strips all
#                                     physical GPU/DRM, sound, USB, Wi-Fi, Bluetooth,
#                                     NVMe, SATA/AHCI, and hardware sensor drivers).
# =============================================================================
/**
  PlagueOS, KSPP, and `linux-hardened` inspired structured Linux Kconfig
  attribute sets (`lib.kernel` values) for Kikko's whittled Host hypervisor and
  `virtio`-only Guest VM kernels (`hardened-lts`).

  # Type

  ```nix
  { lib :: AttrSet } -> {
    commonHardenedKconfig :: AttrSet,
    clangCfiKconfig :: AttrSet,
    mkHostHardenedKconfig :: AttrSet -> AttrSet,
    hostHardenedKconfig :: AttrSet,
    mkHostBalancedKconfig :: AttrSet -> AttrSet,
    balancedHostKconfig :: AttrSet,
    mkGuestVirtioHardenedKconfig :: AttrSet -> AttrSet,
    guestVirtioHardenedKconfig :: AttrSet,
    guestVirtioDevFastKconfig :: AttrSet,
    guestVirtioCanHardenedKconfig :: AttrSet,
    guestVirtioGpuHardenedKconfig :: AttrSet,
  }
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`lib.kernel.{yes,no,module,option}` and `lib.mkForce`).
*/
{ lib }:

let
  inherit (lib.kernel) yes no module option unset;

  # Unset Nixpkgs `common-config.nix` child symbols whose parent subsystem Kikko
  # intentionally strips so `generate-config.pl` succeeds cleanly with
  # `ignoreConfigErrors = false`.
  unsetAll = names: lib.genAttrs names (_: lib.mkForce unset);

  #############################################################################
  # 1. SHARED PLAGUEOS + KSPP BASELINE KCONFIG
  #############################################################################
  /**
    Shared PlagueOS and KSPP baseline structured Kconfig enforcing slab/page
    allocator hardening, stack/KASLR protections, Lockdown LSM (`MODULE_SIG = yes`
    selected by `SECURITY_LOCKDOWN_LSM` with `MODULE_SIG_FORCE = no` so out-of-tree
    Host modules load before `kikko-kernel-lockdown.service` latches lockdown),
    `RUST = option no` (omits `rustc`/`bindgen` from kernel builds), and
    compile-time removal of `debugfs`, `kprobes`, `ftrace`, `kexec`, legacy
    network protocols, obsolete filesystems, and high-risk DMA buses (`IPV6 = yes`
    is retained so `CONFIG_NF_TABLES_INET` / `table inet filter` remains functional
    while `disableIpv6 = true` disables IPv6 at runtime via `ipv6.disable=1`).

    # Type

    ```nix
    AttrSet
    ```
  */
  commonHardenedKconfig = {
    # --- Omit Rust-in-kernel toolchain (`rustc-unwrapped` / `rust-bindgen-unwrapped`) ---
    # `generic.nix` checks `settings.RUST.tristate == "y"`, so `option no` drops Rust
    # from kernel `nativeBuildInputs` without triggering `unused option: RUST` under
    # `ignoreConfigErrors = false` when `RUST_IS_AVAILABLE=n`.
    RUST                           = lib.mkForce (option no);

    # --- Slab & Page Allocator Hardening ---
    # Zero on free ONLY (prevents UAF/cold-boot infoleaks & ensures fresh allocations
    # are already zeroed without paying double-zeroing via INIT_ON_ALLOC + PAGE_POISONING).
    SLAB_MERGE_DEFAULT             = lib.mkForce no;
    SLAB_FREELIST_RANDOM           = yes;
    SLAB_FREELIST_HARDENED         = yes;
    SHUFFLE_PAGE_ALLOCATOR         = yes;
    INIT_ON_ALLOC_DEFAULT_ON       = lib.mkForce no;
    INIT_ON_FREE_DEFAULT_ON        = yes;
    PAGE_POISONING                 = lib.mkForce no;
    HARDENED_USERCOPY              = yes;
    FORTIFY_SOURCE                 = yes;
    ZERO_CALL_USED_REGS            = yes;

    # --- Stack, KASLR & Control-Flow Integrity ---
    STACKPROTECTOR                 = yes;
    STACKPROTECTOR_STRONG          = yes;
    VMAP_STACK                     = yes;
    RANDOMIZE_KSTACK_OFFSET        = yes;
    RANDOMIZE_KSTACK_OFFSET_DEFAULT = yes;
    STRICT_KERNEL_RWX              = yes;
    STRICT_MODULE_RWX              = yes;
    MITIGATION_PAGE_TABLE_ISOLATION = option yes;
    PAGE_TABLE_ISOLATION           = option yes;
    RANDOMIZE_BASE                 = yes;
    RANDOMIZE_MEMORY               = yes;
    LIST_HARDENED                  = yes;
    BUG_ON_DATA_CORRUPTION         = yes;
    X86_USER_SHADOW_STACK          = option yes;

    # --- Lockdown LSM & Syscall / Memory Attack-Surface Reduction ---
    # Note: In Linux 6.18+, `SECURITY_LOCKDOWN_LSM` unconditionally selects
    # `MODULE_SIG if MODULES` (`security/lockdown/Kconfig:4`). Keep `MODULE_SIG = yes`
    # and `MODULE_SIG_FORCE = no`; in-tree `.ko` modules are signed automatically
    # (`MODULE_SIG_ALL = y`), while Hosts with out-of-tree kmods (`bcachefs.ko`,
    # `zfs.ko`, `nvidia.ko`) use `LOCK_DOWN_KERNEL_FORCE_NONE = yes` and latch
    # confidentiality/integrity post-udev via `kikko-kernel-lockdown.service`.
    MODULE_SIG                     = yes;
    MODULE_SIG_ALL                 = yes;
    MODULE_SIG_SHA512              = yes;
    MODULE_SIG_FORCE               = lib.mkForce no;
    SECURITY                       = yes;
    SECURITY_YAMA                  = yes;
    SECURITY_LOCKDOWN_LSM          = yes;
    SECURITY_LOCKDOWN_LSM_EARLY    = yes;
    LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = yes;
    KEXEC                          = lib.mkForce no;
    KEXEC_FILE                     = lib.mkForce no;
    KEXEC_HANDOVER                 = lib.mkForce (option no);
    CRASH_DUMP                     = lib.mkForce (option no);
    PROC_VMCORE                    = lib.mkForce (option no);
    HIBERNATION                    = lib.mkForce no;
    DEVMEM                         = lib.mkForce no;
    DEVKMEM                        = lib.mkForce (option no);
    PROC_KCORE                     = lib.mkForce no;
    COMPAT_VDSO                    = lib.mkForce no;
    LEGACY_VSYSCALL_NONE           = yes;
    MODIFY_LDT_SYSCALL             = lib.mkForce no;
    USERFAULTFD                    = lib.mkForce no;
    LEGACY_PTYS                    = lib.mkForce no;
    MAGIC_SYSRQ                    = lib.mkForce no;
    ACPI_CUSTOM_METHOD             = lib.mkForce (option no);
    ACPI_TABLE_UPGRADE             = lib.mkForce no;

    # --- PlagueOS Debug / Tracing / Profiling Removal ---
    DEBUG_FS                       = lib.mkForce no;
    PM_DEBUG                       = lib.mkForce no;
    PM_ADVANCED_DEBUG              = lib.mkForce (option no);
    DYNAMIC_DEBUG                  = lib.mkForce no;
    DAMON                          = lib.mkForce no;
    MEM_ALLOC_PROFILING            = lib.mkForce no;
    CFG80211_DEBUGFS               = lib.mkForce (option no);
    MAC80211_DEBUGFS               = lib.mkForce (option no);
    # Retain EDAC + RAS_CEC for ECC RAM hardware error detection & CECC page offlining
    EDAC                           = yes;
    PUNIT_ATOM_DEBUG               = lib.mkForce (option no);
    GPIO_VIRTUSER                  = lib.mkForce (option no);
    DRM_I915_GVT                   = lib.mkForce (option no);
    SUNRPC_DEBUG                   = lib.mkForce (option no);
    KPROBES                        = lib.mkForce no;
    UPROBES                        = lib.mkForce (option no);
    FTRACE                         = lib.mkForce no;
    FUNCTION_TRACER                = lib.mkForce (option no);
    STACK_TRACER                   = lib.mkForce (option no);
    KALLSYMS_ALL                   = lib.mkForce no;
    PROFILING                      = lib.mkForce no;
    KGDB                           = lib.mkForce no;
    LKDTM                          = lib.mkForce (option no);

    # --- Modern Queue Discipline, BBR & Optional 8250 Serial Console (`ttyS0`) ---
    SERIAL_8250                    = yes;
    SERIAL_8250_CONSOLE            = yes;
    NET_SCHED                      = yes;
    NET_SCH_FQ                     = module;
    NET_SCH_FQ_CODEL               = module;
    TCP_CONG_ADVANCED              = yes;
    TCP_CONG_BBR                   = module;

    # --- Compile-Time Removal of Legacy / High-CVE Network Protocols ---
    # Keep `IPV6 = yes` compiled in so `CONFIG_NF_TABLES_INET` (`table inet filter`)
    # stays functional and users can toggle `system.disableIpv6` purely at runtime
    # via `ipv6.disable=1` + sysctls without recompiling the kernel.
    IPV6                           = yes;
    IP_DCCP                        = lib.mkForce (option no);
    IP_SCTP                        = lib.mkForce no;
    RDS                            = lib.mkForce no;
    TIPC                           = lib.mkForce no;
    N_HDLC                         = lib.mkForce no;
    AFS_FS                         = lib.mkForce no;
    AX25                           = lib.mkForce (option no);
    NETROM                         = lib.mkForce (option no);
    ROSE                           = lib.mkForce (option no);
    X25                            = lib.mkForce no;
    LAPB                           = lib.mkForce no;
    DECNET                         = lib.mkForce (option no);
    ECONET                         = lib.mkForce (option no);
    AF_802154                      = lib.mkForce (option no);
    ATM                            = lib.mkForce no;
    CAN                            = lib.mkForce no;
    BT                             = lib.mkForce no;
    AF_KCM                         = lib.mkForce no;
    AF_RXRPC                       = lib.mkForce no;
    LLC2                           = lib.mkForce no;
    NET_DSA                        = lib.mkForce no;
    OPENVSWITCH                    = lib.mkForce no;
    MPLS                           = lib.mkForce no;
    NFC                            = lib.mkForce no;
    INFINIBAND                     = lib.mkForce no;
    HAMRADIO                       = lib.mkForce no;

    # --- Compile-Time Removal of Obsolete / Unused Filesystems ---
    CRAMFS                         = lib.mkForce no;
    FREEVXFS_FS                    = lib.mkForce (option no);
    JFFS2_FS                       = lib.mkForce no;
    HFS_FS                         = lib.mkForce no;
    HFSPLUS_FS                     = lib.mkForce no;
    UDF_FS                         = lib.mkForce no;
    CEPH_FS                        = lib.mkForce no;
    CIFS                           = lib.mkForce no;
    NFS_FS                         = lib.mkForce no;
    NFSD                           = lib.mkForce no;
    GFS2_FS                        = lib.mkForce no;
    OCFS2_FS                       = lib.mkForce no;
    REISERFS_FS                    = lib.mkForce (option no);
    JFS_FS                         = lib.mkForce no;
    NILFS2_FS                      = lib.mkForce no;
    F2FS_FS                        = lib.mkForce no;
    MINIX_FS                       = lib.mkForce no;
    OMFS_FS                        = lib.mkForce no;
    HPFS_FS                        = lib.mkForce no;
    QNX4FS_FS                      = lib.mkForce no;
    QNX6FS_FS                      = lib.mkForce no;
    ROMFS_FS                       = lib.mkForce no;
    SYSV_FS                        = lib.mkForce (option no);
    UFS_FS                         = lib.mkForce no;
    AFFS_FS                        = lib.mkForce no;
    BEFS_FS                        = lib.mkForce no;
    BFS_FS                         = lib.mkForce no;
    EFS_FS                         = lib.mkForce no;
    ORANGEFS_FS                    = lib.mkForce no;

    # --- Compile-Time Removal of High-Risk DMA & Legacy Hardware Buses ---
    FIREWIRE                       = lib.mkForce no;
    THUNDERBOLT                    = lib.mkForce (option no);
    USB4                           = lib.mkForce no;
    PCMCIA                         = lib.mkForce (option no);
    PCCARD                         = lib.mkForce no;
    PARPORT                        = lib.mkForce no;
    FPGA                           = lib.mkForce no;
    MOST                           = lib.mkForce no;
    GREYBUS                        = lib.mkForce no;
    STAGING                        = lib.mkForce no;
  }
  // unsetAll [
    # Rust-in-kernel children (`RUST = option no`)
    "DRM_PANIC_SCREEN_QR_CODE" "DRM_NOVA" "NOVA_CORE"
    # `DEVMEM = no` children
    "STRICT_DEVMEM" "IO_STRICT_DEVMEM"
    # `DEBUG_FS = no` / `FTRACE = no` / `KPROBES = no` / `DAMON = no` / `MEM_ALLOC_PROFILING = no` children
    "BPF_EVENTS" "FTRACE_SYSCALLS" "FUNCTION_GRAPH_RETVAL" "FUNCTION_PROFILER"
    "SCHED_TRACER" "HID_BPF" "NET_DROP_MONITOR" "RING_BUFFER_BENCHMARK"
    "DAMON_LRU_SORT" "DAMON_PADDR" "DAMON_RECLAIM" "DAMON_STAT" "DAMON_SYSFS" "DAMON_VADDR"
    "DRM_I915_GVT_KVMGT" "MEM_ALLOC_PROFILING_ENABLED_BY_DEFAULT"
    "PRINTK_INDEX" "PM_TRACE_RTC" "DRM_AMD_SECURE_DISPLAY"
    # Stripped network/FS/bus children from Nixpkgs `common-config.nix`
    "CEPH_FSCACHE" "CEPH_FS_POSIX_ACL"
    "CIFS_DFS_UPCALL" "CIFS_FSCACHE" "CIFS_UPCALL" "CIFS_XATTR"
    "F2FS_FS_COMPRESSION" "FSCACHE_STATS"
    "INFINIBAND_IPOIB" "INFINIBAND_IPOIB_CM"
    "NFSD_V3_ACL" "NFSD_V4" "NFSD_V4_SECURITY_LABEL"
    "NFS_FSCACHE" "NFS_LOCALIO" "NFS_SWAP" "NFS_V3_ACL" "NFS_V4_1" "NFS_V4_2" "NFS_V4_SECURITY_LABEL"
    "SCSI_LOWLEVEL_PCMCIA" "STAGING_MEDIA"
  ];

  /**
    Optional Clang + ThinLTO + Kernel Control-Flow Integrity (`CONFIG_CFI` on
    Linux 6.18+, transitional `CONFIG_CFI_CLANG` on older trees) overlay applied
    when `host.kernelToolchain = "clang-cfi"`.

    # Type

    ```nix
    AttrSet
    ```
  */
  clangCfiKconfig = {
    LTO_NONE       = lib.mkForce no;
    LTO_CLANG_THIN = yes;
    CFI            = yes;
    CFI_CLANG      = option yes;
  };

  #############################################################################
  # 2. WHITTLED HOST HYPERVISOR KCONFIG (`mkHostHardenedKconfig` & `hostHardenedKconfig`)
  #############################################################################
  /**
    Constructs a whittled Host hypervisor structured Kconfig parameterized by a
    compiled `storagePlan` (`filesystem`, `lvm`, `encryption`, `boot`, and `unlock`),
    enabling strictly the required filesystem, `dm-crypt` / `dm-thin`, and TPM2
    subsystems alongside KVM, `vhost-vsock`, IOMMU DMA isolation, NVMe, and `nftables`.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```

    # Inputs

    `storagePlan`
    : Compiled storage plan from `lib/storage.nix` (empty `{}` selects Kikko's default in-tree `btrfs` + LUKS2 profile).
  */
  mkHostHardenedKconfig = storagePlan:
    let
      fs              = storagePlan.filesystem or "btrfs";
      lvmEnable       = (storagePlan.lvm or {}).enable   or false;
      lvmThin         = (storagePlan.lvm or {}).thinPool or false;
      hasLuks         = (storagePlan.encryption or {}).hasLuks or true;
      hasGrubLuks     = (storagePlan.boot or {}).hasGrubLuks   or true;
      isUnified       = (storagePlan.boot or {}).isUnified     or false;
      isLimine        = (storagePlan.boot or {}).isLimine      or false;
      usesCryptenroll    = (storagePlan.unlock or {}).usesCryptenroll or false;
      disableBluetooth   = storagePlan.disableBluetooth or true;
      disableThunderbolt = storagePlan.disableThunderbolt or false;
      enableWifi         = storagePlan.enableWifi or true;
      enableWebcam       = storagePlan.enableWebcam or false;
      enableIntelMei     = storagePlan.enableIntelMei or false;
      enableKernelRust   = storagePlan.enableKernelRust or false;
      hasVfioPassthrough = storagePlan.hasVfioPassthrough or false;
      enableEtcOverlay   = storagePlan.enableEtcOverlay or false;
      sysrqMask          = storagePlan.sysrqMask or 0;
      isAarch64          = storagePlan.isAarch64 or false;
      hasOutOfTreeKmods  = (storagePlan.hasOutOfTreeKmods or false) || fs == "bcachefs" || fs == "zfs";
      needsExt4          = fs == "ext4" || (!isUnified && !isLimine);
      needsDm         = hasLuks || hasGrubLuks || lvmEnable;
      needsDmCrypt    = hasLuks || hasGrubLuks;
      baseKconfig =
        (if enableKernelRust then
          (removeAttrs commonHardenedKconfig [ "DRM_PANIC_SCREEN_QR_CODE" "DRM_NOVA" "NOVA_CORE" ])
          // { RUST = lib.mkForce yes; }
        else
          commonHardenedKconfig)
        // lib.optionalAttrs isAarch64 {
          # Relax x86-only Kconfig symbols to optional on aarch64 so `ignoreConfigErrors = false` succeeds.
          RANDOMIZE_MEMORY     = option yes;
          COMPAT_VDSO          = lib.mkForce (option no);
          LEGACY_VSYSCALL_NONE = option yes;
          MODIFY_LDT_SYSCALL   = lib.mkForce (option no);
        };
    in
    baseKconfig
    // lib.optionalAttrs hasOutOfTreeKmods {
      # Out-of-tree Host modules (`bcachefs.ko` on 6.18+, `zfs.ko`, `nvidia.ko`) are
      # built in separate Nix derivations without the kernel's ephemeral signing key.
      # Because `SECURITY_LOCKDOWN_LSM` selects `MODULE_SIG` in Linux 6.18+, forcing
      # early lockdown rejects unsigned `.ko` loads in Stage-1 initrd (`-EPERM`).
      # Defer lockdown activation to `kikko-kernel-lockdown.service` right after
      # `systemd-modules-load.service` and `systemd-udev-trigger.service` finish.
      LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_NONE            = yes;
    }
    // {
      # KVM Hypervisor, AF_VSOCK & IOMMU DMA Isolation
      VIRTUALIZATION                 = yes;
      KVM                            = if isAarch64 then yes else module;
      KVM_INTEL                      = if isAarch64 then option no else module;
      KVM_AMD                        = if isAarch64 then option no else module;
      VHOST_VSOCK                    = module;
      VHOST_NET                      = module;
      IOMMU_SUPPORT                  = yes;
      INTEL_IOMMU                    = if isAarch64 then option no else yes;
      INTEL_IOMMU_DEFAULT_ON         = if isAarch64 then option no else yes;
      AMD_IOMMU                      = if isAarch64 then option no else yes;

      # Block / NVMe / ESP & zram Baseline (with built-in NLS tables for Stage-1/2 VFAT mounts)
      FAT_FS                         = yes;
      VFAT_FS                        = yes;
      NLS                            = yes;
      NLS_CODEPAGE_437               = yes;
      NLS_ISO8859_1                  = yes;
      NLS_ASCII                      = yes;
      NLS_UTF8                       = yes;
      NVME_CORE                      = yes;
      BLK_DEV_NVME                   = yes;
      NVME_AUTH                      = yes;
      IOSCHED_BFQ                    = option yes;
      ZRAM                           = module;

      # Host nftables Firewall (`table inet` + NAT/masquerade for WireGuard), optional BT/TB4 & FIDO2 CTAPHID (`/dev/hidraw*`)
      IPV6                           = yes;
      BT                             = if disableBluetooth then lib.mkForce no else module;
      THUNDERBOLT                    = if disableThunderbolt then lib.mkForce (option no) else option module;
      USB4                           = if disableThunderbolt then lib.mkForce no else module;
    }
    // lib.optionalAttrs disableBluetooth (unsetAll [
      "BT_HCIBTUSB_AUTOSUSPEND" "BT_HCIBTUSB_MTK"
      "BT_HCIUART" "BT_HCIUART_QCA" "BT_HCIUART_SERDEV" "BT_QCA"
      "NVIDIA_SHIELD_FF"
    ])
    // lib.optionalAttrs (!enableWifi) (
      {
        # Strip wireless radio stack completely on wired-only / air-gapped Hosts
        WLAN                         = lib.mkForce no;
        WIRELESS                     = lib.mkForce no;
        CFG80211                     = lib.mkForce (option no);
        MAC80211                     = lib.mkForce (option no);
      }
      // unsetAll [
        "RT2800USB_RT53XX" "RT2800USB_RT55XX" "RTW88" "RTW88_8822BE" "RTW88_8822CE"
      ]
    )
    // {
      NETFILTER                      = yes;
      NF_CONNTRACK                   = yes;
      NF_TABLES                      = yes;
      NF_TABLES_INET                 = yes;
      NF_TABLES_IPV4                 = yes;
      NF_TABLES_IPV6                 = yes;
      NFT_CT                         = yes;
      NFT_LIMIT                      = yes;
      NFT_LOG                        = yes;
      NFT_REJECT                     = yes;
      NFT_REJECT_INET                = option yes;
      NFT_REJECT_IPV4                = option yes;
      NFT_REJECT_IPV6                = option yes;
      NF_LOG_IPV4                    = option yes;
      NF_LOG_IPV6                    = option yes;
      NF_NAT                         = yes;
      NFT_NAT                        = yes;
      NFT_MASQ                       = yes;
      WIREGUARD                      = module;
      HID                            = yes;
      HIDRAW                         = yes;

      # Strip Guest Paravirtualization & (unless opted in) Intel MEI / Webcam Subsystems on the Host
      MAGIC_SYSRQ                    = if sysrqMask != 0 then yes else lib.mkForce no;
      INTEL_MEI                      = if isAarch64 then lib.mkForce (option no) else if enableIntelMei then yes else lib.mkForce no;
      INTEL_MEI_ME                   = if enableIntelMei && !isAarch64 then module else lib.mkForce (option no);
      XEN                            = lib.mkForce no;
      HYPERV                         = lib.mkForce no;
      VMWARE_BALLOON                 = if isAarch64 then lib.mkForce (option no) else lib.mkForce no;
      VBOXGUEST                      = lib.mkForce no;
      MEDIA_SUPPORT                  = if enableWebcam then module else lib.mkForce no;
      USB_VIDEO_CLASS                = if enableWebcam then module else lib.mkForce (option no);
      SLIP                           = lib.mkForce no;
      PPP                            = lib.mkForce no;
    }
    // lib.optionalAttrs isAarch64 {
      ARM64_PTR_AUTH                 = option yes;
      ARM64_BTI_KERNEL               = option yes;
      ARM_SMMU_V3                    = option yes;
    }
    // lib.optionalAttrs enableWebcam {
      MEDIA_CAMERA_SUPPORT           = yes;
      MEDIA_USB_SUPPORT              = yes;
    }
    // unsetAll (
      # Host-stripped `HYPERV`, `PPP`, `SLIP`, and Nouveau SVM children (+ `MEDIA_SUPPORT` when webcam disabled)
      [
        "DRM_HYPERV" "FB_HYPERV" "DRM_NOUVEAU_SVM"
        "PPP_FILTER" "PPP_MULTILINK" "SLIP_COMPRESSED" "SLIP_SMART"
      ]
      ++ lib.optionals (!enableWebcam) [
        "MEDIA_ANALOG_TV_SUPPORT" "MEDIA_ATTACH" "MEDIA_CAMERA_SUPPORT" "MEDIA_CONTROLLER"
        "MEDIA_DIGITAL_TV_SUPPORT" "MEDIA_PCI_SUPPORT" "MEDIA_USB_SUPPORT"
      ]
    )
    // lib.optionalAttrs (!disableBluetooth) {
      BT_BREDR                       = yes;
      BT_LE                          = yes;
      BT_RFCOMM                      = module;
      BT_BNEP                        = module;
      BT_HIDP                        = module;
      BT_HCIBTUSB                    = module;
      BT_INTEL                       = module;
      BT_BCM                         = module;
      BT_RTL                         = module;
      BT_MTK                         = module;
    }
    // lib.optionalAttrs needsExt4 {
      EXT4_FS                        = yes;
      EXT4_FS_POSIX_ACL              = yes;
      EXT4_FS_SECURITY               = yes;
      QUOTA                          = yes;
      QFMT_V2                        = yes;
    }
    // lib.optionalAttrs (fs == "ext4") {
      # Native kernel `fscrypt` directory encryption (`mkfs.ext4 -O encrypt`):
      FS_ENCRYPTION                  = yes;
      FS_ENCRYPTION_INLINE_CRYPT     = option yes;
    }
    // lib.optionalAttrs (fs == "zfs") {
      ZLIB_INFLATE                   = yes;
      ZLIB_DEFLATE                   = yes;
    }
    // lib.optionalAttrs (fs == "btrfs") {
      # 100% in-tree Linux 6.18 Btrfs with xxhash64 checksums, Zstd compression, and POSIX ACLs:
      # zero out-of-tree kernel modules -> immediate early-boot Confidentiality Lockdown & Clang-KCFI ready.
      BTRFS_FS                       = yes;
      BTRFS_FS_POSIX_ACL             = yes;
      CRYPTO_XXHASH                  = yes;
      CRYPTO_CRC32C                  = yes;
      ZSTD_COMPRESS                  = yes;
      ZSTD_DECOMPRESS                = yes;
    }
    // lib.optionalAttrs (fs == "bcachefs") {
      # Using `option yes` compiles `BCACHEFS_FS` built-in (`=y`) on kernels with
      # in-tree `fs/bcachefs` (< 6.17) and silently succeeds on 6.17+ LTS kernels
      # where `bcachefs` builds out-of-tree (`bcachefs-tools.kernelModule`).
      # Explicitly pin `MD` + `BCACHE` (selects promptless `CONFIG_CLOSURES=y`) and
      # `BLK_DEV_INTEGRITY` (selects `CONFIG_CRC64=y`) so out-of-tree `bcachefs.ko`
      # always has its required kernel library symbols on 6.18+ LTS.
      BCACHEFS_FS                    = option yes;
      BCACHEFS_QUOTA                 = option yes;
      BCACHEFS_POSIX_ACL             = option yes;
      MD                             = yes;
      BCACHE                         = module;
      BLK_DEV_INTEGRITY              = yes;
    }
    // lib.optionalAttrs (fs == "xfs") {
      XFS_FS                         = yes;
      XFS_QUOTA                      = yes;
      XFS_POSIX_ACL                  = yes;
    }
    // lib.optionalAttrs needsDm {
      # `BLK_DEV_DM` depends on `DAX || DAX=n` (where `AUTO_MODULES=1` selects `DAX=m`),
      # so device-mapper + `dm-crypt` build cleanly as modules loaded by Stage-1 initrd.
      BLK_DEV_DM                     = module;
    }
    // lib.optionalAttrs needsDmCrypt {
      DM_CRYPT                       = module;
    }
    // lib.optionalAttrs (lvmEnable && lvmThin) {
      DM_SNAPSHOT                    = module;
      DM_THIN_PROVISIONING           = module;
    }
    // lib.optionalAttrs usesCryptenroll {
      TCG_TPM                        = yes;
      TCG_TIS                        = yes;
      TCG_CRB                        = yes;
    }
    // lib.optionalAttrs enableEtcOverlay {
      # Native NixOS `system.etc.overlay.enable = true` (EROFS + composefs read-only/auditable `/etc`).
      EROFS_FS                       = yes;
      EROFS_FS_ZIP                   = yes;
      OVERLAY_FS                     = yes;
      BLK_DEV_LOOP                   = yes;
    }
    // {
      # Always strip `VFIO_NOIOMMU` — raw DMA without IOMMU violates Kikko's `iommu=force` invariant.
      VFIO_NOIOMMU                   = lib.mkForce (option no);
    }
    // (if hasVfioPassthrough then {
      # Declarative PCIe VFIO passthrough (`hardware.vfioPci != []`, `vm-gpu-passthrough`, `vm-sys-gui`)
      VFIO                           = module;
      VFIO_PCI                       = module;
      VFIO_IOMMU_TYPE1               = module;
      IOMMUFD                        = yes;
      VFIO_DEVICE_CDEV               = yes;
      KVM_VFIO                       = yes;
      VFIO_PCI_VGA                   = option no;
    } else (unsetAll [
      "KVM_VFIO"
      "VFIO_PCI_VGA"
      "VFIO_DEVICE_CDEV"
    ] // {
      VFIO                           = lib.mkForce no;
    }));

  /**
    Default whittled Host hypervisor structured Kconfig (`mkHostHardenedKconfig {}`
    for Kikko's baseline in-tree `btrfs` + 4K LUKS2 Host profile).

    # Type

    ```nix
    AttrSet
    ```
  */
  hostHardenedKconfig = mkHostHardenedKconfig {};

  /**
    Constructs Kikko's `"balanced"` Host Kconfig tier atop `mkHostHardenedKconfig`:
    preserves all KSPP slab/page/stack/KASLR protections, Lockdown LSM,
    and compile-time legacy protocol/filesystem/DMA stripping while retaining
    `DEBUG_FS`, `FTRACE`, `KPROBES`, `UPROBES`, `PROFILING`, `MAGIC_SYSRQ`, and
    USB webcam (`MEDIA_SUPPORT` / `USB_VIDEO_CLASS`) support for observability
    and conferencing workstations.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```

    # Inputs

    `storagePlan`
    : Compiled storage plan from `lib/storage.nix` (empty `{}` selects Kikko's default in-tree `btrfs` + LUKS2 profile).
  */
  mkHostBalancedKconfig = storagePlan:
    let
      fs = storagePlan.filesystem or "btrfs";
      hasOutOfTreeKmods = (storagePlan.hasOutOfTreeKmods or false) || fs == "bcachefs" || fs == "zfs";
    in
    (mkHostHardenedKconfig storagePlan)
    // {
      # Use integrity lockdown (not confidentiality) so read-only debugfs, ftrace,
      # kprobes, uprobes, perf, and /proc/kallsyms work at runtime on the balanced tier
      # while still blocking unsigned kmods, kexec, and raw kernel-memory writes;
      # defer to `kikko-kernel-lockdown.service` when out-of-tree kmods are present.
      LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_INTEGRITY       = if hasOutOfTreeKmods then lib.mkForce no else yes;
      LOCK_DOWN_KERNEL_FORCE_NONE            = if hasOutOfTreeKmods then yes else lib.mkForce no;
      DEBUG_FS        = yes;
      FTRACE          = yes;
      FUNCTION_TRACER = yes;
      KPROBES         = yes;
      UPROBES         = yes;
      PROFILING       = yes;
      KALLSYMS_ALL         = yes;
      MAGIC_SYSRQ          = yes;
      MEDIA_SUPPORT        = module;
      MEDIA_CAMERA_SUPPORT = yes;
      MEDIA_USB_SUPPORT    = yes;
      USB_VIDEO_CLASS      = module;
    };

  /**
    Default `"balanced"` Host hypervisor structured Kconfig (`mkHostBalancedKconfig {}`).

    # Type

    ```nix
    AttrSet
    ```
  */
  balancedHostKconfig = mkHostBalancedKconfig {};

  #############################################################################
  # 3. WHITTLED `virtio`-ONLY GUEST VM KCONFIG (`mkGuestVirtioHardenedKconfig`)
  #############################################################################
  # Inside QEMU/KVM or cloud-hypervisor Guest VMs, physical hardware drivers
  # (GPUs, Wi-Fi, sound cards, USB host controllers, NVMe/SATA controllers)
  # are unused attack surface and compile-time bloat.
  /**
    Constructs a whittled `virtio`-only Guest VM structured Kconfig extending `commonHardenedKconfig`
    with KVM paravirtualization, `virtio-{pci,mmio,blk,net,vsock,balloon,console,fs}`,
    `9p`, `fuse`/`virtiofs`, `squashfs`, `overlayfs`, `ext4`, and namespace/seccomp sandboxing while
    stripping physical GPU/DRM, audio, USB, wireless, Ethernet, NVMe, SATA, and AF_CAN drivers
    by default (`enableCan = true` enables virtual SocketCAN exclusively for `domains.robotics` VMs).

    # Type

    ```nix
    AttrSet -> AttrSet
    ```

    # Inputs

    `opts`
    : Optional feature flags (`{ enableCan ? false, enableGpu ? false, enableWineLdt ? false, strictGuest ? true }`).
  */
  mkGuestVirtioHardenedKconfig =
    { enableCan ? false
    , enableGpu ? false
    , disableIpv6 ? true
    , enableWineLdt ? false
    , strictGuest ? true
    }:
    let
      _ = disableIpv6; # IPv6 stays compiled in (`IPV6 = yes`) and is gated at runtime via `ipv6.disable=1`
    in
    commonHardenedKconfig
    // lib.optionalAttrs (!strictGuest) {
      # Lean `dev-fast` Guest Sandbox kernel: keeps KVM hypervisor boundary +
      # STACKPROTECTOR_STRONG + VMAP_STACK + STRICT_KERNEL_RWX + KASLR + SLAB_FREELIST_HARDENED +
      # YAMA + SECCOMP + VirtIO-only stripping, while dropping heavy per-call/per-alloc
      # tax (`INIT_ON_FREE_DEFAULT_ON`, `ZERO_CALL_USED_REGS`, `SHUFFLE_PAGE_ALLOCATOR`,
      # `RANDOMIZE_KSTACK_OFFSET_DEFAULT`) on passwordless-root compiler sandboxes.
      INIT_ON_FREE_DEFAULT_ON                = lib.mkForce no;
      SHUFFLE_PAGE_ALLOCATOR                 = lib.mkForce no;
      ZERO_CALL_USED_REGS                    = lib.mkForce no;
      RANDOMIZE_KSTACK_OFFSET_DEFAULT        = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_INTEGRITY       = yes;
    }
    // {
      # --- Strictly Required KVM Guest & VirtIO Transport Subsystems ---
      HYPERVISOR_GUEST               = yes;
      PARAVIRT                       = yes;
      KVM_GUEST                      = yes;
      VIRTIO                         = yes;
      VIRTIO_PCI                     = yes;
      VIRTIO_MMIO                    = yes;
      VIRTIO_BALLOON                 = yes;
      VIRTIO_BLK                     = yes;
      VIRTIO_CONSOLE                 = yes;
      VIRTIO_NET                     = yes;
      VSOCKETS                       = yes;
      VIRTIO_VSOCKETS                = yes;
      NET_9P                         = yes;
      NET_9P_VIRTIO                  = yes;
      "9P_FS"                        = yes;
      FUSE_FS                        = yes;
      VIRTIO_FS                      = yes;

      # --- Required Guest Filesystems, Virtual CTAPHID (`uhid`), & Sandboxing Primitives ---
      EXT4_FS                        = yes;
      SQUASHFS                       = yes;
      EROFS_FS                       = yes;
      EROFS_FS_ZIP                   = yes;
      EROFS_FS_ZIP_LZ4               = option yes;
      EROFS_FS_ZIP_LZ4HC             = option yes;
      OVERLAY_FS                     = yes;
      TMPFS                          = yes;
      TMPFS_XATTR                    = yes;
      ZRAM                           = module;
      WIREGUARD                      = module;
      HID                            = yes;
      HIDRAW                         = yes;
      UHID                           = module;
      IPV6                           = yes;
      MODIFY_LDT_SYSCALL             = if enableWineLdt then yes else lib.mkForce no;
      CAN                            = if enableCan then module else lib.mkForce no;
      BINFMT_ELF                     = yes;
      BINFMT_MISC                    = yes;
      SECCOMP                        = yes;
      USER_NS                        = yes;
      NAMESPACES                     = yes;

      # --- Strip All Physical Hardware Subsystems from Guest VMs ---
      SUSPEND                        = lib.mkForce no;
      PM_SLEEP                       = lib.mkForce (option no);
      SCHED_MC_PRIO                  = lib.mkForce no;
      CPU_FREQ                       = lib.mkForce no;
      X86_PLATFORM_DEVICES           = lib.mkForce no;
      SOUND                          = lib.mkForce no;
      SND                            = lib.mkForce (option no);
      DRM                            = if enableGpu then module else lib.mkForce no;
      FB                             = lib.mkForce no;
      BACKLIGHT_CLASS_DEVICE         = if enableGpu then lib.mkForce unset else lib.mkForce (option no);
      USB_SUPPORT                    = lib.mkForce no;
      USB                            = lib.mkForce (option no);
      MMC                            = lib.mkForce no;
      MEMSTICK                       = lib.mkForce no;
      NEW_LEDS                       = lib.mkForce (option no);
      GAMEPORT                       = lib.mkForce no;
      INPUT_JOYSTICK                 = lib.mkForce no;
      INPUT_TABLET                   = lib.mkForce no;
      INPUT_TOUCHSCREEN              = lib.mkForce no;
      WLAN                           = lib.mkForce no;
      WIRELESS                       = lib.mkForce no;
      CFG80211                       = lib.mkForce (option no);
      MAC80211                       = lib.mkForce (option no);
      ETHERNET                       = lib.mkForce no;
      ATA                            = lib.mkForce no;
      SATA_AHCI                      = lib.mkForce (option no);
      SCSI_LOWLEVEL                  = lib.mkForce no;
      BLK_DEV_NVME                   = lib.mkForce no;
      MD                             = lib.mkForce no;
      BLK_DEV_DM                     = lib.mkForce (option no);
      MEDIA_SUPPORT                  = lib.mkForce no;
      XEN                            = lib.mkForce no;
      HYPERV                         = lib.mkForce no;
      VBOXGUEST                      = lib.mkForce (option no);
    }
    // unsetAll [
      # Nixpkgs `common-config.nix` children of Guest-stripped physical hardware subsystems
      "8139TOO_8129" "8139TOO_PIO"
      "AIC79XX_DEBUG_ENABLE" "AIC7XXX_DEBUG_ENABLE" "AIC94XX_DEBUG" "MEGARAID_NEWGEN"
      "ATA_BMDMA" "ATA_SFF" "SATA_MOBILE_LPM_POLICY" "SCSI_SAS_ATA"
      "BT_HCIBTUSB_AUTOSUSPEND" "BT_HCIBTUSB_MTK"
      "BT_HCIUART" "BT_HCIUART_QCA" "BT_HCIUART_SERDEV" "BT_QCA"
      "CPU_FREQ_DEFAULT_GOV_SCHEDUTIL" "CPU_FREQ_GOV_SCHEDUTIL" "CPU_FREQ_STAT"
      "UCLAMP_TASK" "UCLAMP_TASK_GROUP"
      "AMD_HFI" "AMD_WBRF" "INTEL_TURBO_MAX_3" "BXT_WC_PMIC_OPREGION" "TPS68470_PMIC_OPREGION"
      "X86_AMD_PSTATE" "X86_INTEL_PSTATE"
      "X86_PLATFORM_DRIVERS_DELL" "X86_PLATFORM_DRIVERS_HP" "CHROMEOS_LAPTOP" "CHROMEOS_PSTORE" "CHROMEOS_TBMC" "CHROME_PLATFORMS"
      "CROS_EC" "CROS_EC_I2C" "CROS_EC_ISHTP" "CROS_EC_LPC" "CROS_EC_SPI" "CROS_KBD_LED_BACKLIGHT"
      "FB_3DFX_ACCEL" "FB_ATY_CT" "FB_ATY_GX" "FB_EFI" "FB_HYPERV" "FB_NVIDIA_I2C"
      "FB_RIVA_I2C" "FB_SAVAGE_ACCEL" "FB_SAVAGE_I2C" "FB_SIS_300" "FB_SIS_315" "FB_VESA"
      "FRAMEBUFFER_CONSOLE" "FRAMEBUFFER_CONSOLE_DEFERRED_TAKEOVER"
      "FRAMEBUFFER_CONSOLE_DETECT_PRIMARY" "FRAMEBUFFER_CONSOLE_ROTATION"
      "FONT_8x16" "FONT_8x8" "FONTS" "FONT_TER16x32" "LOGO" "SYSFB_SIMPLEFB"
      "DRAGONRISE_FF" "GREENASIA_FF" "HID_ACRUX_FF" "HOLTEK_FF" "JOYSTICK_PSXPAD_SPI_FF"
      "LOGIG940_FF" "LOGIRUMBLEPAD2_FF" "LOGITECH_FF" "LOGIWHEELS_FF"
      "NINTENDO_FF" "NVIDIA_SHIELD_FF" "PLAYSTATION_FF" "SMARTJOYPLUS_FF"
      "SONY_FF" "THRUSTMASTER_FF" "ZEROPLUS_FF"
      "MEDIA_ANALOG_TV_SUPPORT" "MEDIA_ATTACH" "MEDIA_CAMERA_SUPPORT" "MEDIA_CEC_RC"
      "MEDIA_CONTROLLER" "MEDIA_DIGITAL_TV_SUPPORT" "MEDIA_PCI_SUPPORT" "MEDIA_USB_SUPPORT"
      "MMC_BLOCK_MINORS" "NVME_AUTH" "NVME_HOST_AUTH" "NVME_HWMON" "NVME_MULTIPATH"
      "NVME_TARGET" "NVME_TARGET_AUTH" "NVME_TARGET_PASSTHRU" "NVME_TARGET_TCP_TLS" "NVME_TCP_TLS"
      "PM_TRACE_RTC" "PM_WAKELOCKS"
      "RT2800USB_RT53XX" "RT2800USB_RT55XX" "RTW88" "RTW88_8822BE" "RTW88_8822CE"
      "SND_AC97_POWER_SAVE" "SND_AC97_POWER_SAVE_DEFAULT" "SND_DYNAMIC_MINORS"
      "SND_HDA_CODEC_CS8409" "SND_HDA_INPUT_BEEP" "SND_HDA_PATCH_LOADER"
      "SND_HDA_POWER_SAVE_DEFAULT" "SND_HDA_RECONFIG" "SND_OSSEMUL"
      "SND_SOC_INTEL_SOUNDWIRE_SOF_MACH" "SND_SOC_INTEL_USER_FRIENDLY_LONG_NAMES"
      "SND_SOC_SOF_ACPI" "SND_SOC_SOF_APOLLOLAKE" "SND_SOC_SOF_CANNONLAKE"
      "SND_SOC_SOF_COFFEELAKE" "SND_SOC_SOF_COMETLAKE" "SND_SOC_SOF_ELKHARTLAKE"
      "SND_SOC_SOF_GEMINILAKE" "SND_SOC_SOF_HDA_AUDIO_CODEC" "SND_SOC_SOF_HDA_LINK"
      "SND_SOC_SOF_ICELAKE" "SND_SOC_SOF_INTEL_TOPLEVEL" "SND_SOC_SOF_JASPERLAKE"
      "SND_SOC_SOF_MERRIFIELD" "SND_SOC_SOF_PCI" "SND_SOC_SOF_TIGERLAKE" "SND_SOC_SOF_TOPLEVEL"
      "SND_USB_AUDIO_MIDI_V2" "SND_USB_CAIAQ_INPUT"
      "USB_DWC2_DUAL_ROLE" "USB_DWC3_DUAL_ROLE" "USB_EHCI_ROOT_HUB_TT" "USB_EHCI_TT_NEWSCHED"
      "USB_HIDDEV" "USB_SERIAL" "USB_SERIAL_CONSOLE" "USB_SERIAL_GENERIC"
      "USB_XHCI_SIDEBAND" "U_SERIAL_CONSOLE"
      "DRM_HYPERV" "DRM_ACCEL" "DRM_AMD_ACP" "DRM_AMD_DC_FP" "DRM_AMD_DC_SI"
      "DRM_AMDGPU_CIK" "DRM_AMDGPU_SI" "DRM_AMDGPU_USERPTR" "DRM_AMD_ISP" "DRM_AMD_SECURE_DISPLAY"
      "DRM_DISPLAY_DP_AUX_CEC" "DRM_DISPLAY_DP_AUX_CHARDEV" "DRM_FBDEV_EMULATION"
      "DRM_GMA500" "DRM_I915_GVT" "DRM_LOAD_EDID_FIRMWARE" "DRM_NOUVEAU_SVM"
      "DRM_PANIC" "DRM_PANIC_SCREEN" "DRM_SIMPLEDRM"
      "VGA_SWITCHEROO" "HSA_AMD" "HSA_AMD_P2P" "HMM_MIRROR" "AGP"
    ]
    // lib.optionalAttrs enableCan {
      CAN_VCAN                       = module;
      CAN_RAW                        = module;
    }
    // lib.optionalAttrs enableGpu {
      DRM_VIRTIO_GPU                 = module;
      DRM_VIRTIO_GPU_KMS             = option yes;
      SYNC_FILE                      = option yes;
      UDMABUF                        = option yes;
      DRM_AMDGPU                     = lib.mkForce no;
      DRM_RADEON                     = lib.mkForce no;
      DRM_NOUVEAU                    = lib.mkForce no;
      DRM_I915                       = lib.mkForce no;
      DRM_XE                         = lib.mkForce (option no);
      DRM_GMA500                     = lib.mkForce no;
    };

  /**
    Default strict whittled `virtio`-only Guest VM structured Kconfig (`CAN = no`, `strictGuest = true`, used by App VMs and `vmLib.mixins.strictGuestKernel`).

    # Type

    ```nix
    AttrSet
    ```
  */
  guestVirtioHardenedKconfig = mkGuestVirtioHardenedKconfig {};

  /**
    Lean `dev-fast` whittled `virtio`-only Guest Sandbox structured Kconfig (`strictGuest = false`),
    retaining KVM isolation, VirtIO-only driver stripping, KASLR, W^X, VMAP_STACK, and SLAB_FREELIST_HARDENED
    without per-allocation/per-syscall overhead on passwordless-root compiler sandboxes.

    # Type

    ```nix
    AttrSet
    ```
  */
  guestVirtioDevFastKconfig = mkGuestVirtioHardenedKconfig { strictGuest = false; };

  /**
    Whittled `virtio` + virtual SocketCAN (`vcan` / `can_raw`) Guest VM Kconfig used
    selectively when `domains.robotics = true` (`guests.robotics` / `guests.omni`).

    # Type

    ```nix
    AttrSet
    ```
  */
  guestVirtioCanHardenedKconfig = mkGuestVirtioHardenedKconfig { enableCan = true; };

  #############################################################################
  # 4. OPT-IN `virtio-gpu` CROSS-DOMAIN APP VM KCONFIG (`guestVirtioGpuHardenedKconfig`)
  #############################################################################
  /**
    Whittled `virtio-gpu` Guest VM structured Kconfig extending `guestVirtioHardenedKconfig`
    exclusively for `gui.accel = "crosvm-gpu"` App VMs, enabling `DRM_VIRTIO_GPU` and
    `UDMABUF`/`SYNC_FILE` zero-copy buffer sharing while keeping all physical GPU,
    audio, USB host controller, wireless, Ethernet, NVMe, and SATA drivers stripped.

    # Type

    ```nix
    AttrSet
    ```
  */
  guestVirtioGpuHardenedKconfig = mkGuestVirtioHardenedKconfig { enableGpu = true; };

  #############################################################################
  # 5. OPT-IN HARDWARE HACKING & EXPLOIT-DEV GUEST KCONFIG (`guestReHardwareKconfig`)
  #############################################################################
  /**
    Opt-in `re-hardware` Guest VM structured Kconfig (`kernel = "re-hardware"` /
    `vmLib.mixins.reHardwareKernel` / `guests.pentest-hw`) extending the lean
    `dev-fast` VirtIO Guest base with QEMU xHCI USB passthrough (`USB_SUPPORT`,
    `USB_XHCI_HCD`, `USB_SERIAL`, `USB_ACM`), wireless monitor/injection
    (`WIRELESS`, `CFG80211`, `MAC80211`), SocketCAN (`CAN`, `CAN_RAW`, `CAN_GS_USB`),
    and in-Guest kernel RE/tracing primitives (`KPROBES`, `FTRACE`, `UPROBES`,
    `PROFILING`, `KALLSYMS_ALL`, `DEBUG_FS`, `USERFAULTFD`, `BPF_SYSCALL`,
    and `LOCK_DOWN_KERNEL_FORCE_NONE`). Never used on the Host.

    # Type

    ```nix
    AttrSet
    ```
  */
  mkGuestReHardwareKconfig =
    mkGuestVirtioHardenedKconfig {
      enableCan   = true;
      strictGuest = false;
    }
    // {
      USB_SUPPORT                            = lib.mkForce yes;
      USB                                    = lib.mkForce yes;
      USB_XHCI_HCD                           = lib.mkForce yes;
      USB_XHCI_PCI                           = lib.mkForce yes;
      USB_ACM                                = lib.mkForce module;
      USB_SERIAL                             = lib.mkForce module;
      USB_SERIAL_GENERIC                     = lib.mkForce yes;
      USB_SERIAL_FTDI_SIO                    = lib.mkForce module;
      USB_SERIAL_CP210X                      = lib.mkForce module;
      USB_SERIAL_CH341                       = lib.mkForce module;
      USB_SERIAL_PL2303                      = lib.mkForce module;
      USB_HIDDEV                             = lib.mkForce yes;
      WIRELESS                               = lib.mkForce yes;
      WLAN                                   = lib.mkForce yes;
      CFG80211                               = lib.mkForce module;
      MAC80211                               = lib.mkForce module;
      # Re-enable common pentest USB Wi-Fi monitor/injection chipset sub-options stripped by Guest base `unsetAll`
      RT2800USB_RT53XX                       = lib.mkForce (option yes);
      RT2800USB_RT55XX                       = lib.mkForce (option yes);
      RTW88                                  = lib.mkForce (option module);
      RTW88_8822BE                           = lib.mkForce (option module);
      RTW88_8822CE                           = lib.mkForce (option module);
      ETHERNET                               = lib.mkForce yes;
      CAN_GS_USB                             = lib.mkForce module;

      KPROBES                                = lib.mkForce yes;
      FTRACE                                 = lib.mkForce yes;
      FUNCTION_TRACER                        = lib.mkForce (option yes);
      UPROBES                                = lib.mkForce (option yes);
      PROFILING                              = lib.mkForce yes;
      KALLSYMS_ALL                           = lib.mkForce yes;
      DEBUG_FS                               = lib.mkForce yes;
      USERFAULTFD                            = lib.mkForce yes;
      BPF_SYSCALL                            = lib.mkForce yes;
      BPF_JIT                                = lib.mkForce yes;
      # Opt-in isolated RE/exploit-dev Guest VM: leave Lockdown off so debugfs writes,
      # bpf_probe_write_user, and unsigned test kernel modules work inside the lab VM.
      LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_INTEGRITY       = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_NONE            = lib.mkForce yes;
    };

  /**
    Out-of-tree `anthraxx/linux-hardened` Kconfig symbols layered ONLY when the
    pinned `linux-hardened` patchset is applied (`host.enableHardenedPatchset = true`):
    enables SLUB random canaries (`SLAB_CANARY`), recycled slab/page zero-verification
    (`SLAB_SANITIZE_VERIFY`, `PAGE_SANITIZE_VERIFY`), KFENCE data-corruption BUGs,
    `perf_event_paranoid=3` (`SECURITY_PERF_EVENTS_RESTRICT`), `TIOCSTI` restriction,
    boot-default `unprivileged_userns_clone=0` (`USER_NS_UNPRIVILEGED=n`), disabled
    unprivileged `overlayfs` mounts (`OVERLAY_FS_UNPRIVILEGED=n`), disabled TCP
    simultaneous connect (`TCP_SIMULT_CONNECT_DEFAULT_ON=n`), `DEBUG_WX`, and
    `MSEAL_SYSTEM_MAPPINGS`, while explicitly keeping `SECURITY_SELINUX = option no`
    (Kikko uses Lockdown LSM + Yama + seccomp without an SELinux policy).

    Kept separate from `commonHardenedKconfig` so opting out via
    `host.enableHardenedPatchset = false` never triggers `ignoreConfigErrors = false`
    on unpatched mainline Linux 6.18 LTS.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxHardenedPatchKconfig = {
    SLAB_CANARY                    = yes;
    SLAB_SANITIZE_VERIFY           = yes;
    PAGE_SANITIZE_VERIFY           = yes;
    KFENCE_BUG_ON_DATA_CORRUPTION  = option yes;
    SECURITY_PERF_EVENTS_RESTRICT  = option yes;
    SECURITY_TIOCSTI_RESTRICT      = yes;
    SECURITY_SELINUX               = lib.mkForce (option no);
    OVERLAY_FS_UNPRIVILEGED        = option no;
    USER_NS_UNPRIVILEGED           = option no;
    TCP_SIMULT_CONNECT_DEFAULT_ON  = no;
    DEBUG_WX                       = option yes;
    MSEAL_SYSTEM_MAPPINGS          = option yes;
  };

  /**
    `linux-hardened` Kconfig overrides for the `"balanced"` Host kernel tier,
    retaining `SLAB_CANARY`, `SLAB_SANITIZE_VERIFY`, `PAGE_SANITIZE_VERIFY`,
    and `OVERLAY_FS_UNPRIVILEGED=n` while letting `perf` profiling work
    (`SECURITY_PERF_EVENTS_RESTRICT = option no`).

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxHardenedPatchBalancedOverrides = {
    SECURITY_PERF_EVENTS_RESTRICT  = option no;
  };

  /**
    `linux-hardened` Kconfig overrides for strict Guest App VMs (`strictGuest = true`),
    keeping `SLAB_CANARY`, `SLAB_SANITIZE_VERIFY`, `PAGE_SANITIZE_VERIFY`, and
    `OVERLAY_FS_UNPRIVILEGED=n` while enabling `USER_NS_UNPRIVILEGED = option yes`
    so Firefox, Chromium/Electron (`app-antigravity`, `app-obsidian`, `app-signal`),
    and rootless container sandboxes inside isolated KVM App VMs work out of the box.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxHardenedPatchGuestStrictOverrides = {
    USER_NS_UNPRIVILEGED           = option yes;
  };

  /**
    `linux-hardened` Kconfig overrides for lean `dev-fast` Sandbox Guests
    (`strictGuest = false`), retaining zero-overhead `__ro_after_init` / PaX CR4 /
    ASLR / `TIOCSTI` / `OVERLAY_FS_UNPRIVILEGED=n` / `TCP_SIMULT_CONNECT_DEFAULT_ON=n`
    protections while dropping per-allocation/per-page slab verification overhead
    (aligned with `INIT_ON_FREE_DEFAULT_ON = no`) and allowing unprivileged userns
    for browser/container dev workflows.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxHardenedPatchGuestDevFastOverrides = {
    SLAB_CANARY                    = lib.mkForce no;
    SLAB_SANITIZE_VERIFY           = lib.mkForce no;
    PAGE_SANITIZE_VERIFY           = lib.mkForce no;
    USER_NS_UNPRIVILEGED           = option yes;
  };

  /**
    `linux-hardened` Kconfig overrides for opt-in `re-hardware` debug/RE lab Guest VMs,
    allowing `perf` profiling (`SECURITY_PERF_EVENTS_RESTRICT = option no`) and
    unprivileged user namespaces inside the isolated lab VM.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxHardenedPatchGuestReHardwareOverrides = {
    SECURITY_PERF_EVENTS_RESTRICT  = option no;
    USER_NS_UNPRIVILEGED           = option yes;
  };

  /**
    Default opt-in `re-hardware` Guest VM Kconfig alias (`mkGuestReHardwareKconfig`).

    # Type

    ```nix
    AttrSet
    ```
  */
  guestReHardwareKconfig = mkGuestReHardwareKconfig;
in
{
  inherit
    commonHardenedKconfig
    clangCfiKconfig
    linuxHardenedPatchKconfig
    linuxHardenedPatchBalancedOverrides
    linuxHardenedPatchGuestStrictOverrides
    linuxHardenedPatchGuestDevFastOverrides
    linuxHardenedPatchGuestReHardwareOverrides
    mkHostHardenedKconfig
    hostHardenedKconfig
    mkHostBalancedKconfig
    balancedHostKconfig
    mkGuestVirtioHardenedKconfig
    guestVirtioHardenedKconfig
    guestVirtioDevFastKconfig
    guestVirtioCanHardenedKconfig
    guestVirtioGpuHardenedKconfig
    mkGuestReHardwareKconfig
    guestReHardwareKconfig;
}
