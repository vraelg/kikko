# lib/mixins.nix
# =============================================================================
# Kikko Additive Pure-Nix Capability Mixins (`vmLib.mixins.<name>`)
# =============================================================================
# Each mixin is a plain Nix dictionary that ONLY sets the attributes it enables
# (`true`). Because they do not set unrelated language keys to `false` (except
# `minimal` and `pragmatic`, which explicitly reset the language slate), any
# combination of mixins can be merged together without one clobbering another.
# =============================================================================

/**
  Constructs Kikko's additive capability mixin attribute set (`vmLib.mixins`).

  Except for the explicit slate-reset mixins (`minimal`, `minimalGui`, and `pragmatic`), each mixin only sets the keys it enables (`true`) so arbitrary combinations union monotonically under `mergeVmDicts`.

  # Type

  ```nix
  mixinsModule :: { lib :: AttrSet, engine :: AttrSet } -> AttrSet
  ```

  # Inputs

  `lib`
  : The `nixpkgs.lib` standard library attribute set.

  `engine`
  : Evaluated `./lib/engine.nix` attribute set (`mkAllTrueLangs`, `enableLangs`, `mkLangAttrset`, `combineDicts`).
*/
{ lib, engine }:

let
  inherit (engine)
    mkAllTrueLangs
    mkAllFalseDomains
    mkAllTrueDomains
    enableLangs
    mkLangAttrset
    combineDicts;
