# tests/mock-pkgs.nix
/**
  Lightweight pure-Nix mock `pkgs` fixture enabling `< 100 ms` offline smoke
  evaluation of Kikko's NixOS modules (`modules/{cli,host,guest,kernel,microvm}`,
  `configuration.nix`, and `disko-config.nix`) without realizing store derivations.

  # Type

  ```nix
  { lib :: AttrSet } -> AttrSet
  ```
*/
{ lib }:
let
  mkDrv = pname: extra:
    let
      self = {
        type        = "derivation";
        inherit pname;
        name        = "${pname}-${extra.version or "1.0.10"}";
        version     = extra.version or "1.0.10";
        outPath     = "/mock-store/${pname}";
        patches     = [];
        terminfo    = {
          type    = "derivation";
          pname   = "${pname}-terminfo";
          name    = "${pname}-terminfo-1.0";
          outPath = "/mock-store/${pname}-terminfo";
          __toString = s: s.outPath;
        };
        static      = {
          type    = "derivation";
          pname   = "${pname}-static";
          name    = "${pname}-static-1.0";
          outPath = "/mock-store/${pname}-static";
          __toString = s: s.outPath;
        };
        dev         = {
          type    = "derivation";
          pname   = "${pname}-dev";
          name    = "${pname}-dev-1.0";
          outPath = "/mock-store/${pname}-dev";
          __toString = s: s.outPath;
        };
        out         = {
          type    = "derivation";
          pname   = "${pname}-out";
          name    = "${pname}-out-1.0";
          outPath = "/mock-store/${pname}-out";
          __toString = s: s.outPath;
        };
        __toString  = s: s.outPath;
        override    = args:
          let
            a  = if builtins.isAttrs args then args else {};
            ao = if builtins.isAttrs (a.argsOverride or null) then a.argsOverride else {};
            merged = a // ao;
          in
          mkDrv pname (extra // merged) // merged;
        overrideAttrs = fn:
          let
            delta = if builtins.isFunction fn then fn self else fn;
            merged = self // delta;
          in
          mkDrv pname (extra // merged) // merged;
      } // extra;
    in
    self;

  topPkgNames = [
    "SDL2" "acl" "acpi" "aflplusplus" "age" "aircrack-ng" "alacritty" "alire" "amiri" "ante" "antigravity" "aquamarine" "aria2" "asm-lsp" "ast-grep"
    "atlas" "audacity" "autoconf" "automake" "avrdude" "babashka" "bandwhich" "basedpyright" "bash" "bashInteractive" "bat" "bats" "bc"
    "bcachefs-tools" "bear" "bettercap" "binaryen" "binwalk" "biome" "bison" "blas" "blender" "bloodhound-ce" "bloodhound-py" "bootiso"
    "boost" "borgbackup" "bottom" "brightnessctl" "btrfs-progs" "bubblewrap" "bullet" "bundler" "burpsuite"
    "bzip2" "cabal-install" "cacert" "caddy" "cage" "caido-cli" "caido-desktop" "cairo" "can-utils" "cargo" "cargo-xwin"
    "cargo-zigbuild" "carp" "catch2_3" "ccache" "ccls" "certbot" "chawan" "checksec" "chez" "chicken"
    "choose" "chrony" "clang" "clang-tools" "clickhouse" "cliphist" "clippy" "clj-kondo" "clj-pulse" "cljfmt" "clojure"
    "clojure-lsp" "clojuredart" "cloud-hypervisor" "cmake" "codesnap" "comview" "conan" "corepack_22" "coreutils" "coursier"
    "cppcheck" "cpio" "crosvm" "cryptsetup" "csharp-ls" "culmus" "curl" "cyberchef" "dart" "dbmate" "dcd" "dejavu_fonts" "delta" "dfmt" "dfu-util"
    "dhcpcd" "diff-so-fancy" "diffr" "difftastic" "diffutils" "dmd" "dnscrypt-proxy" "dnsutils" "doas-sudo-shim" "doggo"
    "dos2unix" "dosfstools" "dotnet-sdk" "dotnet-sdk_8" "dotnet-sdk_9" "dtc" "dtools" "dub" "duckdb"
    "duf" "dune_3" "dust" "dxvk" "earlyoom" "ed" "efibootmgr" "e2fsprogs" "eigen"
    "elixir" "elixir-ls" "elvish" "emmet-language-server" "emmylua-ls" "envfs" "erlang" "erlang-language-platform" "erofs-utils" "esptool" "ethtool" "exfatprogs" "eza"
    "fable" "fantomas" "fasm" "fcitx5" "fcitx5-bamboo" "fcitx5-black-simplicity" "fcitx5-chewing" "fcitx5-gtk" "fcitx5-hangul" "fcitx5-m17n" "fcitx5-mozc" "fcitx5-openbangla-keyboard" "fcitx5-rime" "fcitx5-table-other" "fd" "fennel-ls" "feroxbuster" "fetchurl" "ffmpeg-full" "ffuf" "file" "filen-cli" "filen-desktop" "findutils"
    "firefox" "fish" "flashrom" "flex" "flutter" "fmt" "fnlfmt" "fnott" "fontconfig" "foot" "fq" "freerdp" "frei0r" "frida-tools" "frr" "fsautocomplete"
    "fuzzel" "fzf" "gambit" "gatus" "gawk" "gcc" "gdb" "gef" "gemini-cli" "gettext" "ghc" "ghidra" "gimp" "git"
    "git-prole" "gleam" "glib" "glibc" "glow" "glslang" "gmp" "gnat" "gnugrep"
    "gnum4" "gnumake" "gnupg" "gnused" "gnustep-base" "gnustep-libobjc" "gnustep-make" "gnutar"
    "go" "goaccess" "gobuster" "godot_4" "gomplate" "gopls" "gprbuild" "gptfdisk" "gradle" "grim"
    "groff" "grub2" "gtest" "guile" "guile_3_0" "guile-hall" "guile-lsp-server"
    "gzip" "hackrf" "handbrake" "hare" "harec" "harlequin" "hashcat" "hashlink" "haskell-language-server" "haxe" "haxe-language-server" "helix-steel"
    "herdr" "hey" "htop" "httpx" "hugo" "hunspell" "hurl" "hwdata" "hyperfine" "hyprcursor" "hyprgraphics" "hypridle" "hyprland"
    "hyprland-qt-support" "hyprland-qtutils" "hyprlang" "hyprlock" "hyprls"
    "hyprpaper" "hyprpicker" "hyprsunset" "hyprutils" "hyprwayland-scanner" "iaito" "ibm-plex" "icdiff" "icoutils" "icu"
    "ideviceinstaller" "ifuse" "imagemagick" "imhex" "imv" "include-what-you-use" "inkscape" "intel-media-driver" "intel-vaapi-driver" "intelephense" "ipcalc" "iperf3" "iproute2" "iputils"
    "impala" "iw" "iwd" "janet" "janet-lsp" "janet-spork" "jdk25" "jdt-language-server" "jetbrains-mono" "john" "jq" "julia"
    "julia-bin" "just" "k6" "kbd" "keyutils" "kikko-ipc-helpers" "kikko-webdev-templates" "kismet" "kitty" "kmod" "krita" "kwt" "lapack" "lazysql" "ldc" "ldns"
    "leiningen" "less" "let-go" "libGL" "libavif" "libdisplay-info" "libdrm" "libev" "libevent" "libffi" "libfido2"
    "libgit2" "libglvnd" "libimobiledevice" "libinput" "libliftoff"
    "libmpc" "libnotify" "libobjc" "libplist" "libpwquality" "libreoffice-fresh" "libresprite" "libtool"
    "libuv" "libva-vdpau-driver" "libvdpau-va-gl" "libwebp" "libxcb" "libxcb-errors" "libxcb-render-util" "libxcb-util" "libxcb-wm" "libxkbcommon" "libxml2" "libxslt" "libyaml" "lighthouse" "limine" "linux-firmware" "linux-pam" "linuxHeaders"
    "linuxquota" "litecli" "live-server" "lklug-sinhala" "llama-cpp" "lld" "lldb" "llvm" "lm_sensors" "localsend" "love" "lowdown" "lsof" "lua" "lua5_4"
    "lua5_5" "luajit" "lua-language-server" "luarocks" "lunarml" "lvm2" "lychee" "lz4" "mailpit" "makeInitrdNGTool" "mako" "mandrel"
    "man-pages" "man-pages-posix" "mariadb" "masscan" "maven" "mediainfo" "mesa" "meson" "metals" "metasploit" "microcode-amd" "microcode-intel" "mill" "millet"
    "minicom" "minisign" "mise" "mitmproxy" "mkvtoolnix" "mlton" "mold" "moreutils" "mpfr" "mpv" "msitools" "msmtp" "mtr" "mujoco" "multipath-tools"
    "musl" "mycli" "nasm" "nbb" "ncurses" "neil" "neko" "neovim" "net-snmp" "netcat-gnu" "netexec" "networkmanager" "nftables" "nginx" "nim"
    "nimble" "nimlangserver" "nimlsp" "ninja" "nixos-facter" "nlohmann_json" "nmap" "nodejs_22" "noto-fonts" "noto-fonts-cjk-sans" "noto-fonts-cjk-serif" "noto-fonts-monochrome-emoji" "nrepl-janet"
    "nsis" "nuclei" "nushell" "nvidia-vaapi-driver" "nvme-cli" "obs-studio" "obsidian" "ocaml" "ollama" "omnisharp-roslyn" "one_gadget" "oniguruma"
    "opam" "opencv" "openocd" "openresolv" "openresty" "openssh" "openssl" "osslsigncode" "ouch" "p7zip"
    "pam" "pam_u2f" "pamixer" "pandoc" "pango" "parinfer-rust" "parted" "passt" "patch" "patchelf" "pciutils" "pcl" "pcre2" "pdfarranger" "perl" "perlnavigator" "peru"
    "pev" "pgcli" "php" "php84" "phpactor" "phpstan" "picocom" "picotool" "pinentry-tty" "pinta" "pipewire" "pixman" "pkg-config" "platformio-core" "playerctl" "playwright-test" "pnpm" "polyml"
    "poppler-utils" "postgresql" "postgresql_17" "powertop" "prek" "prettier" "probe-rs-tools" "procps" "procs" "prometheus" "prometheus-alertmanager" "prometheus-blackbox-exporter" "prose" "proxychains-ng" "psmisc" "pulseaudio" "pulseview" "pv" "pwgen"
    "pwru" "pyrefly" "pyright" "python3" "qbe" "qemu" "qemu_kvm" "qemu-user" "qpdf"
    "quickshell" "radare2" "rakudo" "raylib" "rcodesign" "re2" "readline" "readpe" "rebar3" "responder"
    "ripgrep" "rizin" "rlwrap" "ropgadget" "roslyn-ls" "roswell" "rsync" "rtl-sdr" "rubocop" "ruby" "ruby-lsp" "ruff" "rust-analyzer" "rust-docs" "rustc" "rustfmt" "rustscan" "rutabaga_gfx"
    "sarasa-gothic" "satty" "sbcl" "sbctl" "sbt" "scala" "scala-cli"
    "scalafmt" "sccache" "scdoc" "scheherazade-new" "scooter" "sd" "sdl3" "seatd" "serve-d" "shaderc" "shadow-cljs"
    "shellcheck" "shotcut" "siege" "signal-desktop" "sigrok-cli" "sil-padauk" "silicon" "slurp" "smartmontools" "smlnj" "socat" "sof-firmware" "solargraph" "sourcekit-lsp" "sox" "spdlog" "spirv-tools" "spleen"
    "sqitchPg" "sqitchSqlite" "sqlfluff" "sqlite" "sqlite-interactive" "sqlmap" "squashfsTools" "stack" "steel-helix" "step-cli" "stm32flash" "strace" "streamlink" "subfinder" "superhtml" "swaks" "swaybg"
    "swift" "swiftformat" "swiftlint" "swiftpm" "switch-to-configuration-ng" "swtpm" "syncthing" "syncthingtray-minimal" "systemd" "tailscale" "tailwindcss-language-server" "tcpdump" "tealdeer" "termshark" "texinfo"
    "thc-hydra" "thin-provisioning-tools" "tibetan-machine" "tiled" "tinymist" "tio" "tldr-pages" "tmux" "tomlplusplus" "tree" "tree-sitter" "trippy" "trivy" "tshark" "ty" "typescript"
    "typescript-go" "typescript-language-server" "typst" "ubootTools" "udev" "units" "unzip" "uptime-kuma" "urdfdom" "urh" "usage"
    "usbmuxd" "usbutils" "usql" "util-linux" "uv" "v-analyzer" "v4l-utils" "valgrind" "valkey" "vazir-fonts" "vegeta" "vim"
    "virtiofsd" "virglrenderer" "vkd3d" "vlang" "vpl-gpu-rt" "vscode-langservers-extracted" "vtsls" "vulkan-headers"
    "vulkan-loader" "vulkan-tools" "wabt" "wasmer" "wasmtime" "watchexec" "waybar" "wayland" "wayland-proxy-virtwl"
    "wayland-protocols" "wayland-scanner" "waypipe" "wezterm" "wf-recorder" "wget" "which"
    "whois" "winetricks" "wireguard-tools" "wireless-regdb" "wireplumber" "wireshark" "wireshark-cli" "wl-clipboard" "wlvncc"
    "wlr-randr" "wob" "wpa_supplicant" "xcodegen" "xdg-desktop-portal" "xdg-desktop-portal-gtk" "xdg-desktop-portal-hyprland" "xfsprogs" "xournalpp" "xwayland"
    "xwin" "xz" "yara" "yarn" "yasm" "yt-dlp" "zap" "zathura" "zef" "zellij" "zellij-send-keys" "zenoh" "zfs" "zig" "zigdoc" "ziglint" "zip" "zls" "zlib" "zstd" "zuban"
  ];

  mkKernelPackages = kver: rec {
    kernel = mkDrv "linux" {
      version = kver;
      modDirVersion = kver;
    };
    bcachefs = mkDrv "bcachefs-kmod" { version = kver; };
    zfs = mkDrv "zfs-kmod" { version = kver; };
    nvidiaPackages = {
      stable     = mkDrv "nvidia-x11-stable" { version = "570.124.04"; };
      beta       = mkDrv "nvidia-x11-beta" { version = "570.124.04"; };
      production = mkDrv "nvidia-x11-production" { version = "570.124.04"; };
    };
    extend = _overlay: mkKernelPackages kver;
  };

  mkCrossTarget = prefix: {
    stdenv = {
      cc = mkDrv "${prefix}-gcc" {};
    };
    windows = {
      mingw_w64 = mkDrv "${prefix}-mingw-w64" {};
      mingw_w64_pthreads = mkDrv "${prefix}-pthreads" {};
      pthreads = mkDrv "${prefix}-pthreads" {};
      mcfgthreads = mkDrv "${prefix}-mcfgthreads" {};
    };
  };

  mkPkgs = overrides:
    let
      base = lib.genAttrs topPkgNames (n: mkDrv n {});
      self = base // {
        system = "x86_64-linux";
        runtimeShell = "/bin/sh";
        inherit lib;

        stdenv = {
          hostPlatform = {
            isLinux = true;
            system  = "x86_64-linux";
          };
          cc = (mkDrv "gcc-wrapper" {}) // {
            cc = (mkDrv "gcc-lib" {}) // {
              lib = mkDrv "gcc-lib-out" {};
            };
          };
          mkDerivation = attrs: mkDrv (attrs.pname or attrs.name or "drv") attrs;
        };
        stdenvNoCC = self.stdenv;
        buildEnv = attrs: mkDrv (attrs.name or "build-env") attrs;
        formats = {
          toml = _opts: {
            generate = name: val: mkDrv name { text = builtins.toJSON val; };
          };
        };

        writeText = name: text:
          mkDrv name { inherit text; };
        writeTextDir = relPath: text:
          mkDrv "text-dir" { inherit relPath text; };
        writeShellScript = name: text:
          mkDrv name { inherit text; };
        writeShellScriptBin = name: text:
          mkDrv name { inherit text; };
        runCommand = name: env: buildCommand:
          mkDrv name (env // { inherit buildCommand; });
        symlinkJoin = attrs:
          mkDrv (attrs.name or "symlink-join") attrs;
        linkFarm = name: entries:
          mkDrv name { inherit entries; };
        makeDesktopItem = attrs:
          mkDrv (attrs.name or "desktop-item") attrs;
        closureInfo = attrs:
          mkDrv "closure-info" attrs;
        callPackage = _fn: attrs:
          mkDrv "called-pkg" attrs;
        fetchurl = attrs:
          mkDrv "fetchurl" attrs;

        nvtopPackages = {
          full  = mkDrv "nvtop" {};
          intel = mkDrv "nvtop" {};
          amd   = mkDrv "nvtop" {};
        };

        nerd-fonts = {
          jetbrains-mono = mkDrv "nerd-fonts-jetbrains-mono" {};
        };

        python3 = (mkDrv "python3" {}) // {
          withPackages = fn: mkDrv "python3-with-packages" { envPackages = fn self.python3Packages; };
          override = _args: self.python3;
        };

        perl = (mkDrv "perl" {}) // {
          withPackages = fn: mkDrv "perl-with-packages" { envPackages = fn self.perlPackages; };
        };

        # Match nixos-26.05 removal/rename aliases (`pkgs ? <attr> == true`, indexing/forcing throws)
        nodePackages  = throw "nodePackages has been removed in nixos-26.05";
        graalvm-ce    = throw "'graalvm-ce' has been renamed to/replaced by 'graalvmPackages.graalvm-ce'";
        erlang-ls     = throw "'erlang-ls' has been removed as it has been archived upstream. Consider using 'erlang-language-platform' instead";
        probe-rs       = throw "'probe-rs' has been renamed to/replaced by 'probe-rs-tools'";
        poppler_utils  = throw "'poppler_utils' has been renamed to/replaced by 'poppler-utils'";
        bloodhound     = throw "'bloodhound' pulls EOL Electron in nixos-26.05; use 'bloodhound-ce' + 'bloodhound-py'";
        penpot-desktop = throw "'penpot-desktop' pulls EOL Electron in nixos-26.05; use 'inkscape' + 'krita' + 'gimp'";
        caido          = throw "'caido' has been split into 'caido-cli' and 'caido-desktop' in nixos-26.05";

        playwright-driver = (mkDrv "playwright-driver" {}) // {
          browsers = mkDrv "playwright-browsers" {};
        };

        wrapOBS = _opts: mkDrv "obs-studio-wrapped" {};
        OVMF =
          let
            ovmfDrv = (mkDrv "OVMF" {}) // {
              fd          = mkDrv "OVMF-fd" {};
              firmware    = "/mock-store/OVMF-fd/FV/OVMF_CODE.fd";
              variables   = "/mock-store/OVMF-fd/FV/OVMF_VARS.fd";
              variablesMs = "/mock-store/OVMF-fd/FV/OVMF_VARS.ms.fd";
              override    = _opts: ovmfDrv;
            };
          in
          ovmfDrv;
        virtio-win = (mkDrv "virtio-win" {}) // {
          src = "/mock-store/virtio-win.iso";
        };
        obs-studio-plugins = lib.genAttrs [
          "wlrobs" "obs-vkcapture" "obs-pipewire-audio-capture" "obs-websocket"
        ] (n: mkDrv n {});

        kdePackages = {
          kdenlive = mkDrv "kdenlive" {};
        };

        hunspellDicts = {
          en_US = mkDrv "hunspell-dict-en-us" {};
          ru_RU = mkDrv "hunspell-dict-ru-ru" {};
          he_IL = mkDrv "hunspell-dict-he-il" {};
          id_ID = mkDrv "hunspell-dict-id-id" {};
          ko_KR = mkDrv "hunspell-dict-ko-kr" {};
          th_TH = mkDrv "hunspell-dict-th-th" {};
        };

        beamPackages = {
          expert = mkDrv "expert" {};
        };

        lohit-fonts = lib.genAttrs [
          "devanagari" "bengali" "marathi" "tamil" "gujarati"
          "kannada" "malayalam" "gurmukhi" "kashmiri" "nepali"
        ] (n: mkDrv "lohit-fonts-${n}" {});

        qt6Packages = {
          fcitx5-chinese-addons = mkDrv "fcitx5-chinese-addons" {};
          fcitx5-configtool     = mkDrv "fcitx5-configtool" {};
          fcitx5-unikey         = mkDrv "fcitx5-unikey" {};
          fcitx5-with-addons    = mkDrv "fcitx5-with-addons" {};
        };

        php84Packages = {
          composer     = mkDrv "composer" {};
          php-cs-fixer = mkDrv "php-cs-fixer" {};
          psalm        = mkDrv "psalm" {};
          phpstan      = throw "'php84Packages.phpstan' has been replaced by top-level 'pkgs.phpstan'";
        };

        graalvmPackages = {
          graalvm-ce = mkDrv "graalvm-ce" {};
        };

        helixSteelPlugins = mkDrv "helix-steel-plugins" {
          cogNames = [
            "nrepl.hx" "paredit.hx" "smith.hx" "vim-hx" "helix-file-watcher"
            "grove" "codesnap" "hx-tmux-navigator" "breadcrumbs" "scooter"
            "smooth-scroll" "matte.hx" "extend-sibling.hx" "ui-utils.hx"
            "run-command" "repl-ui.hx" "ts-utils.hx" "devicons" "context" "flash.hx"
          ];
          dylibNames = [
            "libsteel_nrepl.so" "libhelix_file_watcher.so" "libscooter_hx.so"
          ];
        };

        vimPlugins = lib.genAttrs [
          "actions-preview-nvim" "blink-cmp" "blink-indent" "blink-pairs"
          "colorful-menu-nvim" "conjure" "cutlass-nvim" "debugprint-nvim"
          "diffview-nvim" "dropbar-nvim" "fidget-nvim" "friendly-snippets" "fzf-lua"
          "gitsigns-nvim" "goto-preview" "inc-rename-nvim" "lazy-nvim"
          "marks-nvim" "namu-nvim" "neogit" "nfnl" "nvim-bqf"
          "nvim-lightbulb" "nvim-lspconfig" "nvim-treesitter"
          "nvim-treesitter-context" "oil-nvim" "plenary-nvim" "preto" "refactoring-nvim"
          "smart-splits-backend-tmux" "smart-splits-backend-zellij-lua"
          "smart-splits-nvim" "stickybuf-nvim" "symbol-usage-nvim"
          "textobj-diagnostic-nvim" "tiny-inline-diagnostic-nvim"
          "trouble-nvim" "which-key-nvim"
        ] (n: mkDrv "vimplugin-${n}" {}) // {
          nvim-treesitter =
            let
              mockGrammars = lib.genAttrs [
                "ada" "asm" "bash" "c" "c_sharp" "clojure" "cmake" "comment" "commonlisp" "cpp" "css"
                "d" "dart" "diff" "dockerfile" "elixir" "elm" "erlang" "fennel" "fish"
                "fortran" "fsharp" "gitcommit" "gitignore" "gleam" "go" "gomod" "gosum" "gowork"
                "hare" "haskell" "html" "hyprlang" "janet_simple" "java" "javascript" "json" "julia"
                "kotlin" "lua" "make" "markdown" "markdown_inline" "nasm" "nim" "nix" "objc"
                "ocaml" "ocaml_interface" "odin" "perl" "php" "prolog" "python" "qmljs" "query"
                "r" "racket" "regex" "ruby" "rust" "scala" "scheme" "scss" "sql"
                "swift" "tcl" "toml" "tsx" "typescript" "v" "vim" "vimdoc" "xml" "yaml" "zig"
              ] (g: mkDrv "ts-grammar-${g}" {});
            in
            (mkDrv "nvim-treesitter" {}) // {
              builtGrammars   = mockGrammars;
              withAllGrammars = mkDrv "nvim-treesitter-all-grammars" {};
              withPlugins     = fn:
                let gs = fn mockGrammars; in
                mkDrv "nvim-treesitter-gated" {
                  selectedGrammars = map (g: g.pname) gs;
                };
            };
        };

        luaPackages = {
          fennel = mkDrv "fennel" {};
        };

        perlPackages = {
          Appcpanminus       = mkDrv "cpanminus" {};
          Mojolicious        = mkDrv "Mojolicious" {};
          PerlCritic         = mkDrv "Perl-Critic" {};
          PerlLanguageServer = mkDrv "Perl-LanguageServer" {};
          PerlTidy           = mkDrv "Perl-Tidy" {};
          PLS                = mkDrv "PLS" {};
        };

        python3Packages = lib.genAttrs [
          "gymnasium" "huggingface-hub" "hypothesis" "impacket" "jedi-language-server" "jupyterlab"
          "locust" "numpy" "onnxruntime" "opencv4" "pandas" "pip" "playwright"
          "polars" "pwntools" "pybullet" "pymavlink" "python-lsp-server" "ropper" "safetensors" "scapy" "scikit-learn" "scipy"
          "tensorboard" "torch" "torchvision" "transformers" "virtualenv" "west"
        ] (n: mkDrv "python3-${n}" {});

        ocamlPackages = {
          dream     = throw "'ocamlPackages.dream' pulls insecure mirage-crypto-rng-2.1.0 (CVE-2026-87732) in nixos-26.05; use opam inside Guest";
          findlib   = mkDrv "ocaml-findlib" {};
          ocaml-lsp = mkDrv "ocaml-lsp" {};
          reason    = mkDrv "ocaml-reason" {};
          utop      = mkDrv "ocaml-utop" {};
        };

        elmPackages = {
          elm                 = mkDrv "elm" {};
          elm-format          = mkDrv "elm-format" {};
          elm-json            = mkDrv "elm-json" {};
          elm-language-server = mkDrv "elm-language-server" {};
          elm-review          = mkDrv "elm-review" {};
          elm-test            = mkDrv "elm-test" {};
        };

        qt6 = lib.genAttrs [
          "qt5compat" "qtbase" "qtdeclarative" "qtmultimedia"
          "qtshadertools" "qtsvg" "qttools" "qtwayland"
        ] (n: mkDrv "qt6-${n}" {});

        xorg = lib.genAttrs [
          "libxcb" "xcbutil" "xcbutilerrors" "xcbutilrenderutil" "xcbutilwm"
        ] (n: mkDrv "xorg-${n}" {});

        wineWow64Packages = {
          waylandFull = mkDrv "wine-wayland" {};
          full        = mkDrv "wine-full" {};
        };

        pkgsStatic = {
          qemu-user = mkDrv "qemu-user-static" {};
          musl      = mkDrv "musl-static" {};
        };

        pkgsCross = {
          aarch64-multiplatform = mkCrossTarget "aarch64-linux";
          aarch64-multiplatform-musl = mkCrossTarget "aarch64-musl";
          riscv64 = mkCrossTarget "riscv64-linux";
          riscv64-embedded = mkCrossTarget "riscv64-elf";
          armv7l-hf-multiplatform = mkCrossTarget "armv7l-linux";
          arm-embedded = mkCrossTarget "arm-eabi";
          musl64 = mkCrossTarget "x86_64-musl";
          gnu32 = mkCrossTarget "i686-linux";
          musl32 = mkCrossTarget "i686-musl";
          ppc64 = mkCrossTarget "ppc64le-linux";
          powernv = mkCrossTarget "ppc64le-linux";
          s390x = mkCrossTarget "s390x-linux";
          mipsel-linux-gnu = mkCrossTarget "mipsel-linux";
          mingwW64 = mkCrossTarget "x86_64-w64-mingw32";
          mingw32 = mkCrossTarget "i686-w64-mingw32";
          avr = mkCrossTarget "avr";
        };

        linuxPackages_6_12     = mkKernelPackages "6.12.24";
        linuxPackages_6_18     = mkKernelPackages "6.18.63";
        linuxPackages_latest   = mkKernelPackages "6.18.63";
        linuxPackages_hardened = mkKernelPackages "6.12.24-hardened1";
        linuxPackages_zen      = mkKernelPackages "6.12.24-zen1";
        linuxPackages_xanmod   = mkKernelPackages "6.12.24-xanmod1";
        linuxPackages_rt       = mkKernelPackages "6.12.24-rt1";
        linuxPackagesFor       = k: (mkKernelPackages (k.version or "6.18.63")) // { kernel = k; };

        nixos = moduleFn:
          let
            evalCfg =
              {
                security.polkit.enable           = false;
                virtualisation.mountHostNixStore = false;
                system.build.toplevel            = mkDrv "guest-toplevel" {};
              }
              // evaluated
              // {
                security = (evaluated.security or {}) // {
                  polkit = ((evaluated.security or {}).polkit or {}) // {
                    enable =
                      let
                        raw = ((evaluated.security or {}).polkit or {}).enable or false;
                      in
                      if builtins.isAttrs raw then (raw.content or false) else raw;
                  };
                };
              };
            evaluated =
              if builtins.isFunction moduleFn then
                moduleFn { config = evalCfg; inherit lib; pkgs = self; }
              else
                moduleFn;
            failedAssertions = builtins.filter (a: !(a.assertion or false)) (evaluated.assertions or []);
          in
          if failedAssertions != [] then
            throw "Mock Guest NixOS assertion failed: ${(builtins.head failedAssertions).message}"
          else
            {
              config = evalCfg // {
                fileSystems =
                  if builtins.isAttrs (evaluated.fileSystems or null) && ((evaluated.fileSystems._type or "") == "override") then
                    evaluated.fileSystems.content
                  else
                    (evaluated.fileSystems or {});
                security = evaluated.security or { polkit.enable = false; };
                system = (evaluated.system or {}) // {
                  build = ((evaluated.system or {}).build or {}) // {
                    toplevel = mkDrv "guest-toplevel" { guestAttrs = builtins.attrNames evaluated; };
                  };
                };
              };
            };

        extend = overlay:
          let
            applied = overlay final self;
            final   = mkPkgs (overrides // applied);
          in
          final;
      } // overrides;
    in
    self;
in
mkPkgs {}
