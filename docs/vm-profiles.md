# Declarative VM Fleet Architecture (`./guests`, `./lib` & `kikkoVars.vms`)

Instead of hardcoding positional Guest VM lists (`01`..`10`), **Kikko** (亀甲) models every Sandbox Guest VM as a **pure Nix dictionary / hash table (attribute set `{ ... }`)**, and `vms` in [`kikko.nix`](../kikko.nix) (`kikkoVars.vms` in [`flake.nix`](../flake.nix)) as an **idiomatic Nix attribute set (`{ <name> = <spec>; ... }`)** mapping each VM's explicit name to its specification—just like `nixosConfigurations`, `systemd.services`, or `microvm.vms`.

Inspired by Void Linux's `common/` + `srcpkgs/<name>/` and Chimera Linux's `cports`:
* **[`./lib/`](../lib/default.nix)** (corollary to `common/`) houses the pure-Nix evaluation engine ([`./lib/engine.nix`](../lib/engine.nix)), additive capability mixins ([`./lib/mixins.nix`](../lib/mixins.nix)), and reusable templates ([`./lib/templates.nix`](../lib/templates.nix)).
* **[`./guests/`](../guests/default.nix)** (corollary to `srcpkgs/`) houses self-contained Guest VM definitions (`./guests/<name>/default.nix`), each automatically discovered via `builtins.readDir ./guests` as `guests.<name>` and able to co-locate its own `./files/` and `./patches/` subdirectories (or define multiple VMs that work together in unison via `vmLib.group`).

Whether you prefer to write a **plain Nix attribute set of named VMs**, pick or extend a **named preset** (`solo`, `lazy`, `classic`, `guiWorkstation`, `specialist`, `omni` via `//`), or clone a VM across **explicit dotted sub-names** (`sys = guests.systems [ "linux" "embed" ];` → `sys.linux`, `sys.embed`), [`./lib`](../lib/default.nix) normalizes your fleet with zero positional slot shifting and automatically deduplicates SquashFS images across identical VMs.

---

## 1. Pure Nix Dictionaries (`{ ... }`) & Named Fleet Attribute Sets (`vms = { ... }`)

In the Nix expression language, an **attribute set (`{ key = value; ... }`)** is the universal associative map. Kikko uses attribute sets at both levels:
* Each **Guest VM definition** is a plain attribute set (`{ kernel = "hardened-lts"; languages.rust = true; ... }`).
* Your **VM fleet (`vms = { ... };`)** is an attribute set whose **keys are the persistent identities** of your VMs across `/var/lib/ai-vms/<name>`, `/home/dev/workspaces/<name>`, `ai-vm@<name>.service`, per-workspace storage quotas (Btrfs `squota` / `bcachefs` / `XFS` project quotas / `ZFS` dataset quotas), `vmshell <name>`, `vmgui <name>`, and the Guest VM's own hostname (`dev@<name>`):
  * **Singleton**: Uses the exact attribute key (`win = guests.windows-dev;` → **`win`**).
  * **Named Clone List (`[ "a" "b" ]`)**: Expands under that key's dotted namespace (`sandbox = guests.sandbox [ "work" "agent" ];` → **`sandbox.work`**, **`sandbox.agent`**).
  * **Nested Nix Attribute Set**: Flattens with `.` (`sandbox.work = guests.sandbox; sandbox.agent = guests.sandbox { diskSizeGiB = 128; };` → **`sandbox.work`**, **`sandbox.agent`**), so graduating one cloned VM into a customized sibling keeps the exact same on-disk path and workspace.

### 1.1 The Complete Pure-Nix VM Dictionary Schema (`defaultVm` / `vmLib.defaultVmDict`)
In [`lib/engine.nix`](../lib/engine.nix) (and [`guests/sandbox/default.nix`](../guests/sandbox/default.nix)), a single VM definition is a self-contained pure Nix dictionary:

```nix
defaultVm = {
  name              = "sandbox";
  description       = "Kikko Sandbox Guest VM";
  hypervisor        = "qemu-kvm"; # App VM VMM backend ("qemu-kvm" | "microvm" | "cloud-hypervisor" | "crosvm")
  storeBackend      = "squashfs"; # Isolated Guest store ("squashfs" | "erofs" | "hardlink-virtiofs" — NEVER Host /nix/store)
  diskSizeGiB       = 64; # Sparse ext4 root disk size (/var/lib/ai-vms/<name>/root.ext4.img)
  swapFileGiB       = 16; # In-guest NVMe overflow swapfile (/var/swapfile)
  workspaceQuotaGiB = 64; # Per-VM workspace quota (/home/dev/workspaces/<name>)
  maxCpuPercent     = 75; # vCPU burst ceiling (% of Host logical CPU threads)
  maxRamPercent     = 75; # RAM burst ceiling (% of Host physical RAM)

  gui = {
    enable       = true;      # Guest-to-Host Wayland GUI forwarding (`waypipe` over `virtio-vsock`, `gui-run` & Host `vmgui`)
    accel        = "waypipe"; # "waypipe" (DRM=no default) | "crosvm-gpu" (App VM virtio-gpu + wayland-proxy-virtwl)
    clipboard    = "shared";  # "shared" | "explicit" (`kikko-clip push` / `kikko-clip pull` only)
    x11Bridge    = true;      # `cage` + `xwayland` bridge for legacy X11 apps (`gui-run --x11`)
    headlessShot = true;      # `gui-headless-shot` (`cage` + `grim`) for AI agent visual PNG capture
    windows = {
      enable = false;     # Wine (`wineWow64Packages.waylandFull`), `wine-gui`, and `winetricks`
      dxvk   = true;      # Direct3D 9/10/11/12 -> Vulkan translation (`dxvk` + `vkd3d`)
      binfmt = true;      # Register Windows PE (`MZ`) `binfmt_misc` in Guest VM kernel
    };
  };

  audio = {
    enable = false; # Mediated PipeWire-Pulse playback over AF_VSOCK (`SOUND=no` in Guest kernel)
    mic    = false; # Keep microphone / camera nodes Perm.NONE via WirePlumber PermissionManager
  };

  fido2 = {
    enable       = false; # Mediated 64B CTAPHID / FIDO2 `/dev/uhid` security-key proxy over AF_VSOCK (`USB=no`)
    confirmTouch = true;  # Require Host Fuzzel confirmation before MakeCredential / GetAssertion ceremonies
  };

  broker = {
    openUrls  = true; # Wire Guest `$BROWSER` / `xdg-open` -> `kikko-open` -> Host `kikko-url-broker` (`9900`) -> `app-firefox`
    clipboard = true; # Enable explicit `kikko-clip` Host<->Guest clipboard endpoint over AF_VSOCK
  };

  languages = {
    lua = true; fennel = true;
    # All 46 other languages (ada, asm, c, carp, clojure, clojuredart, clojurescript,
    # cpp, csharp, fsharp, go, haskell, html, hyprland, janet, java, javascript, letgo,
    # mandrel, nim, objc, ocaml, perl, php, python, ruby, rust, scala, swift, zig, etc.)
    # default to false — opt in per-VM or via `vmLib.mixins.*` (`systems`, `web`, ...):
    ada = false; /* ... */
  };

  domains = {
    ai = false; dba = false; embedded = false; gamedev = false; netadmin = false;
    office = false; pentest = false; qa = false;
    remote = { filen = false; localsend = false; syncthing = false; tailscale = false; };
    robotics = false; streaming = false; ux = false; video = false;
    webdev = false; webmaster = false;
  };

  lsp = {
    enable     = true;
    treesitter = true;
    servers    = { lua = true; /* ... 41 gated LSPs ... */ };
  };

  helix = {
    enable  = false; # Opt-in Steel-enabled Helix (`hx`, `vmLib.mixins.helix`) + 15 Steel plugins
    vimMode = false; # Set `true` (or `vmLib.mixins.helixVimMode`) to activate `vim.hx` modal keybindings at startup
  };

  ai = {
    gemini = true;  # Apache-2.0 `gemini-cli` (`:GeminiToggle` in Neovim; opt-out via `vmLib.mixins.noGemini`)
    ante   = false; # Opt-in binary-only `ante` (`vmLib.mixins.ante`, requires `system.allowPrebuiltBinaries = true`)
  };

  cross = {
    enable   = false;
    qemuUser = true;
    binfmt   = true;
    zigbuild = true;
    windows  = { msvcSdk = true; packaging = true; };
    targets  = {
      aarch64 = true; riscv64 = true; arm = true; x86_64Musl = true; wasi = true;
      i686 = false; ppc64le = false; s390x = false; mipsel = false; mingw = false; avr = false;
    };
  };

  extraPackages     = [];
  packagePatches    = {};
  provision         = [];
  rootfs            = null;
  kernel            = "hardened-lts"; # "hardened-lts" | "re-hardware" | "6.18" | ...
  strictGuestKernel = false;          # false = lean `dev-fast` Sandbox kernel; true = strict App VM kernel
  ephemeral         = false;          # true (or `vmLib.mixins.ephemeral`) = RAM-only DispVM (no root.ext4.img, zero swap)
  kernelPatches     = [];
  extraKernelParams = [];
  extraSysctl       = {};
  env               = {};
  shellAliases      = {};
  bootScript        = "";
  userInitScript    = "";
  extraShares       = [];
  hardware = {
    usb     = []; # Opt-in QEMU `usb-host` passthrough (`"VID:PID"`, e.g. `"1d50:6089"`; qemu-kvm only)
    serial  = []; # Opt-in Host UART passthrough (`"/dev/ttyUSB0"` / `"/dev/ttyACM0"`; qemu-kvm only)
    vfioPci = []; # Opt-in VFIO PCI passthrough (`"0000:01:00.0"`; qemu-kvm + `LimitMEMLOCK=infinity`)
  };
  network = {
    mode            = "passt"; # "passt" (default rootless NAT) | "slirp" | "offline" | "tap" (opt-in L2 tap, qemu-kvm only)
    forwardPorts    = [];      # Explicit port mappings (`{ host = 8080; guest = 8080; }`)
    devPreviewPorts = [];      # Loopback-only Host dev preview ports (e.g. `[ 3000 5173 ]` -> `127.0.0.1:<p>`)
    tapIface        = null;    # Required when `mode = "tap"` (e.g. `"tap-lab0"`)
    tapBridge       = null;    # Optional bridge label metadata
  };
};
```

### 1.2 Declaring Named VMs in `kikko.nix` (`vms = { ... };`)
Because `normalizeFleet` recursively merges every dictionary in `kikkoVars.vms` over `defaultVm` (via `mergeVmDicts`), you can declare named VMs in pure Nix without calling any helper functions—and insert, remove, reorder, or customize VMs at any time without shifting any other VM's disk or workspace:

* **Single Lean Daily-Driver Sandbox (the default in [`kikko.nix`](../kikko.nix))**:
  ```nix
  vms = {
    sandbox = guests.sandbox; # 1 lean VM (`sandbox` — calm Waybar `SANDBOX ■` badge)
  };
  ```

* **Scaling Out to a Multi-VM Fleet (`guests.sandbox [ "work" "agent" ]` or `guests.presets.classic`)**:
  ```nix
  vms = {
    sandbox = guests.sandbox [ "work" "agent" ]; # Expands to sandbox.work, sandbox.agent (sharing 1 SquashFS image)
  };
  ```

* **Customizing Individual Named VMs with Pure Nix Dictionaries**:
  You only need to specify the keys you want to override in each dictionary—omitted keys automatically inherit from `defaultVm`:
  ```nix
  vms = {
    # 1. Singleton baseline VM (`vmshell dev`, `/home/dev/workspaces/dev`)
    dev = guests.sandbox;

    # 2. Windows (.exe) Wine Wayland GUI sandbox (`vmshell win`, `vmgui win`)
    win = {
      description = "Linux + Windows Wine GUI Sandbox";
      gui.windows.enable = true;
    };

    # 3. Dedicated Functional / Lisp VM (`vmshell lisp`)
    lisp = {
      languages = {
        clojure       = true;
        clojurescript = true;
        haskell       = true;
        ocaml         = true;
        sbcl          = true;
      };
    };

    # 4. Dedicated Embedded & Linux Cross-Compilation VM with 128 GiB disk (`vmshell cross`)
    cross = {
      diskSizeGiB  = 128;
      cross.enable = true;
    };
  };
  ```

---

## 2. Architectural Design: Content-Addressed SquashFS Deduplication (`profileKey`) & Hash-Derived Kernel IDs

When a workstation defines multiple Guest VMs, evaluating `pkgs.nixos` and building a `make-squashfs.nix` store image for each VM independently would waste hours of build time and tens of gigabytes of disk space whenever multiple VMs share the same software configuration.

