# guests/sandbox/default.nix
# =============================================================================
# Baseline Kikko Sandbox Guest VM Definition (`guests.sandbox` / `defaultVm`)
# =============================================================================
# Co-locate any files or patches for this VM in:
#   - `./files/`   (e.g. `(installConf ./files/myapp.conf)`)
#   - `./patches/` (e.g. `packagePatches.waypipe = ./patches/fix.patch;`,
#                   `(patchPkg "httpx" ./patches/fix.patch)`, `kernelPatches = [ ./patches/kvm.patch ];`,
#                   or `(installConf ./files/myapp.conf { patches = [ ./patches/local.patch ]; })`)
# =============================================================================
/**
  Baseline daily-driver Kikko Sandbox Guest VM definition (`guests.sandbox` / `guests.default`),
  combining Linux Wayland/X11 GUI forwarding, Neovim (`fzf-lua` + `oil.nvim`),
  `tmux`, `gemini-cli`, and the lean Host-aligned `lua`/`fennel` scripting core
  (opt into heavy language toolchains or domains cleanly via `vmLib.mixins.*`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:

vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    name              = "sandbox";
    description       = "Lean Kikko Sandbox Guest VM (Wayland GUI + Lua/Fennel + Neovim + Gemini CLI)";
    storeBackend      = "squashfs"; # Isolated `/nix/.ro-store`: "squashfs" (default virtio-blk), "erofs" (fast LZ4HC virtio-blk), or "hardlink-virtiofs" (closure-scoped dir via virtiofsd; never Host `/nix/store`)
    diskSizeGiB       = 64; # Per-VM sparse ext4 disk image size (/var/lib/ai-vms/<name>/root.ext4.img)
    swapFileGiB       = 16; # In-guest NVMe overflow swapfile (/var/swapfile, priority 10, discard=both)
    workspaceQuotaGiB = 64; # Default 64 GiB (67,108,864 KiB) hard project quota per VM workspace directory
    maxCpuPercent     = 75; # Each VM can burst up to 75% of Host logical CPU threads
    maxRamPercent     = 75; # Each VM can burst up to 75% of Host physical RAM (freed pages returned via virtio-balloon)

    # Gated Guest VM GUI Application Forwarding, Headless Visual Capture & Windows PE (Wine) Runtime
    gui = {
      enable       = true;      # Master switch: Guest-to-Host Wayland GUI forwarding (`waypipe` over `virtio-vsock`, Guest `gui-run` & Host `vmgui`)
      accel        = "waypipe"; # "waypipe" (default AF_VSOCK forwarding, zero Guest DRM) or "crosvm-gpu" (opt-in `virtio-gpu` cross-domain for `crosvm` App VMs)
      clipboard    = "shared";  # "shared" (Wayland focus-scoped clipboard) or "explicit" (explicit `kikko-clip push`/`pull` only)
      x11Bridge    = true;      # Install `cage` + `xwayland` in Guest VM so legacy X11 GUI apps forward seamlessly via `gui-run --x11`
      headlessShot = true;      # Install `gui-headless-shot` (`cage` + `grim` headless wlroots compositor) for AI agent visual PNG capture
      windows = {
        enable = false; # Install Wine (`wineWow64Packages.waylandFull`), `wine-gui`, and `winetricks` in Guest VM for Windows (.exe) GUI apps
        dxvk   = true;  # When `gui.windows.enable = true`, include DXVK & VKD3D (Direct3D 9/10/11/12 -> Vulkan translation)
        binfmt = true;  # When `gui.windows.enable = true`, register Windows PE (`MZ`) `binfmt_misc` in Guest VM so `./app.exe` runs directly
      };
    };

    # Mediated Peripherals & Cross-Realm Brokers over `AF_VSOCK` (default-off audio & FIDO2; active URL/clipboard brokers)
    audio = {
      enable = false; # Set `true` (or apply `vmLib.mixins.audio`) for playback-only PipeWire-Pulse over `AF_VSOCK`
      mic    = false; # Microphone capture remains denied on Host WirePlumber (`Perm.NONE`) unless `true`
    };
    fido2 = {
      enable       = false; # Set `true` (or apply `vmLib.mixins.fido2`) for mediated CTAPHID (`0xF1D0`) WebAuthn/SSH `-K` passkey forwarding
      confirmTouch = true;  # Require Host Fuzzel confirmation before `MakeCredential` / `GetAssertion` ceremonies
    };
    broker = {
      openUrls  = true; # Forward `https?://` links via `kikko-open` (`$BROWSER`) over `AF_VSOCK` to Host `kikko-url-broker` -> `app-firefox`
      clipboard = true; # Enable explicit Host<->Guest `kikko-clip push` / `kikko-clip pull` transfer channel
    };

    # Per-Language Toolchain Gating inside this Sandbox Guest VM
    # Default lean workbench ships only Lua + Fennel (matching the lean Host core);
    # opt into compiled/runtime stacks via `vmLib.mixins.{rust,web,cpp,systems,...}` or `languages.<lang> = true`.
    languages = {
      ada           = false; # Ada / SPARK (gnat, gprbuild, alire)
      asm           = false; # Assembly (nasm, yasm, fasm + gas/llvm-mc)
      c             = false; # C (GCC, Clang, LLVM, LLD, Mold, CMake, Meson, Ninja, Autotools, GDB, LLDB)
      carp          = false; # Carp (statically typed Clojure-inspired Lisp compiling to C: carp, carp-header-parse, clang)
      chicken       = false; # Chicken Scheme (chicken, csc, csi, chicken-install)
      clojure       = false; # Clojure (clojure, babashka, leiningen, clj-kondo, neil; LSP: clj-pulse | clojure-lsp)
      clojuredart   = false; # ClojureDart (Tensegritics ClojureDart cljd CLI + clojure + dart + flutter)
      clojurescript = false; # ClojureScript (shadow-cljs, nbb, clojure, nodejs_22; LSP: clj-pulse | clojure-lsp)
      cpp           = false; # C++23/26 (Clang++, G++, Boost, Catch2, fmt, GTest, spdlog, nlohmann_json, iwyu, cppcheck, valgrind)
      csharp        = false; # C# (.NET SDK 8/9, dotnet, nuget; LSP: csharp-ls | omnisharp | roslyn)
      d             = false; # D (ldc, dmd, dub, dfmt, dtools)
      dart          = false; # Dart + Flutter (dart, flutter)
      elixir        = false; # Elixir (elixir, mix, iex; automatically pulls in Erlang/OTP; LSP: elixir-ls | expert)
      elm           = false; # Elm (elm, elm-format, elm-json, elm-review, elm-test)
      erlang        = false; # Erlang/OTP (erl, erlc, rebar3, dialyzer)
      fennel        = true;  # Fennel (shared core on both Host & default Sandbox Guest VM)
      fsharp        = false; # F# + Fable (.NET SDK fsi/fsc, fable, fantomas, fsautocomplete, nodejs_22)
      gambit        = false; # Gambit Scheme (gsi, gsc, gambit-C compiler)
      gleam         = false; # Gleam (gleam; automatically pulls in Erlang/OTP)
      go            = false; # Go (go, gofmt)
      guile         = false; # GNU Guile Scheme (guile 3.0, guild, guile-hall)
      hare          = false; # Hare (hare, harec, haredoc, qbe)
      haskell       = false; # Haskell (ghc, cabal-install, stack)
      haxe          = false; # Haxe (haxe, haxelib, neko, hashlink)
      html          = false; # HTML5 / CSS3 / Tailwind / Emmet (superhtml, vscode-langservers-extracted, tailwindcss-language-server, emmet-language-server, prettier)
      hyprland      = false; # Hyprland Core C++ SDK (aquamarine, hypr*, wayland-protocols, libdrm) + QuickShell & Qt6/QML
      janet         = false; # Janet (janet, spork, nrepl-janet, janet-lsp)
      java          = false; # Java (JDK 25)
      javascript    = false; # Node.js 22, TypeScript, Corepack, pnpm, yarn, Biome & CSS/HTML/JSON (LSP: tsserver | vtsls | tsgo)
      julia         = false; # Julia (julia-bin)
      letgo         = false; # let-go (Go-hosted Clojure dialect & bytecode VM with goroutines/channels & nREPL: lg + go; native clj-pulse LSP)
      lua           = true;  # Lua 5.x, Lua 5.5 & LuaJIT (shared core on both Host & default Sandbox Guest VM; LSP: lua-ls | emmylua-ls)
      mandrel       = false; # Mandrel / GraalVM CE (native-image, graalvm-ce, static zlib/glibc AOT linking)
      nim           = false; # Nim (nim, nimble, nimsuggest, nimpretty, nimgrep; LSP: nimlangserver | nimlsp)
      objc          = false; # Objective-C / Objective-C++ (clang, gnustep-base, gnustep-make, libobjc, cctools, rcodesign, libimobiledevice)
      ocaml         = false; # OCaml (ocaml, opam, dune_3, findlib, utop)
      perl          = false; # Perl 5 & Raku (perl, cpanm, PerlCritic, PerlTidy, rakudo, zef; LSP: pls | perlnavigator | perl-languageserver)
      php           = false; # PHP 8.4 (php84, composer, phpstan, psalm, php-cs-fixer; LSP: phpactor | intelephense)
      python        = false; # Python 3 (python3, pip, virtualenv, uv; LSP: pyright | basedpyright | ty | pyrefly | zuban | pylsp | jedi + ruff)
      reason        = false; # ReasonML (reason, refmt, rtop; automatically pulls in OCaml/Dune)
      ruby          = false; # Ruby (ruby, bundler, rubocop, rake, gem; LSP: ruby-lsp | solargraph)
      rust          = false; # Rust (rustc, cargo, rustfmt, clippy)
      sbcl          = false; # Common Lisp (sbcl, roswell)
      scala         = false; # Scala 3 (scala, sbt, mill, scala-cli, coursier, scalafmt, metals)
      sml           = false; # Standard ML (smlnj, polyml, lunarml, mlton)
      swift         = false; # Swift + Apple/iOS Tooling (swift, swiftpm, sourcekit-lsp, cctools, rcodesign, libimobiledevice, ideviceinstaller)
      v             = false; # V (vlang)
      zig           = false; # Zig (zig, zigdoc, ziglint)
    };

    # Per-Domain Toolchain, Lab & Service Gating inside this Sandbox Guest VM (all off by default; never on Host)
    domains = {
      ai        = false; # AI / ML / CV / NN / RL / Local LLM (PyTorch, OpenCV, Scikit-Learn, Gymnasium, ONNX, Ollama, llama.cpp, JupyterLab)
      dba       = false; # Database Administration (PostgreSQL, MariaDB, SQLite, Valkey/Redis, DuckDB, ClickHouse, pgcli/usql/lazysql/harlequin/sqlfluff/dbmate/atlas)
      embedded  = false; # Embedded Firmware & SBC Dev (OpenOCD, probe-rs-tools, dfu-util, esptool, picotool, avrdude, stm32flash, PlatformIO, Zephyr west, dtc, U-Boot, sigrok, tio)
      gamedev   = false; # Game Development (Godot 4, Raylib, SDL2/SDL3, LÖVE, Tiled, LibreSprite/Aseprite, Blender, glslang/shaderc/SPIR-V)
      netadmin  = false; # Network Administration (Wireshark/tshark/termshark, tcpdump, nmap, mtr, iperf3, ipcalc, bandwhich, trippy, doggo, FRR, WireGuard, SNMP)
      office    = false; # Office & Document Productivity (LibreOffice Fresh, Hunspell, Xournal++, PDF Arranger, poppler-utils, qpdf, Pandoc)
      pentest   = false; # DefCon Security Research & Pentesting (Metasploit, Burp/ZAP/mitmproxy/Caido, Nuclei/ffuf/sqlmap, Ghidra/Rizin/iaito/gef, Hashcat/John, Impacket/NetExec/BloodHound, SDR/flashrom)
      qa        = false; # QA, Load & Fuzz Testing (Playwright, k6, Vegeta, Locust, Hurl, Hypothesis, Bats, Hyperfine, Trivy)
      remote = {
        filen     = false; # End-to-end encrypted Filen cloud drive CLI/desktop inside isolated VM
        localsend = false; # LocalSend LAN peer-to-peer file transfer inside isolated VM
        syncthing = false; # Continuous P2P folder synchronization daemon/CLI inside isolated VM
        tailscale = false; # Userspace-networking Tailscale mesh VPN (`tailscaled --tun=userspace-networking`) scoped strictly to the VM
      };
      robotics  = false; # Robotics & Control Systems (MuJoCo, Bullet/PyBullet, Eigen, PCL, OpenCV, URDF, PyMAVLink, Zenoh, can-utils)
      streaming = false; # Online Video Streaming & Broadcast (OBS Studio + wlrobs/vkcapture/pipewire/websocket, Streamlink, FFmpeg-full, yt-dlp, mpv, v4l-utils)
      ux        = false; # UX, Accessibility & Design Systems (Lighthouse, Playwright visual diff, Inkscape, Krita, GIMP, ImageMagick, WebP/AVIF)
      video     = false; # Non-Linear Video & Audio Editing (Kdenlive, Shotcut, FFmpeg-full, MediaInfo, MKVToolNix, HandBrake, Frei0r, Audacity, SoX)
      webdev    = false; # Full-Stack Webdev Tooling + 23 Vendored Starter Templates in `/usr/share/kikko/templates/webdev/<stack>`
      webmaster = false; # Website Uptime/TLS/DNS Monitoring, HTTP Servers & Alerting (Prometheus + Blackbox + Alertmanager, Gatus, Uptime Kuma, msmtp/swaks/Mailpit, Caddy, Nginx, step-cli/Certbot, GoAccess, Lychee, hey/siege)
    };

    # Master & Per-Language LSP Gating inside this Sandbox Guest VM (never installed on Host)
    lsp = {
      enable     = true;
      treesitter = true;
      servers = {
        asm           = true;
        c             = true;
        carp          = true;
        clojure       = true;
        clojuredart   = true;
        clojurescript = true;
        cpp           = true;
        csharp        = true;
        css           = true;
        d             = true;
        dart          = true;
        elixir        = true;
        elm           = true;
        erlang        = true;
        fennel        = true;
        fsharp        = true;
        gleam         = true;
        go            = true;
        guile         = true;
        haskell       = true;
        html          = true;
        hyprland      = true;
        janet         = true;
        java          = true;
        javascript    = true;
        letgo         = true;
        lua           = true;
        mandrel       = true;
        nim           = true;
        objc          = true;
        ocaml         = true;
        perl          = true;
        php           = true;
        python        = true;
        reason        = true;
        ruby          = true;
        rust          = true;
        scala         = true;
        sml           = true;
        swift         = true;
        zig           = true;
      };
      # Configurable competing LSP providers (can also pass a provider string directly in `lsp.servers.<lang>`):
      providers = {
        c          = "clangd";        # "clangd" | "ccls"
        clojure    = "clj-pulse";     # "clj-pulse" (abogoyavlensky/clj-pulse) | "clojure-lsp"
        cpp        = "clangd";        # "clangd" | "ccls"
        csharp     = "csharp-ls";     # "csharp-ls" | "omnisharp" | "roslyn"
        elixir     = "elixir-ls";     # "elixir-ls" | "expert"
        html       = "vscode-html";   # "vscode-html" | "superhtml"
        javascript = "tsserver";      # "tsserver" | "vtsls" | "tsgo"
        lua        = "lua-ls";        # "lua-ls" | "emmylua-ls"
        nim        = "nimlangserver"; # "nimlangserver" | "nimlsp"
        perl       = "pls";           # "pls" | "perlnavigator" | "perl-languageserver"
        php        = "phpactor";      # "phpactor" | "intelephense"
        python     = "pyright";       # "pyright" | "basedpyright" | "ty" | "pyrefly" | "zuban" | "pylsp" | "jedi" (+ ruff)
        ruby       = "ruby-lsp";      # "ruby-lsp" | "solargraph"
      };
    };

    gitPager = null; # `null` inherits `system.gitPager` ("delta" | "comview" | "difftastic" | "diffr" | "diff-so-fancy" | "less")

    # Opt-In Steel-Enabled Helix Editor (`hx`) + 15 Steel Scheme Plugins alongside Neovim
    helix = {
      enable  = false; # Opt in via `helix.enable = true;` or `vmLib.mixins.helix` (decoupled from default builds)
      vimMode = false; # Set `true` (or apply `vmLib.mixins.helixVimMode`) to activate `vim.hx` modal keybindings on startup
    };

    # In-Guest AI Coding Agent Harnesses (`gemini-cli` default Apache-2.0; `ante` strictly opt-in)
    ai = {
      gemini = true;  # Open-source Apache-2.0 Google Gemini CLI (`gemini`, `AI_AGENT=gemini`, Neovim `:GeminiToggle`)
      ante   = false; # Opt-in closed-source Ante terminal harness (requires `system.allowPrebuiltBinaries = true;`)
    };

    # Gated Cross-Compilation Toolchains, `qemu-user-static` Emulation & Windows Cross-SDK inside this VM
    cross = {
      enable   = false;
      qemuUser = true;
      binfmt   = true;
      zigbuild = true;
      windows = {
        msvcSdk   = true;
        packaging = true;
      };
      targets = {
        aarch64    = true;
        riscv64    = true;
        arm        = true;
        x86_64Musl = true;
        i686       = false;
        ppc64le    = false;
        s390x      = false;
        mipsel     = false;
        mingw      = false;
        avr        = false;
        wasi       = true;
      };
    };

    kernel            = "hardened-lts"; # Sandboxes use lean `dev-fast` VirtIO kernel by default (`strictGuestKernel = false`; apply `vmLib.mixins.strictGuestKernel` for strict)
    kernelPatches     = [];
    extraKernelParams = [];
    extraSysctl       = {};
    extraPackages     = [];
    packagePatches    = {};
    provision         = [];
    rootfs            = null;
    env               = {};
    shellAliases      = {};
    bootScript        = "";
    userInitScript    = "";
    extraShares       = [];
    network = {
      mode         = "passt"; # Rootless out-of-process NAT (`--no-map-gw --map-host-loopback none`); opt into `"slirp"` / `"tap"` / `"offline"` per VM
      forwardPorts = [];
    };
  };
}
