# Guest-to-Host GUI Forwarding, Windows GUI Runtime & Cross-Compilation Architecture

**Kikko** (亀甲 — Japanese hexagonal tortoise-shell armor) separates **Guest VM GUI Application Forwarding & Windows PE Runtime (`gui`)** from **Cross-Compilation Toolchains & Foreign ELF Emulation (`cross`)** across Guest VM definitions in [`kikko.nix`](../kikko.nix) and [`./guests/<name>/default.nix`](../guests/sandbox/default.nix).

Most developers working inside Kikko's sandboxed Guest VMs (`vms = { <name> = <spec>; };`) want to run and test GUI applications with native Wayland windows on the Host Hyprland desktop (`gui-run`, `vmgui`, `gui-headless-shot`), without needing multi-architecture cross-compilation toolchains. Conversely, developers who do need Windows GUI execution (`wine-gui`) or cross-compilation (`aarch64`, `riscv64`, `mingw`, `cargo-xwin`, etc.) can enable only the exact layers their workflow requires.

This document explains both **how to configure and use** these capabilities and the **architectural decisions and threat-model trade-offs** that shaped their design.

---

## 1. Architectural Motivation & Threat Model

### 1.1 Why `binfmt_misc`, Cross-Compilers & Wine Are Banned on the Host
On a conventional Linux workstation, enabling transparent execution of foreign-architecture ELF binaries (`qemu-user-static`) or Windows PE executables (`wine`) requires registering magic-byte handlers in the kernel's `/proc/sys/fs/binfmt_misc` filesystem.

On a security-hardened hypervisor, **registering `binfmt_misc` handlers on the Host kernel is unacceptable**:
1. **Kernel `execve()` Attack Surface**: Any process that triggers `execve()` on a file matching a registered magic header (`\x7fELF` for foreign architectures or `MZ` / `0x4d5a` for DOS/Windows PE binaries) causes the kernel to spawn a complex userland interpreter (`qemu-*-static` or `wine`). Historically, `binfmt_misc` registration combined with credential-calculation flags (`C` / `O`) or malformed binary headers has been a recurring vector for privilege escalation and container escapes.
2. **Host Closure Bloat & Supply-Chain Surface**: Multi-architecture C/C++ toolchains, Windows SDK headers, 32-bit/64-bit WoW64 Wine libraries, and DirectX-to-Vulkan translation layers add gigabytes of attack surface that have no business residing in the Host hypervisor's `/nix/store`.

**Kikko's Architectural Solution**:
* **The Host (`workstation`)** remains strictly neutered: it never installs cross-compilers, never installs `qemu-user` or Wine, and **never mounts or registers `binfmt_misc` handlers**. When at least one Guest VM sets `gui.enable = true` (`hostEnableGuiForwarding` in [`modules/host/default.nix`](../modules/host/default.nix)), the Host only installs `waypipe` and the unprivileged `vmgui` vsock listener CLI.
* **The QEMU/KVM Guest VMs (`ai-vm@<name>.service`)** act as hardware-virtualized, cgroup-v2-isolated compilation and execution sandboxes. Any enabled `binfmt_misc` handlers (`boot.binfmt.preferStaticEmulators = true` for foreign ELFs when `cross.enable && cross.qemuUser && cross.binfmt`, or `boot.binfmt.registrations.windows-pe` for Windows `MZ` executables when `gui.windows.enable && gui.windows.binfmt`) are registered strictly inside the Guest VM kernel.

---

## 2. Fine-Grained Per-VM Gating (`kikko.nix` & `./guests`): `gui` vs. `cross`

Rather than bundling Wayland GUI forwarding, Wine, and cross-compilers behind a single monolithic switch, every Guest VM specification (`vms = { ... };` or `defaultVm` in [`kikko.nix`](../kikko.nix), and `./guests/<name>/default.nix`) splits them into two orthogonal configuration blocks: **`gui`** and **`cross`** (with prebuilt mixins in [`lib/mixins.nix`](../lib/mixins.nix) and role definitions like `guests.linux-gui`, `guests.windows-gui`, `guests.windows-dev`, `guests.cross-linux`, and `guests.cross-embedded`).

### 2.1 User Persona Configuration Matrix