in
rec {
  # Base slate resets:

  /**
    Slate-reset mixin disabling GUI forwarding, Wine, cross-compilation, domain stacks, and all optional languages except C and Host-shared Lua/Fennel/Janet/Perl.

    # Type

    ```nix
    minimal :: AttrSet
    ```
  */
  minimal = {
    languages = mkLangAttrset [ "c" ];
    domains   = mkAllFalseDomains;
    gui = {
      enable         = false;
      x11Bridge      = false;
      headlessShot   = false;
      windows.enable = false;
    };
    cross.enable = false;
  };

  /**
    Slate-reset mixin combining `minimal` (C + Lua/Fennel/Janet/Perl only) with Linux Wayland/X11 GUI forwarding (`gui`).

    # Type

    ```nix
    minimalGui :: AttrSet
    ```
  */
  minimalGui = lib.recursiveUpdate minimal gui;

  /**
    Slate-reset mixin enabling Kikko's default pragmatic systems and scripting languages (`asm`, `c`, `cpp`, `rust`, `go`, `python`, `javascript`, `zig`, `lua`, `fennel`, `janet`, `perl`, `hyprland`).

    # Type

    ```nix
    pragmatic :: AttrSet
    ```
  */
  pragmatic = {
    languages = mkLangAttrset [
      "asm" "c" "cpp" "rust" "go" "python" "javascript" "zig" "lua" "fennel" "janet" "perl" "hyprland"
    ];
  };

  # GUI capabilities:

  /**
    Enables Guest-to-Host Linux Wayland GUI forwarding (`waypipe` over `virtio-vsock`), legacy X11 bridging (`cage` + `xwayland`), and headless screenshot capture (`gui-headless-shot`).

    # Type

    ```nix
    gui :: AttrSet
    ```
  */
  gui = {
    gui = {
      enable       = true;
      x11Bridge    = true;
      headlessShot = true;
    };
  };

  /**
    Disables all Guest Wayland/X11 GUI forwarding, headless screenshot compositors, and Windows Wine GUI support.

    # Type

    ```nix
    noGui :: AttrSet
    ```
  */
  noGui = {
    gui = {
      enable         = false;
      x11Bridge      = false;
      headlessShot   = false;
      windows.enable = false;
    };
  };

  /**
    Disables Host desktop window forwarding while keeping `gui-headless-shot` (`cage` + `grim`) enabled for autonomous visual PNG capture.

    # Type

    ```nix
    headlessGui :: AttrSet
    ```
  */
  headlessGui = {
    gui = {
      enable       = false;
      x11Bridge    = false;
      headlessShot = true;
    };
  };

  /**
    Enables Linux Wayland/X11 GUI forwarding plus Windows PE GUI execution via `wineWow64Packages.waylandFull`, DXVK/VKD3D, and Guest `binfmt_misc`.

    # Type

    ```nix
    windowsGui :: AttrSet
    ```
  */
  windowsGui = {
    gui = {
      enable       = true;
      x11Bridge    = true;
      headlessShot = true;
      windows = {
        enable = true;
        dxvk   = true;
        binfmt = true;
      };
    };
  };

  /**
    Ergonomic alias for `vmLib.mixins.windowsGui`.

    # Type

    ```nix
    wine :: AttrSet
    ```
  */
  wine = windowsGui;

  /**
    Opt-in GPU-accelerated zero-copy Wayland forwarding mixin (`hypervisor = "crosvm"`, `gui.accel = "crosvm-gpu"`) for trusted media/browser App VMs (`virtio-gpu` cross-domain + `wayland-proxy-virtwl`).

    # Type

    ```nix
    crosvmGpu :: AttrSet
    ```
  */
  crosvmGpu = {
    hypervisor = "crosvm";
    gui = {
      enable = true;
      accel  = "crosvm-gpu";
    };
  };

  /**
    Ergonomic alias for `vmLib.mixins.crosvmGpu`.

    # Type

    ```nix
    gpuAccel :: AttrSet
    ```
  */
  gpuAccel = crosvmGpu;

  # Mediated peripheral & isolated store-backend capabilities:

  /**
    Enables mediated playback-only PipeWire-Pulse audio over `AF_VSOCK` while keeping microphone capture default-denied (`audio.mic = false`).

    # Type

    ```nix
    audio :: AttrSet
    ```
  */
  audio = {
    audio = {
      enable = true;
      mic    = false;
    };
  };

  /**
    Enables mediated PipeWire-Pulse audio playback plus microphone input forwarding (`audio.mic = true`) over `AF_VSOCK`.

    # Type

    ```nix
    audioMic :: AttrSet
    ```
  */
  audioMic = {
    audio = {
      enable = true;
      mic    = true;
    };
  };

  /**
    Enables the mediated CTAPHID / FIDO2 (`0xF1D0` usage page, 64-byte HID frames) security-key proxy over `AF_VSOCK` with Host Wayland Fuzzel touch confirmation (`fido2.confirmTouch = true`).

    # Type

    ```nix
    fido2 :: AttrSet
    ```
  */
  fido2 = {
    fido2 = {
      enable       = true;
      confirmTouch = true;
    };
  };

  /**
    Switches GUI clipboard mode to `"explicit"` and enables the vsock `kikko-clip`
    broker (`kikko-clip push/pull`) for intentional Host <-> VM transfers.

    Enforced at the Host Wayland wire-protocol boundary via `kikko-wayland-relay`
    `--secctx --no-clipboard` for both `waypipe` and `crosvm-gpu` VMs: strips
    `wl_data_device_manager`, `zwp_primary_selection_device_manager_v1`,
    `gtk_primary_selection_device_manager`, `zwlr_data_control_manager_v1`, and
    `ext_data_control_manager_v1` announcements and fails closed on bind attempts.

    # Type

    ```nix
    explicitClipboard :: AttrSet
    ```
  */
  explicitClipboard = {
    gui.clipboard    = "explicit";
    broker.clipboard = true;
  };

  /**
    Selects the fast LZ4HC-compressed read-only EROFS `virtio-blk` Guest `/nix/.ro-store` backend (`storeBackend = "erofs"`), preserving zero Host `/nix/store` exposure and zero FUSE daemon overhead.

    # Type

    ```nix
    erofsStore :: AttrSet
    ```
  */
  erofsStore = {
    storeBackend = "erofs";
  };

  /**
    Selects the rapid-iteration closure-scoped `virtiofs` Guest `/nix/.ro-store` backend (`storeBackend = "hardlink-virtiofs"`), staging strictly the VM's `store-paths` closure into an isolated directory via `bcachefs` CoW reflinks without ever exposing Host `/nix/store`.

    # Type

    ```nix
    hardlinkVirtiofsStore :: AttrSet
    ```
  */
  hardlinkVirtiofsStore = {
    storeBackend = "hardlink-virtiofs";
  };

  /**
    Ergonomic alias for `vmLib.mixins.hardlinkVirtiofsStore`.

    # Type

    ```nix
    fastStore :: AttrSet
    ```
  */
  fastStore = hardlinkVirtiofsStore;

  /**
    Explicitly selects sandboxed `virtiofs` (`virtiofsd --sandbox=namespace
    --seccomp=kill` + `memory-backend-memfd,share=on`) for `/home/dev/workspace` and
    `extraShares` (`workspaceBackend = "virtiofs"`, the default across all Sandboxes
    and App VMs for POSIX correctness, symlink/xattr fidelity, and high I/O throughput).

    # Type

    ```nix
    virtiofsWorkspace :: AttrSet
    ```
  */
  virtiofsWorkspace = {
    workspaceBackend = "virtiofs";
  };

  /**
    Opts a QEMU/KVM Guest VM into legacy in-process `virtio-9p-pci` (`9p2000.L`)
    for `/home/dev/workspace` and shares (`workspaceBackend = "9p"`). Useful for
    ultra-minimal offline VMs that want to drop `@mount` syscalls (`~@mount`) and
    avoid spawning a per-share `virtiofsd` helper process.

    # Type

    ```nix
    ninepWorkspace :: AttrSet
    ```
  */
  ninepWorkspace = {
    workspaceBackend = "9p";
  };

  # Editor capabilities:

  /**
    Enables the experimental Steel-enabled Helix editor (`hx`, `helix.enable = true`)
    plus 15 Steel Scheme plugins inside a Guest VM (opt-in; decoupled from default builds).

    # Type

    ```nix
    helix :: AttrSet
    ```
  */
  helix = {
    helix = {
      enable  = true;
      vimMode = false;
    };
  };

  /**
    Enables `vim.hx` modal Vim keybindings (`set-vim-keybindings!`) inside the Guest VM's Steel-enabled Helix editor (`hx`).

    # Type

    ```nix
    helixVimMode :: AttrSet
    ```
  */
  helixVimMode = {
    helix = {
      enable  = true;
      vimMode = true;
    };
  };

  /**
    Disables the Steel-enabled Helix editor (`hx`), Steel runtime/cogs, and `~/.config/helix` dotfiles inside a Guest VM while retaining Neovim.

    # Type

    ```nix
    noHelix :: AttrSet
    ```
  */
  noHelix = {
    helix = {
      enable  = false;
      vimMode = false;
    };
  };

  /**
    Explicitly enables the emulated `ttyS0` 16550A UART serial console (`console=ttyS0,115200n8`, `-serial stdio`, and `serial-getty@ttyS0`) on a Guest VM even when `serialConsole.guests = false` fleet-wide.

    # Type

    ```nix
    serialConsole :: AttrSet
    ```
  */
  serialConsole = {
    serialConsole = true;
  };

  /**
    Disables the emulated `ttyS0` 16550A UART serial console (`-serial none`, omitting `console=ttyS0` and `serial-getty@ttyS0`) on a Guest VM while retaining VirtIO `hvc0`/`hvc1` (`vmshell`) consoles.

    # Type

    ```nix
    noSerialConsole :: AttrSet
    ```
  */
  noSerialConsole = {
    serialConsole = false;
  };

  # Additive language family mixins (only set enabled languages to `true`):

  /**
    Additive systems-programming mixin enabling C, C++, Rust, Zig, Assembly, Ada, D, Hare, Nim, and V.

    # Type

    ```nix
    systems :: AttrSet
    ```
  */
  systems = {
    languages = enableLangs [ "c" "cpp" "rust" "zig" "asm" "ada" "d" "hare" "nim" "v" ];
  };

  /**
    Additive Rust toolchain mixin enabling C, Rust, and Zig (`cargo-zigbuild` ready).

    # Type

    ```nix
    rust :: AttrSet
    ```
  */
  rust = {
    languages = enableLangs [ "c" "rust" "zig" ];
  };

  /**
    Additive C/C++ and Assembly toolchain mixin (`c`, `cpp`, `asm`).

    # Type

    ```nix
    cpp :: AttrSet
    ```
  */
  cpp = {
    languages = enableLangs [ "c" "cpp" "asm" ];
  };

  /**
    Additive full-stack web and scripting mixin (`html`, `javascript`, `php`, `python`, `go`, `ruby`, `clojurescript`, `elm`, `gleam`).

    # Type

    ```nix
    web :: AttrSet
    ```
  */
  web = {
    languages = enableLangs [
      "html" "javascript" "php" "python" "go" "ruby" "clojurescript" "elm" "gleam"
    ];
  };

  /**
    Additive JVM ecosystem mixin (`java`, `scala`, `clojure`, `clojurescript`, `mandrel`).

    # Type

    ```nix
    jvm :: AttrSet
    ```
  */
  jvm = {
    languages = enableLangs [ "java" "scala" "clojure" "clojurescript" "mandrel" ];
  };

  /**
    Additive .NET ecosystem mixin (`csharp`, `fsharp`, `javascript` for Fable).

    # Type

    ```nix
    dotnet :: AttrSet
    ```
  */
  dotnet = {
    languages = enableLangs [ "csharp" "fsharp" "javascript" ];
  };

  /**
    Additive Apple/Swift/Objective-C toolchain mixin (`swift`, `objc`, `c`, `cpp`).

    # Type

    ```nix
    apple :: AttrSet
    ```
  */
  apple = {
    languages = enableLangs [ "swift" "objc" "c" "cpp" ];
  };

  /**
    Combined enterprise mixin uniting `jvm`, `dotnet`, and `apple`.

    # Type

    ```nix
    enterprise :: AttrSet
    ```
  */
  enterprise = combineDicts {} [ jvm dotnet apple ];

  /**
    Additive typed functional and BEAM language mixin (`haskell`, `ocaml`, `reason`, `sml`, `elm`, `gleam`, `elixir`, `erlang`).

    # Type

    ```nix
    functional :: AttrSet
    ```
  */
  functional = {
    languages = enableLangs [ "haskell" "ocaml" "reason" "sml" "elm" "gleam" "elixir" "erlang" ];
  };

  /**
    Additive Clojure and Clojure-dialect family mixin (`clojure`, `clojurescript`, `carp`, `clojuredart`, `letgo`, `gambit`, `c`, `cpp`, `dart`, `go`).

    # Type

    ```nix
    clojureDialects :: AttrSet
    ```
  */
  clojureDialects = {
    languages = enableLangs [
      "clojure" "clojurescript" "carp" "clojuredart" "letgo"
      "gambit" "c" "cpp" "dart" "go"
    ];
  };

  /**
    Ergonomic alias for `vmLib.mixins.clojureDialects`.

    # Type

    ```nix
    clojure :: AttrSet
    ```
  */
  clojure = clojureDialects;

  /**
    Additive Lisp and Scheme family mixin (`clojure`, `clojurescript`, `carp`, `clojuredart`, `letgo`, `sbcl`, `janet`, `guile`, `gambit`, `chicken`, `fennel`, `lua`, `c`, `cpp`, `dart`, `go`).

    # Type

    ```nix
    lisp :: AttrSet
    ```
  */
  lisp = {
    languages = enableLangs [
      "clojure" "clojurescript" "carp" "clojuredart" "letgo"
      "sbcl" "janet" "guile" "gambit" "chicken" "fennel" "lua"
      "c" "cpp" "dart" "go"
    ];
  };

  /**
    Alias for `vmLib.mixins.lisp`.

    # Type

    ```nix
    scheme :: AttrSet
    ```
  */
  scheme = lisp;

  /**
    Additive scientific and numerical computing mixin (`python`, `julia`, `c`, `cpp`).

    # Type

    ```nix
    scientific :: AttrSet
    ```
  */
  scientific = {
    languages = enableLangs [ "python" "julia" "c" "cpp" ];
  };

  /**
    Additive cross-platform mobile and game-scripting mixin (`dart`, `haxe`, `javascript`, `swift`, `objc`).

    # Type

    ```nix
    mobile :: AttrSet
    ```
  */
  mobile = {
    languages = enableLangs [ "dart" "haxe" "javascript" "swift" "objc" ];
  };

  /**
    Additive Flutter/Dart desktop & mobile GUI mixin (`gui` + `dart`, `c`, `cpp`).

    # Type

    ```nix
    flutter :: AttrSet
    ```
  */
  flutter = combineDicts gui [
    { languages = enableLangs [ "dart" "c" "cpp" ]; }
  ];

  /**
    Additive Hyprland C++26 compositor, QuickShell, and Qt6/QML development mixin (`gui` + `hyprland`, `cpp`, `c`, `lua`, `fennel`).

    # Type

    ```nix
    hyprland :: AttrSet
    ```
  */
  hyprland = combineDicts gui [
    { languages = enableLangs [ "hyprland" "cpp" "c" "lua" "fennel" ]; }
  ];

  # Cross-compilation & Windows SDK mixins:

  /**
    Enables Linux and WebAssembly cross-compilation (`aarch64`, `riscv64`, `arm`, `x86_64Musl`, `wasi`) with `cargo-zigbuild` and Guest `qemu-user-static` `binfmt_misc`.

    # Type

    ```nix
    crossLinux :: AttrSet
    ```
  */
  crossLinux = {
    cross = {
      enable   = true;
      qemuUser = true;
      binfmt   = true;
      zigbuild = true;
      targets = {
        aarch64    = true;
        riscv64    = true;
        arm        = true;
        x86_64Musl = true;
        wasi       = true;
      };
    };
  };

  /**
    Enables bare-metal and embedded cross-compilation (`arm`, `riscv64`, `avr`, `mipsel`) with Guest `qemu-user-static` emulation.

    # Type

    ```nix
    crossEmbedded :: AttrSet
    ```
  */
  crossEmbedded = {
    cross = {
      enable   = true;
      qemuUser = true;
      binfmt   = true;
      targets = {
        arm     = true;
        riscv64 = true;
        avr     = true;
        mipsel  = true;
      };
    };
  };

  /**
    Enables Windows cross-compilation (`mingw` sysroots, `cargo-xwin`/`xwin` MSVC CRT & Windows 11 SDK, and `.msi`/`.exe`/Authenticode packaging tools).

    # Type

    ```nix
    crossWindows :: AttrSet
    ```
  */
  crossWindows = {
    cross = {
      enable = true;
      windows = {
        msvcSdk   = true;
        packaging = true;
      };
      targets.mingw = true;
    };
  };

  /**
    Full Windows GUI development mixin uniting `windowsGui` (Wine Wayland + DXVK), `crossWindows` (MinGW + MSVC `cargo-xwin`), and `c`/`cpp`/`rust`/`zig`.

    # Type

    ```nix
    windowsDev :: AttrSet
    ```
  */
  windowsDev = combineDicts {} [
    windowsGui
    crossWindows
    { languages = enableLangs [ "c" "cpp" "rust" "zig" ]; }
  ];

  /**
    Enables all 50 supported programming language toolchains inside a Guest VM.

    # Type

    ```nix
    allLanguages :: AttrSet
    ```
  */
  allLanguages = {
    languages = mkAllTrueLangs;
  };

  /**
    Alias for `vmLib.mixins.allLanguages`.

    # Type

    ```nix
    polyglot :: AttrSet
    ```
  */
  polyglot = allLanguages;

  # Additive VM-isolated domain & remote workflow mixins (`domains.*`):

  /**
    Enables the QA, load, API, property-based, and vulnerability testing domain (`domains.qa = true` + `python`, `javascript`, `go`).

    # Type

    ```nix
    qa :: AttrSet
    ```
  */
  qa = {
    domains.qa = true;
    languages  = enableLangs [ "python" "javascript" "go" ];
  };

  /**
    Enables the UX, accessibility, visual regression, and vector/UI design domain (`domains.ux = true` + `gui` + `html`, `javascript`).

    # Type

    ```nix
    ux :: AttrSet
    ```
  */
  ux = combineDicts gui [
    {
      domains.ux = true;
      languages  = enableLangs [ "html" "javascript" ];
    }
  ];

  /**
    Enables the Database Administration domain (`domains.dba = true`: PostgreSQL, MariaDB, SQLite, Valkey/Redis, DuckDB, ClickHouse, `pgcli`/`usql`/`lazysql`/`harlequin`/`sqlfluff`/`dbmate`/`atlas`).

    # Type

    ```nix
    dba :: AttrSet
    ```
  */
  dba = {
    domains.dba = true;
    languages   = enableLangs [ "python" ];
  };

  /**
    Enables the Game Development domain (`domains.gamedev = true` + `gui` + playback `audio` + `c`, `cpp`, `rust`, `lua`, `csharp`, `haxe`).

    # Type

    ```nix
    gamedev :: AttrSet
    ```
  */
  gamedev = combineDicts gui [
    audio
    {
      domains.gamedev = true;
      languages       = enableLangs [ "c" "cpp" "rust" "lua" "csharp" "haxe" ];
    }
  ];

  /**
    Enables the Network Administration & packet/routing analysis domain (`domains.netadmin = true` + `gui`).

    # Type

    ```nix
    netadmin :: AttrSet
    ```
  */
  netadmin = combineDicts gui [
    {
      domains.netadmin = true;
    }
  ];

  /**
    Enables the VM-isolated DefCon offensive/defensive security research, reversing, and pentesting domain (`domains.pentest = true` + `gui` + `c`, `cpp`, `python`, `go`, `rust`, `ruby`, `asm`).

    # Type

    ```nix
    pentest :: AttrSet
    ```
  */
  pentest = combineDicts gui [
    {
      domains.pentest = true;
      languages       = enableLangs [ "c" "cpp" "python" "go" "rust" "ruby" "asm" ];
    }
  ];

  /**
    Ergonomic alias for `vmLib.mixins.pentest` (DefCon security research suite).

    # Type

    ```nix
    defcon :: AttrSet
    ```
  */
  defcon = pentest;

  /**
    Enables the Online Video Streaming & broadcast domain (`domains.streaming = true` + `gui` + `audioMic`: OBS Studio + `wlrobs`/`vkcapture`/`pipewire`/`websocket`, Streamlink, `ffmpeg-full`, `yt-dlp`, `mpv`, `v4l-utils`).

    # Type

    ```nix
    streaming :: AttrSet
    ```
  */
  streaming = combineDicts gui [
    audioMic
    {
      domains.streaming = true;
    }
  ];

  /**
    Enables the Non-Linear Video & Audio Editing domain (`domains.video = true` + `gui` + playback `audio`: Kdenlive, Shotcut, `ffmpeg-full`, MediaInfo, MKVToolNix, HandBrake, Frei0r, Audacity, SoX).

    # Type

    ```nix
    video :: AttrSet
    ```
  */
  video = combineDicts gui [
    audio
    {
      domains.video = true;
    }
  ];

  /**
    Ergonomic alias for `vmLib.mixins.video`.

    # Type

    ```nix
    videoEditing :: AttrSet
    ```
  */
  videoEditing = video;

  /**
    Enables the Full-Stack Webdev domain (`domains.webdev = true`), installing all 23 vendored Nix-managed framework starter templates at `/usr/share/kikko/templates/webdev/<stack>` alongside their backing language toolchains.

    # Type

    ```nix
    webdev :: AttrSet
    ```
  */
  webdev = combineDicts gui [
    {
      domains.webdev = true;
      languages = enableLangs [
        "html" "javascript" "php" "python" "go" "ruby" "rust"
        "elixir" "gleam" "csharp" "fsharp" "dart" "java" "scala" "ocaml"
        "lua" "perl" "julia" "swift"
      ];
    }
  ];

  /**
    Enables the Webmaster synthetic monitoring, HTTP server, TLS, and SMTP alerting domain (`domains.webmaster = true`).

    # Type

    ```nix
    webmaster :: AttrSet
    ```
  */
  webmaster = {
    domains.webmaster = true;
  };

  /**
    Enables the AI, Computer Vision, Machine Learning, Neural Network, Reinforcement Learning, and Local LLM domain (`domains.ai = true` + `python`, `c`, `cpp`, `julia`, `rust`).

    # Type

    ```nix
    ai :: AttrSet
    ```
  */
  ai = {
    domains.ai = true;
    languages  = enableLangs [ "python" "c" "cpp" "julia" "rust" ];
  };

  /**
    Ergonomic alias for `vmLib.mixins.ai`.

    # Type

    ```nix
    ml :: AttrSet
    ```
  */
  ml = ai;

  /**
    Enables the Robotics, simulation, point-cloud, kinematics, and middleware domain (`domains.robotics = true` + `gui` + `c`, `cpp`, `python`, `rust`).

    # Type

    ```nix
    robotics :: AttrSet
    ```
  */
  robotics = combineDicts gui [
    {
      domains.robotics = true;
      languages        = enableLangs [ "c" "cpp" "python" "rust" ];
    }
  ];

  /**
    Enables the Embedded Firmware & SBC development domain (`domains.embedded = true` + `crossEmbedded` + `c`, `cpp`, `rust`, `zig`, `asm`, `python`).

    # Type

    ```nix
    embedded :: AttrSet
    ```
  */
  embedded = combineDicts crossEmbedded [
    {
      domains.embedded = true;
      languages        = enableLangs [ "c" "cpp" "rust" "zig" "asm" "python" ];
    }
  ];

  /**
    Enables the Office & Document Productivity domain (`domains.office = true` + `gui`: LibreOffice Fresh, Hunspell, Xournal++, PDF Arranger, `poppler-utils`, `qpdf`, Pandoc).

    # Type

    ```nix
    office :: AttrSet
    ```
  */
  office = combineDicts gui [
    {
      domains.office = true;
    }
  ];

  /**
    Enables userspace-networking Tailscale (`tailscaled --tun=userspace-networking`) strictly inside the Guest VM (`domains.remote.tailscale = true`).

    # Type

    ```nix
    tailscale :: AttrSet
    ```
  */
  tailscale = {
    domains.remote.tailscale = true;
  };

  /**
    Enables continuous P2P Syncthing folder synchronization strictly inside the Guest VM (`domains.remote.syncthing = true`).

    # Type

    ```nix
    syncthing :: AttrSet
    ```
  */
  syncthing = {
    domains.remote.syncthing = true;
  };

  /**
    Enables LocalSend LAN peer-to-peer file transfer inside the Guest VM (`domains.remote.localsend = true` + `gui`).

    # Type

    ```nix
    localsend :: AttrSet
    ```
  */
  localsend = combineDicts gui [
    {
      domains.remote.localsend = true;
    }
  ];

  /**
    Enables end-to-end encrypted Filen cloud sync CLI and desktop client inside the Guest VM (`domains.remote.filen = true` + `gui`).

    # Type

    ```nix
    filen :: AttrSet
    ```
  */
  filen = combineDicts gui [
    {
      domains.remote.filen = true;
    }
  ];

  /**
    Unites all four Omarchy-inspired VM-isolated remote/sync tools (`tailscale`, `syncthing`, `localsend`, `filen`) inside a Guest VM.

    # Type

    ```nix
    remoteDev :: AttrSet
    ```
  */
  remoteDev = combineDicts gui [
    {
      domains.remote = {
        filen     = true;
        localsend = true;
        syncthing = true;
        tailscale = true;
      };
    }
  ];

  /**
    Ergonomic alias for `vmLib.mixins.remoteDev`.

    # Type

    ```nix
    remote :: AttrSet
    ```
  */
  remote = remoteDev;

  /**
    Enables every Guest VM domain stack and remote capability (`domains` all `true`).

    # Type

    ```nix
    allDomains :: AttrSet
    ```
  */
  allDomains = {
    domains = mkAllTrueDomains;
  };

  /**
    Maximalist mixin combining `allLanguages` (50 languages), `allDomains` (15 domain stacks), `windowsDev`, `crossLinux`, and mediated `audio`.

    # Type

    ```nix
    omni :: AttrSet
    ```
  */
  omni = combineDicts {} [
    allLanguages
    allDomains
    windowsDev
    crossLinux
    audio
  ];

  # Kernel & Network isolation mixins:

  /**
    Selects Kikko's strict whittled `"hardened-lts"` Guest kernel (`strictGuestKernel = true`)
    with explicit slab/allocator/stack hardening (`init_on_free=1` single-pass zeroing and
    single `lockdown=confidentiality` emitted by `modules/guest/default.nix`).

    # Type

    ```nix
    hardenedKernel :: AttrSet
    ```
  */
  hardenedKernel = {
    kernel = "hardened-lts";
    strictGuestKernel = true;
  };

  /**
    Selects `linux-zen` with `mitigations=off` and `nowatchdog` for trusted high-throughput compilation sandboxes.

    # Type

    ```nix
    fastBuildKernel :: AttrSet
    ```
  */
  fastBuildKernel = {
    kernel = "zen";
    extraKernelParams = [ "mitigations=off" "nowatchdog" ];
  };

  /**
    Disconnects all virtual network interfaces (`-nic none`) for 100% air-gapped execution while retaining `virtio-vsock` (`vmshell`/`vmgui`) and `virtio-9p` (`~/workspace`).

    # Type

    ```nix
    airgapped :: AttrSet
    ```
  */
  airgapped = {
    network.mode = "offline";
  };

  /**
    Alias for `vmLib.mixins.airgapped`.

    # Type

    ```nix
    offline :: AttrSet
    ```
  */
  offline = airgapped;

  # LSP provider & Git pager customization mixins:

  /**
    Selects `abogoyavlensky/clj-pulse` (fast low-memory Rust Clojure & `let-go` LSP)
    as the Clojure-family language server (`lsp.providers.clojure = "clj-pulse"`).

    # Type

    ```nix
    cljPulse :: AttrSet
    ```
  */
  cljPulse = {
    lsp.providers.clojure = "clj-pulse";
  };

  /**
    Selects `clojure-lsp` instead of default `clj-pulse` for Clojure and Clojure dialects
    (`lsp.providers.clojure = "clojure-lsp"`).

    # Type

    ```nix
    clojureLsp :: AttrSet
    ```
  */
  clojureLsp = {
    lsp.providers.clojure = "clojure-lsp";
  };

  /**
    Constructs an additive Guest VM mixin overriding one or more competing LSP
    server providers (`lsp.providers.<lang>`), e.g. `vmLib.mixins.lspProviders { clojure = "clojure-lsp"; python = "ty"; }`.

    # Type

    ```nix
    lspProviders :: AttrSet -> AttrSet
    ```

    # Inputs

    `providers`
    : Attribute set mapping language keys to canonical LSP provider IDs (or aliases).
  */
  lspProviders = providers: {
    lsp.providers = providers;
  };

  /**
    Overrides the Guest VM's Git diff/show pager to `rockorager/comview` (`gitPager = "comview"`).

    # Type

    ```nix
    gitPagerComview :: AttrSet
    ```
  */
  gitPagerComview = {
    gitPager = "comview";
  };

  /**
    Overrides the Guest VM's Git pager to monochrome `vim-preto` `delta` (`gitPager = "delta"`).

    # Type

    ```nix
    gitPagerDelta :: AttrSet
    ```
  */
  gitPagerDelta = {
    gitPager = "delta";
  };

  /**
    Forces Kikko's full strict KSPP Guest VM kernel (confidentiality lockdown,
    `INIT_ON_FREE_DEFAULT_ON`, `ZERO_CALL_USED_REGS`, `slab_nomerge`, `pti=on`)
    on a dev Sandbox VM (App VMs always enable strict Guest kernels automatically).

    # Type

    ```nix
    strictGuestKernel :: AttrSet
    ```
  */
  strictGuestKernel = {
    strictGuestKernel = true;
  };

  /**
    Opt-in AntigmaLabs `ante` AI coding agent inside a Guest VM (requires `system.allowPrebuiltBinaries = true`).

    # Type

    ```nix
    ante :: AttrSet
    ```
  */
  ante = {
    ai.ante = true;
  };

  /**
    Disables the default Apache-2.0 `gemini-cli` (`gemini`) AI coding agent inside a Guest VM.

    # Type

    ```nix
    noGemini :: AttrSet
    ```
  */
  noGemini = {
    ai.gemini = false;
  };

  /**
    Enables explicit opt-in Guest `127.0.0.1:<port>` -> Host `127.0.0.1:<port>`
    TCP dev-preview forwarding over kernel-authenticated `AF_VSOCK` (e.g.
    `vmLib.mixins.devPreviewPorts [ 3000 8000 8080 ]` on `app-firefox`) without
    exposing general Host loopback services.

    # Type

    ```nix
    devPreviewPorts :: [Int] -> AttrSet
    ```

    # Inputs

    `ports`
    : List of unprivileged TCP port integers (`1024..65535`, max 16) allowed through the AF_VSOCK dev-preview proxy.
  */
  devPreviewPorts = ports: {
    network.devPreviewPorts = ports;
  };

  /**
    Enables Disposable VM (`DispVM`) mode (`ephemeral = true`, `swapFileGiB = 0`):
    mounts `/` and `/nix/.rw-store` exclusively in RAM `tmpfs`, skips creating or
    attaching `root.ext4.img`, omits `/var/swapfile`, and leaves zero persistent
    disk or CoW residue on shutdown.

    # Type

    ```nix
    ephemeral :: AttrSet
    ```
  */
  ephemeral = {
    ephemeral   = true;
    swapFileGiB = 0;
  };

  /**
    Alias for `vmLib.mixins.ephemeral` (Qubes-style disposable RAM-only DispVM).

    # Type

    ```nix
    dispVm :: AttrSet
    ```
  */
  dispVm = ephemeral;

  /**
    Selects the opt-in `re-hardware` Guest VM kernel (`USB_SUPPORT`, `USB_XHCI_HCD`,
    `USB_SERIAL`, `MAC80211`, `CAN`, `KPROBES`, `FTRACE`, `UPROBES`, `PROFILING`,
    `DEBUG_FS`, `USERFAULTFD`, and `LOCK_DOWN_KERNEL_FORCE_NONE`) for hardware hacking,
    SDR/JTAG, and exploit development.

    # Type

    ```nix
    reHardwareKernel :: AttrSet
    ```
  */
  reHardwareKernel = {
    kernel = "re-hardware";
  };

  /**
    Declares scoped Host-to-Guest QEMU/KVM hardware passthrough (`usb` `VVVV:PPPP`
    pairs, `serial` `/dev/ttyUSB*`/`/dev/ttyACM*` adapters, and/or `vfioPci`
    `DDDD:BB:DD.F` PCI BDFs), automatically wiring per-VM `DeviceAllow` drop-ins.

    # Type

    ```nix
    hardwarePassthrough :: { usb ? [String], serial ? [String], vfioPci ? [String] } -> AttrSet
    ```

    # Inputs

    `hw`
    : Hardware passthrough specification (`{ usb ? [], serial ? [], vfioPci ? [] }`).
  */
  hardwarePassthrough = hw: {
    hardware = hw;
  };

  /**
    Switches a `qemu-kvm` Guest VM onto an opt-in Layer-2 `tap` interface
    (`network.mode = "tap"`, `script=no,downscript=no`) for raw packet injection,
    ARP/802.11 monitoring, or bridged lab topologies.

    # Type

    ```nix
    tapNetwork :: { tapIface ? String, tapBridge ? String } -> AttrSet
    ```

    # Inputs

    `cfg`
    : TAP interface specification (`{ tapIface ? "", tapBridge ? "" }`).
  */
  tapNetwork = { tapIface ? "", tapBridge ? "" }: {
    network = {
      mode = "tap";
      inherit tapIface tapBridge;
    };
  };

  /**
    Overrides the Guest VM's external Git diff renderer to AST-aware `difftastic` (`gitPager = "difftastic"`).

    # Type

    ```nix
    gitPagerDifftastic :: AttrSet
    ```
  */
  gitPagerDifftastic = {
    gitPager = "difftastic";
  };
}
