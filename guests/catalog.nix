# guests/catalog.nix
# =============================================================================
# Kikko Built-In Guest & App VM Blueprint Catalog (48 Declarative Definitions)
# =============================================================================
# Replaces 48 identical 20-line `./guests/<name>/default.nix` boilerplate
# directories with a single readable attrset table while `guests/default.nix`
# preserves directory auto-discovery for `./guests/sandbox` and any custom user
# `./guests/<name>/default.nix` carrying co-located `./files/` or `./patches/`.
# =============================================================================
/**
  Declarative catalog of Kikko's 48 built-in specialized Sandbox and desktop GUI
  App VM blueprints, composed atop `vmLib.defaultVmDict` and `vmLib.mixins.*`.

  Merged by `guests/default.nix` underneath filesystem-discovered
  `./guests/<name>/default.nix` blueprints (`guests/sandbox` and user-added dirs).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> AttrSet
  ```

  # Inputs

  `vmLib`
  : Kikko pure-Nix VM combinator library (`lib/default.nix`).
*/
{ vmLib, ... }:

let
  minBase    = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimal;
  minGuiBase = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;

  mkMinGui = mixin: extra:
    vmLib.mkVm {
      base  = minGuiBase;
      delta = mixin // extra;
    };

  mkMin = mixin: extra:
    vmLib.mkVm {
      base  = minBase;
      delta = mixin // extra;
    };

  mkApp = extra:
    vmLib.mkVm {
      base  = vmLib.defaultVmDict;
      delta = {
        hypervisor = "qemu-kvm";
      } // extra;
    };

  windows-gui = mkMinGui vmLib.mixins.windowsGui {
    name        = "windows-gui";
    description = "Lean Windows (.exe/.msi) & Linux GUI sandbox VM (Wine Wayland + DXVK + `wine-gui` + `wine-install`)";
  };

  wine-app = windows-gui vmLib.mixins.audio {
    name        = "wine-app";
    description = "General-Purpose Win32/.NET Application Bottle VM (Wine Wayland + DXVK, `wine-install`, ClearType, Audio)";
  };

  ux-wine = wine-app vmLib.mixins.ux {
    name        = "ux-wine";
    description = "UX & Proprietary Win32/.NET Prototyping VM (`guests.wine-app` + `domains.ux`)";
  };