| User Persona | Goal | `gui` Settings | `cross` Settings |
| :--- | :--- | :--- | :--- |
| **User 1**<br>*(Default: `guests.sandbox`)* | Forward native Linux Wayland & X11 GUI apps (`gui-run`) + headless AI screenshots (`gui.headlessShot`); **no Windows / Wine, no cross-compilers** | `gui.enable = true;`<br>`gui.x11Bridge = true;`<br>`gui.headlessShot = true;`<br>`gui.windows.enable = false;` | `cross.enable = false;` |
| **User 2**<br>*(`guests.windows-gui`)* | Forward both **Linux GUI apps and Windows (`.exe`) GUI apps** (`wine-gui`, Wine Wayland, DXVK/VKD3D, PE `binfmt_misc`); **no cross-compilers** | `gui.enable = true;`<br>`gui.windows.enable = true;`<br>`gui.windows.dxvk = true;`<br>`gui.windows.binfmt = true;` | `cross.enable = false;` |
| **User 3**<br>*(`guests.cross-linux`)* | **Cross-compile for Linux / Embedded / WASI** (`aarch64`, `riscv64`, `arm`, `x86_64Musl`, `wasi`) + `qemu-user-static`; **no Windows / Wine** | `gui.enable = true;` *(or `false`)*<br>`gui.windows.enable = false;` | `cross.enable = true;`<br>`cross.qemuUser = true;`<br>`cross.targets.mingw = false;` |
| **User 4**<br>*(`guests.windows-dev`)* | **Full Windows GUI Developer**: Cross-compile Windows GUI apps (`mingw` + `cargo-xwin`/`xwin` MSVC SDK + `.msi`/`.exe` installers) **and** run/forward them via `wine-gui` | `gui.enable = true;`<br>`gui.windows.enable = true;` | `cross.enable = true;`<br>`cross.targets.mingw = true;`<br>`cross.windows.msvcSdk = true;`<br>`cross.windows.packaging = true;` |
| **User 5**<br>*(`mixins.crossWindows`)* | **Headless Windows CI / Release Builder**: Cross-compile & sign Windows `.exe` / `.msi` artifacts with **zero Wine or GUI runtime** | `gui.enable = false;`<br>`gui.windows.enable = false;` | `cross.enable = true;`<br>`cross.targets.mingw = true;` |

### 2.2 Full `gui` & `cross` Reference (`defaultVm` / `./guests/sandbox/default.nix`)

```nix
# 1. Guest VM GUI Application Forwarding, Headless Visual Capture & Windows PE (Wine) Runtime
gui = {
  enable       = true;      # Master switch: Guest-to-Host Wayland GUI forwarding (`waypipe` over `virtio-vsock`, Guest `gui-run` & Host `vmgui`)
  accel        = "waypipe"; # "waypipe" (default zero-DRM vsock) | "crosvm-gpu" (`appVms`-only zero-copy `virtio-gpu` `cross-domain` + `wayland-proxy-virtwl`)
  clipboard    = "shared";  # "shared" (Wayland clipboard) | "explicit" (Host `kikko-wayland-relay --secctx --no-clipboard` strips Wayland clipboard globals; transfers strictly via `kikko-clip push/pull` over vsock)
  x11Bridge    = true;      # Install `cage` + `xwayland` in Guest VMs so legacy X11 GUI apps forward seamlessly via `gui-run --x11`
  headlessShot = true;      # Install `gui-headless-shot` (`cage` + `grim` headless wlroots compositor) for AI agent visual PNG capture
  windows = {
    enable = false; # Install Wine (`wineWow64Packages.waylandFull`), `wine-gui`, and `winetricks` in Guest VMs for Windows (.exe) GUI apps
    dxvk   = true;  # When `gui.windows.enable = true`, include DXVK & VKD3D (Direct3D 9/10/11/12 -> Vulkan translation)
    binfmt = true;  # When `gui.windows.enable = true`, register Windows PE (`MZ`) `binfmt_misc` in Guest VMs so `./app.exe` runs directly
  };
};

# 2. Gated Cross-Compilation Toolchains, `qemu-user-static` Emulation & Windows Cross-SDK
cross = {
  enable   = false; # Master switch for Guest VM cross-compilation toolchains
  qemuUser = true;  # When `cross.enable = true`, install static QEMU user-mode emulators (`qemu-*-static`)
  binfmt   = true;  # When `cross.enable && cross.qemuUser`, register foreign ELF `binfmt_misc` (`F` fix-binary flag) in Guest VMs
  zigbuild = true;  # When `cross.enable && languages.rust && languages.zig`, install `cargo-zigbuild`
  windows = {
    msvcSdk   = true; # When `cross.targets.mingw = true`, include Clang/LLVM MSVC-ABI toolchain (`clang-cl`, `lld-link`, `llvm-rc`, `xwin`, `cargo-xwin`)
    packaging = true; # When `cross.targets.mingw = true`, include `.msi`/`.exe` installers, icon & Authenticode signing tools (`wixl`, `makensis`, `osslsigncode`, `icoutils`, `readpe`)
  };
  targets = {
    aarch64    = true;  # aarch64-unknown-linux-{gnu,musl} (Void: cross-aarch64-linux-{gnu,musl})
    riscv64    = true;  # riscv64-unknown-linux-gnu & riscv64-none-elf (Void: cross-riscv64-linux-gnu)
    arm        = true;  # armv7l-unknown-linux-gnueabihf & arm-none-eabi (Void: cross-armv7l-linux-gnueabihf)
    x86_64Musl = true;  # x86_64-unknown-linux-musl (Void: cross-x86_64-linux-musl)
    i686       = false; # i686-unknown-linux-{gnu,musl} (Void: cross-i686-linux-{gnu,musl})
    ppc64le    = false; # powerpc64le-unknown-linux-gnu (Void: cross-powerpc64le-linux-gnu)
    s390x      = false; # s390x-unknown-linux-gnu (Void: cross-s390x-linux-gnu)
    mipsel     = false; # mipsel-unknown-linux-gnu (Void: cross-mipsel-linux-gnu)
    mingw      = false; # {x86_64,i686}-w64-mingw32 (Void: cross-{x86_64,i686}-w64-mingw32) + winpthreads/mcfgthread sysroots
    avr        = false; # avr (Void: cross-avr 8-bit bare-metal microcontrollers)
    wasi       = true;  # WebAssembly / WASI (wasmtime, wabt, binaryen, lld wasm-ld)
  };
};
```