[`lib/engine.nix`](../lib/engine.nix) solves both image deduplication and zero-shift kernel addressing:
1. **`normalizeFleet`** expands `kikkoVars.vms` into individual VM records (`id`, `groupKey`, `guestCid`, `vsockPort`, `audioVsockPort`, `fido2VsockPort`, `clipboardVsockPort`, `projId`) and computes:
   * A deterministic 16-character SHA-256 **`profileKey`** over each VM's effective software specification (`{ kernelId, kernelPatchSpecs, extraKernelParams, extraSysctl, storeBackend, languages, domains, lsp, helix, gui, audio, fido2, broker, cross, swapFileGiB, extraPackageNames, packagePatchSpecs, provisionDirectiveSpecs, extraShareMounts, rootfsRouteForVm, env, shellAliases, bootScript, userInitScript }`) — **excluding** `id` so identical VMs share one Guest `/nix/.ro-store` image while setting `/proc/sys/kernel/hostname` dynamically from `kikko.vm_id=<id>` at boot (`dev@<vm-name>`).
   * Deterministic collision-free SHA-256-derived integers (`allocateHashOffsets`) from `vm.id` for `vhost-vsock` Context ID (`guestCid` in `1000..50999`), Wayland forwarding port (`vsockPort` in `10000..59999`), mediated peripheral sidecar ports (`audioVsockPort`, `fido2VsockPort`, `clipboardVsockPort`), and workspace quota project ID (`projId` in `1000..50999`).
   * **Strict Zero Host `/nix/store` Sharing Across All 3 `storeBackend` Modes**: Unlike `astro/microvm.nix` (which defaults to sharing the entire Host `/nix/store` over `virtiofs`/`9p`, leaking Host store contents and `st_nlink` metadata), Kikko enforces `virtualisation.mountHostNixStore = false` via build-time NixOS assertions on every VM:
     * `"squashfs"` *(default)*: Immutable uncompressed SquashFS image (`make-squashfs.nix`, `-noI -noId -noD -noF -noX` so builds finish in seconds without CPU decompression overhead) over read-only `virtio-blk`.
     * `"erofs"` (`vmLib.mixins.erofsStore`): Block-aligned LZ4HC EROFS image (`mkfs.erofs -zlz4hc --tar=f`) over read-only `virtio-blk` for sub-millisecond random page-cache reads.
     * `"hardlink-virtiofs"` (`vmLib.mixins.hardlinkVirtiofsStore` / `vmLib.mixins.fastStore`): A `flock`-serialized root `ExecStartPre` helper (`kikko-prepare-vfs-store`) materializes an isolated, **closure-scoped directory** (`/nix/.kikko-vm-closures/<profileKey>`, owned by `root:root`) containing strictly the paths listed in `guestClosureInfo/store-paths` (plus `nix-path-registration`) via same-mount zero-space in-process `FICLONE` CoW reflinks (`btrfs`/`bcachefs`/`xfs`), mounted kernel-read-only exclusively inside the dedicated per-VM `kikko-virtiofs-{vm,app}@<slot>.service` unit (`BindReadOnlyPaths = [ "-/nix/.kikko-vm-closures/<profileKey>" ]`) and served via `virtiofsd --sandbox=namespace --seccomp=kill --readonly`—eliminating image compression time during rapid iteration without ever exposing `/nix/store`, Host `st_nlink` reference counts, or cross-VM store mutation.
2. **`uniqueVmProfiles`** in [`modules/guest/default.nix`](../modules/guest/default.nix) evaluates `mkGuestVmProfile` **strictly once per unique `profileKey`**.
   * When `vms = { sandbox = guests.sandbox [ "alpha" .. "juliet" ]; };`, all 10 VMs (`sandbox.alpha`..`sandbox.juliet`) produce the exact same `profileKey`, so Nix builds **only 1 SquashFS image**.
   * When `vms` has **2 Systems VMs + 2 Web VMs + 1 Windows GUI Dev VM**, Nix builds **only 3 SquashFS images**—each containing strictly the compilers, LSPs (including per-profile AOT-compiled `lsp.fnl` and `conjure.fnl` Neovim configs), and runtimes required by that role.
3. **`start-ai-vm-instance` (`ai-vm@<name>.service`)** — implemented in zero-crate static-PIE `musl` Rust (`kikko-vm-cli`) — reads the root-verified JSON manifest `/etc/kikko/vms/<name>.json` (plus `/etc/kikko/vm-runtime.json`) to launch each VM with its `profileKey`'s kernel, initrd, and SquashFS/EROFS/closure-reflinked store, while applying per-VM disk size, workspace quota, vCPU%, and RAM% limits even among VMs that share a store image.

```mermaid
flowchart LR
    subgraph Flake["kikko.nix (vms = { ... })"]
        S1["sys = guests.systems ['linux' 'embed']\n(sys.linux, sys.embed)"]
        S2["web = guests.web ['app' 'api']\n(web.app, web.api)"]
        S3["win = guests.windows-dev\n(win)"]
    end

    subgraph Profiles["uniqueVmProfiles (Content-Addressed by profileKey)"]
        P1["SquashFS #1 (systems)\nC, C++, Rust, Zig, ASM + Wayland GUI"]
        P2["SquashFS #2 (web)\nTS/JS, Python, Go, ClojureScript + GUI"]
        P3["SquashFS #3 (windows-dev)\nMinGW + MSVC cargo-xwin + Wine Wayland"]
    end

    S1 --> P1
    S2 --> P2
    S3 --> P3
```

---

## 3. Named Presets (`guests.presets.*`) & Extending Presets with `//`

For users who prefer a ready-made fleet configuration, [`guests/default.nix`](../guests/default.nix) ships with 6 attribute-set presets (and because every preset is a plain Nix attribute set, you can customize or extend any preset inline via `vms = guests.presets.specialist // { audit = guests.minimal; };`):

| Preset (`vms = ...`) | Named VMs | Unique SquashFS Images | Target Audience & Rationale |
| :--- | :---: | :---: | :--- |
| **`guests.presets.solo`**<br>*(alias: `guests.presets.one`)* | **`main`**<br>*(1 VM)* | **1** | **Single-VM User**: Wants one daily-driver sandbox VM (`main`) with mainstream languages + Linux Wayland GUI forwarding. Typing `vmshell` or `vmgui` with **no arguments** always connects to `main`. |
| **`guests.presets.lazy`** | **`sandbox.work`, `sandbox.agent`, `sandbox.scratch`**<br>*(3 VMs)* | **1** | **The "Zero-Decision" Preset**: 3 identical "batteries-included" boxes (`sandbox.work`, `sandbox.agent`, `sandbox.scratch`: Pragmatic Languages + Linux Wayland GUI + Windows Wine `.exe` GUI runtime) sharing a single SquashFS closure. |
| **`guests.presets.classic`**<br>*(alias: `guests.presets.ten`)* | **`sandbox.alpha`..`sandbox.juliet`**<br>*(10 VMs)* | **1** | **Classic 10-VM Fleet**: `sandbox = guests.sandbox [ "alpha" .. "juliet" ];` (`sandbox.alpha`..`sandbox.juliet`). |
| **`guests.presets.guiWorkstation`** | **`gui.alpha..charlie`, `wine.alpha..bravo`**<br>*(5 VMs)* | **2** | **Desktop GUI Tester**: `gui.alpha..charlie` are lean Linux Wayland/X11 GUI VMs (`gui-run` + `gui-headless-shot`); `wine.alpha..bravo` add the full Windows Wine Wayland + DXVK runtime (`wine-gui`). |
| **`guests.presets.specialist`**<br>*(alias: `guests.presets.atelier`)* | **`systems.alpha..bravo`, `web.alpha..bravo`, `hyprland`, `functional`, `enterprise`, `cross`, `windows.alpha..bravo`**<br>*(10 VMs)* | **7** | **Role-Specialized Polyglot Fleet**: Each named entry is purpose-built:<br>• `systems.alpha..bravo` (**`systems`**): C, C++, Rust, Zig, ASM, Ada, D, Hare, Nim, V<br>• `web.alpha..bravo` (**`web`**): TS/JS, Python, Go, Ruby, ClojureScript, Elm, Gleam<br>• `hyprland` (**`hyprland-dev`**): Hyprland Core C++26, QuickShell & Qt6 QML<br>• `functional`: Haskell, OCaml, SML, Clojure, SBCL, Guile, Gambit, Chicken, Janet<br>• `enterprise`: Java 25, Mandrel GraalVM, Scala, C#/.NET, F#/Fable, Swift, Obj-C<br>• `cross` (**`cross-linux`**): AArch64, RISC-V, ARM, musl, WASI + `qemu-user-static`<br>• `windows.alpha..bravo` (**`windows-dev`**): MinGW + MSVC `cargo-xwin` + Wine Wayland + `.msi`/`.exe` packaging |
| **`guests.presets.omni`**<br>*(alias: `guests.presets.maximal`)* | **`omni.alpha`..`omni.juliet`**<br>*(10 VMs)* | **1** | **Turn Everything On Everywhere**: 10 identical VMs (`omni.alpha`..`omni.juliet`) with all 48 programming languages, all 41 LSPs, all 15 domain stacks (`domains.*`), Linux & Windows Wine GUI forwarding, and cross-compilation enabled. |

---

## 4. Additive Composition & Named Instance Expansion (`__functor`)

### 4.1 Callable Guest VM Definitions (`__functor`) & Explicit Sub-Names (`[ "client" "server" ]`)
Nix provides a first-class metaprogramming hook on attribute sets: **`__functor = self: arg: ...`**, which makes a Nix dictionary **callable like a function** via juxtaposition (`vmSpec arg`).

Instead of blind numeric multiplication (which generates opaque anonymous indices), calling any Guest VM definition with a **list of explicit sub-name strings** (`sandbox = guests.sandbox [ "client" "server" ];`) expands those clones under that key's dotted namespace (`sandbox.client`, `sandbox.server`) — matching Nix's own nested attribute syntax (`sandbox.client = ...; sandbox.server = ...;`).

### 4.2 Additive Pure-Nix Mixins (`vmLib.mixins.*`) & Composable Roles (`guests.*`)
If two role dictionaries both set all 50 keys of `languages` (`true` for their own languages and `false` for the other 35+), merging them with `lib.recursiveUpdate` would cause the second dictionary's `false` keys to overwrite the first dictionary's `true` keys.

To make composition **additive (monotonic)** in pure Nix:
* Each capability dictionary in **`vmLib.mixins.*`** (`minimal`, `minimalGui`, `pragmatic`, `gui`, `noGui`, `headlessGui`, `windowsGui`, `crosvmGpu`, `gpuAccel`, `audio`, `audioMic`, `fido2`, `explicitClipboard`, `erofsStore`, `hardlinkVirtiofsStore`, `fastStore`, `helix`, `helixVimMode`, `noHelix`, `ante`, `noGemini`, `strictGuestKernel`, `reHardwareKernel`, `ephemeral`, `dispVm`, `hardwarePassthrough`, `tapNetwork`, `systems`, `rust`, `cpp`, `web`, `jvm`, `dotnet`, `apple`, `enterprise`, `functional`, `lisp`, `clojureDialects`, `scientific`, `mobile`, `flutter`, `hyprland`, `crossLinux`, `crossEmbedded`, `crossWindows`, `windowsDev`, `qa`, `ux`, `dba`, `gamedev`, `netadmin`, `pentest`, `streaming`, `video`, `webdev`, `webmaster`, `ai`, `robotics`, `embedded`, `office`, `tailscale`, `syncthing`, `localsend`, `filen`, `remoteDev`, `allDomains`, `allLanguages`, `omni`) is a **partial Nix dictionary** that **only sets the keys it enables (`true`)** (via `enableLangs` and `domains.*`).
* Only `vmLib.mixins.minimal` (and `minimalGui`) resets the 48-language and 15-domain slate to `false`.
* Every Guest VM definition in **`./guests/<name>`** is both a complete standalone VM dictionary **and** carries its additive `_delta` so roles, mixins, `vmTemplate`, and explicit sub-name lists can be combined in three pure-Nix ways without clobbering each other:

1. **Chaining Callable Guest VM Definitions (`__functor`)**:
   ```nix
   vms = {
     # 2 named Systems VMs (`sys.linux`, `sys.embed`)
     sys = guests.systems [ "linux" "embed" ];

     # Union Systems + Lisp + Windows Wine GUI + 85% RAM cap across `poly.work` & `poly.agent`:
     poly = guests.systems guests.lisp guests.windows-gui { maxRamPercent = 85; } [ "work" "agent" ];
   };
   ```