in
{
  # --- Specialized Polyglot & Domain Sandbox VMs ---
  inherit windows-gui wine-app ux-wine;

  minimal = mkMin vmLib.mixins.minimal {
    name        = "minimal";
    description = "Minimal CLI sandbox VM (C, Lua, Fennel; no GUI)";
  };

  linux-gui = vmLib.mkVm {
    base  = vmLib.defaultVmDict;
    delta = vmLib.mixins.gui // {
      name        = "linux-gui";
      description = "Linux Wayland/X11 GUI sandbox VM (`gui-run` + `gui-headless-shot`)";
    };
  };

  omni = vmLib.mkVm {
    base  = vmLib.defaultVmDict;
    delta = vmLib.mixins.omni // {
      name        = "omni";
      description = "Maximalist polyglot & multi-domain VM (All 48 languages + All 15 Domains + Linux/Windows GUI + Full Cross-Compilation)";
    };
  };

  ai = mkMinGui vmLib.mixins.ai {
    name          = "ai";
    description   = "AI, CV, ML, NN, RL & Local LLM VM (Ollama, llama.cpp, PyTorch, OpenCV, Gymnasium, ONNX, JupyterLab)";
    diskSizeGiB   = 128;
    maxRamPercent = 85;
  };

  apple = mkMinGui vmLib.mixins.apple {
    name        = "apple";
    description = "Swift, Objective-C/C++, cctools & rcodesign development VM";
  };

  clojure = mkMinGui vmLib.mixins.clojureDialects {
    name        = "clojure";
    description = "Clojure & Dialects VM (Clojure, ClojureScript, Carp, ClojureDart, let-go)";
  };

  cpp = mkMinGui vmLib.mixins.cpp {
    name        = "cpp";
    description = "Dedicated C, C++23/26 & Assembly systems VM";
  };

  cross-embedded = vmLib.mkVm {
    base  = minBase;
    delta = (vmLib.combineDicts {} [ vmLib.mixins.systems vmLib.mixins.crossEmbedded ]) // {
      name        = "cross-embedded";
      description = "Bare-metal & embedded cross-compilation VM (ARM Cortex-M, RISC-V, AVR, MIPS)";
    };
  };

  cross-linux = vmLib.mkVm {
    base  = minGuiBase;
    delta = (vmLib.combineDicts {} [ vmLib.mixins.systems vmLib.mixins.crossLinux { languages.go = true; } ]) // {
      name        = "cross-linux";
      description = "Multi-arch Linux & WASI cross-compilation VM (aarch64, riscv64, armv7l, musl, wasi + qemu-user)";
    };
  };

  dba = mkMin vmLib.mixins.dba {
    name        = "dba";
    description = "Database Administration VM (PostgreSQL, MariaDB, Valkey, DuckDB, ClickHouse, usql, lazysql, dbmate)";
  };

  dotnet = mkMinGui vmLib.mixins.dotnet {
    name        = "dotnet";
    description = ".NET C# & F#/Fable development VM";
  };

  embedded = mkMinGui vmLib.mixins.embedded {
    name        = "embedded";
    description = "Embedded Firmware & SBC Dev VM (OpenOCD, probe-rs, esptool, picotool, PlatformIO, Zephyr west, ARM/RISC-V/AVR)";
  };

  enterprise = mkMinGui vmLib.mixins.enterprise {
    name        = "enterprise";
    description = "Enterprise JVM, .NET & Swift/ObjC VM (Java 25, Scala, Mandrel, C#, F#, Swift, Objective-C)";
  };

  functional = vmLib.mkVm {
    base  = minGuiBase;
    delta = (vmLib.combineDicts {} [ vmLib.mixins.functional vmLib.mixins.lisp ]) // {
      name        = "functional";
      description = "Functional & Lisp/Scheme VM (Haskell, OCaml, SML, Clojure, SBCL, Guile, Gambit, Chicken, Janet)";
    };
  };

  gamedev = mkMinGui vmLib.mixins.gamedev {
    name        = "gamedev";
    description = "Game Development VM (Godot 4, Raylib, SDL2/3, LÖVE, Tiled, LibreSprite, Blender, SPIR-V)";
  };

  hyprland-dev = mkMinGui vmLib.mixins.hyprland {
    name        = "hyprland-dev";
    description = "Hyprland Core C++26, QuickShell & Qt6 QML desktop development VM";
  };

  jvm = mkMinGui vmLib.mixins.jvm {
    name        = "jvm";
    description = "JVM & GraalVM/Mandrel VM (Java 25, Scala 3, Clojure, ClojureScript, Mandrel native-image)";
  };

  lisp = mkMinGui vmLib.mixins.lisp {
    name        = "lisp";
    description = "Lisp, Clojure-dialect & Scheme VM (Clojure, CLJS, Carp, ClojureDart, let-go, SBCL, Guile, Gambit, Chicken, Janet, Fennel)";
  };

  netadmin = mkMinGui vmLib.mixins.netadmin {
    name        = "netadmin";
    description = "Network Administration VM (Wireshark, tshark, tcpdump, nmap, mtr, iperf3, trippy, FRR, SNMP)";
  };

  pentest = vmLib.mkVm {
    base  = minGuiBase;
    delta = (vmLib.combineDicts {} [ vmLib.mixins.pentest vmLib.mixins.explicitClipboard ]) // {
      name        = "pentest";
      description = "DefCon Security Research & Pentesting VM (Metasploit, Burp/ZAP/Caido, Ghidra/Rizin, pwntools/AFL++, Nuclei, Impacket)";
    };
  };

  pentest-hw = vmLib.mkVm {
    base  = minGuiBase;
    delta = (vmLib.combineDicts {} [ vmLib.mixins.pentest vmLib.mixins.reHardwareKernel vmLib.mixins.explicitClipboard ]) // {
      name        = "pentest-hw";
      description = "DefCon Hardware Hacking, SDR, Exploit-Dev & Kernel RE VM (`re-hardware` kernel: USB xHCI/serial, mac80211, CAN, kprobes/ftrace/debugfs/userfaultfd; compose with `vmLib.mixins.hardwarePassthrough` & `vmLib.mixins.tapNetwork`)";
    };
  };

  qa = mkMinGui vmLib.mixins.qa {
    name        = "qa";
    description = "QA, Load, API & Vulnerability Testing VM (Playwright, k6, Vegeta, Locust, Hurl, Bats, Trivy)";
  };

  remote = mkMinGui vmLib.mixins.remoteDev {
    name        = "remote";
    description = "VM-Isolated Remote Mesh & File Sync VM (Userspace Tailscale, Syncthing, LocalSend, Filen)";
  };

  robotics = mkMinGui vmLib.mixins.robotics {
    name        = "robotics";
    description = "Robotics & Control Systems VM (MuJoCo, Bullet/PyBullet, Eigen, PCL, OpenCV, URDF, PyMAVLink, Zenoh)";
  };

  rust = mkMinGui vmLib.mixins.rust {
    name        = "rust";
    description = "Dedicated Rust, C & Zig systems VM";
  };

  scientific = mkMinGui vmLib.mixins.scientific {
    name        = "scientific";
    description = "Python, Julia & C/C++ numerical computing VM";
  };

  streaming = mkMinGui vmLib.mixins.streaming {
    name        = "streaming";
    description = "Online Video Streaming VM (OBS Studio + wlrobs/websocket, Streamlink, FFmpeg-full, yt-dlp, audioMic)";
  };

  systems = mkMinGui vmLib.mixins.systems {
    name        = "systems";
    description = "Systems programming VM (C, C++, Rust, Zig, Assembly, Ada, D, Hare, Nim, V)";
  };

  ux = mkMinGui vmLib.mixins.ux {
    name        = "ux";
    description = "UX, Accessibility & UI Design VM (Lighthouse, Inkscape, Krita, GIMP, Playwright, WebP/AVIF)";
  };

  video = mkMinGui vmLib.mixins.video {
    name          = "video";
    description   = "Video & Audio Editing VM (Kdenlive, Shotcut, FFmpeg-full, MKVToolNix, HandBrake, Audacity)";
    diskSizeGiB   = 128;
    maxRamPercent = 80;
  };

  web = mkMinGui vmLib.mixins.web {
    name        = "web";
    description = "Full-stack Web & scripting VM (HTML/CSS, TS/JS, PHP, Python, Go, Ruby, ClojureScript, Elm, Gleam)";
  };

  webdev = mkMinGui vmLib.mixins.webdev {
    name        = "webdev";
    description = "Full-Stack Webdev VM + 23 Vendored Starter Templates (`/usr/share/kikko/templates/webdev/<stack>`)";
  };

  webmaster = mkMin vmLib.mixins.webmaster {
    name        = "webmaster";
    description = "Webmaster Monitoring & Alerting VM (Prometheus/Blackbox/Alertmanager, Gatus, Uptime Kuma, msmtp/Mailpit, Caddy)";
  };

  windows-dev = mkMinGui vmLib.mixins.windowsDev {
    name        = "windows-dev";
    description = "Full Windows GUI cross-compilation (MinGW + MSVC `cargo-xwin`) & Wine Wayland VM";
  };

  # --- Compartmentalized Desktop GUI App VMs ---
  app-antigravity = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui ];
    name          = "app-antigravity";
    description   = "Compartmentalized Google Antigravity Agentic IDE App VM (`waypipe --vsock`; requires `system.allowUnfree = true;`)";
    appCommand    = "antigravity --enable-wayland-ime";
    desktopName   = "Antigravity (Sandbox App VM)";
    maxCpuPercent = 75;
    maxRamPercent = 50;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
    extraPackages = [ "antigravity" ];
  };

  app-firefox = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.audio vmLib.mixins.fido2 ];
    name          = "app-firefox";
    description   = "Compartmentalized Firefox Wayland App VM (mediated audio + CTAPHID FIDO2)";
    appCommand    = "firefox";
    desktopName   = "Firefox (Sandbox App VM)";
    maxCpuPercent = 50;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "firefox" ];
  };

  app-libreoffice = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.office vmLib.mixins.offline ];
    name          = "app-libreoffice";
    description   = "Compartmentalized Offline LibreOffice & Document Suite App VM (`waypipe --vsock`)";
    appCommand    = "libreoffice";
    desktopName   = "LibreOffice (Sandbox App VM)";
    maxCpuPercent = 50;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
  };

  app-kdenlive = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.audio vmLib.mixins.offline ];
    name          = "app-kdenlive";
    description   = "Compartmentalized Offline Kdenlive Video Editor App VM (`waypipe --vsock` + audio)";
    appCommand    = "kdenlive";
    desktopName   = "Kdenlive (Sandbox App VM)";
    maxCpuPercent = 75;
    maxRamPercent = 60;
    diskSizeGiB   = 64;
    swapFileGiB   = 8;
    extraPackages = [ "kdePackages.kdenlive" "ffmpeg-full" "frei0r" ];
  };

  app-obs = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.streaming ];
    name          = "app-obs";
    description   = "Compartmentalized OBS Studio Streaming App VM (`waypipe --vsock` + mediated audioMic)";
    appCommand    = "obs";
    desktopName   = "OBS Studio (Sandbox App VM)";
    maxCpuPercent = 75;
    maxRamPercent = 50;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
  };

  app-obsidian = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.offline ];
    name          = "app-obsidian";
    description   = "Compartmentalized Offline Obsidian Notes App VM (`waypipe --vsock`)";
    appCommand    = "obsidian --enable-wayland-ime";
    desktopName   = "Obsidian (Sandbox App VM)";
    maxCpuPercent = 40;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "obsidian" ];
  };

  app-pinta = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.offline ];
    name          = "app-pinta";
    description   = "Compartmentalized Offline Pinta Image Editor App VM (`waypipe --vsock`)";
    appCommand    = "pinta";
    desktopName   = "Pinta (Sandbox App VM)";
    maxCpuPercent = 40;
    maxRamPercent = 20;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "pinta" ];
  };

  app-signal = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.audio vmLib.mixins.explicitClipboard ];
    name          = "app-signal";
    description   = "Compartmentalized Signal Messenger App VM (`waypipe --vsock` + explicit clipboard)";
    appCommand    = "signal-desktop --enable-wayland-ime";
    desktopName   = "Signal (Sandbox App VM)";
    maxCpuPercent = 40;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "signal-desktop" ];
  };

  app-filen = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.filen ];
    name          = "app-filen";
    description   = "Compartmentalized Filen E2EE Cloud Drive App VM (`waypipe --vsock`)";
    appCommand    = "filen-desktop";
    desktopName   = "Filen Drive (Sandbox App VM)";
    maxCpuPercent = 35;
    maxRamPercent = 25;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
  };

  app-localsend = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.localsend ];
    name          = "app-localsend";
    description   = "Compartmentalized LocalSend LAN File Transfer App VM (`waypipe --vsock`)";
    appCommand    = "localsend_app";
    desktopName   = "LocalSend (Sandbox App VM)";
    maxCpuPercent = 35;
    maxRamPercent = 20;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    network = {
      mode = "passt";
      forwardPorts = [
        { bind = "0.0.0.0"; proto = "tcp"; host = 53317; guest = 53317; }
        { bind = "0.0.0.0"; proto = "udp"; host = 53317; guest = 53317; }
      ];
    };
  };

  app-syncthing = mkApp {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.syncthing ];
    name          = "app-syncthing";
    description   = "Compartmentalized Syncthing P2P Sync App VM (`syncthingtray` + `127.0.0.1:8384` Web UI)";
    appCommand    = "syncthingtray --windowed --wait";
    desktopName   = "Syncthing (Sandbox App VM)";
    maxCpuPercent = 35;
    maxRamPercent = 20;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
    network = {
      mode = "passt";
      forwardPorts = [
        { bind = "127.0.0.1"; proto = "tcp"; host = 8384;  guest = 8384; }
        { bind = "0.0.0.0";   proto = "tcp"; host = 22000; guest = 22000; }
        { bind = "0.0.0.0";   proto = "udp"; host = 22000; guest = 22000; }
        { bind = "0.0.0.0";   proto = "udp"; host = 21027; guest = 21027; }
      ];
    };
  };
}