After updating [`kikko.nix`](../kikko.nix) (or `./guests/<name>/default.nix`), rebuild the workstation and restart any updated Guest VMs:

```bash
sudo nixos-rebuild switch --flake /etc/nixos#workstation
ai-vm-ctl restart-updated
```

---

## 3. Target Triplet Architecture: Canonical 4-Part Nix/LLVM/Rust Triplets vs. 3-Part Void Linux Triplets

### 3.1 Why 3-Part Distribution Triplets (`voidPrefixes`) Are Preserved as Benign Metadata Only
Distributions like Void Linux (`cross-aarch64-linux-gnu`) and Debian (`gcc-aarch64-linux-gnu`) name their cross-compilers using **3-part vendorless triplets** (`<arch>-<os>-<abi>`, e.g., `aarch64-linux-gnu-gcc`). By contrast, **Nixpkgs (`pkgsCross`)**, **LLVM/Clang**, and **Rust (`rustc`)** standardize on **canonical 4-part triplets** (`<arch>-<vendor>-<os>-<abi>`, e.g., `aarch64-unknown-linux-gnu-gcc`).

Attempting to paper over this difference by symlinking 3-part names (`aarch64-linux-gnu-gcc`) directly onto Nixpkgs' 4-part `stdenv.cc` wrappers in `/bin` creates subtle, hard-to-debug build failures:
1. **`-dumpmachine` vs. `--host` Mismatch**: When GNU Autotools (`./configure --host=aarch64-linux-gnu`) or CMake invokes `aarch64-linux-gnu-gcc -dumpmachine`, the underlying Nixpkgs GCC binary reports its true compiled-in target: `aarch64-unknown-linux-gnu`. Many build scripts treat a discrepancy between `--host` and `-dumpmachine` as a broken cross-compiler or fail to locate `<triplet>-pkg-config` (`aarch64-unknown-linux-gnu-pkg-config`).
2. **Nix `cc-wrapper` Environment Variable Salts**: Nixpkgs' `cc-wrapper` and `bintools-wrapper` inject target sysroot flags using environment variable salts derived from the 4-part triplet (`NIX_CFLAGS_COMPILE_aarch64_unknown_linux_gnu` and `NIX_LDFLAGS_aarch64_unknown_linux_gnu`).
3. **Rust / Cargo Alignment**: `cargo build --target <triplet>` strictly requires the 4-part LLVM/Rust target name (`aarch64-unknown-linux-gnu`, `aarch64-unknown-linux-musl`, `riscv64gc-unknown-linux-gnu`).

To give developers migrating from Void Linux (`atweiden/voidvault` or `void-packages` `cross-*` templates) clear cross-reference documentation without polluting `/bin`, [`mkCrossToolchain`](../modules/guest/default.nix) separates executable wrappers from distribution metadata:
- **Executable `/bin` & `/usr/bin` Wrappers**: Exposes **pure, canonical 4-part Nixpkgs triplets** across `/run/current-system/sw/bin`, `/bin`, and `/usr/bin` for every binutils and compiler tool (`addr2line`, `ar`, `as`, `c++`, `c++filt`, `cc`, `cpp`, `dlltool`, `dllwrap`, `elfedit`, `g++`, `gcc`, `ld`, `ld.bfd`, `nm`, `objcopy`, `objdump`, `ranlib`, `readelf`, `size`, `strings`, `strip`, `widl`, `windmc`, `windres`).
- **Benign `voidPrefixes` Reference Metadata**: Records the corresponding Void Linux 3-part triplet(s) in `/run/current-system/sw/share/kikko-sysroots/<triplet>/void-triplets.txt` for inspection or documentation lookup without placing incompatible 3-part compiler symlinks on `PATH`.

