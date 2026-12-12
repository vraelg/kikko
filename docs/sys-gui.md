# GPU Passthrough Studio VMs (Architecture A) & Headless `sys-gui` (Architecture B)

Kikko provides two orthogonal VFIO isolation bricks for workloads that require real GPU hardware acceleration or total removal of GPU/Wayland code from bare-metal dom0:

- **Architecture A — [`bricks/vm-gpu-passthrough.nix`](../bricks/vm-gpu-passthrough.nix)** (`studio-workstation` appliance): Dual-GPU workstation where the Host stays on the integrated GPU (iGPU) running Polkit-free `seatd` + Hyprland, while heavy creative apps (Blender, DaVinci Resolve, Krita, CAD, DAWs) or local AI inference (ComfyUI, `llama.cpp`, PyTorch) run inside isolated KVM Guests owning the discrete GPU (dGPU) via VFIO.
- **Architecture B — [`bricks/vm-sys-gui.nix`](../bricks/vm-sys-gui.nix)** (`headless-sys-gui` appliance): Full Qubes-class headless dom0 where **zero** DRM drivers (`amdgpu`/`i915`/`xe`/`nouveau`), **zero** Mesa/Vulkan, **zero** Wayland/Hyprland, and **zero** `PipeWire` run on the Host. The primary GPU and an optional dedicated PCIe xHCI USB controller are handed off in Stage-2 to an ephemeral, offline, RAM-only `sys-gui` compositor VM.

---

## 1. Architecture A vs. Architecture B Comparison

| Property | Architecture A (`vm-gpu-passthrough`) | Architecture B (`vm-sys-gui`) |
| :--- | :--- | :--- |
| **Host (dom0) Graphics Stack** | iGPU DRM + `seatd` + Hyprland | **None** (100% headless TTY; native GPU drivers blacklisted) |
| **Target Hardware** | Dual-GPU desktop/workstation (iGPU + dGPU) | Any VT-d/AMD-Vi host with clean GPU IOMMU group (+ optional dedicated PCIe xHCI) |
| **Primary Threat Mitigated** | Isolates untrusted creative/AI apps & proprietary GPU stacks from Host secrets and writable `$HOME` | Removes the entire ~3M-LoC GPU driver + Mesa + Wayland compositor attack surface from dom0 |
| **Persistence of GPU VM** | Persistent `virtio-blk` volumes (`root`, `scratch`, RO `library`, `deliver`) | **100% Ephemeral** (zstd SquashFS `/nix/.ro-store` + volatile RAM `tmpfs` `/`, zero disk) |
| **Default Networking** | Air-gapped (`offline = true`; opt-in rootless `passt` + RFC1918 cage) | **Unconditionally Offline** (zero NIC, `PrivateNetwork = true`, `IPAddressDeny = "any"`) |
| **App VM Display Path** | Host `waypipe --no-gpu` -> `kikko-wayland-relay` -> Host Hyprland | Zero-parser 16 MiB dom0 `kikko-vsock-gate` star-bridge -> `sys-gui` `waypipe` -> `kikko-wayland-relay` -> `sys-gui` Hyprland |
| **FIDO2 Security Keys** | Dom0 `kikko-fido2-broker` (UID `20990`) | **Still Dom0** `kikko-fido2-broker` (UID `20990`) — compromised `sys-gui` cannot forge RP-ID policy |
| **Mandatory Recovery Entry** | `specialisation.rescue-no-vfio` | `specialisation.host-tty-rescue` (+ 45s automatic TTY1 watchdog restore) |

---

## 2. Hardware Prerequisites & Preflight Audit

Both bricks require hardware IOMMU isolation (Intel VT-d or AMD-Vi enabled in UEFI) and **fail closed at evaluation time** if any of the following anti-patterns appear in `boot.kernelParams` or `boot.kernelModules`:

- `pcie_acs_override` (breaks PCIe peer-to-peer DMA isolation across IOMMU groups)
- `vfio_iommu_type1.allow_unsafe_interrupts=1` (weakens interrupt remapping isolation)
- Wildcard `vfio-pci.ids=` (breaks on dual identical GPUs and steals the wrong card)
- Out-of-tree `kvmfr.ko` (violates Kernel Lockdown; Architecture A defaults to direct DP/HDMI output and uses plain `ivshmem-plain` if Looking Glass is explicitly opted in)