2. **Using `mixins = [ ... ];` & `instances = [ ... ];` Inside Any Plain Nix VM Dictionary**:
   ```nix
   vms = {
     jvm-dotnet = {
       description = "Combined JVM, .NET & Windows Wine GUI Sandbox";
       mixins      = [
         vmLib.mixins.minimalGui
         vmLib.mixins.jvm
         vmLib.mixins.dotnet
         vmLib.mixins.windowsGui
       ];
       instances = [ "app" "ci" ]; # -> jvm-dotnet.app, jvm-dotnet.ci
     };
   };
   ```
3. **Using `vmLib.combine [ ... ]`**:
   ```nix
   vms = {
     rust-emb = vmLib.combine [
       vmLib.mixins.minimalGui
       vmLib.mixins.rust
       vmLib.mixins.crossEmbedded
       { instances = [ "stm32" "esp32" ]; }
     ];
   };
   ```

### 4.3 Compartmentalized App VMs, `crosvm-gpu` Zero-Copy Wayland & Mediated `AF_VSOCK` Peripherals
Inspired by Spectrum OS and `d2b` (*Double Dutch Bus*), Kikko integrates four VMM backends (`"qemu-kvm"`, `"microvm"`, `"cloud-hypervisor"`, and `"crosvm"`) plus narrow, brokered `AF_VSOCK` peripheral channels without adding any second VM framework:

```nix
appVms = {
  # GPU-accelerated zero-copy Wayland (`crosvm` + `virtio-gpu` cross-domain + `wayland-proxy-virtwl`),
  # playback-only audio, Fuzzel-confirmed CTAPHID FIDO2 WebAuthn, explicit clipboard, and EROFS store:
  firefox = guests.app-firefox [
    vmLib.mixins.crosvmGpu
    vmLib.mixins.explicitClipboard
    vmLib.mixins.erofsStore
  ];
  libreoffice = guests.app-libreoffice vmLib.mixins.explicitClipboard;
};
```

* **Zero-Copy `crosvm-gpu` (`vmLib.mixins.crosvmGpu`, App VMs only)**: Keeps `DRM = no` on all AI coding sandboxes, while selecting `linuxPackages_hardened_lts_guest_gpu` (`DRM = module`, `DRM_VIRTIO_GPU = module`, `UDMABUF = yes`; physical GPU drivers `DRM_{AMDGPU,I915,XE,NOUVEAU,RADEON} = no`), running `crosvm run --gpu context-types=cross-domain:virgl2 --wayland-sock ...` via Kikko's static-PIE `musl` Rust `SCM_RIGHTS` FD-preserving Wayland relay (`rust/bins/kikko-wayland-relay/src/main.rs`), and running `wayland-proxy-virtwl --virtio-gpu --tag="[<vm>] "` inside the Guest.
* **Playback-Only PipeWire Audio (`vmLib.mixins.audio`, default on `app-firefox`)**: Keeps `SOUND = no` in the Guest kernel and streams PulseAudio over `AF_VSOCK` to Host `$XDG_RUNTIME_DIR/pulse/kikko-vm-playback`, where a WirePlumber 0.5 `PermissionManager` Lua policy enforces `Perm.NONE` on `Audio/Source*`, `Stream/Input/Audio*`, and `Video/Source*` unless `vmLib.mixins.audioMic` (`audio.mic = true`) is explicitly applied.
* **Mediated CTAPHID / FIDO2 Security-Key Proxy (`vmLib.mixins.fido2`, default on `app-firefox`)**: Keeps `USB = no` in the Guest kernel, registers a virtual `0xF1D0` 64-byte CTAPHID device via `/dev/uhid` (`rust/bins/kikko-fido2-guest/src/main.rs`, static-PIE `musl` Rust), and proxies strictly `0xF1D0` Host `/dev/hidraw*` frames (`rust/bins/kikko-fido2-broker/src/main.rs`, pure static-PIE `musl` Rust with zero embedded scripting VM), blocking `authenticatorReset` (`0x07`), `ClientPIN` `setPIN`/`changePIN`, and vendor commands (`0x40..0x7F`) while prompting on Host Hyprland via monochrome `fuzzel --dmenu` before every `MakeCredential` / `GetAssertion` / `ClientPIN` / `U2F` ceremony (`fido2.confirmTouch = true`).
* **Cross-Realm URL & Explicit Clipboard Brokers (`kikko-open`, `kikko-broker`, `kikko-clip`)**: Inside headless/sandboxed VMs, `$BROWSER` and `xdg-open` point to `kikko-open`, forwarding validated `http(s)://` URLs over `AF_VSOCK` port `9900` to Host `kikko-url-broker.service` for Fuzzel confirmation into `kikko-app firefox`. Explicit clipboard transfers run via `kikko-clip push --gui` (`Super + Alt + V`) and `kikko-clip pull --gui` (`Super + Alt + Shift + V`).
* **Configurable Host & Guest UART Serial Consoles (`serialConsole` in [`kikko.nix`](../kikko.nix) + `vmLib.mixins.{serialConsole,noSerialConsole}`)**: `serialConsole = { host = false; guests = true; hostPort = "ttyS0"; hostBaud = 115200; hostUnit = 0; }` independently gates physical/IPMI Host `ttyS0` (`GRUB2` + kernel `console=` + `serial-getty@ttyS0`) and Guest/App VM emulated 16550A UART `ttyS0` (`-serial stdio` + `serial-getty@ttyS0` vs. `-serial none`), while per-VM `vmLib.mixins.noSerialConsole` / `vmLib.mixins.serialConsole` override the fleet default without affecting VirtIO `hvc0`/`hvc1` (`vmshell`) consoles.
* **Compartmentalized Omarchy & Productivity `appVms` Catalog**: Beyond `guests.app-firefox` and `guests.app-libreoffice` (`libreoffice-fresh`, `hunspell`, `pdfarranger`, `poppler-utils`, `qpdf`, `pandoc`, `xournalpp`), [`./guests/`](../guests/default.nix) ships ready-to-enable compartmentalized App VMs (`kikko-app <name>`) so browsers, media tools, encrypted messengers, and file-sync daemons never execute on the Host hypervisor:
  * **Media & Studio**: `guests.app-obs` (`wrapOBS` + `wlrobs`, `obs-vkcapture`, `obs-pipewire-audio-capture`, `obs-websocket`, `ffmpeg-full`, mediated `audioMic`), `guests.app-kdenlive` (`kdePackages.kdenlive`, `shotcut`, `ffmpeg-full`, `audacity`).
  * **Omarchy Remote & Sync**: `guests.app-localsend` (LAN TCP+UDP `53317` peer transfer via `passt` + `kikko-mcast-join` `224.0.0.167` passive IGMP membership, auto-opening `53317/tcp+udp` in `@app_{tcp,udp}_allowed_ports` while running), `guests.app-syncthing` (`syncthing` P2P folder sync + `syncthingtray` Wayland GUI & `127.0.0.1:8384` loopback Web UI; optional direct LAN sync via `kikko-lan window syncthing 30m`), `guests.app-filen` (zero-knowledge encrypted cloud drive `filen-desktop` + `filen-cli`).
  * **Notes, Graphics, IDE & Messaging**: `guests.app-obsidian` (Markdown knowledge base), `guests.app-pinta` (quick raster annotation), `guests.app-antigravity` (opt-in unfree Google Antigravity GUI agentic IDE; requires `system.allowUnfree = true`), `guests.app-signal` (`signal-desktop` with `explicitClipboard` and playback audio).

### 4.4 Gated Domain Stacks (`domains.*`) & 23 Vendored Webdev Project Templates

Every specialized workflow stack is **strictly Guest VM-isolated** (`domains.<name> = false` by default in `defaultVmDict` and banned on Host via `vmLib.defineHost`). Enable any domain individually via `domains.<name> = true`, compose via `vmLib.mixins.<name>`, or instantiate its dedicated `./guests/<name>` blueprint:

| Blueprint (`guests.*`) | Domain Toggle / Mixin | Key Isolated Tooling & Guest Services |
| :--- | :--- | :--- |
| **`guests.clojure`** | `mixins.clojureDialects` | JVM `clojure` + `clojurescript` + all 3 native/cross-host Clojure dialects: `carp`, `clojuredart` (`cljd` + `flutter`), `let-go` (`lg` Go VM + nREPL). |
| **`guests.qa`** | `domains.qa` / `mixins.qa` | End-to-end, load, API & property testing: `playwright-test` + Chromium/Firefox/WebKit drivers, `k6`, `vegeta`, `locust`, `hurl`, `hypothesis`, `bats`, `hyperfine`, `trivy`, `jq`. |
| **`guests.wine-app`** *(alias `wineApp`)* | `guests.windows-gui` + `mixins.audio` | General-purpose Win32/.NET desktop application bottle (`wine-gui`, `wine-install`, `winetricks`, DXVK/VKD3D, automatic ClearType + synced `/usr/local/share/fonts`, playback `audio`), composable with any domain (`guests.wine-app vmLib.mixins.embedded`). |
| **`guests.ux`** | `domains.ux` / `mixins.ux` | Accessibility, CWV & UI/vector design: `lighthouse`, `playwright-test` visual regression, `inkscape`, `krita`, `gimp`, `imagemagick`, `libwebp`, `libavif`, `freerdp`. |
| **`guests.ux-wine`** *(alias `uxWine`)* | `guests.wine-app` + `mixins.ux` | Wine-enabled UX & Win32/.NET prototyping VM layered cleanly atop `guests.wine-app` (`wine-gui`, `wine-install`, `domains.ux`; live-checkpoint via `ai-vm-ctl checkpoint ux activated`). |
| **`guests.dba`** | `domains.dba` / `mixins.dba` | PostgreSQL 17, MariaDB, SQLite, Valkey, DuckDB, ClickHouse + `pgcli`, `mycli`, `litecli`, `usql`, `lazysql`, `harlequin`, `sqlfluff`, `dbmate`, `atlas`, `sqitchPg`, `sqitchSqlite`. |
| **`guests.gamedev`** | `domains.gamedev` / `mixins.gamedev` | `godot_4`, `blender`, `raylib`, `SDL2`, `sdl3`, `love`, `tiled`, `libresprite`, `glslang`, `shaderc`, `spirv-tools`, `vulkan-tools` + playback `audio`. |
| **`guests.netadmin`** | `domains.netadmin` / `mixins.netadmin` | `wireshark`, `tshark`, `termshark`, `tcpdump`, `nmap`, `mtr`, `iperf3`, `ipcalc`, `bandwhich`, `trippy`, `doggo`, `dnsutils`, `netcat-gnu`, `socat`, `frr`, `wireguard-tools`, `nftables`, `net-snmp`. |
| **`guests.pentest`** *(alias `defcon`)* | `domains.pentest` / `mixins.pentest` | **DefCon Security Research & Reversing VM** (`explicitClipboard`): `metasploit`, `burpsuite`, `zap`, `mitmproxy`, `caido-cli` + `caido-desktop`, `sqlmap`, `ffuf`, `feroxbuster`, `gobuster`, `nuclei`, `httpx`, `subfinder`, `nmap`, `rustscan`, `masscan`, `ghidra`, `rizin`, `radare2`, `iaito`, `gdb` + `gef`, `pwntools`, `ropper`, `scapy`, `aflplusplus`, `checksec`, `one_gadget`, `ropgadget`, `tcpdump`, `wireshark-cli`, `binwalk`, `imhex`, `fq`, `frida-tools`, `hashcat`, `john`, `thc-hydra`, `impacket`, `netexec`, `bloodhound-ce` + `bloodhound-py`, `responder`, `aircrack-ng`, `kismet`, `bettercap`, `yara`, `cyberchef`, `rtl-sdr`, `hackrf`, `urh`, `flashrom`. |
| **`guests.pentest-hw`** *(alias `pentestHw`)* | `guests.pentest` + `mixins.reHardwareKernel` | **Hardware-Hacking & RE Lab VM**: Layers the opt-in `re-hardware` Guest kernel (`USB` xHCI/CDC-ACM/FTDI/CP210x/CH341/PL2303/HIDRAW, `AF_PACKET`, `BPF`, `DEBUGFS`, `FTRACE`, `KPROBES`, `PERF_EVENTS`, relaxed debugging sysctls) onto `guests.pentest` for pairing with `vmLib.mixins.hardwarePassthrough` (`usb`, `serial`, `vfioPci` with per-VM scoped systemd `DeviceAllow`) and `vmLib.mixins.tapNetwork` (`network.mode = "tap"`). |
| **`guests.streaming`** | `domains.streaming` / `mixins.streaming` | `wrapOBS` (`wlrobs`, `obs-vkcapture`, `obs-pipewire-audio-capture`, `obs-websocket`), `ffmpeg-full`, `streamlink`, `yt-dlp`, `mpv`, `v4l-utils` + mediated `audioMic`. |
| **`guests.video`** | `domains.video` / `mixins.video` | `kdePackages.kdenlive`, `shotcut`, `ffmpeg-full`, `mediainfo`, `mkvtoolnix`, `handbrake`, `frei0r`, `audacity`, `sox` + playback `audio`. |
| **`guests.webdev`** | `domains.webdev` / `mixins.webdev` | Full-stack polyglot web compilers/runtimes (20 languages) + `hugo`, `live-server`, `luarocks`, `openresty`, `maven`, `gradle`, `Mojolicious`, and all **23 vendored starter templates** at `/usr/share/kikko/templates/webdev/<stack>`. |
| **`guests.webmaster`** | `domains.webmaster` / `mixins.webmaster` | Website monitoring, TLS, proxies & SMTP alerting: `prometheus`, `prometheus-blackbox-exporter`, `prometheus-alertmanager`, `gatus`, `uptime-kuma`, `msmtp`, `swaks`, `mailpit`, `certbot`, `step-cli`, `caddy`, `nginx`, `goaccess`, `lychee`, `hey`, `siege`. |
| **`guests.ai`** *(alias `ml`)* | `domains.ai` / `mixins.ai` | CV, ML, NN, RL & Local LLM (`128 GiB` disk): `ollama` (`kikko-guest-ollama.service` on `127.0.0.1:11434`), `llama-cpp`, PyTorch, Torchvision, OpenCV4, Scikit-Learn, NumPy, SciPy, Pandas, Polars, Gymnasium, Transformers, HuggingFace Hub, Safetensors, ONNX Runtime, JupyterLab, TensorBoard. |
| **`guests.robotics`** | `domains.robotics` / `mixins.robotics` | Physics simulation, perception & middleware: `mujoco`, `bullet`, `pybullet`, `eigen`, `pcl`, `opencv`, `opencv4`, `urdfdom`, `pymavlink`, `zenoh`, `can-utils`. |
| **`guests.embedded`** | `domains.embedded` / `mixins.embedded` | Firmware & SBC bring-up (`crossEmbedded`): `openocd`, `probe-rs-tools`, `dfu-util`, `esptool`, `picotool`, `avrdude`, `stm32flash`, `platformio-core`, `west`, `dtc`, `ubootTools`, `minicom`, `picocom`, `tio`, `sigrok-cli`, `pulseview`, `flashrom`. |
| **`guests.remote`** | `domains.remote.*` / `mixins.remoteDev` | Omarchy-inspired VM-isolated mesh & sync: userspace `tailscaled --tun=userspace-networking --socks5-server=127.0.0.1:1055` (`kikko-guest-tailscaled.service` — zero Host WireGuard/TUN interface), `syncthing` + `syncthingtray` (`kikko-guest-syncthing.service`), `localsend`, `filen-cli` + `filen-desktop`. |