| `cross.targets` Key | Canonical 4-Part Nix / LLVM / Rust Triplet | Void Linux `cross-*` Equivalent (`voidPrefixes`) | Target Libc / Environment | Emulation / Execution Handler |
| :--- | :--- | :--- | :--- | :--- |
| **`aarch64`** | `aarch64-unknown-linux-gnu-*`<br>`aarch64-unknown-linux-musl-*` | `cross-aarch64-linux-gnu`<br>`cross-aarch64-linux-musl` | `glibc` & `musl` (64-bit ARMv8-A) | `qemu-aarch64-static`<br>(ELF `binfmt_misc`) |
| **`riscv64`** | `riscv64-unknown-linux-gnu-*`<br>`riscv64-none-elf-*` | `cross-riscv64-linux-gnu`<br>`riscv64-none-elf` | `glibc` (Linux) & `newlib` (Bare-metal) | `qemu-riscv64-static`<br>(ELF `binfmt_misc`) |
| **`arm`** | `armv7l-unknown-linux-gnueabihf-*`<br>`arm-none-eabi-*` | `cross-armv7l-linux-gnueabihf`<br>`cross-arm-linux-gnueabihf`<br>`cross-arm-none-eabi` | `glibc` hard-float & Cortex-M bare-metal | `qemu-arm-static`<br>(ELF `binfmt_misc`) |
| **`x86_64Musl`** | `x86_64-unknown-linux-musl-*`<br>`musl-gcc` | `cross-x86_64-linux-musl` | `musl` (Static-ready `x86_64` Linux) | Native `x86_64` execution |
| **`i686`** | `i686-unknown-linux-gnu-*`<br>`i686-unknown-linux-musl-*` | `cross-i686-linux-gnu`<br>`cross-i686-linux-musl` | `glibc` & `musl` (32-bit `x86`) | Native IA32 / `qemu-i386-static` |
| **`ppc64le`** | `powerpc64le-unknown-linux-gnu-*` | `cross-powerpc64le-linux-gnu` | `glibc` (64-bit OpenPOWER Little-Endian) | `qemu-ppc64le-static`<br>(ELF `binfmt_misc`) |
| **`s390x`** | `s390x-unknown-linux-gnu-*` | `cross-s390x-linux-gnu` | `glibc` (IBM Z / LinuxONE Big-Endian) | `qemu-s390x-static`<br>(ELF `binfmt_misc`) |
| **`mipsel`** | `mipsel-unknown-linux-gnu-*` | `cross-mipsel-linux-gnu` | `glibc` (32-bit MIPS Little-Endian) | `qemu-mipsel-static`<br>(ELF `binfmt_misc`) |
| **`mingw`** | `x86_64-w64-mingw32-*`<br>`i686-w64-mingw32-*`<br>`clang-cl` / `lld-link` / `cargo-xwin` | `cross-x86_64-w64-mingw32`<br>`cross-i686-w64-mingw32` | MinGW-w64 (`winpthreads` + `mcfgthread`) & Official Microsoft MSVC SDK | `wine` / `wine64` / `wine-gui`<br>(PE `MZ` `binfmt_misc`) |
| **`avr`** | `avr-*` | `cross-avr` | `avr-libc` (8-bit AVR microcontrollers) | Bare-metal firmware (`objcopy -O ihex`) |
| **`wasi`** | `wasm-ld`, `wasm-opt`, `wasm2wat`, `wat2wasm` | *(WASI SDK / LLVM)* | `wasm32-wasi` / `wasm32-unknown-unknown` | `wasmtime`, `wasmer` |

---

## 4. Transparent Foreign ELF Execution (`qemu-user-static` & `binfmt_misc`)

When `cross.enable = true` and `cross.qemuUser = true`:
1. **`qemuUserStaticPkg`** installs statically linked user-mode emulators from `pkgs.pkgsStatic.qemu-user` and creates `qemu-<arch>-static` aliases in `/bin` and `/usr/bin` (`qemu-aarch64-static`, `qemu-riscv64-static`, `qemu-arm-static`, `qemu-ppc64le-static`, `qemu-s390x-static`, `qemu-mipsel-static`, `qemu-i386-static`, `qemu-x86_64-static`).
2. **Guest `boot.binfmt`** sets `preferStaticEmulators = true`, which registers each emulator in `/proc/sys/fs/binfmt_misc/` with the kernel **`F` (fix-binary)** flag.

### Why `preferStaticEmulators = true` (`F` Flag) Matters for Foreign Chroots
When the kernel `binfmt_misc` handler is registered with the `F` flag, the kernel opens and pins the static `qemu-*-static` binary file descriptor **at registration time** rather than looking up `/run/current-system/sw/bin/qemu-aarch64-static` inside the current mount namespace at `execve()` time.

This means you can `chroot` or `bwrap` (bubblewrap) into a foreign `aarch64` or `riscv64` root filesystem inside a Guest VM **without copying `qemu-aarch64-static` into the target rootfs**:

```bash
# 1. Compile and immediately execute a static AArch64 musl binary
aarch64-unknown-linux-musl-gcc -O2 -static hello.c -o hello-aarch64
./hello-aarch64

# 2. Trace foreign Linux syscalls explicitly
qemu-aarch64-static -strace ./hello-aarch64

# 3. Enter a foreign AArch64 rootfs cleanly via bubblewrap (zero emulator copying required)
bwrap --bind ./aarch64-rootfs / --proc /proc --dev /dev /bin/sh
```

---

## 5. Windows GUI Cross-Compilation Architecture (`cross.targets.mingw = true`)

Cross-compiling production Windows GUI applications from Linux—and especially from NixOS—historically breaks down due to four ecosystem friction points. Below is how Kikko solves each one.