Run the read-only preflight audit helper before declaring PCI BDFs:

```bash
kikko-vfio-audit
```

Verify four hardware invariants before enabling either brick:

1. **Exact PCI BDFs**: Record every function in the GPU's IOMMU group (e.g., VGA `0000:01:00.0` + HDMI audio `0000:01:00.1`, plus any USB-C/UCSI controller sharing that group).
2. **Clean IOMMU Groups**: Every non-bridge sibling (`class` not `0x0604*`/`0x0600*`) in the group must be declared in `pciBdfs` / `gpuBdfs` / `usbControllerBdfs`, or the preflight service aborts before binding.
3. **PCIe Reset Support**: `RESET_METHOD` must contain `flr`, `bus`, or `pm` so stopping a VM cleanly resets VRAM and DMA state before re-leasing or console restore.
4. **Dedicated Input Controller (Architecture B)**: Pass a dedicated PCIe xHCI USB controller (`usbControllerBdfs`) for keyboard and mouse rather than sharing raw Host `/dev/input/event*` devices into `sys-gui`. Keep your hardware FIDO2 USB key plugged into a **Host-owned** USB controller.

---

## 3. Architecture A: Dual-GPU Studio & AI-GPU Passthrough (`vm-gpu-passthrough`)

1. **Kernel VFIO Support**: When combined with [`bricks/kernel-hardened.nix`](../bricks/kernel-hardened.nix), set `kikko.bricks.kernelHardened.enableVfio = true` (auto-wired by `brickCatalog.crossBrickRules`). This enables `VFIO`, `VFIO_PCI`, `VFIO_IOMMU_TYPE1`, `IOMMUFD`, `VFIO_DEVICE_CDEV`, and `KVM_VFIO` while keeping `VFIO_NOIOMMU = n` and `VFIO_PCI_VGA = n`.
2. **Exclusive GPU Leases (`gpuLeaseGroup`)**: Multiple VMs (for example, an air-gapped `studio` DaVinci/Blender VM and a `passt`-bridged `comfyui` inference VM) can share one physical dGPU by setting the same `gpuLeaseGroup = "dgpu-0"`. Both `kikko-gpu-vm-*` and `kikko-vfio-preflight-*` emit `Conflicts=` against sibling leases; on stop, `kikko-vfio-preflight-*`'s `ExecStop` revokes `/dev/vfio/*` ownership back to `root:root 0600` and triggers `/sys/bus/pci/devices/<BDF>/reset`.
3. **3-Volume `virtio-blk` Airlock (Zero Writable Host `$HOME`)**:
   - `root.raw` (`rootGiB`): Guest OS disk.
   - `scratch.raw` (`scratchGiB`): Local NVMe-backed scratch/render cache.
   - `libraryRoImg`: Optional read-only raw image for shared fonts, LUTs, stock assets, or LLM/diffusion model weights.
   - `deliver.raw` (`deliverGiB`): Dedicated export volume extracted strictly after the VM stops via `kikko-vm-deliver <vm> <dest-dir>` (strictly in userspace via `e2fsprogs` `debugfs` — zero ring-0 kernel ext4 mount — into a fresh `mktemp -d` subdirectory, extracting only regular non-dotfile paths with mode `0644` and rejecting sensitive destinations like `/etc`, `/boot`, `/root`, `/var`, `/usr`, `/run`, `~/.ssh`, `~/.config`).
4. **Zero `virtio-balloon-pci`**: Omitted deliberately because dynamic ballooning conflicts with VFIO DMA memory pinning (`LimitMEMLOCK = memoryMiB + 512M`).

---

## 4. Architecture B: Headless Dom0 + Ephemeral `sys-gui` (`vm-sys-gui`)

### Two-Stage `simpledrm` -> `vfio-pci` Boot Flow & Watchdog

Binding the primary display GPU to `vfio-pci` in Stage-1 initrd blanks the screen before the Stage-1 LUKS2 or OpenZFS passphrase prompt renders. Architecture B avoids this trap via a two-stage handoff:

```text
UEFI GOP / simpledrm (Stage-1 initrd)
  └─> Operator types LUKS2 / ZFS passphrase on screen
        └─> Stage-2 Dom0 boots (amdgpu/i915/xe/nouveau blacklisted)
              └─> kikko-sys-gui-handoff.service
                    ├─ Checks IOMMU group purity & flr/bus/pm reset_method
                    ├─ Unbinds vtcon* & simple-framebuffer/efi-framebuffer
                    ├─ Binds gpuBdfs + usbControllerBdfs via driver_override = vfio-pci
                    └─ Grants 0600 /dev/vfio/* ownership strictly to kikko-vm-10050
                          └─> kikko-sys-gui.service boots ephemeral RAM-only NixOS Guest
                                (reusing bricks/desktop-hyprland-seatd.nix)
                                ├─ /dev/dri/card* + seatd active -> sends SYS_GUI_READY (vsock:4950)
                                └─ Timeout (default 45s) -> kikko-sys-gui-console-restore.service
                                      stops sys-gui, unbinds vfio-pci, rebinds vtcon*, restores TTY1
```

### Zero-Parser Dom0 Star-Bridge

Dom0 never parses Wayland frames or runs `waypipe`:

```text
App VM (CID 201, UID 10201)
  waypipe --no-gpu --local-clipboard server (connects CID 2 port 5201)
    └─> Dom0 vhost-device-vsock (UID 10201)
          └─> Dom0 kikko-sysgui-bridge-firefox.service (UID 46201, MemoryMax=16M, PrivateNetwork=true)
                kikko-vsock-gate --listen-unix .../vsock.sock_5201 10201
                                 --upstream-uid 10050
                                 --ch-target /run/kikko-vsock-bridge-sys-gui/vsock.sock 5201
                  └─> Dom0 vhost-device-vsock (UID 10050, sys-gui)
                        └─> sys-gui Guest (CID 50, offline, tmpfs /)
                              kikko-vsock-gate --listen 5201 2 --unix waypipe.sock
                                └─> waypipe --no-gpu client
                                      └─> kikko-wayland-relay --allowlist --secctx --no-gpu
                                                              --no-fullscreen --no-clipboard
                                                              --title-prefix --app-id-prefix
                                            └─> sys-gui Hyprland (per-VM colored borders)
```

Because every App VM bridge is a dedicated 16 MiB static-PIE byte-pump bound strictly to that App VM's `SO_PEERCRED` UID and `sys-gui`'s `SO_PEERCRED` UID, App VMs have **zero** lateral reachability to each other and dom0 exposes **zero** graphics parser surface.

### Dom0 FIDO2 Trust Boundary

Hardware FIDO2 keys remain physically attached to a dom0 USB controller and mediated by dom0's privilege-separated `kikko-fido2-broker` (UID `20990`) with per-VM `allowedRpIds` and optional Host Secure Attention Key (`sakFile`) arming. Even a total compromise of `sys-gui` cannot authorize WebAuthn/SSH credentials for an unauthorized relying party.

---

## 5. 3am Emergency Recovery Runbook

Both bricks unconditionally generate a bootloader rescue specialisation (`specialisation.rescue-no-vfio` for Architecture A; `specialisation.host-tty-rescue` for Architecture B):

1. Reboot and select **`NixOS - host-tty-rescue`** (or **`rescue-no-vfio`**) in GRUB/Limine.
2. The specialisation forces `vmSysGui.enable = false` / `vmGpuPassthrough.enable = false`, removes all GPU DRM blacklists and VFIO bindings, switches `kernel-hardened` back to stock Linux `6.18`, and drops directly onto TTY1 with a printed cheat-card in `/etc/issue`.
3. Inspect failure logs and hardware state:
   ```bash
   kikko-vfio-audit
   journalctl -b -1 -u 'kikko-sys-gui*' -u 'kikko-vfio-*'
   ```
4. Verify sealed config integrity using stock tools, fix `/etc/nixos/`, and rebuild:
   ```bash
   (cd /etc/nixos && sha256sum -c --strict SHA256SUMS)
   sudo nixos-rebuild switch --flake /etc/nixos
   ```