#### Copying the 23 Vendored Webdev Starter Templates (`cp -R`)

When `domains.webdev = true` (enabled automatically in `guests.webdev` and `guests.omni`, or added to any VM via `vmLib.mixins.webdev`), Kikko mounts `pkgs.kikko-webdev-templates` from [`resources/templates/webdev/`](../resources/templates/webdev/README.md) at **`/usr/share/kikko/templates/webdev`** (`$KIKKO_WEBDEV_TEMPLATES`).

Because `/usr/share/kikko/templates/webdev` links into the immutable read-only Guest `/nix/store` (`0444`/`0555` files), scaffold any project into your writable workspace with `cp -r` followed by `chmod -R u+w` (preserving `+x` on binstubs such as `rails/bin/*`):

```bash
# List all 23 vendored templates and read the catalog overview:
ls /usr/share/kikko/templates/webdev
glow /usr/share/kikko/templates/webdev/README.md

# Copy any starter into your writable workspace and run it (see each stack's README.md):
cp -r /usr/share/kikko/templates/webdev/axum ~/workspace/my-axum-app
chmod -R u+w ~/workspace/my-axum-app
cd ~/workspace/my-axum-app
glow README.md
```

| Language | Template Directory (`/usr/share/kikko/templates/webdev/<stack>`) | Framework & Entrypoint |
| :--- | :--- | :--- |
| **C#** | [`aspnet-core`](../resources/templates/webdev/aspnet-core/README.md) | ASP.NET Core Minimal API (`Program.cs`, `App.csproj`) |
| **Dart** | [`jaspr`](../resources/templates/webdev/jaspr/README.md) | Jaspr SSR/Static Dart Web (`lib/main.dart`, `pubspec.yaml`) |
| **Elixir** | [`phoenix`](../resources/templates/webdev/phoenix/README.md) | Phoenix + Bandit single-tree app (`mix.exs`, `lib/kikko_app.ex`) |
| **F#** | [`falco`](../resources/templates/webdev/falco/README.md) | Falco functional routing on Kestrel (`Program.fs`, `App.fsproj`) |
| **Gleam** | [`wisp`](../resources/templates/webdev/wisp/README.md) | Wisp + Mist BEAM HTTP server (`gleam.toml`, `src/kikko_wisp_app.gleam`) |
| **Go** | [`hugo`](../resources/templates/webdev/hugo/README.md) | Hugo static site with monochrome `vim-preto` base layout (`hugo.toml`, `layouts/`) |
| **Java** | [`spring-boot`](../resources/templates/webdev/spring-boot/README.md), [`vertx`](../resources/templates/webdev/vertx/README.md) | Spring Boot 3 REST (`pom.xml`) & Eclipse Vert.x reactive HTTP (`pom.xml`) |
| **JS / TS** | [`astro`](../resources/templates/webdev/astro/README.md), [`nextjs`](../resources/templates/webdev/nextjs/README.md) | Astro 5 (`src/pages/index.astro`) & Next.js 15 App Router TypeScript (`app/page.tsx`) |
| **Julia** | [`genie`](../resources/templates/webdev/genie/README.md) | Genie.jl web & JSON server (`Project.toml`, `app.jl`) |
| **Lua** | [`lapis`](../resources/templates/webdev/lapis/README.md) | Lapis on `cqueues` / OpenResty (`config.lua`, `app.lua`) |
| **OCaml** | [`dream`](../resources/templates/webdev/dream/README.md) | Dream type-safe async web framework (`dune-project`, `bin/main.ml`) |
| **Perl** | [`mojolicious`](../resources/templates/webdev/mojolicious/README.md) | `Mojolicious::Lite` real-time web starter (`app.pl`, `cpanfile`) |
| **PHP** | [`laravel`](../resources/templates/webdev/laravel/README.md) | Laravel 12 structure (`composer.json`, `routes/web.php`, `public/index.php`) |
| **Python** | [`django`](../resources/templates/webdev/django/README.md), [`fastapi`](../resources/templates/webdev/fastapi/README.md) | Django 5 (`manage.py`, `app/`) & FastAPI + Uvicorn (`pyproject.toml`, `app/main.py`) |
| **Ruby** | [`rails`](../resources/templates/webdev/rails/README.md) | Full Ruby on Rails 8 + SQLite3 + Hotwire (Turbo Streams + Stimulus) + Propshaft + Importmap + Minitest starter (`Gemfile`, `app/`, `db/migrate/`, `test/`) |
| **Rust** | [`axum`](../resources/templates/webdev/axum/README.md), [`actix-web`](../resources/templates/webdev/actix-web/README.md) | Axum 0.8 + Tokio (`src/main.rs`) & Actix Web 4 (`src/main.rs`) |
| **Scala** | [`play`](../resources/templates/webdev/play/README.md), [`zio-http`](../resources/templates/webdev/zio-http/README.md) | Play Framework 3 Scala 3 (`build.sbt`, `conf/routes`) & ZIO HTTP 3 (`build.sbt`, `Main.scala`) |
| **Swift** | [`vapor`](../resources/templates/webdev/vapor/README.md) | Vapor 4 SwiftPM server (`Package.swift`, `Sources/App/main.swift`) |

#### Licensed Windows & Proprietary Applications (`guests.wine-app`, `guests.ux-wine` & `kikko-win-vm`)

1. **Tier 1 — Wine-Compatible Win32/.NET Apps (`guests.wine-app` / `guests.ux-wine` + `wine-install`)**:
   Declare `wine = guests.wine-app;` (or `ux = guests.ux-wine;` for UX tooling) in [`kikko.nix`](../kikko.nix), start `vmgui ux` on the Host, run `wine-install ~/workspace/Setup.exe` inside `vmshell ux` (or `wine-install prep --dotnet` first), and capture a live zero-downtime QMP-quiesced CoW checkpoint on the Host via `ai-vm-ctl checkpoint ux activated`.
2. **Tier 2 — Full Licensed Windows 10/11 Guest VM under QEMU/KVM + Loopback FreeRDP (`host.windowsKvm = true` + `kikko-win-vm`)**:
   For Adobe Creative Cloud, AppX/MSIX, or WebView2 apps requiring the real Windows NT kernel without installing `libvirtd` or Polkit on the Host, set `windowsKvm = true;` inside `host = vmLib.defineHost { ... };` in [`kikko.nix`](../kikko.nix):
   ```bash
   kikko-win-vm init ux --disk 96G                 # Uncompressed CoW subvolume + OVMF SecureBoot + TPM 2.0
   kikko-win-vm install ux ~/Downloads/Win11.iso   # Auto-mounts signed virtio-win.iso + opens Wayland VNC for OOBE
   kikko-win-vm eject-iso ux                       # Switch to pure headless loopback RDP (InaccessiblePaths=-/run/user)
   kikko-win-vm offline ux                         # Optional: sever Windows internet (passt --no-dns --no-gw + cgroup-BPF IPAddressDeny=any) after activation
   kikko-win-vm checkpoint ux activated            # Live QMP-quiesced CoW subvolume checkpoint (millisecond pause)
   kikko-win-vm rdp ux                             # Native Wayland FreeRDP + \\tsclient\workspace drive share
   ```

#### Bidirectional On-Demand LAN App Port Airlock (`kikko-lan` / `@app_{tcp,udp}_allowed_ports`)

Host `nftables` keeps `chain input { policy drop; }` at boot (`@app_tcp_allowed_ports` and `@app_udp_allowed_ports` start empty) and enforces symmetric LAN radio silence on `chain output` (suppressing outbound `224.0.0.167` / `53317` LocalSend multicast and `21027/udp` + RFC1918 `22000/tcp+udp` Syncthing LAN beacons whenever closed). Launching `kikko-app localsend` automatically opens `53317/tcp+udp` and starts `kikko-mcast-join 224.0.0.167` strictly while `kikko-app-vm@app-localsend.service` runs, or open timed kernel-enforced LAN windows manually via `kikko-lan`:

```bash
kikko-lan window localsend 15m    # Open 53317/tcp+udp for 15m (kernel auto-expiry)
kikko-lan window syncthing 30m    # Open 22000/tcp+udp & 21027/udp for 30m (8384 Web UI stays 127.0.0.1-only)
kikko-lan status                  # Inspect live @app_{tcp,udp}_allowed_ports & remaining TTLs
kikko-lan down all                # Flush all open LAN app ports immediately
```

---

## 5. `void-mklive` & Chimera `cbuild`-Inspired Host & Guest Customization Hooks