### 5.1 Impetus #1: Solving the Nixpkgs MinGW Threading (`winpthreads` / `mcfgthread`) & Runtime DLL Gap
In Nixpkgs, `pkgs.pkgsCross.mingwW64.stdenv.cc` wraps `x86_64-w64-mingw32-gcc` with the base MinGW-w64 C headers and import libraries (`kernel32`, `user32`, `gdi32`), but **separates POSIX/C++11 threading (`windows.pthreads` and `windows.mcfgthread`) into distinct derivations**.

As a result, on stock NixOS:
* Compiling multi-threaded C++ (`#include <thread>`, `#include <mutex>`, `-pthread`) with `x86_64-w64-mingw32-g++` fails with `fatal error: pthread.h: No such file or directory` or `cannot find -lpthread`.
* Compiling any Rust project for `x86_64-pc-windows-gnu` (`cargo build --target x86_64-pc-windows-gnu`) fails at link time with `ld: cannot find -l:libpthread.a`.
* Running a dynamically linked MinGW `.exe` under Wine fails with `err:module:import_dll Library libwinpthread-1.dll (or libstdc++-6.dll) not found`.

**Kikko's Solution (`/run/current-system/sw/share/kikko-sysroots/`)**:
1. [`mkCrossToolchain`](../modules/guest/default.nix) accepts `extraTargetPkgs` and constructs a unified sysroot in `/run/current-system/sw/share/kikko-sysroots/{x86_64,i686}-w64-mingw32/{include,lib,bin}` containing `windows.pthreads` (`pthread.h`, `libpthread.a`, `libwinpthread.dll.a`, `libwinpthread-1.dll`), `windows.mcfgthread`, and GCC runtime DLLs (`libstdc++-6.dll`, `libgcc_s_seh-1.dll`, `libssp-0.dll`).
2. [`guestNixos`](../modules/guest/default.nix) exports the Nix `cc-wrapper` salt variables (`NIX_CFLAGS_COMPILE_x86_64_w64_mingw32` and `NIX_LDFLAGS_x86_64_w64_mingw32`), Cargo target flags (`CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER` and `CARGO_TARGET_X86_64_PC_WINDOWS_GNU_RUSTFLAGS`), and `WINEPATH` automatically:
   * `x86_64-w64-mingw32-g++ -O2 -pthread -mwindows main.cpp -o app.exe` works with zero `-I`/`-L` flags.
   * `cargo build --target x86_64-pc-windows-gnu` links `libpthread.a` cleanly on the first run.
   * `wine ./app.exe` (or `./app.exe` directly) locates `libwinpthread-1.dll` and `libstdc++-6.dll` automatically via `WINEPATH`.

### 5.2 Impetus #2: Dual-ABI Support (Why You Need Both `windows-gnu` and `windows-msvc`)
Windows has two distinct C/C++/Rust ABIs:
1. **MinGW-w64 GNU ABI (`x86_64-pc-windows-gnu` / `x86_64-w64-mingw32-g++`)**:
   * **Best for**: C/C++ Win32 API apps, Qt6/SDL/GLFW/Raylib games, Go CGO (`GOOS=windows`), and pure-Rust GUI apps without proprietary Microsoft `.lib` dependencies.
2. **Microsoft Visual C++ ABI (`x86_64-pc-windows-msvc` / `clang-cl` + `lld-link` + `cargo-xwin`)**:
   * **Why it is essential for modern Windows GUI**: Modern Rust GUI frameworks (`tauri`, `wry`, `egui`, `iced`, `slint`, `dioxus`, `windows-rs`) and DirectX 12 / DirectWrite / WinUI 3 C++ apps frequently link against official Microsoft SDK import libraries (such as **`WebView2Loader.dll.lib`** for Tauri/WebView2 or the **DirectX 12 Agility SDK**) that use MSVC C++ name-mangling, SEH unwinding, and official Windows 11 SDK headers (`WebView2.h`, `d3d12.h`, `dxgi1_6.h`, `UIAutomation.h`).

**Kikko's Solution (`cargo-xwin` + `xwin` + LLVM MSVC Toolchain)**:
When `cross.targets.mingw = true` and `cross.windows.msvcSdk = true` (default), Kikko installs `cargo-xwin`, `xwin`, `clang` (`clang-cl`), `lld` (`lld-link`), and `llvm` (`llvm-rc`, `llvm-mt`, `llvm-cvtres`, `llvm-lib`, `llvm-pdbutil`):

```bash
# 1. Rust GUI (egui / iced / slint / tauri / windows-rs) targeting MSVC ABI:
# cargo-xwin automatically downloads & caches the official Microsoft MSVC CRT + Windows 11 SDK
# into ~/.cache/cargo-xwin and links with lld-link!
cargo xwin build --release --target x86_64-pc-windows-msvc

# 2. Standalone C/C++ MSVC ABI builds with clang-cl & lld-link:
# Download and splat the case-folded Windows 11 SDK + MSVC CRT once:
xwin --accept-license splat --output ~/.cache/xwin

clang-cl /O2 /EHsc /MT \
  /imsvc ~/.cache/xwin/crt/include \
  /imsvc ~/.cache/xwin/sdk/include/ucrt \
  /imsvc ~/.cache/xwin/sdk/include/um \
  /imsvc ~/.cache/xwin/sdk/include/shared \
  main.cpp /link \
  /libpath:~/.cache/xwin/crt/lib/x86_64 \
  /libpath:~/.cache/xwin/sdk/lib/ucrt/x86_64 \
  /libpath:~/.cache/xwin/sdk/lib/um/x86_64 \
  /SUBSYSTEM:WINDOWS user32.lib gdi32.lib dwmapi.lib /out:app.exe
```

