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
    mkHostHardenedKconfig :: AttrSet -> AttrSet,
    hostHardenedKconfig :: AttrSet,
    mkHostBalancedKconfig :: AttrSet -> AttrSet,
    balancedHostKconfig :: AttrSet,
    mkGuestVirtioHardenedKconfig :: AttrSet -> AttrSet,
    guestVirtioHardenedKconfig :: AttrSet,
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
  inherit (lib.kernel) yes no module option;

  #############################################################################
  # 1. SHARED PLAGUEOS + KSPP + LINUX-HARDENED BASELINE KCONFIG
  #############################################################################
  /**
    Shared PlagueOS, KSPP, and `linux-hardened` baseline structured Kconfig
    enforcing slab/page allocator hardening, stack/KASLR protections,
    confidentiality lockdown (`MODULE_SIG = no` for NixOS out-of-tree modules),
    and compile-time removal of `debugfs`, `kprobes`, `ftrace`, `kexec`,
    legacy network protocols, obsolete filesystems, and high-risk DMA buses
    (`IPV6 = yes` is retained so `CONFIG_NF_TABLES_INET` / `table inet filter`
    remains functional while `disableIpv6 = true` disables IPv6 at runtime via
    `ipv6.disable=1` and sysctls).

    # Type

    ```nix
    AttrSet
    ```
  */
  commonHardenedKconfig = {
    # --- Slab & Page Allocator Hardening ---
    SLAB_MERGE_DEFAULT             = lib.mkForce no;
    SLAB_FREELIST_RANDOM           = yes;
    SLAB_FREELIST_HARDENED         = yes;
    SHUFFLE_PAGE_ALLOCATOR         = yes;
    INIT_ON_ALLOC_DEFAULT_ON       = yes;
    INIT_ON_FREE_DEFAULT_ON        = yes;
    PAGE_POISONING                 = yes;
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
    PAGE_TABLE_ISOLATION           = yes;
    RANDOMIZE_BASE                 = yes;
    RANDOMIZE_MEMORY               = yes;
    LIST_HARDENED                  = yes;
    BUG_ON_DATA_CORRUPTION         = yes;

    # --- Confidentiality Lockdown & Syscall / Memory Attack-Surface Reduction ---
    # Note on `MODULE_SIG` under `lockdown=confidentiality` on NixOS:
    # `linux-hardened` defaults to `CONFIG_MODULE_SIG_FORCE=y` with an ephemeral build-time
    # signing key (`certs/signing_key.pem`) that is discarded after the kernel build finishes.
    # Because NixOS compiles `boot.extraModulePackages` in separate derivations after the kernel
    # build, those `.ko` files do not have access to the throwaway key and would fail to load at
    # boot (`-EKEYREJECTED: Lockdown: unsigned module loading is restricted`) if `MODULE_SIG` is enabled.
    # On NixOS, `/lib/modules` resides in the immutable `/nix/store` (and Stage-1 initrd on LUKS `/boot`),
    # so we disable `MODULE_SIG` / `MODULE_SIG_FORCE` and compile critical rootfs drivers (`BCACHEFS_FS`)
    # directly into the Host kernel (`= yes`).
    MODULE_SIG                     = lib.mkForce no;
    MODULE_SIG_FORCE               = lib.mkForce no;
    SECURITY                       = yes;
    SECURITY_YAMA                  = yes;
    SECURITY_LOCKDOWN_LSM          = yes;
    SECURITY_LOCKDOWN_LSM_EARLY    = yes;
    LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = yes;
    KEXEC                          = lib.mkForce no;
    KEXEC_FILE                     = lib.mkForce no;
    HIBERNATION                    = lib.mkForce no;
    DEVMEM                         = lib.mkForce no;
    DEVKMEM                        = lib.mkForce no;
    PROC_KCORE                     = lib.mkForce no;
    COMPAT_VDSO                    = lib.mkForce no;
    LEGACY_VSYSCALL_NONE           = yes;
    MODIFY_LDT_SYSCALL             = lib.mkForce no;
    USERFAULTFD                    = lib.mkForce no;
    LEGACY_PTYS                    = lib.mkForce no;
    MAGIC_SYSRQ                    = lib.mkForce no;
    ACPI_CUSTOM_METHOD             = lib.mkForce no;
    ACPI_TABLE_UPGRADE             = lib.mkForce no;

    # --- PlagueOS Debug / Tracing / Profiling Removal ---
    DEBUG_FS                       = lib.mkForce no;
    KPROBES                        = lib.mkForce no;
    UPROBES                        = lib.mkForce no;
    FTRACE                         = lib.mkForce no;
    FUNCTION_TRACER                = lib.mkForce no;
    STACK_TRACER                   = lib.mkForce no;
    KALLSYMS_ALL                   = lib.mkForce no;
    PROFILING                      = lib.mkForce no;
    KGDB                           = lib.mkForce no;
    LKDTM                          = lib.mkForce no;

    # --- Modern Queue Discipline, BBR & Optional 8250 Serial Console (`ttyS0`) ---
    SERIAL_8250                    = yes;
    SERIAL_8250_CONSOLE            = yes;
    NET_SCHED                      = yes;
    NET_SCH_FQ_CODEL               = module;
    TCP_CONG_ADVANCED              = yes;
    TCP_CONG_BBR                   = module;

    # --- Compile-Time Removal of Legacy / High-CVE Network Protocols ---
    # Keep `IPV6 = yes` compiled in so `CONFIG_NF_TABLES_INET` (`table inet filter`)
    # stays functional and users can toggle `system.disableIpv6` purely at runtime
    # via `ipv6.disable=1` + sysctls without recompiling the kernel.
    IPV6                           = yes;
    IP_DCCP                        = lib.mkForce no;
    IP_SCTP                        = lib.mkForce no;
    RDS                            = lib.mkForce no;
    TIPC                           = lib.mkForce no;
    N_HDLC                         = lib.mkForce no;
    AX25                           = lib.mkForce no;
    NETROM                         = lib.mkForce no;
    ROSE                           = lib.mkForce no;
    X25                            = lib.mkForce no;
    LAPB                           = lib.mkForce no;
    DECNET                         = lib.mkForce no;
    ECONET                         = lib.mkForce no;
    AF_802154                      = lib.mkForce no;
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
    FREEVXFS_FS                    = lib.mkForce no;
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
    REISERFS_FS                    = lib.mkForce no;
    JFS_FS                         = lib.mkForce no;
    NILFS2_FS                      = lib.mkForce no;
    F2FS_FS                        = lib.mkForce no;
    MINIX_FS                       = lib.mkForce no;
    OMFS_FS                        = lib.mkForce no;
    HPFS_FS                        = lib.mkForce no;
    QNX4FS_FS                      = lib.mkForce no;
    QNX6FS_FS                      = lib.mkForce no;
    ROMFS_FS                       = lib.mkForce no;
    SYSV_FS                        = lib.mkForce no;
    UFS_FS                         = lib.mkForce no;
    AFFS_FS                        = lib.mkForce no;
    BEFS_FS                        = lib.mkForce no;
    BFS_FS                         = lib.mkForce no;
    EFS_FS                         = lib.mkForce no;
    ORANGEFS_FS                    = lib.mkForce no;

    # --- Compile-Time Removal of High-Risk DMA & Legacy Hardware Buses ---
    FIREWIRE                       = lib.mkForce no;
    THUNDERBOLT                    = lib.mkForce no;
    USB4                           = lib.mkForce no;
    PCMCIA                         = lib.mkForce no;
    PCCARD                         = lib.mkForce no;
    PARPORT                        = lib.mkForce no;
    GAMEPORT                       = lib.mkForce no;
    FPGA                           = lib.mkForce no;
    MOST                           = lib.mkForce no;
    GREYBUS                        = lib.mkForce no;
    STAGING                        = lib.mkForce no;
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
    : Compiled storage plan from `lib/storage.nix` (empty `{}` selects Kikko's default `bcachefs` + LUKS2 profile).
  */
  mkHostHardenedKconfig = storagePlan:
    let
      fs              = storagePlan.filesystem or "bcachefs";
      lvmEnable       = (storagePlan.lvm or {}).enable   or false;
      lvmThin         = (storagePlan.lvm or {}).thinPool or false;
      hasLuks         = (storagePlan.encryption or {}).hasLuks or true;
      hasGrubLuks     = (storagePlan.boot or {}).hasGrubLuks   or true;
      isUnified       = (storagePlan.boot or {}).isUnified     or false;
      isLimine        = (storagePlan.boot or {}).isLimine      or false;
      usesCryptenroll    = (storagePlan.unlock or {}).usesCryptenroll or false;
      disableBluetooth   = storagePlan.disableBluetooth or true;
      disableThunderbolt = storagePlan.disableThunderbolt or true;
      enableWifi         = storagePlan.enableWifi or true;
      needsExt4          = fs == "ext4" || (!isUnified && !isLimine);
      needsDm         = hasLuks || hasGrubLuks || lvmEnable;
      needsDmCrypt    = hasLuks || hasGrubLuks;
    in
    commonHardenedKconfig
    // {
      # KVM Hypervisor, AF_VSOCK & IOMMU DMA Isolation
      VIRTUALIZATION                 = yes;
      KVM                            = module;
      KVM_INTEL                      = module;
      KVM_AMD                        = module;
      VHOST_VSOCK                    = module;
      VHOST_NET                      = module;
      IOMMU_SUPPORT                  = yes;
      INTEL_IOMMU                    = yes;
      INTEL_IOMMU_DEFAULT_ON         = yes;
      AMD_IOMMU                      = yes;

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
      ZRAM                           = module;

      # Host nftables Firewall (`table inet` + NAT/masquerade for WireGuard), optional BT/TB4 & FIDO2 CTAPHID (`/dev/hidraw*`)
      IPV6                           = yes;
      BT                             = if disableBluetooth then lib.mkForce no else module;
      THUNDERBOLT                    = if disableThunderbolt then lib.mkForce no else module;
      USB4                           = if disableThunderbolt then lib.mkForce no else module;
    }
    // lib.optionalAttrs (!enableWifi) {
      # Strip wireless radio stack completely on wired-only / air-gapped Hosts
      WLAN                           = lib.mkForce no;
      WIRELESS                       = lib.mkForce no;
      CFG80211                       = lib.mkForce no;
      MAC80211                       = lib.mkForce no;
    }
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

      # Strip Guest Paravirtualization, Intel MEI & Webcam/Capture Subsystems on the Host
      INTEL_MEI                      = lib.mkForce no;
      INTEL_MEI_ME                   = lib.mkForce no;
      XEN                            = lib.mkForce no;
      HYPERV                         = lib.mkForce no;
      VMWARE_BALLOON                 = lib.mkForce no;
      VBOXGUEST                      = lib.mkForce no;
      MEDIA_SUPPORT                  = lib.mkForce no;
      USB_VIDEO_CLASS                = lib.mkForce no;
      SLIP                           = lib.mkForce no;
      PPP                            = lib.mkForce no;
    }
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
      BLK_DEV_DM                     = yes;
    }
    // lib.optionalAttrs needsDmCrypt {
      DM_CRYPT                       = yes;
    }
    // lib.optionalAttrs (lvmEnable && lvmThin) {
      DM_SNAPSHOT                    = module;
      DM_THIN_PROVISIONING           = module;
    }
    // lib.optionalAttrs usesCryptenroll {
      TCG_TPM                        = yes;
      TCG_TIS                        = yes;
      TCG_CRB                        = yes;
    };

  /**
    Default whittled Host hypervisor structured Kconfig (`mkHostHardenedKconfig {}`
    for Kikko's baseline `bcachefs` + 4K LUKS2 Host profile).

    # Type

    ```nix
    AttrSet
    ```
  */
  hostHardenedKconfig = mkHostHardenedKconfig {};

  /**
    Constructs Kikko's `"balanced"` Host Kconfig tier atop `mkHostHardenedKconfig`:
    preserves all KSPP slab/page/stack/KASLR protections, confidentiality lockdown,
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
    : Compiled storage plan from `lib/storage.nix` (empty `{}` selects Kikko's default `bcachefs` + LUKS2 profile).
  */
  mkHostBalancedKconfig = storagePlan:
    (mkHostHardenedKconfig storagePlan)
    // {
      # Use integrity lockdown (not confidentiality) so debugfs, ftrace, kprobes,
      # uprobes, perf, and /proc/kallsyms actually work at runtime on the balanced tier.
      LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY = lib.mkForce no;
      LOCK_DOWN_KERNEL_FORCE_INTEGRITY       = yes;
      DEBUG_FS        = yes;
      FTRACE          = yes;
      FUNCTION_TRACER = yes;
      KPROBES         = yes;
      UPROBES         = yes;
      PROFILING       = yes;
      KALLSYMS_ALL    = yes;
      MAGIC_SYSRQ     = yes;
      MEDIA_SUPPORT   = module;
      USB_VIDEO_CLASS = module;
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
    : Optional feature flags (`{ enableCan ? false, enableGpu ? false, enableWineLdt ? false }`).
  */
  mkGuestVirtioHardenedKconfig =
    { enableCan ? false
    , enableGpu ? false
    , disableIpv6 ? true
    , enableWineLdt ? false
    }:
    let
      _ = disableIpv6; # IPv6 stays compiled in (`IPV6 = yes`) and is gated at runtime via `ipv6.disable=1`
    in
    commonHardenedKconfig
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
      PM_SLEEP                       = lib.mkForce no;
      CPU_FREQ                       = lib.mkForce no;
      SOUND                          = lib.mkForce no;
      SND                            = lib.mkForce no;
      DRM                            = if enableGpu then module else lib.mkForce no;
      FB                             = lib.mkForce no;
      BACKLIGHT_CLASS_DEVICE         = lib.mkForce no;
      USB_SUPPORT                    = lib.mkForce no;
      USB                            = lib.mkForce no;
      MMC                            = lib.mkForce no;
      MEMSTICK                       = lib.mkForce no;
      NEW_LEDS                       = lib.mkForce no;
      INPUT_JOYSTICK                 = lib.mkForce no;
      INPUT_TABLET                   = lib.mkForce no;
      INPUT_TOUCHSCREEN              = lib.mkForce no;
      WLAN                           = lib.mkForce no;
      WIRELESS                       = lib.mkForce no;
      CFG80211                       = lib.mkForce no;
      MAC80211                       = lib.mkForce no;
      ETHERNET                       = lib.mkForce no;
      ATA                            = lib.mkForce no;
      SATA_AHCI                      = lib.mkForce no;
      SCSI_LOWLEVEL                  = lib.mkForce no;
      BLK_DEV_NVME                   = lib.mkForce no;
      MD                             = lib.mkForce no;
      BLK_DEV_DM                     = lib.mkForce no;
      MEDIA_SUPPORT                  = lib.mkForce no;
      XEN                            = lib.mkForce no;
      HYPERV                         = lib.mkForce no;
      VBOXGUEST                      = lib.mkForce no;
    }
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
      DRM_XE                         = lib.mkForce no;
    };

  /**
    Default whittled `virtio`-only Guest VM structured Kconfig (`CAN = no`).

    # Type

    ```nix
    AttrSet
    ```
  */
  guestVirtioHardenedKconfig = mkGuestVirtioHardenedKconfig {};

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
in
{
  inherit
    commonHardenedKconfig
    mkHostHardenedKconfig
    hostHardenedKconfig
    mkHostBalancedKconfig
    balancedHostKconfig
    mkGuestVirtioHardenedKconfig
    guestVirtioHardenedKconfig
    guestVirtioCanHardenedKconfig
    guestVirtioGpuHardenedKconfig;
}