Inspired by Void Linux's [`void-mklive`](https://github.com/void-linux/void-mklive) (`-p` packages, `-I` rootfs file overlay, `-v` kernel series, `-C` cmdline, `-S` service/init hooks, `-l` locale, `-k` keymap) and Chimera Linux's [`cports` / `cbuild`](https://github.com/chimera-linux/cports/blob/master/Packaging.md) (`install_file`, `install_files`, `install_dir`, `install_bin`, `install_lib`, `install_man`, `install_license`, `install_link`, `install_completion`, `install_service`, `install_tmpfiles`, `install_sysusers`), both the **Host (`kikkoVars.host`)** and **each Guest VM (`defaultVm`, `vmTemplate`, `vms`)** share the exact same customization field names:

| Chimera / Void Inspiration | Host (`kikkoVars.host.*` / `kikkoVars.*`) | Guest VM (`defaultVm.*` / `vmTemplate` / `vms`) | Description |
| :--- | :--- | :--- | :--- |
| **`-p <pkgs>`** | `host.extraPackages` | `extraPackages` | List of extra packages (`with pkgs; [ htop ripgrep ]`, `pkgs: ...`, `(vmLib.patchPkg "httpx" ./patches/fix.patch)`, or attribute names). |
| **`patches/` (`xbps-src`)** | `host.packagePatches` / `host.kernelPatches` | `packagePatches` / `kernelPatches` | Per-package Nixpkgs overlay patches (`packagePatches.waypipe = ./patches/fix.patch;`) and Linux `boot.kernelPatches` (`kernelPatches = [ ./patches/kvm.patch ];`). |
| **`-I <dir>`** | `rootfs` (`targets = [ "host" ]`) | `rootfs` (`true` or `rootfs.targets`) | Rootfs directory tree (`./rootfs/`) `rsync`'d in full (`rsync -rlptDc`) into `/`. |
| **`install_*` (`cbuild`)** | `host.provision` | `provision` | List of Chimera-inspired provisioning directives (`installFile`, `installFiles`, `installDir`, `installBin`, `installLib`, `installMan`, `installDoc`, `installConf`, `installLicense`, `installFont`, `installLink`, `installCompletion`, `installService`, `installTmpfiles`, `installSysusers`) with optional per-item `patches` and `build` hooks. |
| **`-v <kernel>`** | `host.kernel` | `kernel` | Kernel selector: `"hardened-lts"` (default: Linux 6.18 LTS + PlagueOS-style whittled Host vs. `virtio`-only Guest Kconfig), `"6.18"` (`"lts"`), `"6.12"`, `"6.6"`, `"latest"`, `"hardened"`, `"zen"`, `"xanmod"`, `"rt"`, or a custom `pkgs: ...` function. |
| **`-C <cmdline>`** | `host.extraKernelParams` | `extraKernelParams` | Extra kernel command-line parameters (plus `host.extraSysctl` / `extraSysctl` for `/proc/sys` tunables). |
| **`-S` / Hooks** | `host.bootScript`, `host.userInitScript`, `host.env`, `host.shellAliases` | `bootScript`, `userInitScript`, `env`, `shellAliases` | Root boot script, user init script, session environment variables, and shell aliases. |
| **`-l` / `-k`** | `timeZone`, `locale`, `consoleKeyMap`, `xkbLayout`, `xkbVariant`, `xkbOptions` | *(Inherited by Guest VMs)* | System timezone, UTF-8 locale, TTY keymap, and Wayland/XKB keyboard layout/options. |
| *(QEMU Net/FS)* | — | `network`, `extraShares` | Per-VM `"slirp"` or `"passt"` NAT with `forwardPorts = [ { host = 8080; guest = 8080; } ]` or `"offline"` (`-nic none` air-gapped VM), plus extra Host->Guest VirtIO-9p/VirtioFS mounts. |

### 5.1 Custom Linux Kernels (`kernel = "hardened-lts"` / `"zen"` / `"6.18"`) & Air-Gapped VMs
Because each Guest VM boots its own kernel and initrd directly via QEMU `-kernel` / `-initrd`, different named VMs in `kikkoVars.vms` can run completely different Linux kernels and network policies:

```nix
vms = {
  # `fast.alpha`, `fast.bravo`: Fast compile-farm VMs running linux-zen with CPU mitigations off
  fast = guests.systems vmLib.mixins.fastBuildKernel [ "alpha" "bravo" ];

  # `audit`: Hardened, 100% air-gapped VM (`linux-hardened` + `-nic none`) for auditing untrusted code
  # (`vmshell audit`, `vmgui audit`, and `~/workspace` still work over virtio-vsock and virtiofs / opt-in virtio-9p!)
  audit = guests.sandbox vmLib.mixins.hardenedKernel vmLib.mixins.airgapped {
    description = "Air-gapped linux-hardened sandbox VM (no NIC; vsock & workspace only)";
  };

  # `web`: Web VM forwarding localhost:8080 and localhost:5173 from Host to Guest
  web = guests.web {
    network.forwardPorts = [
      { host = 8080; guest = 8080; }
      { host = 5173; guest = 5173; }
    ];
  };

  # `win`: Pre-Warmed Windows GUI VM — Initializes ~/.wine headlessly on boot, enables
  # Wine Wayland + ClearType, and links synced ./rootfs/usr/local/share/fonts into C:\windows\Fonts
  win = guests.windows-dev {
    rootfs = true;
    userInitScript = ''
      export WINEDEBUG=-all
      if [ ! -d "$HOME/.wine/drive_c" ]; then
        wineboot --init
        wineserver --wait
        wine reg add "HKCU\\Control Panel\\Desktop" /v FontSmoothing /t REG_SZ /d 2 /f
        wine reg add "HKCU\\Control Panel\\Desktop" /v FontSmoothingType /t REG_DWORD /d 2 /f
        wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /t REG_SZ /d "wayland,x11" /f
      fi
      mkdir -p "$HOME/.wine/drive_c/windows/Fonts"
      for fdir in "/usr/local/share/fonts" "$HOME/.local/share/fonts"; do
        if [ -d "$fdir" ]; then
          find "$fdir" -type f \( -iname '*.ttf' -o -iname '*.otf' -o -iname '*.ttc' \) \
            -exec ln -sf {} "$HOME/.wine/drive_c/windows/Fonts/" \;
        fi
      done
    '';
  };
};
```

---

## 6. `./rootfs` Rootfs Overlay Tree (`rsync`'d in Full) & Chimera-Inspired `vmTemplate`

Inspired by Chimera Linux's `cbuild` (`install_file`, `install_files`, `install_dir`, `install_bin`, `install_lib`, `install_man`, `install_license`, `install_link`, `install_completion`, `install_service`, `install_tmpfiles`, `install_sysusers`) and Void Linux's `void-mklive -I <includedir>`, Kikko provides two complementary ways to stage arbitrary files, binaries, libraries, fonts, headers, man pages, completions, services, and `/etc` or `$HOME` configs:

### 6.1 `./rootfs` Rootfs Overlay Tree (`rsync`'d in Full)
Rather than memorizing special magic directory names, **`./rootfs/`** is a literal root filesystem tree whose child directory hierarchy mirrors `/`:
* `./rootfs/usr/local/share/fonts/BerkeleyMono.ttf` (or `.zip`/`.7z`/`.tar.*` archives, which are unpacked automatically) -> `/usr/local/share/fonts/...` (indexed by Fontconfig + `fc-cache -f`)
* `./rootfs/usr/local/bin/my-tool` -> `/usr/local/bin/my-tool` (on `PATH`)
* `./rootfs/usr/local/lib/libfoo.so` -> `/usr/local/lib/libfoo.so` (on `LIBRARY_PATH`)
* `./rootfs/usr/local/include/foo.h` -> `/usr/local/include/foo.h` (on `C_INCLUDE_PATH` / `CPLUS_INCLUDE_PATH`)
* `./rootfs/usr/local/share/man/man1/my-tool.1.scd` -> compiled via `scdoc` and synced to `/usr/local/share/man/man1/my-tool.1`
* `./rootfs/etc/my.conf` or `./rootfs/home/dev/.config/foo/config.toml` -> `/etc/my.conf` or `/home/dev/.config/foo/config.toml`

By default, `./rootfs` is `rsync`'d (`rsync -rlptDc` — using `--checksum` so same-byte-length edits to Nix store epoch-timestamped files always update, archiving overwritten/removed files into `/var/lib/kikko/rootfs-backups`, pruning empty removed parent directories, and scoping `chown` strictly to staged paths) into the **Host machine only** (`targets = [ "host" ]`). You can route the entire `./rootfs` tree or specific subtrees (`routes.<subpath>`) via `kikkoVars.rootfs` in [`kikko.nix`](../kikko.nix) / [`flake.nix`](../flake.nix) (Single Source of Truth), or set `rootfs = true;` (or `rootfs = ./custom-rootfs;`) on any individual VM dictionary:

```nix
rootfs = {
  enable       = true;
  source       = ./rootfs;
  targets      = [ "host" ]; # Or `[ "host" "all-vms" ]`, `[ "win" ]`, `[ "sys" ]`, `[ "systems" ]`
  rsyncFlags   = [ "-rlptDc" ];
  autoPatchelf = false;      # Set `true` to auto-patch ELF binaries/libs inside `./rootfs`
  compileScdoc = true;       # Automatically compile `*.scd` man pages via `scdoc`
  build        = null;       # Optional `pkgs: src: ...` build hook applied to `./rootfs`
  routes = {
    "usr/local/share/fonts"      = { targets = [ "host" "all-vms" ]; };
    "usr/local/lib/libvendor.so" = { targets = [ "sys" "systems" ]; autoPatchelf = true; };
  };
};
```

### 6.2 Chimera-Inspired `vmTemplate` & `install*` Helpers
When former Void core maintainer q66 designed Chimera Linux's `cbuild` (`cports`), he replaced Void's untyped Bash strings (`depends="foo bar"`, `make_dirs="/var/cache/foo 0750 user group"`) and `v*` shell functions with structured data and self-documenting `install_*` methods.

Kikko brings that same philosophy to pure Nix: **`vmTemplate`** uses the **exact same clean, structured Nix fields as `host` and `defaultVm`** (`extraPackages`, `provision`, `userInitScript`, `bootScript`, `env`, etc.), paired with self-documenting **`install*`** helper functions that accept native Nix path literals (`./...`), lists of paths (`[ ./bin/a ./bin/b ]`), and structured attribute sets (`{ mode = 644; glob = "*.ttf"; }`):

| Chimera `cbuild` / Void Construct | Kikko `vmTemplate` / `host` Equivalent | Description |
| :--- | :--- | :--- |
| `depends` | `extraPackages = with pkgs; [ htop ripgrep ];` | Native Nix package list (or `pkgs: ...`) merged into the target |
| `def install(self):` | `provision = [ (installFile ...) (installBin ...) ];` | List of declarative provisioning directives |
| `post_install` | `userInitScript = '' ... '';` (or `bootScript`) | Provisioning script appended to the Guest VM's user/root init |
| `install_file(src, dest, mode)` | `(installFile ./etc/myapp.conf { mode = 644; })` | Install file(s) with explicit octal mode and target/dir |
| `install_files(src, dest)` | `(installFiles ./assets/icons { dir = "/usr/local/share/icons"; })` | Install file or directory tree into target directory (`symlinks = true`) |
| `install_dir(dest, mode)` | `(installDir "/var/cache/app" { mode = 750; user = "dev"; group = "users"; })` | Create directory with structured octal mode, owner, and group |
| `install_bin(src)` | `(installBin ./scripts/my-helper.sh)` | Install executable (`0755`) into `/usr/local/bin` |
| `install_lib(src)` | `(installLib ./vendor/libfoo.so { autoPatchelf = true; })` | Install library (`0644`) into `/usr/local/lib` |
| `install_man(src)` | `(installMan ./docs/my-helper.8.scd)` | Install man page (auto-detecting `man1`..`man8` & compiling `.scd`) |
| *(doc helper)* | `(installDoc ./docs/README.md)` | Install documentation (`0644`) into `/usr/local/share/doc` |
| *(conf helper)* | `(installConf ./etc/myapp.conf)` | Install configuration file (`0644`) into `/etc` |
| `install_license(src)` | `(installLicense ./LICENSE)` | Install license file (`0644`) into `/usr/local/share/licenses` |
| *(font helper)* | `(installFont ./fonts/BerkeleyMono.zip { family = "Berkeley Mono"; })` | Install & unpack font file/archive/glob into `/usr/local/share/fonts` |
| `install_link(dest, target)` | `(installLink "/usr/local/bin/vi" "/run/current-system/sw/bin/nvim")` | Create a symbolic link at `dest` pointing to `target` |
| `install_completion(src, shell)` | `(installCompletion ./completions/mytool.zsh "zsh")` | Install shell completion (`"bash"`, `"zsh"`, `"fish"`, or `"nushell"`) |
| `install_service(src, enable)` | `(installService ./services/my-daemon.service { enable = true; start = true; })` | Install systemd system (or `.user`) unit and optionally enable/start it |
| `install_tmpfiles(src)` | `(installTmpfiles ./tmpfiles/myapp.conf)` | Install `/etc/tmpfiles.d/<name>.conf` & run `systemd-tmpfiles --create` |
| `install_sysusers(src)` | `(installSysusers ./sysusers/myapp.conf)` | Install `/etc/sysusers.d/<name>.conf` & run `systemd-sysusers` |

Every `install*` directive also accepts a list of paths (`(installBin [ ./bin/a ./bin/b ])`), `{ glob = "*.ttf"; }` on directories, and an optional `build = pkgs: src: ...;` hook (for example, unpacking a custom SDK tarball or patching a font with `nerd-font-patcher` at Nix build time before provisioning it):

```nix
host = vmLib.defineHost {
  kernel = "hardened-lts";
  provision = [
    (installFont ./fonts/PragmataPro.ttf {
      family = "PragmataPro";
      build  = pkgs: src:
        pkgs.runCommand "pragmatapro-nerdfont" {
          inherit src;
          nativeBuildInputs = [ pkgs.nerd-font-patcher ];
        } ''
          mkdir -p "$out"
          nerd-font-patcher --complete "$src" -out "$out"
        '';
    })
  ];
};
```

#### Attaching `vmTemplate` to Guest VMs
1. **Approach A — As an Argument to Any VM Definition (Recommended)**:
   Every VM definition created with `vmLib.define` accepts `vmTemplate`, an optional list of sub-names (`[ "work" "agent" ]`), or an override dictionary in **any order**:
   ```nix
   vmTemplate = {
     extraPackages = with pkgs; [
       pkg-config
       scdoc
       openssl
       zlib
       htop
       ripgrep
     ];
     provision = [
       (installFile       ./etc/myapp.conf       { mode = 644; })
       (installBin        ./scripts/my-helper.sh)
       (installLib        ./vendor/libfoo.so     { autoPatchelf = true; })
       (installMan        ./docs/my-helper.1.scd)
       (installDoc        ./docs/README.md)
       (installLicense    ./LICENSE)
       (installCompletion ./completions/my-helper.zsh "zsh")
       (installService    ./services/my-daemon.service { enable = true; })
       (installFont       ./fonts/BerkeleyMono.zip { family = "Berkeley Mono"; })
       (installDir        "/var/cache/custom-sdk" { mode = 750; user = "dev"; group = "users"; })
       (installLink       "/usr/local/bin/vi" "/run/current-system/sw/bin/nvim")
     ];
     userInitScript = ''
       echo "Initialized custom SDK"
     '';
   };

   vms = {
     dev     = guests.sandbox vmTemplate;                     # -> dev
     work    = guests.sandbox vmTemplate [ "app" "agent" ];   # -> work.app, work.agent
     sys     = guests.systems vmTemplate [ "linux" "embed" ]; # -> sys.linux, sys.embed
     sandbox = guests.sandbox [ "alpha" "bravo" ];            # -> sandbox.alpha, sandbox.bravo
   };
   ```
2. **Approach B — Explicit Dictionary Field (`template = vmTemplate;`)**:
   Inside any plain dictionary in `vms`, write `my-vm = { template = vmTemplate; };` (or `templates = [ vmTemplateA vmTemplateB ];`).

---

## 7. Inspecting & Managing Your Fleet (`vmfind` / `vmf`, `ai-vm-ctl` & `kikko-menu`)

### 7.1 `vmfind` (alias `vmf`) — Fuzzy VM Finder & Interactive Action Menu
`vmfind` (`vmf`, or `Super + Shift + V` in Hyprland for `vmfind --gui`) lets you fuzzy-find any Guest VM using `fzf` (with a live right-hand status, resource, and Git preview pane) or `fuzzel --dmenu`, matching across:
* **VM Name**: `sandbox.alpha`, `sys.linux`, `win`, `audit`, ...
* **Live Systemd State**: `ACTIVE` (running), `ACTIVE*` (running with staged update), or `inactive` (stopped)
* **Role Name & Description**: `systems`, `web`, `windows-dev`, `sandbox`, ...
* **Live Workspace Git Repo & Branch**: `git:<repo>@<branch>` (inspected live in `/home/dev/workspaces/<name>`)
* **Kernel Variant**: `kernel:6.18`, `kernel:hardened`, `kernel:zen`, ...
* **Network Mode & Forwarded Ports**: `net:slirp`, `net:offline`, `ports:8080->8080`
* **GUI & Wine Capabilities**: `gui:wayland`, `gui:x11`, `gui:wine`, `gui:headless-shot`
* **Cross-Compilation Targets**: `cross:aarch64,riscv64,mingw,...`
* **Enabled Languages & LSPs**: `lang:rust,cpp,zig,clojure,...`, `lsp:rust-analyzer,clangd,...`
* **Resource Caps & SquashFS Profile Key**: `cpu:75%`, `ram:75%`, `disk:64G`, `quota:64G`, `profile:<16-char-hash>`

Selecting a VM opens its **Interactive Action Menu** (or use direct `fzf` hotkeys):
* **A) Summon VM as `admin` (`Ctrl-A`)**: Enters the VM as `admin` on dedicated VirtIO console `hvc1` (`vmshell <name> --admin`), auto-booting the VM if stopped.
* **B) Summon VM as `dev` (`Ctrl-D`)**: Enters the VM as `dev` on VirtIO console `hvc0` (`vmshell <name>`), auto-booting the VM and syncing terminal dimensions out-of-band over `AF_VSOCK`.
* **C) Summon GUI Listener (`Ctrl-G`)**: Launches `vmgui <name>` (`waypipe` vsock client on Host Hyprland).
* **D) Power Off VM (`Ctrl-X`)**: Stops `ai-vm@<name>.service`.
* **E) Start / Boot VM**: Starts `ai-vm@<name>.service` in the background.
* **F) Reboot / Restart VM (`Ctrl-R`)**: Restarts `ai-vm@<name>.service`.
* **G) Snapshot VM State (`Ctrl-S`)**: Creates a live QMP-quiesced CoW checkpoint of `/var/lib/ai-vms/<name>` (`ai-vm-ctl checkpoint`).
* **H) Reset Root Disk**: Stops the VM and wipes its ephemeral `root.ext4.img` (while preserving `/home/dev/workspaces/<name>`).
* **I) Inspect Workspace & Quota**: Shows disk usage, workspace quota, and pure-Rust `.git/HEAD` branch summary for `/home/dev/workspaces/<name>` (zero Host `git` subprocess execution over Guest-writable repos).
* **J) Follow Live VM Logs**: Tails `journalctl -u ai-vm@<name>.service -f`.
* **K) Open Host Workspace**: Spawns a Host shell inside `/home/dev/workspaces/<name>`.