### 5.3 Impetus #3: Win32 Resources, Per-Monitor V2 HiDPI Manifests & Subsystem Linking
If you compile a Windows GUI executable without an embedded **Win32 Resource (`.rc`)** and **Application Manifest (`.manifest`)**:
1. Windows assumes the application is legacy DPI-unaware and bitmap-stretches the window on 4K/HiDPI displays, resulting in blurry text and controls.
2. Windows links against `comctl32.dll` v5 (Windows 95 visual style) instead of Common Controls v6.
3. Without `-mwindows` (MinGW), `/SUBSYSTEM:WINDOWS` (MSVC), or `#![windows_subsystem = "windows"]` (Rust), Windows spawns a black `cmd.exe` console box behind your GUI window.

Because [`mkCrossToolchain`](../modules/guest/default.nix) exposes `x86_64-w64-mingw32-windres`, `windmc`, `widl`, `dlltool`, `llvm-rc`, and `llvm-mt` in `/bin` and `/usr/bin`, you can embed icons, version metadata, and Per-Monitor V2 HiDPI manifests directly into your `.exe`:

#### Example: `app.manifest` (Per-Monitor V2 HiDPI + Common Controls v6 + UTF-8 Codepage)
```xml
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0" xmlns:asmv3="urn:schemas-microsoft-com:asm.v3">
  <dependency>
    <dependentAssembly>
      <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls"
        version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>
    </dependentAssembly>
  </dependency>
  <asmv3:application>
    <asmv3:windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2, PerMonitor</dpiAwareness>
      <activeCodePage xmlns="http://schemas.microsoft.com/SMI/2019/WindowsSettings">UTF-8</activeCodePage>
    </asmv3:windowsSettings>
  </asmv3:application>
</assembly>
```

#### Example: `app.rc` & Compilation with `windres`
```rc
#include <winuser.h>
1 RT_MANIFEST "app.manifest"
101 ICON "app.ico"
```

```bash
# Convert a 256x256 PNG into a Windows .ico using icoutils
icotool -c -o app.ico icon-256.png

# Compile the .rc resource + HiDPI manifest into a COFF object
x86_64-w64-mingw32-windres app.rc -O coff -o app.res.o

# Link into the final GUI .exe (-mwindows sets PE Subsystem = IMAGE_SUBSYSTEM_WINDOWS_GUI)
x86_64-w64-mingw32-g++ -O2 -pthread -mwindows main.cpp app.res.o -ldwmapi -luxtheme -lcomctl32 -lgdi32 -o app.exe
```

### 5.4 Impetus #4: PE Inspection, Installer Generation (`.msi` / `.exe`) & Authenticode Signing
When `cross.targets.mingw = true` and `cross.windows.packaging = true` (default), Guest VMs include the full release-engineering pipeline for Windows desktop software:

```bash
# 1. Inspect PE32+ headers, DLL imports, embedded resources & ASLR/DEP security flags (pev / readpe)
readpe -i app.exe          # List imported DLLs and functions
pesec app.exe              # Verify ASLR, DEP/NX, and Authenticode signature status
peres -l app.exe           # List embedded icons, manifests, and version resources

# 2. Build a native Windows .msi installer from WiX XML (msitools)
wixl -v -o app-installer.msi installer.wxs

# 3. Or build a Windows .exe setup wizard from an NSIS script (nsis)
makensis installer.nsi

# 4. Sign and timestamp the .exe or .msi with an Authenticode certificate (osslsigncode)
osslsigncode sign \
  -certs codesign-cert.pem \
  -key codesign-key.pem \
  -n "My Application" \
  -t http://timestamp.digicert.com \
  -in app-installer.msi \
  -out app-installer-signed.msi
```

---

## 6. Guest-to-Host GUI Display Architecture (`vmgui`, `gui-run`, `wine-gui`, `gui-headless-shot`)

### 6.1 Architectural Impetus: Why Headless VMs + `virtio-vsock` + `waypipe`?
Kikko's Guest VMs (`ai-vm@<name>.service`) boot with `-nographic -nodefaults` inside [`startAiVmInstance`](../modules/cli/default.nix).

We intentionally avoid QEMU's built-in graphical display backends (`-display gtk`, `-vga qxl`, `virtio-gpu-gl`, SPICE) for three reasons:
1. **Hypervisor Security**: Virtual GPU command-stream parsers (`virglrenderer`, QXL, SPICE) are among the highest-CVE components in QEMU. Running `-nographic -nodefaults` eliminates that entire device-emulation attack surface.
2. **Elastic Density**: Rendering a full virtual desktop environment inside concurrent VMs wastes gigabytes of RAM. Forwarding only individual application Wayland surfaces on demand consumes zero resources when idle.
3. **Native Hyprland Ergonomics**: A full VM desktop traps your cursor and keybindings inside a nested window. Forwarding individual application surfaces via **`waypipe`** makes a Guest Linux or Windows GUI application behave like a **native tiled or floating window on the Host's Hyprland desktop**.