### 7.2 `ai-vm-ctl list` & `ai-vm-ctl restart-updated`
Once booted, `ai-vm-ctl list` displays every configured VM, its live systemd state (`ACTIVE`, `ACTIVE*` when an update is staged on disk, or `inactive`), its role name, its content-addressed `PROFILE_KEY` (showing which VMs share a SquashFS image), and its description:

```text
$ ai-vm-ctl list
VM                 STATE      ROLE             PROFILE_KEY        DESCRIPTION
--                 -----      ----             -----------        -----------
sys.linux          ACTIVE     systems          a94f1c08d3e27b11   Systems programming VM (C, C++, Rust, Zig, Assembly, Ada, D, Hare, Nim, V)
sys.embed          inactive   systems          a94f1c08d3e27b11   Systems programming VM (C, C++, Rust, Zig, Assembly, Ada, D, Hare, Nim, V)
web.app            ACTIVE*    web              4e82b910c7a53d02   Full-stack Web & scripting VM (TS/JS, Python, Go, Ruby, ClojureScript, Elm, Gleam)
win                ACTIVE     windows-dev      91b0f4e812c03d77   Windows cross-compilation & Wine Wayland GUI VM
...

  * ACTIVE* = running older generation; run 'ai-vm-ctl restart <vm>' or 'ai-vm-ctl restart-updated' when ready.
```

### 7.3 Post-Bootstrap `./guests` Lifecycle, Zero-Shift Named VMs & Disk Resizing

Post-bootstrap, the entire Kikko repository lives in `/etc/nixos` (copied there by `nix run .#install`). Applying edits via `sudo nixos-rebuild switch --flake /etc/nixos#workstation` obeys three operational properties:

1. **Non-Disruptive Rebuilds (`restartIfChanged = false` + `/etc/kikko/vms/<name>.json`)**:
   * Both [`ai-vm@.service`](../modules/host/vms.nix) (sandbox VMs) and [`kikko-app-vm@.service`](../modules/microvm/default.nix) (GUI App VMs) set `restartIfChanged = false;` and read their kernel/initrd/store paths at launch time from root-verified JSON manifests (`/etc/kikko/vms/<name>.json` and `/etc/kikko/app-vms/<name>.json`) via static-PIE Rust `kikko-vm-cli`.
   * Running `nixos-rebuild switch` **never** kills live `tmux`, `nvim`, `ante`, or GUI App VM sessions. Instead, each booted VM snapshots its launch manifest to `/run/ai-vm-<name>/booted.json` (or `/run/kikko-app-<name>/booted.json`). When `/etc/kikko/...` changes under a running VM, `ai-vm-ctl list`, `vmfind`, `kikko-app list`, and Waybar (`◈`) flag that specific VM as **`ACTIVE*` (`restart pending`)**.
   * Run `ai-vm-ctl restart-updated` (or `kikko-app restart-updated`) when you are ready to restart *only* the running VMs whose configuration changed.
2. **Zero-Shift Named VM Identity (`vms = { <name> = <spec>; };`)**:
   * Because `vms` is an attribute set keyed by explicit VM name—and `guestCid`, `vsockPort`, `vmUid`, and workspace quota `projId` are deterministically SHA-256-derived from `vm.id` via `allocateHashOffsets`—adding, removing, reordering, or customizing any entry in `vms = { ... };` **never** shifts any other VM's `/var/lib/ai-vms/<name>/root.ext4.img`, `/home/dev/workspaces/<name>`, project quota, or `ai-vm@<name>.service` unit.
   * Moreover, graduating a cloned namespace (`sandbox = guests.sandbox [ "work" "agent" ];`) into nested per-VM overrides (`sandbox.work = guests.sandbox; sandbox.agent = guests.sandbox { diskSizeGiB = 128; };`) keeps the exact `sandbox.work` and `sandbox.agent` identities intact on disk.
3. **Default Static Per-VM Host UID Isolation (`system.isolateVmUids = true`)**:
   * Enabled **by default (`system.isolateVmUids = true`)** in [`kikko.nix`](../kikko.nix), placing a full Linux kernel DAC boundary between Host `dev` and every Sandbox / App VM process (and between sibling VMs): each Sandbox VM receives a deterministic static system account `<vmUserPrefix><uid>` (`10000..19999`, default `kikko-vm-<uid>` via customizable `system.vmUserPrefix`), each App VM receives `<vmUserPrefix><uid>` (`20000..20699`), optional licensed Windows KVM instances use customizable `system.winVmUser` (default `"kikko-win"`) at static UID/GID `system.winVmUid` (`20700..59999`, default `20999`, disjoint from upstream Nixpkgs `< 1000`, normal users, VM UIDs, and systemd `>= 60000`), per-VM systemd drop-ins set `User=<vmUserPrefix><uid>` / `Group=<vmUserPrefix><uid>`, state directories (`/var/lib/ai-vms/<id>`) are `0700 <vmUserPrefix><uid>:<vmUserPrefix><uid>`, checkpoints (`/var/lib/ai-vms/.checkpoints`) are `0700 root:root`, workspaces use `2770 dev:<vmUserPrefix><uid>` + POSIX ACLs (`g:<vmUserPrefix>ws:x` execute-only traversal on `/home/dev` & `/home/dev/workspaces`), and `dev` / `admin` join each `<vmUserPrefix><uid>` group so Host tools (`vmshell`, `vmgui`, `kikko-app`, `kikko-wayland-relay`) retain seamless access while sibling VMs have zero DAC access to each other's disks, workspaces, or sockets.
   * **Legacy opt-out (`system.isolateVmUids = false`)**: Retained only for backwards compatibility on older shared-UID workstations (emitting a NixOS deprecation warning); toggling between `false` and `true` requires stopping VMs (`ai-vm-ctl stop` / `kikko-app stop`) so `kikko-storage-init.service` and `kikko-app-vm-storage.service` can re-chown existing `/var/lib/ai-vms/<id>` and apply `setfacl` on existing `/home/dev/workspaces/<id>` directories cleanly.
4. **Growing `diskSizeGiB` on Existing `root.ext4.img`**:
   * `diskSizeGiB` sets the sparse `ext4` image size when `/var/lib/ai-vms/<name>/root.ext4.img` is first created. Increasing `diskSizeGiB` later in `./guests/<name>` or `kikko.nix` does not auto-resize existing images.
   * Either wipe the ephemeral root disk via `vmfind` → **H) Reset Root Disk** (which preserves `/home/dev/workspaces/<name>`), or grow the image offline while the VM is stopped:
     ```bash
     ai-vm-ctl stop sandbox.alpha
     truncate -s 128G /var/lib/ai-vms/sandbox.alpha/root.ext4.img
     e2fsck -f /var/lib/ai-vms/sandbox.alpha/root.ext4.img
     resize2fs /var/lib/ai-vms/sandbox.alpha/root.ext4.img
     ai-vm-ctl start sandbox.alpha
     ```

---

## 8. Architecture Reference: How Guest VM Definitions (`./guests`), Mixins (`./lib/mixins.nix`), Roles & `vmTemplate` Fit Together

### 8.1 Conceptual & Mechanical Comparison

At the lowest level, all four constructs are **Nix attribute sets (`{ ... }`)** merged by [`mergeVmDicts`](../lib/engine.nix). They differ in **completeness** (full schema vs. partial delta), **callable behavior** (`__functor`), and **authoring intent**:

| Construct | What It Is | Completeness | Callable (`__functor`)? | Primary Intent |
| :--- | :--- | :--- | :--- | :--- |
| **Guest VM Definition** (`guests.<name>` in `./guests/<name>/default.nix`, or `{ ... }` in `vms`) | A bootable Guest VM specification (with optional co-located `./files/` & `./patches/`) assigned to an explicit attribute key (`<key>` or `<key>.<subname>`). | **Both**: carries a complete VM spec **plus** its partial `_delta` attribute | **Yes** (via `mkVm`: accepts `[ "a" "b" ]` sub-names, `vmTemplate`, mixins, or another `guests.<name>` in any order) | Define a standalone Guest VM role/machine (or chain its `_delta` onto another Guest VM definition). |
| **Multi-VM Group** (`vmLib.group { vms = { db = ...; worker = ...; }; inherit db worker; }`) | A "metapackage + subpackages" bundle of multiple VMs defined in a single `./guests/<name>/default.nix`. | **Set/list of complete VMs** (`_vms`) + sub-attributes (`.db`, `.worker`) | **Yes** (`guests.my-pair [ "staging" "prod" ]` or `guests.my-pair vmTemplate`) | Deploy two or more VMs that work together in unison (while allowing individual selection via `.worker`). |
| **Mixin** (`vmLib.mixins.<name>` in `./lib/mixins.nix`) | A small, additive capability fragment shipped by Kikko. | **Partial** (only sets the specific keys it turns on, e.g. `languages.rust = true`) | **No** (plain attribute set) | Toggle built-in Kikko feature flags (`languages`, `gui`, `cross`, `kernel`, `network.mode`) without clobbering other mixins. |
| **`vmTemplate`** (`kikkoVars.vmTemplate` or `vmLib.templates.*`) | A user-authored or vendored Chimera/Void-style provisioning recipe. | **Partial** (usually sets `extraPackages`, `provision`, `userInitScript`, `bootScript`) | **Optional** (plain `{ ... }` or wrapped with `vmLib.define`) | Layer **user-specific packages, files/binaries/fonts/services (`install*`), and init scripts** onto any Guest VM definition or group. |

#### Why Have Both Mixins and `vmTemplate`?
* **Mixins (`vmLib.mixins.*`)** select **what Kikko already knows how to build** (turning on the Ada/Rust/Zig compilers via `mixins.systems`, enabling Wine Wayland + DXVK via `mixins.windowsGui`, or switching to `linux-hardened` via `mixins.hardenedKernel`).
* **`vmTemplate`** defines **your own local overlay** (installing `./scripts/my-helper.sh` via `installBin`, unpacking `./fonts/BerkeleyMono.zip` via `installFont`, adding `[ ripgrep jq ]` to `extraPackages`, or running a custom `userInitScript`) and lets you stamp that overlay onto any combination of VMs via `guests.sandbox vmTemplate [ "work" "agent" ]` or `guests.systems vmTemplate`.

---

### 8.2 Co-Located `./files/`, `./patches/` & Multi-VM Unison Groups in `./guests/<name>/`

Because each subdirectory `./guests/<name>/default.nix` is evaluated in its own lexical directory scope, Nix resolves relative path literals (`./files/...` and `./patches/...`) directly to `./guests/<name>/files/...` and `./guests/<name>/patches/...` without needing `$FILESDIR` or `$PATCHESDIR` variables.

Furthermore, you can define **multiple VMs that work together in unison** inside a single `./guests/<name>/default.nix` using `vmLib.group` (analogous to a Void Linux template defining subpackages plus a metapackage, but using pure Nix lists and attributes instead of a dependency solver):

```text
guests/cluster-pair/
├── default.nix
├── files/
│   ├── cluster.toml
│   ├── pg_hba.conf
│   └── worker.service
└── patches/
    └── 0001-custom-pool.patch
```

```nix
# guests/cluster-pair/default.nix
{ vmLib, pkgs, ... }:
let
  inherit (vmLib) define group mixins installConf installService patchPkg;

  sharedClusterTemplate = {
    provision = [
      (installConf ./files/cluster.toml { dir = "/etc/cluster"; })
    ];
  };

  db = (define {
    name          = "cluster-db";
    mixins        = [ mixins.minimal mixins.systems ];
    extraPackages = with pkgs; [ postgresql_16 redis ];
    provision     = [
      (installConf ./files/pg_hba.conf { dir = "/etc/postgresql"; })
    ];
    network.forwardPorts = [ { host = 5432; guest = 5432; } ];
  }) sharedClusterTemplate;

  worker = (define {
    name   = "cluster-worker";
    mixins = [ mixins.minimal mixins.rust mixins.web ];
    # Patch extra packages inline via `patchPkg` (or patch any Guest package—including
    # built-in `waypipe`, `neovim`, or `python3Packages.*`—via `packagePatches = { ... };`):
    extraPackages = [
      (patchPkg "httpx" ./patches/0001-custom-pool.patch)
    ];
    provision = [
      (installService ./files/worker.service { enable = true; })
    ];
    network.forwardPorts = [ { host = 8080; guest = 8080; } ];
  }) sharedClusterTemplate;
in
group {
  vms = { inherit db worker; };
  inherit db worker;
}
```

#### Applying Co-Located `./patches/` (`packagePatches`, `patchPkg`, `kernelPatches`, & `install*`)

Unlike Void's `srcpkgs/<pkg>/patches/` (where a single package source tree is implicit), a Guest VM builds an entire NixOS closure, so Kikko provides four concise ways to target `./patches/*.patch` without `overrideAttrs` ceremony (all content-addressed by SHA-256 into `profileKey`):

1. **`packagePatches = { <pkg> = ...; };`** — Compiles to a per-Guest `pkgs` overlay (`overrideScope` for `python3Packages.*`, `luaPackages.*`, etc.), patching **both** `extraPackages` and built-in Guest packages (`waypipe`, `tmux`, `neovim`) inside that Guest VM's SquashFS:
   ```nix
   packagePatches = {
     waypipe                   = ./patches/vsock-keepalive.patch;
     "python3Packages.uvicorn" = [ ./patches/uds-perms.patch ];
   };
   ```
2. **`vmLib.patchPkg <pkg> <patches>`** — Inline combinator for `extraPackages` (accepts a `pkgs` attribute string, `pkgs:` function, or derivation, plus optional `{ patch = ...; strip = 0; flags = [ ... ]; }`):
   ```nix
   extraPackages = with vmLib; [
     (patchPkg "httpx" ./patches/0001-custom-pool.patch)
   ];
   ```
3. **`kernelPatches = [ ... ];`** — Auto-lifts bare `.patch` paths to `{ name; patch; }` on `boot.kernelPatches` (also accepting full `{ patch; extraStructuredConfig; }` records):
   ```nix
   kernelPatches = [ ./patches/0001-virtio-vsock.patch ];
   ```
4. **`patches = [ ... ];` on any `install*` directive** — Applies single-file or directory (`-p1`) diffs at Nix build time (including post-extraction when `extract = true`):
   ```nix
   provision = [
     (installConf ./files/upstream.conf {
       dir     = "/etc/myapp";
       patches = [ ./patches/local-defaults.patch ];
     })
   ];
   ```

In [`kikko.nix`](../kikko.nix) (via [`flake.nix`](../flake.nix)), `guests/default.nix` auto-discovers `guests/cluster-pair/default.nix` so you can write:
* `cluster = guests.cluster-pair;` — Deploys **both** `cluster.db` and `cluster.worker` in unison
* `cluster = guests.cluster-pair [ "staging" "prod" ];` — Deploys **both** environments (`cluster.staging.db`..`cluster.prod.worker`)
* `cluster = guests.cluster-pair vmTemplate;` — Applies `vmTemplate` across both VMs in the pair
* `worker  = guests.cluster-pair.worker;` — Deploys **only** `worker`

---

### 8.3 Evaluation & Realization Pipeline

```mermaid
flowchart LR
  subgraph Lib ["1. ./lib/ (Engine, Mixins & Templates)"]
    Engine["lib/engine.nix\n(defaultVmDict, mkVm, group, install*)"]
    Mixins["lib/mixins.nix\n(vmLib.mixins.*)"]
    Templates["lib/templates.nix\n(vmLib.templates.*)"]
  end

  subgraph GuestsCatalog ["2. ./guests/<name>/ (Self-Contained Guest VM Definitions)"]
    Sandbox["guests/sandbox/\n(default.nix + files/ + patches/)"]
    Systems["guests/systems/\n(default.nix)"]
    Presets["guests/default.nix\n(Auto-discovery + presets)"]
  end

  subgraph Flake ["3. kikko.nix & flake.nix (Single Source of Truth)"]
    Template["vmTemplate\n(extraPackages + provision)"]
    VmsAttr["vms = {\n  dev = guests.sandbox vmTemplate ['work' 'agent'];\n  sys = guests.systems ['linux' 'embed'];\n}"]
    Norm["normalizedVms\n(vmLib.normalizeFleet + allocateHashOffsets)"]
  end

  subgraph Config ["4. ./modules/{kernel,host,guest,microvm,cli} (NixOS & QEMU Realization)"]
    Unique["uniqueVmProfiles\n(modules/guest: 1 SquashFS per profileKey)"]
    Rootfs["mkRootfsSyncBundle\n(modules/host: system.activationScripts.kikkoRootfs)"]
    Systemd["ai-vm@<name>.service & kikko-app\n(modules/host, modules/microvm & modules/cli)"]
  end

  Engine --> Sandbox
  Engine --> Systems
  Mixins --> Systems
  Templates --> Flake
  Sandbox --> Presets
  Systems --> Presets
  Presets --> VmsAttr
  Template --> VmsAttr
  VmsAttr --> Norm
  Norm --> Unique
  Norm --> Rootfs
  Unique --> Systemd
  Rootfs --> Systemd
```

---

### 8.4 Repository Locations, Imports/Dependencies & Invariants

#### 1. [`./lib/`](../lib/default.nix) ([`engine.nix`](../lib/engine.nix), [`mixins.nix`](../lib/mixins.nix), [`templates.nix`](../lib/templates.nix))
* **Houses:** `defaultVmDict`, `installFile`..`installSysusers`, `parseProvisionDirectives`, `normalizePatchSpec`, `applyPatchesToPkg`, `patchPkg`, `mergePackagePatches`, `mkPackagePatchesOverlay`, `normalizeKernelPatches`, `mergeVmDicts`, `combineDicts` (`mergeVmAttrsList`), `mixins`, `templates`, `mkVm`, `mkVmGroup`, `allocateHashOffsets`, and `normalizeFleet`.
* **A) Imports / Dependencies:**
  * `mixins.nix` and `templates.nix` accept `{ lib, engine }:` (`nixpkgs.lib` plus evaluated `./lib/engine.nix`), while `engine.nix` accepts `{ lib, pkgs ? null }:` so `normalizeFleet` can evaluate `pkgs: ...` package lambdas when hashing `profileKey`. `lib/default.nix` accepts `{ lib, pkgs ? null }:` and passes `pkgs` through to `engine.nix` and `./guests/<name>/default.nix`.
* **B) Invariants That Must Hold:**
  1. **Additive Mixin Invariant (`enableLangs`):** Mixins in `lib/mixins.nix` (except explicit slate resets `minimal`, `minimalGui`, and `pragmatic`) must **only** set enabled keys to `true` and omit disabled keys so `lib.recursiveUpdate` unions multiple mixins without clobbering.
  2. **`_delta` Separation Invariant (`mkVm`):** Every Guest VM definition in `./guests/<name>` stores its partial changes in `_delta` separately from its merged `base`. When used standalone in `vms`, its full merged dictionary is used; when passed as an argument to another Guest VM definition (`guests.systems guests.lisp`), `mkVm` extracts only `arg._delta` (stripping `name`, `description`, `instances`).
  3. **List/Map-Merge & Metadata-Stripping Invariant (`mergeVmDicts`):** `mergeVmDicts` explicitly concatenates/merges `extraPackages`, `packagePatches` (`mergePackagePatches`), `provision`, `kernelPatches`, `extraKernelParams`, `extraShares`, `bootScript`, and `userInitScript`, and calls `stripInternalAttrs` to remove `__functor`, `_delta`, `_kikkoVm`, `_kikkoVmGroup`, `_vms`, `mixins`, `template`, and `templates`.
  4. **JSON-Hashable `profileIdentity` & Hash-Derived Kernel Integer Invariant (`normalizeFleet` & `allocateHashOffsets`):** `normalizeFleet` evaluates `pkgs:` lambdas and `patchPkg` functors in `extraPackages`, fingerprints regular file and `.patch` contents (`builtins.hashFile "sha256"`) across `provision`, `packagePatches`, `patchPkg`, and `kernelPatches`, and projects `kernel` down to deterministic strings (`extraPackageNames`, `packagePatchSpecs`, `provisionDirectiveSpecs`, `kernelId`, `kernelPatchSpecs`) so `builtins.toJSON profileIdentity` is always valid, fast, and collision-free—while deriving `guestCid`, `vsockPort`, and `projId` deterministically from `vm.id` via `allocateHashOffsets` so adding/removing VMs never shifts any other VM's kernel IDs.
  5. **Repo & `guests/<name>/files/` Path Normalization Invariant (`cleanRelPath`):** `cleanRelPath` strips `repoRootPrefix`, `"rootfs/"`, and `"guests/<name>/files/"` so writing `(installFile ./files/etc/myapp.conf)` inside `./guests/<name>/default.nix` automatically resolves to `/etc/myapp.conf` in the destination rootfs.