### 6.2 How `kikko.vm_id`, `kikko.vsock_port` & Per-VM `AF_VSOCK` Multiplexing Work
Guest VMs sharing the same software profile boot from the **exact same immutable `guestKernel`, `guestInitrd`, and `guestStoreImg` SquashFS closure**. To route Wayland windows between any named Guest VM (`win`, `sandbox.alpha`, `sys.linux`, ...) and the Host without any TCP/IP networking or positional index collisions:

1. **Hash-Derived Kernel Context IDs & Command-Line Tagging (`kikko.vm_id` & `kikko.vsock_port`)**:
   In [`lib/engine.nix`](../lib/engine.nix), `allocateHashOffsets` derives a collision-free SHA-256 `guestCid` (`1000..50999`) and `vsockPort` (`10000..59999`) directly from each VM's explicit name (`vm.id`), writing them to `/etc/kikko/vms/<name>.json`. When [`startAiVmInstance`](../modules/cli/vm-runtime.nix) (static-PIE Rust `kikko-vm-cli`) launches `ai-vm@<name>.service`, it attaches a `vhost-vsock-pci` device (`guest-cid=<guestCid>`) and passes `kikko.vm_id=<id> kikko.vsock_port=<vsockPort>` on the kernel `-append` command line.
   * The Linux kernel ignores unknown dotted parameters (`<namespace>.<key>=<value>`) during boot and exposes the full line in `/proc/cmdline` (which `kikko-guest-hostname.service` in [`modules/guest/brokers.nix`](../modules/guest/brokers.nix) also reads to set the Guest hostname to `<name>`).
2. **Per-VM VSOCK Port Routing**:
   Inside the Guest VM, [`gui-run`](../modules/guest/brokers.nix) reads `kikko.vsock_port` directly from `/proc/cmdline`, while on the Host, [`vmgui <name>`](../modules/cli/vm-tools.nix) (static-PIE Rust `kikko-vm-cli`) reads `"vsockPort"` from `/etc/kikko/vms/<name>.json`.
   * In `AF_VSOCK`, Context ID `2` (`VMADDR_CID_HOST`) always refers to the Host hypervisor.
   * Because each VM name maps deterministically to its own dedicated port, you can run `vmgui win` and `vmgui sandbox.alpha` on the Host simultaneously—and add/remove VMs in `kikko.nix` without shifting any running VM's port.

```mermaid
flowchart LR
  subgraph GuestVM["Named Guest Sandbox VM (<name>) — Hash-Derived CID (1000..50999)"]
    WinApp["Windows .exe\n(Wine 9/10)"]
    LinuxApp["Linux GUI App\n(Qt6 / QuickShell / Flutter)"]
    WineWL["winewayland.drv\n(Native Wayland)"]
    CageX11["cage -d + Xwayland\n(--x11 Legacy Mode)"]
    Headless["cage (WLR_BACKENDS=headless)\n+ grim PNG Capture"]
    WaypipeSrv["gui-run\n(waypipe --vsock -s <VM_VSOCK_PORT> server)"]

    WinApp -->|"wine-gui"| WineWL
    WinApp -->|"wine-gui --x11"| CageX11
    WinApp -->|"wine-gui --headless-shot"| Headless
    LinuxApp -->|"gui-run"| WaypipeSrv
    LinuxApp -->|"gui-run --x11"| CageX11
    LinuxApp -->|"gui-headless-shot"| Headless
    WineWL --> WaypipeSrv
    CageX11 --> WaypipeSrv
  end

  subgraph Host["Host Hypervisor (kikko) — CID 2"]
    WaypipeCli["vmgui <name>\n(waypipe --vsock -s <VM_VSOCK_PORT> client)"]
    Hyprland["Host Hyprland Compositor\n(Native Tiled / Floating Window)"]
    WaypipeCli --> Hyprland
  end

  WaypipeSrv ==>|"AF_VSOCK (Zero TCP/IP)"| WaypipeCli
```

### 6.3 The Three GUI Execution Modes

#### Mode 1: Native Wayland Forwarding (`vmgui` + `wine-gui` / `gui-run`)
Wine 9.0+ / 10.0+ (`pkgs.wineWow64Packages.waylandFull`) includes a first-class native Wayland graphics driver (`winewayland.drv`). When you run `wine-gui ./app.exe`, it configures the Wine registry (`HKCU\Software\Wine\Drivers\Graphics = wayland`) and launches Wine directly through `gui-run`:

```bash
# 1. On the Host (or via Super+Space -> kikko-menu -> "Listen for VM GUI Windows"):
vmgui win

# 2. Inside 'vmshell win':
# Run a Windows GUI .exe via Wine's native Wayland driver -> opens on Host Hyprland
wine-gui ./app.exe

# Run any Linux Wayland GUI app (QuickShell, Qt6, Flutter, egui, iced, slint) -> opens on Host Hyprland
gui-run ./my-linux-app
```