#### 2. [`./guests/`](../guests/default.nix) (`./guests/catalog.nix` + `./guests/<name>/{default.nix,files,patches}`)
* **Houses:** 49 self-contained Guest & App VM definitions (`sandbox`, `minimal`, `linux-gui`, `windows-gui`, `wine-app`, `windows-dev`, `systems`, `rust`, `cpp`, `web`, `webdev`, `webmaster`, `hyprland-dev`, `functional`, `lisp`, `clojure`, `jvm`, `dotnet`, `enterprise`, `apple`, `scientific`, `ai`, `robotics`, `embedded`, `qa`, `ux`, `ux-wine`, `dba`, `gamedev`, `netadmin`, `pentest`, `pentest-hw`, `streaming`, `video`, `remote`, `cross-linux`, `cross-embedded`, `omni`, `app-firefox`, `app-libreoffice`, `app-obs`, `app-kdenlive`, `app-localsend`, `app-syncthing`, `app-filen`, `app-obsidian`, `app-pinta`, `app-signal`, `app-antigravity`) and attribute-set `presets`.
* **A) Imports / Dependencies:**
  * Each `./guests/<name>/default.nix` is a Nix function accepting `{ vmLib, lib ? ..., pkgs ? ... }:`.
* **B) Invariants That Must Hold:**
  1. **Auto-Discovery Convention (`builtins.readDir ./.`):** Every non-hidden subdirectory under `./guests/` containing a `default.nix` is automatically imported by `guests/default.nix` and exposed as `guests.<dir-name>` alongside catalog entries from `guests/catalog.nix`.
  2. **Return Type Invariant:** Every `./guests/<name>/default.nix` must return either a Guest VM definition created with `vmLib.define` / `vmLib.mkVm` or a multi-VM group created with `vmLib.group`.

#### 3. [`kikko.nix`](../kikko.nix) & [`flake.nix`](../flake.nix) — User Configuration & Single Source of Truth (`kikkoVars`)
* **Houses:** [`kikko.nix`](../kikko.nix) is the clean, top-level Single Source of Truth defining `storage`, `bootstrap`, `system`, `host`, `rootfs`, `vmTemplate`, `appVms`, `defaultVm` (`= guests.sandbox;`), and `vms`. [`flake.nix`](../flake.nix) imports `./kikko.nix`, normalizes `kikkoVars` (`normalizedVms`, `vmIds`), and exposes the network-resilient `nix run .#install` installer plus custom `install-iso` / `install-iso-offline` LiveUSB images.
* **A) Imports / Dependencies:**
  * `flake.nix` imports `vmLib = import ./lib { inherit lib pkgs; };`, binds `guests = vmLib.guests;`, and passes `{ inherit lib pkgs vmLib guests; }` into `./kikko.nix`.
* **B) Invariants That Must Hold:**
  1. **Clean Catalog vs. Fleet Separation (`guests` vs. `vms`):** `./guests` is passed as `{ guests, ... }:` (`guests.<name>` and `guests.presets.<name>`), cleanly distinct from `vms = { ... };` (`kikkoVars.vms`), which holds the live instantiated VM fleet.
  2. **`vmLib.define` Wrapping on `defaultVm` and `host`:** `defaultVm` (`guests.sandbox`) and `host` are wrapped in `vmLib.define` / `mkVm` so they can be called as functions (`guests.sandbox vmTemplate [ "work" "agent" ]`) while still behaving as attribute sets when read directly.
  3. **Non-Empty `vms` Invariant (Desktop Mode):** On non-minimal full desktop workstations (`host.minimal = false`), `kikkoVars.vms` must expand to at least 1 VM (`totalCount >= 1`), whereas `host.minimal = true` and Host-only bootstrap stages (`workstation-phase1`, `workstation-host`, `workstation-host-full`) permit `vms = {}`.

#### 4. [`configuration.nix`](../configuration.nix) & `./modules/{kernel,host,guest,microvm,cli,iso}` — NixOS Host, Guest SquashFS, LiveISO & `./rootfs` Realization
* **Houses:**
  * [`configuration.nix`](../configuration.nix): Clean top-level NixOS module importer.
  * [`modules/kernel/default.nix`](../modules/kernel/default.nix): `resolveKernelPackages` (including Clang KCFI Host kernels compatible with default in-tree `btrfs`, `linuxPackages_dev_fast_guest`, `linuxPackages_hardened_lts_guest_gpu`, and `linuxPackages_re_hardware_guest`), GRUB2 cryptodisk + `grubPasswordHash` PBKDF2 superuser assertion, `cpuVendor` assertion, Stage-1 LUKS2/`btrfs` initrd, early-boot Confidentiality Lockdown on in-tree filesystems, kernel cmdline/modprobe/sysctl hardening, and `.4+` kernel point-release assertion.
  * [`modules/host/default.nix`](../modules/host/default.nix): `gomplateBaseContext` (`sanitizeForJson`), [`modules/host/gomplate.nix`](../modules/host/gomplate.nix) (build-time upstream Go `pkgs.gomplate` with `--missing-key error`), `resolvePackageList`, `realizeFileAsset`, `mkRootfsSyncBundle` (`system.activationScripts.kikkoRootfs`), `renderedEtcDir`, `/etc/kikko/ctl.json`, `mkHjemUserConfig` (`xdg.{config,data,cache,mime-apps}` + `hostDesktopUserSystemd` including `kikko-url-broker.service`), Polkit-free `seatd` + PipeWire (`unix:kikko-vm-playback` + WirePlumber `PermissionManager` playback-only isolation) + `xdg-desktop-portal-hyprland` + `xdg-desktop-portal-gtk`, `host.memoryAllocator = "graphene-hardened-light"`, Stage-1 initrd/VT XKB keymap synthesis (`console.useXkbConfig`), two-unit declarative `sshd.service` / `sshd-sftp.service` + `@ssh_allowed_ports` airlock, `devUser` never-in-`proc` assertion, default per-VM UID isolation (`system.isolateVmUids = true`) + customizable `system.winVmUser` / `system.winVmUid` (`20999`) / `system.vmUserPrefix` (`"kikko-vm-"`), per-VM minimal `/nix/.kikko-vmm-stores/<slot>:/nix/store` isolation, `btrfs` subvolumes/`chattr +C`/`squota` (plus optional `bcachefs`/`zfs`/`xfs`/`ext4` + 5-LV Thin-LVM), and `ai-vm@.service`.
  * [`modules/guest/default.nix`](../modules/guest/default.nix) & `./modules/guest/{editors,toolchains,brokers}.nix`: `mkGuestVmProfile`, `kikko-guest-hostname.service` (`dev@<vm-name>`), Guest `machineId` parity, ephemeral RAM-only DispVM `tmpfs` `/` + `/nix/.rw-store`, `services.envfs`, 48-language, 41-LSP & 15-domain (`domains.*`) gating, 23 vendored `/usr/share/kikko/templates/webdev` starter projects (including full Rails 8 + SQLite3 + Hotwire), Guest-isolated `kikko-guest-{tailscaled,syncthing,ollama}` services, headless `mkCompiledNvimConfig` check, Wayland/X11/Wine GUI forwarding (`waypipe` or `wayland-proxy-virtwl` for `crosvm-gpu`), mediated `AF_VSOCK` PipeWire-Pulse audio (`kikko-guest-audio`), `/dev/uhid` CTAPHID FIDO2 proxy (`kikko-guest-fido2`), cross-realm `kikko-open` URL launcher & MIME-aware explicit clipboard agent (`kikko-guest-clip`), 11-target cross-compilation sysroots, `guestNixos`, isolated `storeBackend` (`squashfs` / `erofs` / closure-reflinked `hardlink-virtiofs`), and `uniqueVmProfiles`.
  * [`modules/microvm/default.nix`](../modules/microvm/default.nix): Compartmentalized Desktop GUI App VMs (`appVms`, multi-backend `qemu-kvm` / `microvm` / `cloud-hypervisor` / `crosvm` + static-PIE `musl` `kikko-wayland-relay` `SCM_RIGHTS` FD relay + default dedicated `kikko-virtiofs-app@.service` `virtiofsd --sandbox=namespace` units / opt-in `9p` via `mixins.ninepWorkspace` + rootless `passt` in `startKikkoAppVmInstance`, mediated Host audio & `kikko-fido2-broker` security-key sidecars, `network.forwardPorts`, `extraShares` `virtiofs`/`9p` + systemd `BindPaths`, `workspaceQuotaGiB` `btrfs` simple quotas / `bcachefs` project quotas, `kikko-app-vm@.service`, `kikko-app` CLI launcher, and `.desktop` entries).
  * [`modules/cli/default.nix`](../modules/cli/default.nix): `/etc/kikko/vms/<name>.json`, static-PIE Rust `kikko-vm-cli` (`start-ai-vm-instance`, `vmshell`, `vmfind`/`vmf`, `vmgui`, `kikko-broker`, `kikko-clip`), static-PIE Rust `kikko-sys-cli` (`ai-vm-ctl`, `kikko-ctl`, `kikko-ssh`, `kikko-sftp`, `kikko-lan`, `kikko-tmp`, `kikko-wg-server-{up,down}`), `kikkoVmCompletions` (Bash + Fish vendor completions), `kikko-menu`, `waybar-vm-status`, `waybar-desktop-status`, `kikko-capture`, `kikko-osd`, `kikko-nightlight`, `kikko-caffeine`, `kikko-keybindings`, `kikko-doctor`, and `alignment-validator`.
  * [`modules/options/default.nix`](../modules/options/default.nix): Typed, read-only NixOS module option schema (`options.kikko.{vars,kernel,host,guest,microvm,cli}`) governing all cross-module exports and `config.kikko.*` fixed-point resolution.
  * [`modules/iso/default.nix`](../modules/iso/default.nix): Self-contained BIOS + UEFI Kikko LiveUSB/LiveISO module (`install-iso` & air-gapped `install-iso-offline`) pre-loaded with `btrfs-progs`, `bcachefs`, `lvm2`, pinned `disko`, `grub2`, `kikko-install`, locked `flake.lock` input store trees, staged `/root/kikko` repository, and optional pre-baked Host + Guest VM SquashFS store closure.
* **A) Imports / Dependencies:**
  * Receives `{ config, lib, pkgs, kikkoVars, hjem, ... }:` via `specialArgs` from `flake.nix`, shares typed inter-module exports via `options.kikko.*` / `config.kikko.{vars,kernel,host,guest,microvm,cli}`, and reads `./rootfs` and `./resources`.
* **B) Invariants That Must Hold:**
  1. **Gomplate JSON-Safety Invariant (`sanitizeForJson`):** `sanitizeForJson` automatically filters `kikkoVars` down to pure JSON-safe values so functions, derivations, and `__functor` objects never reach `builtins.toJSON`.
  2. **Activation Script Ordering, Checksum Sync & Scoped Ownership Invariant (`system.activationScripts.kikkoRootfs`):** `kikkoRootfs` declares `lib.stringAfter [ "users" "groups" "etc" "usrbinenv" ]`, pre-creates `/usr/local/{bin,lib,include,share/...}`, `/home/dev`, `/home/admin`, and `/var/lib/kikko`, invokes `rsync -rlptDc --backup --backup-dir=/var/lib/kikko/rootfs-backups/<ts>` (using `--checksum` so Nix store `mtime=1` files never skip same-size edits), archives removed `.kikko-files-manifest` entries + prunes empty parent directories, and scopes `chown` strictly to staged home paths (never walking workspaces).
  3. **Image-Level vs. Instance-Level Separation & Non-Disruptive Rebuild Invariant (`mkGuestVmProfile` & `/etc/kikko/`):** Anything that alters the Guest NixOS `/nix/store` closure stays in `profileIdentity` (`profileKey`), while per-VM store paths, dynamic hostname (`kikko.vm_id`), and hash-derived `vsock` parameters are written to `/etc/kikko/vms/<name>.json` and `/etc/kikko/app-vms/<name>.json` (plus `/etc/kikko/vm-runtime.json`) with `restartIfChanged = false;` on `ai-vm@.service` and `kikko-app-vm@.service`, ensuring `nixos-rebuild switch` never interrupts running VMs.