> **Security Context & Explicit Clipboard Isolation (`gui.clipboard = "explicit"`)**: Both `crosvm-gpu` (`virtio-gpu` `cross-domain`) and `waypipe` (`vmgui` / `kikko-app-vm@`) route Guest Wayland streams through Kikko's zero-crate static-PIE `musl` Rust [`kikko-wayland-relay`](../rust/bins/kikko-wayland-relay/src/main.rs) proxy. When the Host compositor advertises `wp_security_context_manager_v1` (Hyprland), `kikko-wayland-relay --secctx` registers a per-VM Wayland security context so privileged compositor globals (screencopy, global shortcuts, input capture) stay inaccessible to Guests. When a VM configures `gui.clipboard = "explicit"` (`vmLib.mixins.explicitClipboard`), `kikko-wayland-relay --no-clipboard` additionally strips `wl_data_device_manager`, `zwp_primary_selection_device_manager_v1`, `zwlr_data_control_manager_v1`, `ext_data_control_manager_v1`, and `gtk_primary_selection_device_manager` from `wl_registry.global` advertisements (and rejects `wl_registry.bind` on those names), forcing all Host↔Guest clipboard transfers through explicit `kikko-clip push/pull` over `AF_VSOCK`.

#### Mode 2: Rootless X11-in-Wayland Forwarding (`wine-gui --x11` / `gui-run --x11`)
Some legacy Win32 applications or older X11-only Linux tools rely on X11-specific window management quirks. Passing `--x11` switches Wine to `winex11.drv` and wraps the application inside `cage -d` (which starts an on-demand `Xwayland` server inside the Guest VM and forwards the resulting Wayland surface over `waypipe` to Host Hyprland):

```bash
wine-gui --x11 ./legacy-win32-app.exe
gui-run --x11 ./legacy-x11-tool
```

#### Mode 3: Autonomous Headless Screenshot Capture (`gui-headless-shot` / `wine-gui --headless-shot`)
When an AI coding agent (`ante`) is iterating on a Windows `.exe` or Linux GUI inside `vmshell win`, it needs to verify layout rendering and visual regressions autonomously without popping windows onto your Host desktop or requiring `vmgui` to be running.

`gui-headless-shot` (and `wine-gui --headless-shot`) launches an isolated, CPU-rendered headless `wlroots` compositor (`WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman cage -d`), runs the GUI application inside it, waits `GUI_SHOT_DELAY` seconds (default `2`), captures a lossless PNG screenshot using `grim`, and tears down the compositor automatically:

```bash
# Capture a headless PNG screenshot of a Windows GUI .exe inside the Guest VM
wine-gui --headless-shot ./build-preview.png ./app.exe

# Capture a headless PNG screenshot of a Qt6 / QuickShell / Flutter Linux GUI app (5s delay)
GUI_SHOT_DELAY=5 gui-headless-shot ./ui-test.png ./my-qt-app
```

---

## 7. Other Language Cross-Compilation Recipes

### A. C, C++ & Linux Kernel / U-Boot (`CROSS_COMPILE=`)
Pass the canonical 4-part prefix to `CROSS_COMPILE=`:

```bash
# Linux kernel / U-Boot cross-build for AArch64 or RISC-V
make ARCH=arm64 CROSS_COMPILE=aarch64-unknown-linux-gnu- -j$(nproc)
make ARCH=riscv CROSS_COMPILE=riscv64-unknown-linux-gnu- -j$(nproc)

# Fully static x86_64 or AArch64 musl C/C++ build
x86_64-unknown-linux-musl-gcc -O3 -static main.c -o main-x86_64-static
aarch64-unknown-linux-musl-gcc -O3 -static main.c -o main-aarch64-static
```

### B. Rust (`cargo-zigbuild`, `cargo-xwin` & `pkgsCross` Linkers)
```bash
# 1. Linux cross-compilation via cargo-zigbuild (supports explicit glibc version targeting!)
cargo zigbuild --release --target aarch64-unknown-linux-musl
cargo zigbuild --release --target aarch64-unknown-linux-gnu.2.31

# 2. Cross-compile and run `cargo test` transparently via GCC linker + qemu-user-static
CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=aarch64-unknown-linux-musl-gcc \
  cargo test --target aarch64-unknown-linux-musl

# 3. Windows GNU target (pre-configured in Guest environment — zero extra flags needed!)
cargo build --release --target x86_64-pc-windows-gnu

# 4. Windows MSVC target (using official Windows 11 SDK via cargo-xwin)
cargo xwin build --release --target x86_64-pc-windows-msvc
```

### C. C# / F# (.NET 9 Cross-Published Windows & Linux Binaries)
```bash
# Self-contained single-file Windows x64 GUI executable
dotnet publish -r win-x64 -c Release --self-contained true -p:PublishSingleFile=true

# Self-contained Linux AArch64 executable
dotnet publish -r linux-arm64 -c Release --self-contained true -p:PublishSingleFile=true
```
