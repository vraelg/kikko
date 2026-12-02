# Gated Language Toolchains, Neovim (`nfnl` Fennel), Helix (`steel` Scheme) & Multiplexer Architecture

**Kikko** (亀甲) enforces a strict architectural separation between the **Host hypervisor** and its **named QEMU/KVM Guest VMs (`ai-vm@<name>.service`)**:

* **Host Hypervisor (`workstation`)**: Omits Neovim, Helix, Steel, compilers, C headers, `nix-ld`, language servers, cross-compilers, and AI coding agents from the default closure for Qubes-style compartmentalization (discouraged on Host, not forbidden — opt into any extra Host package via `host.extraPackages` or extra shells via `host.extraShells = [ "nushell" "elvish" ]`). The default Host ships standalone **Vim** (`EDITOR=vim`, styled with the orthodox 24-step grayscale `preto` palette), **Lua (`lua`, `lua5.5`, `luajit`) & Fennel (`fennel`)**, `bash` + `fish`, repository utilities (`just`, `peru`, `git`, `git-prole`, `prek`, `prose`), and the lean Hyprland Wayland desktop.
* **Guest Sandbox VMs (`ai-vm@<name>.service`)**: Provide the lean default workbench (`lua`, `fennel`, `git`, modern CLI, AOT-compiled `nfnl` Fennel **Neovim** with `fzf-lua` + `oil.nvim`, `tmux`, and open-source Apache-2.0 **Google Gemini CLI (`gemini-cli`)**), plus 48 gated language toolchains, 41 bundled LSPs, `/bin` & `/usr/bin` FHS compatibility (`services.envfs` + `nix-ld`), opt-in `ante`/`herdr`/`kwt` harnesses, and opt-in **Helix (`hx`, `helix.enable = true` / `vmLib.mixins.helix`)** built from the experimental **Steel (Scheme in Rust)** plugin branch (`mattwparas/helix` `steel-event-system`) with 15 pre-bundled Steel plugins.

For cross-compilation toolchains, Windows GUI SDK support, and Guest-to-Host `waypipe` display forwarding, see [Cross-Compilation, Windows GUI SDK & Guest-to-Host Display Architecture](./cross-compilation.md).

---

## 1. Gated Language Toolchains & LSP Matrix (`languages` & `lsp`)

All Guest VM language toolchains are controlled per-VM via `languages` (and `lsp.enable = true` / `lsp.servers.<lang>`) in [`kikko.nix`](../kikko.nix), [`./guests/<name>/default.nix`](../guests/sandbox/default.nix), or [`./lib/mixins.nix`](../lib/mixins.nix). Disabling a language in `languages` automatically removes:

1. Its compiler, runtime, and build system packages from the Guest VM SquashFS image;
2. Its `/bin/*` and `/usr/bin/*` FHS compatibility symlinks;
3. Its Language Server Protocol (LSP) package; and
4. Its Neovim LSP/Conjure wiring ([`resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl`](../resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl), [`resources/dotfiles/nvim/fnl/plugins/conjure.fnl.tmpl`](../resources/dotfiles/nvim/fnl/plugins/conjure.fnl.tmpl)) and Helix LSP/formatter wiring ([`resources/dotfiles/helix/languages.toml.tmpl`](../resources/dotfiles/helix/languages.toml.tmpl)).

### Default-Enabled Lean Core Languages (`guests.sandbox` / `defaultVm`)

| Key | Default | Compilers, Runtimes & Tooling | LSP Server(s) |
| :--- | :---: | :--- | :--- |
| `lua` | `true` | `lua5_4` (`lua`), `lua5_5` (`lua5.5`), `luajit` (also on Host) | `lua-ls` *(default)* or `emmylua-ls` + Conjure REPL |
| `fennel` | `true` | `fennel` (`luaPackages.fennel`, also on Host), `fnlfmt` | `fennel_ls` (`fennel-ls`) + Conjure stdio REPL + Helix `paredit.hx` |

*(Need a full polyglot dev kit immediately? Compose `guests.sandbox vmLib.mixins.pragmatic` or pick a specialized blueprint such as `guests.rust`, `guests.web`, `guests.cpp`, or `guests.systems`.)*

### Optional Gated Languages & Ecosystem Toolchains (`default = false`)

| Key | Compilers, Runtimes & Tooling | LSP Server(s) & REPL Support |
| :--- | :--- | :--- |
| `ada` | `gnat` (GCC Ada: `gnatmake`, `gnatbind`, `gnatlink`), `gprbuild`, `alire` | *(no bundled Nixpkgs 26.05 LSP; wire custom via `~/.config/nvim-local/init.lua`)* |
| `asm` | `nasm`, `yasm`, `fasm` (+ `as` / `llvm-mc` via `c`) | `asm_lsp` (`asm-lsp`) |
| `c` | `gcc`, `clang`, `clang-tools`, `llvm`, `lld`, `mold`, `gdb`, `lldb`, `cmake`, `ninja`, `meson`, `gnumake`, `autoconf`, `automake`, `libtool`, `bison`, `flex`, `pkg-config`, `bear`, `ccache`, `sccache` | `clangd` *(default)* or `ccls` |
| `carp` | `carp` (`carp`, `carp-header-parse` — statically typed borrow-checked Clojure-inspired Lisp compiling to C; pairs with `c`/`clang`) | `clangd` / `ccls`, `clj-pulse` / `clojure-lsp` + Helix `paredit.hx` & `extend-sibling.hx` |
| `chicken` | `chicken` (`csc`, `csi`, `chicken-install`) | Conjure `csi` stdio REPL *(no bundled Nixpkgs 26.05 LSP)* |
| `clojure` | `clojure`, `leiningen`, `babashka`, `clj-kondo`, `cljfmt`, `neil` | `clj-pulse` *(default; `abogoyavlensky/clj-pulse` + `jar:` handler)* or `clojure-lsp` + Conjure nREPL + Helix `nrepl.hx` & `paredit.hx` |
| `clojuredart` | `clojuredart` (`cljd` — Clojure dialect targeting Dart & Flutter; pairs with `clojure`, `dart`, `flutter`) | `clj-pulse` / `clojure-lsp`, `dartls` + Helix `paredit.hx` |
| `clojurescript` | `shadow-cljs`, `nbb`, `cljfmt` (+ `clojure` & `nodejs_22`) | `clj-pulse` / `clojure-lsp` + Conjure Shadow-CLJS nREPL + Helix `nrepl.hx` & `paredit.hx` |
| `cpp` | Modern C++23/26 tooling: `cppcheck`, `include-what-you-use`, `valgrind`, `catch2_3`, `gtest`, `fmt`, `spdlog`, `nlohmann_json`, `boost`, `conan` (pairs with `c`) | `clangd` *(default)* or `ccls` |
| `csharp` | `dotnet-sdk_9` (fallback `dotnet-sdk_8`) | `csharp-ls` *(default)*, `omnisharp`, or `roslyn` (`roslyn-ls`) |
| `d` | `ldc` (`ldc2`, `ldmd2`), `dmd`, `dub`, `dtools` (`rdmd`, `ddemangle`, `dustmite`), `dfmt` | `serve_d` (`serve-d` + `dcd`) |
| `dart` | `dart`, `flutter` (Linux desktop + cross toolchains) | `dartls` (`dart language-server --protocol=lsp`) |
| `elixir` | `elixir` (`elixir`, `mix`, `iex`), `erlang`, `rebar3` | `elixir-ls` *(default)* or `expert` (official unified Elixir LSP) |
| `elm` | `elm`, `elm-format`, `elm-test`, `elm-review`, `elm-json` | `elmls` (`elm-language-server`) |
| `erlang` | `erlang` (`erl`, `erlc`, `dialyzer`), `rebar3` | `elp` (`erlang-language-platform`) |
| `fsharp` | `dotnet-sdk_9` (`dotnet fsi`), `fable`, `fantomas` (+ `nodejs_22`) | `fsautocomplete` (`--adaptive-lsp-server-enabled`) |
| `gambit` | `gambit` (`gsc`, `gsi` — Gambit-C Scheme-to-C compiler & interpreter) | Conjure `gsi -:d-` stdio REPL |
| `gleam` | `gleam`, `erlang`, `rebar3` | `gleam` (`gleam lsp`) |
| `go` | `go` (`go`, `gofmt`) | `gopls` (`gofumpt` + `staticcheck` + CodeLens + inlay hints) |
| `guile` | `guile_3_0` (`guile`, `guild`), `guile-hall` | `guile_ls` (`guile-lsp-server`) + Conjure `guile -q` stdio REPL |
| `hare` | `hare` (`hare`, `harec`, `haredoc`), `qbe` | Tree-sitter + `.ha` filetype integration |
| `haskell` | `ghc`, `cabal-install`, `stack` | `hls` (`haskell-language-server`) |
| `haxe` | `haxe`, `neko`, `hashlink` (`hl`), `nodejs_22` | *(no bundled Nixpkgs 26.05 LSP; wire custom via `~/.config/nvim-local/init.lua`)* |
| `html` | `superhtml`, `prettier`, `vscode-langservers-extracted`, `tailwindcss-language-server`, `emmet-language-server` | `vscode-html` *(default)* or `superhtml` (+ `cssls`, `tailwindcss`, `emmet_language_server`) |
| `hyprland` | Aquamarine + `hyprwayland-scanner` + `hyprutils` + `hyprlang` + `hyprcursor` + `hyprgraphics` + `wayland-protocols` + `libdrm` + `mesa` + `vulkan-loader` + `quickshell` + `qt6.{qtbase,qtdeclarative,qtwayland,qt5compat,qtshadertools,qtsvg,qtmultimedia,qttools}` | `hyprls`, `qmlls` (`qmlls -E`), `clangd` |
| `janet` | `janet`, `janet-spork` (`janet-format`, `janet-netrepl`), `nrepl-janet` (`janet-nrepl`) | `janet_lsp` (`janet-lsp`) + Conjure `janet` netrepl + Helix `nrepl.hx` & `paredit.hx` |
| `java` | `jdk25` (JDK 25) | `jdtls` (`jdt-language-server`) |
| `javascript` | `nodejs_22`, `corepack_22`, `pnpm`, `yarn`, `typescript`, `biome` | `tsserver` *(default)*, `vtsls`, or `tsgo` (+ `biome`, `cssls`) |
| `julia` | `julia-bin` (`julia`) | Conjure stdio REPL *(no bundled Nixpkgs 26.05 LSP)* |
| `letgo` | `let-go` (`lg` — Go-hosted Clojure dialect & bytecode VM with CSP goroutines/channels & built-in nREPL; pairs with `go`) | `clj-pulse` *(native `.lg` + `lgx.edn` support)* / `clojure-lsp` + Conjure / Helix `nrepl.hx` (`lg -n`) & `paredit.hx` |
| `mandrel` | `graalvmPackages.graalvm-ce` (`native-image`, `gu`) + `glibc.static` + `zlib.static` for static native Java/Clojure/Scala binaries | `jdtls` (pairs with `clj-pulse` / `clojure-lsp` / `metals`) |
| `nim` | `nim`, `nimble` | `nimlangserver` *(default)* or `nimlsp` |
| `objc` | `clang`, `gnustep-base`, `gnustep-make`, `rcodesign`, `libimobiledevice`, `ideviceinstaller`, `ifuse`, `usbmuxd` | `clangd` / `ccls` + `sourcekit` (`.m` / `.mm` Objective-C/C++) |
| `ocaml` | `ocaml`, `dune_3`, `opam`, `findlib`, `utop` | `ocamllsp` (`ocaml-lsp`) |
| `perl` | `perl`, `cpanminus` (`cpanm`), `PerlCritic`, `PerlTidy`, `rakudo` (Raku), `zef` | `pls` *(default)*, `perlnavigator`, or `perl-languageserver` (`perlls`) |
| `php` | `php84` (`php`), `composer`, `phpstan`, `php-cs-fixer`, `psalm` | `phpactor` *(default)* or `intelephense` |
| `python` | `python3` (+ `pip`, `virtualenv`), `uv` | `pyright` *(default)*, `basedpyright`, `ty`, `pyrefly`, `zuban`, `pylsp`, or `jedi` (+ `ruff`) + Conjure stdio REPL |
| `reason` | `reason` (`refmt`, `rtop`, pairs with `ocaml` / `dune_3`) | `ocamllsp` (`ocaml-lsp`) |
| `ruby` | `ruby`, `bundler`, `rubocop` | `ruby-lsp` *(default)* or `solargraph` |
| `rust` | `rustc`, `cargo`, `clippy`, `rustfmt` (+ `sccache` via `c`) | `rust_analyzer` (`clippy` check + CodeLens + inlay hints) |
| `sbcl` | `sbcl`, `roswell`, `swank` (`sbclPackages.swank`) | Conjure Swank Common Lisp REPL *(no bundled Nixpkgs 26.05 LSP)* |
| `scala` | `scala`, `sbt`, `mill`, `scala-cli`, `coursier`, `scalafmt` | `metals` (`showImplicitArguments`, `superMethodLensesEnabled`) |
| `sml` | `mlton`, `smlnj`, `polyml`, `lunarml` | `millet` (`millet-ls`) |
| `swift` | `swift`, `swiftpm`, `swiftformat`, `swiftlint`, `rcodesign`, `libimobiledevice`, `ideviceinstaller`, `ifuse`, `usbmuxd` | `sourcekit` (`sourcekit-lsp`) |
| `v` | `vlang` (`v`) | *(no bundled Nixpkgs 26.05 LSP; wire custom via `~/.config/nvim-local/init.lua`)* |
| `zig` | `zig`, `zigdoc` (`baskingspot/zigdoc`), `ziglint` (`baskingspot/ziglint`) | `zls` |

### Configurable Competing LSP Providers (`lsp.providers` & `lsp.servers` Shorthand)

Languages with competing Language Server Protocol implementations are configurable per VM in a congruent way—either explicitly under `lsp.providers.<lang>`, via the `vmLib.mixins.lspProviders { ... }` mixin, or by passing the provider name directly as a string in `lsp.servers.<lang>` (automatically normalized into `lsp.servers.<lang> = true` + canonical `lsp.providers.<family>` and hashed into `profileKey`):

```nix
# Example in kikko.nix:
vms.poly = guests.sandbox {
  languages.clojure = true;
  languages.elixir  = true;
  lsp.providers = {
    clojure    = "clj-pulse"; # default; or "clojure-lsp" (or use `vmLib.mixins.clojureLsp`)
    python     = "ty";        # "pyright" | "basedpyright" | "ty" | "pyrefly" | "zuban" | "pylsp" | "jedi"
    javascript = "tsgo";      # "tsserver" | "vtsls" | "tsgo"
    elixir     = "expert";    # "elixir-ls" | "expert"
    lua        = "emmylua-ls";# "lua-ls" | "emmylua-ls"
  };
  # Equivalent string shorthand:
  # lsp.servers.clojure = "clojure-lsp";
};
```

Selecting a provider installs only that LSP derivation in the Guest SquashFS image and renders matching client configurations in both Neovim ([`resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl`](../resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl), including `clj-pulse`'s `jar:` `clojure/dependencyContents` handler) and Steel Helix ([`resources/dotfiles/helix/languages.toml.tmpl`](../resources/dotfiles/helix/languages.toml.tmpl)).

### Configurable CLI Git Pagers & Diff Renderers (`system.gitPager` & Per-VM `gitPager`)

Both `delta` (orthodox `vim-preto` monochrome default) and `comview` (`rockorager/comview` interactive terminal diff viewer with Vim motions, folding, side-by-side toggle, and `.comview/comments.json` review notes) are pre-installed on Host and Guest VMs. Select the active Git pager globally via `system.gitPager` in [`kikko.nix`](../kikko.nix) or override it per VM (`gitPager = "comview"`, or `vmLib.mixins.{gitPagerComview,gitPagerDelta,gitPagerDifftastic}`):

* `"delta"` *(default)*: `core.pager = delta` + `interactive.diffFilter = delta --color-only` styled with the 24-step grayscale `vim-preto` palette.
* `"comview"`: `pager.diff = comview`, `pager.show = comview`, `core.pager = less -FRX`, and `interactive.diffFilter = delta --color-only` (keeping `git log` / `git add -p` clean while launching `comview` automatically on `git diff` and `git show`).
* `"difftastic"`: AST-aware `diff.external = difft` + `difftool.difftastic` + `core.pager = less -FRX`.
* `"diffr"` / `"diff-so-fancy"` / `"less"`: lightweight streaming diff highlighters or plain `less -FRX`.

### Multilingual Desktop & Guest VM Language Support (`i18n`)

Top-level `i18n` in [`kikko.nix`](../kikko.nix) (**disabled by default** to keep base closures lean; opt in via `i18n = true;` or per-pack flags; implemented in [`modules/host/i18n.nix`](../modules/host/i18n.nix)) provides zero-tofu rendering, verified glibc UTF-8 locales (`i18n.extraLocales`), Latin-first `fontconfig` fallback chains (`JetBrainsMono Nerd Font` / `IBM Plex` -> `Sarasa Mono` -> `Noto` -> script fonts), Host Wayland `fcitx5` (`waylandFrontend = true`, `Ctrl+Space` toggle, monochrome `Black-Simplicity` UI, supervised under Hjem `kikko-hyprland-session.target` with zero Polkit, proxied seamlessly into `waypipe`-forwarded Guest App VMs), and LibreOffice Hunspell spellcheck dictionaries across all 7 modular packs:

* `packs.cjk`: Chinese (Simplified & Traditional), Japanese, Korean (`noto-fonts-cjk-sans`, `noto-fonts-cjk-serif`, `sarasa-gothic`, `fcitx5-chinese-addons`, `fcitx5-rime`, `fcitx5-chewing`, `fcitx5-mozc`, `fcitx5-hangul`, `hunspellDicts.ko_KR`).
* `packs.southeastAsian`: Thai, Burmese (Myanmar), Lao, Vietnamese, Bahasa Indonesia (`noto-fonts`, `sil-padauk`, `fcitx5-unikey`, `fcitx5-bamboo`, `fcitx5-m17n`, `fcitx5-table-other`, `hunspellDicts.{th_TH,id_ID}`).
* `packs.tibetan`: Tibetan (`noto-fonts`, `tibetan-machine`, `fcitx5-m17n` Wylie/EWTS).
* `packs.southAsian`: Hindi, Bengali/Bangla, Marathi, Sinhala, Tamil, Gujarati, Urdu, Kannada, Malayalam, Punjabi, Kashmiri, Nepali (`noto-fonts`, `lohit-fonts.*`, `lklug-sinhala`, `amiri`, `scheherazade-new`, `fcitx5-openbangla-keyboard`, `fcitx5-m17n`, `fcitx5-table-other`).
* `packs.hebrew`: Hebrew RTL (`noto-fonts`, `culmus`, `fcitx5-m17n`, XKB `il`, `hunspellDicts.he_IL`).
* `packs.arabic`: Arabic RTL (`noto-fonts`, `amiri`, `scheherazade-new`, `vazir-fonts`, `fcitx5-m17n`, `fcitx5-table-other`, XKB `ara`).
* `packs.russian`: Russian Cyrillic (`jetbrains-mono`, `ibm-plex`, `noto-fonts`, `dejavu_fonts`, `fcitx5-m17n`, `fcitx5-table-other`, XKB `ru`, `hunspellDicts.ru_RU`).

---

## 2. Specialized Ecosystem Toolchains

### Hyprland Core C++23/26, QuickShell & Qt6/QML (`languages.hyprland = true`)
Modern Hyprland and Omarchy desktop development spans two tightly coupled stacks:
1. **Hyprland Core C++**: Built on `aquamarine`, `hyprwayland-scanner`, `hyprutils`, `hyprlang`, `hyprcursor`, `hyprgraphics`, `wayland`, `wayland-protocols`, `libdrm`, `libinput`, `pixman`, `libxkbcommon`, `pango`, `cairo`, and `vulkan-loader`. Enabling `languages.hyprland` (alongside default `c` and `cpp`) injects all headers and `pkg-config` / `cmake` paths into the Guest VM environment so `clangd` resolves `<aquamarine/...>`, `<hyprutils/...>`, and generated Wayland protocols out of the box.
2. **QuickShell & Qt6/QML**: Provides `quickshell` (`qs`), `qt6.qtbase`, `qt6.qtdeclarative` (`qmllint`, `qmlformat`, `qmlscene`, `qmlls`), `qt6.qtwayland`, `qt6.qtshadertools` (`qsb`), and `qt6.qtsvg`. Neovim automatically starts both `hyprls` (for `hypr*.conf` files) and `qmlls -E` (for `.qml` QuickShell widgets).

### macOS & iOS Tooling on Linux (`languages.swift` & `languages.objc`)
While Apple's proprietary UIKit/AppKit SDK frameworks require an Xcode SDK tarball (`SDKROOT`), enabling `swift` or `objc` equips the Guest VMs with:
* **Compilers & Build Systems**: `swift`, `swift-build` (`swiftpm`), `clang` (with `-ObjC` / `-fobjc-arc`), `gnustep-base`, and `gnustep-make`.
* **Pure-Rust Apple Code Signing & Notarization**: `apple-codesign` (`rcodesign`) for signing `.app` bundles and `.ipa` archives, generating provisioning profiles, and notarizing with Apple's API without a macOS machine.
* **USB iOS Device Provisioning & Debugging**: `libimobiledevice` (`idevice_id`, `ideviceinfo`, `idevicesyslog`, `idevicepair`, `idevicedebug`), `ideviceinstaller`, `ifuse`, and `usbmuxd`.

### Clojure Dialects Beyond JVM & JS (`carp`, `clojuredart`, `letgo`)
Alongside JVM `clojure`, `clojurescript`, and `babashka` (`bb`), Kikko packages three native/cross-host Clojure dialects as pinned flake inputs in [`flake.nix`](../flake.nix) (`overlays.sourceOnly` / `overlays.prebuilt`), gated individually or together via `vmLib.mixins.clojureDialects` / `guests.clojure`:
* **`carp` (`languages.carp = true`)**: Statically typed, GC-free, borrow-checked Clojure-inspired Lisp (`carp`, `carp-header-parse`, `CARP_DIR`) compiling directly to C99 for systems, audio, and game programming.
* **`clojuredart` (`languages.clojuredart = true`)**: `Tensegritics/ClojureDart` (`cljd` CLI wrapper) paired with `clojure`, `dart`, and `flutter` for compiling idiomatic Clojure namespaces to native Dart & Flutter desktop/mobile/web apps.
* **`letgo` (`languages.letgo = true`)**: Go-hosted Clojure dialect and bytecode VM (`lg`, `LETGO_SRC`) featuring Go-style lightweight goroutines (`go`), typed/untyped channels (`chan`, `<!`, `>!`), and a built-in nREPL server (`lg -n`) compatible with Neovim Conjure and Helix `nrepl.hx`.
* **Editor Integration**: Both Neovim ([`options.fnl`](../resources/dotfiles/nvim/fnl/core/options.fnl), [`lsp.fnl.tmpl`](../resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl), [`conjure.fnl.tmpl`](../resources/dotfiles/nvim/fnl/plugins/conjure.fnl.tmpl)) and Helix ([`languages.toml.tmpl`](../resources/dotfiles/helix/languages.toml.tmpl)) automatically map `.carp`, `.cljd`, and `.lg` buffers to Clojure/Lisp Tree-sitter structural editing (`paredit.hx`, `extend-sibling.hx`, quote-safe `auto-pairs`), `clj-pulse` / `clojure-lsp`, and interactive REPL evaluation.

---

## 3. Guest VM Neovim Architecture (AOT `nfnl` Fennel + `vim-preto`)

Neovim is configured exclusively in **Fennel** under [`resources/dotfiles/nvim/fnl/`](../resources/dotfiles/nvim/fnl/) and compiled ahead-of-time (AOT) during `nixos-rebuild` by [`mkCompiledNvimConfig`](../modules/guest/editors.nix) in [`modules/guest/editors.nix`](../modules/guest/editors.nix) (which pre-trusts `.nfnl.fnl` via `nvim --headless -u NONE -i NONE +'lua vim.secure.trust({action = "allow", bufnr = 0})' +qa .nfnl.fnl`, invokes `require('nfnl.api')['compile-all-files']('$out')`, verifies every non-macro `.fnl` source emitted a `.lua` artifact, and runs a headless Neovim bytecode + runtime + Neovim 0.11 `vim.lsp.config` check against `nvim-lspconfig`). Flake builds expose this check directly as `checks.x86_64-linux.nvim-config` (testing both `guests.sandbox` and 48-language/41-LSP `guests.omni`), while [`scripts/check-nvim.janet`](../scripts/check-nvim.janet) verifies balanced Fennel forms, 1:1 `.languages.<k>` / `.lsp.servers.<k>` parity, and headless `nvim` startup in `< 30 ms`.

All Neovim plugins (including `fzf-lua`, `oil.nvim`, and upstream `smart-splits.nvim` v3's `backend-tmux` and `backend-zellij-lua` plugins) are built directly into the Nix store ([`mkNvimPluginPack`](../modules/guest/editors.nix) / [`nvimPluginPack`](../modules/guest/editors.nix) in [`modules/guest/editors.nix`](../modules/guest/editors.nix)) with `lazy.nvim` locked down (`install.missing = false`, `checker.enabled = false`). Guest AI coding harnesses default to Apache-2.0 **`gemini-cli`** (`ai.gemini = true`, stateful single-pane `:GeminiToggle` / `<leader>ai` in [`ante.fnl`](../resources/dotfiles/nvim/fnl/plugins/ante.fnl)) alongside `herdr` and `kwt`, while binary-only `ante` (`ai.ante = false` by default, opt-in via `vmLib.mixins.ante` with `system.allowPrebuiltBinaries = true`) and GUI `guests.app-antigravity` (`system.allowUnfree = true`) remain cleanly opt-in. Every LSP server in [`resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl`](../resources/dotfiles/nvim/fnl/plugins/lsp.fnl.tmpl) uses Neovim 0.11's native `vim.lsp.config` + `vim.lsp.enable` API (without top-level `require('lspconfig')` deprecation warnings) guarded by `server-cmd-available?` (`vim.fn.executable`).

Every UI component is styled via [`resources/dotfiles/nvim/fnl/core/preto.fnl.tmpl`](../resources/dotfiles/nvim/fnl/core/preto.fnl.tmpl) to adhere strictly to the orthodox 24-step grayscale `vim-preto` palette (`#000000` background, `#121212` / `#1c1c1c` floats, `#d0d0d0` / `#ffffff` crisp monochrome typography).

### Installed Plugin Suite & Keybindings (`<Space>` Leader)

| Category | Plugin | Purpose & Keybindings |
| :--- | :--- | :--- |
| **Completion & Pairs** | `blink.cmp` + `colorful-menu.nvim` + `friendly-snippets` + `blink.pairs` + `blink.indent` | Rust-backed fuzzy completion with treesitter-highlighted columns, signature help (`<C-k>`), auto-pairs, and crisp `│` indent guides |
| **Symbol Jump & CodeLens** | `namu.nvim` + `symbol-usage.nvim` | Live-preview fuzzy symbol jumper (`<leader>ss` buffer, `<leader>sw` workspace) + non-intrusive virtual-text reference/definition/implementation counts + native `vim.lsp.codelens` (`<leader>cl` run, `<leader>cL` refresh) |
| **Breadcrumbs & Context** | `dropbar.nvim` + `nvim-treesitter-context` | Interactive winbar symbol breadcrumbs (`<leader>;` interactive picker) + sticky top Treesitter scope context header |
| **LSP Previews & Rename** | `goto-preview` + `actions-preview.nvim` + `inc-rename.nvim` + `nvim-lightbulb` + `fidget.nvim` | Stackable floating definition/implementation/reference previews (`gpd`, `gpt`, `gpi`, `gpD`, `gpr`, `gP` close all), diffed code action picker (`<leader>ca`), live incremental rename (`<leader>rn`), monochrome `[!]` sign-column code-action indicator, and bottom-right LSP progress |
| **Diagnostics** | `tiny-inline-diagnostic.nvim` + `trouble.nvim` + `textobj-diagnostic.nvim` | Multiline virtual-text diagnostics on cursor line, structured diagnostic/symbol/quickfix drawers (`<leader>xx`, `<leader>xb`, `<leader>xs`, `<leader>xl`, `<leader>xq`), and `]d` / `[d` diagnostic jumps |
| **Interactive Lisp REPL** | `conjure` (`Olical/conjure`) | Interactive evaluation HUD (`<localleader>` = `,`): `,ee` eval current form, `,er` eval root form, `,ew` eval word, `,eb` eval buffer, `,ls` / `,lv` / `,lt` toggle HUD log |
| **Multiplexer Splits & Send-Keys** | `smart-splits.nvim` (v3) + [`fnl/plugins/zellij.fnl`](../resources/dotfiles/nvim/fnl/plugins/zellij.fnl) | Seamless `<C-h/j/k/l>` navigation, `<A-h/j/k/l>` resizing, `<leader><leader>h/j/k/l` buffer swapping across Tmux/Zellij, plus `<leader>zl`/`<leader>zs`/`<leader>zb`/`<leader>zp`/`<leader>zt`/`<leader>zf` (`:ZellijSend*`, `:ZellijSelectPane`, `:ZellijPickPane`) via native Zellij 0.44+ `zellij-send-keys` |
| **Editing Ergonomics** | `cutlass.nvim` + `refactoring.nvim` + `debugprint.nvim` + `marks.nvim` + `nvim-bqf` + `stickybuf.nvim` | Cut-vs-delete separation (`d`/`c` go to blackhole register `_`; `m` is preserved as the `cutlass` cut operator), gutter marks remapped cleanly under `<leader>m` (`<leader>mm` set, `<leader>m,` set next, `<leader>m;` toggle, `<leader>m]`/`<leader>m[` next/prev, `<leader>m:` preview, `<leader>md`/`<leader>mD` delete), AST refactoring (`<leader>re`, `<leader>rf`, `<leader>rv`, `<leader>ri`), polyglot debug print insertion (`g?p`, `g?v`, `<leader>dp`), rich quickfix preview (`nvim-bqf`), and pinned special buffers (`stickybuf.nvim`) |
| **Git Suite** | `neogit` + `diffview.nvim` + `gitsigns.nvim` | Magit-style staging/commit UI (`<leader>gg`), multi-file side-by-side diffs & file history (`<leader>gd`, `<leader>gh`, `<leader>gX`), and hunk staging/navigation (`]h`, `[h`, `<leader>hs`, `<leader>hr`, `<leader>hp`, `<leader>hb`) |

---

## 4. Guest VM Helix Architecture (Opt-In Steel Scheme Branch + 15 Plugins + Structural Lisp)

Alongside Neovim, any Guest VM can opt into **Helix (`hx`)** via `helix.enable = true` (default `false` in [`lib/engine.nix`](../lib/engine.nix) and [`guests/sandbox/default.nix`](../guests/sandbox/default.nix) to avoid slow Rust/Steel source builds on first bootstrap; opt in with `vmLib.mixins.helix` or `helix = { enable = true; }`), compiled from `mattwparas/helix` (`steel-event-system` branch, `--features steel,git`) paired with an ABI-aligned **Steel** Scheme runtime (`steel`, `forge`, `steel-language-server`, `cargo-steel-lib`, `repl-connect`).

* **Per-VM Configuration & Mixins**: Controlled per-VM via `helix = { enable = true; vimMode = false; };` or [`lib/mixins.nix`](../lib/mixins.nix) (`vmLib.mixins.helix` to enable Helix/Steel; `vmLib.mixins.helixVimMode` to enable Helix/Steel and activate `vim.hx` modal keybindings at startup; `vmLib.mixins.noHelix` to explicitly disable Helix/Steel). `helix` is part of `profileKey` so VMs sharing the same Helix/language config share a single SquashFS image.
* **Offline-First Nix Store + Writable `$STEEL_HOME`**: All 20 Steel cogs (15 top-level plugins + 5 shared UI/Tree-sitter libraries) and all 3 ABI-matched Rust `cdylib` native extensions (`libsteel_nrepl.so`, `libhelix_file_watcher.so`, `libscooter_hx.so`) are compiled into `pkgs.helixSteelPlugins` and symlinked individually into writable `/home/dev/.local/share/steel/{cogs,native}` (`STEEL_HOME`), while Hjem provisions `.config/helix/{config.toml,languages.toml,helix.scm,init.scm,themes/preto.toml}` as individual files so `~/.config/helix/steel/plugins/` remains writable for runtime `smith.hx` and `forge` experimentation.
* **Isolated `steel` vs. `scheme` Language Routing**: [`resources/dotfiles/helix/languages.toml.tmpl`](../resources/dotfiles/helix/languages.toml.tmpl) defines a dedicated `[[language]] name = "steel"` stanza (`grammar = "scheme"`, matching `*.steel`, `cog.scm`, `helix.scm`, `init.scm`, and `*/{helix,steel}/**/*.scm`) bound exclusively to `steel-language-server`, keeping standard `[[language]] name = "scheme"` (`*.scm`/`*.ss`/`*.sld`/`*.sls`) clean for Guile/Chicken Scheme LSPs without spurious Steel diagnostics.
* **Monochrome `vim-preto` Theme & Verification**: Styled via [`resources/dotfiles/helix/themes/preto.toml.tmpl`](../resources/dotfiles/helix/themes/preto.toml.tmpl) using strictly 24-step grayscale `.palette.*` tokens (`#000000` background, zero chromatic colors), validated in `< 20 ms` by [`scripts/check-helix.janet`](../scripts/check-helix.janet) and at Nix build time by `checks.x86_64-linux.helix-config`.

### Clojure & Janet Structural Editing + Interactive nREPL in Helix

1. **Tree-Sitter Structural S-Expression Editing (`paredit.hx` + `extend-sibling.hx` + `parinfer-rust`)**:
   * `paredit.hx` (`waddie/paredit.hx`) and `extend-sibling.hx` (`waddie/extend-sibling.hx`), sharing `ts-utils.hx`, operate directly on Helix's Tree-sitter syntax trees (`clojure`, `janet-simple`, `fennel`, `scheme`, `common-lisp`):
     * **Direct chords** (Normal, Select, and Insert): `C-right` (`:slurp-forward`), `C-left` (`:barf-forward`), `A-right` (`:drag-element-forward`), `A-left` (`:drag-element-backward`), `A-up` (`:raise-element`), `A-down` (`:splice-form`), `A-N` / `A-P` in Normal & Select (`:extend_next_sibling` / `:extend_prev_sibling`, keeping Select-mode `A-n`/`A-p` AST node selection unobstructed), `A-ret` (`:nrepl-eval-selection`).
     * **Full `<Space>l` Paredit & Sibling menu**: `s`/`S` slurp forward/backward, `b`/`B` barf forward/backward, `e`/`E` drag element, `f`/`F` drag enclosing form, `p`/`P` drag key/value pair (ideal for Clojure `{:k v}` maps and Janet `{:k v}` / `@[:a 1]` structs), `r`/`R` raise element/form, `u` splice, `j` join, `k` split, `n`/`N` extend next/previous Tree-sitter sibling, `i` inspect AST node.
   * **Smart Parinfer (`parinfer-rust`)**: `<Space>P` (`:parinfer-smart`) pipes the buffer or active selection through `parinfer-rust --mode smart`.
   * **Quote-Safe Lisp `auto-pairs`**: [`resources/dotfiles/helix/languages.toml.tmpl`](../resources/dotfiles/helix/languages.toml.tmpl) overrides `auto-pairs` for `clojure`, `janet`, `fennel`, `scheme`, and `common-lisp` to omit `'`, preventing `'sym` from inserting a trailing closing quote.
   * **Live Lisp Scope Context (`context.hx`)**: Custom Tree-sitter `clojure.tsq`, `janet.tsq`, and `fennel.tsq` queries render the enclosing `defn`/`defmacro`/`ns`/`let` header in Helix's right statusline.
2. **Native Clojure & Janet nREPL + LSP + Formatting (`nrepl.hx`, `nrepl-janet`, `janet-lsp`)**:
   * **Janet**: Ships `janet-lsp` (`CFiggers/janet-lsp`, `--stdio`), `janet-spork` (`janet-format` buffer formatter + `spork/*` native C modules), and `nrepl-janet` (`janet-nrepl` server pre-wired onto `JANET_PATH`) so `:nrepl-jack-in` (`<Space>nj`) spawns a live Janet nREPL server directly inside Helix without external setup.
   * **Clojure & ClojureScript**: `:nrepl-jack-in` (`<Space>nj`) auto-detects `deps.edn`, `project.clj`, `bb.edn`, and `shadow-cljs.edn` alongside `clj-pulse` / `clojure-lsp` and `cljfmt`.

### Pre-Installed Steel Plugin Suite (`resources/dotfiles/helix/{helix.scm,init.scm.tmpl}`)

| Plugin | Native `.so` / CLI | Keybindings & Typable Commands |
| :--- | :--- | :--- |
| **`nrepl.hx`** | `libsteel_nrepl.so`, `janet-nrepl` | `<Space>n` menu (`j` jack-in, `c` connect, `e` / `A-ret` eval selection, `b` eval buffer, `f` load file, `d` lookup docs, `s` sessions, `i` interrupt) |
| **`paredit.hx`** | Tree-sitter (`ts-utils.hx`) | `C-left/right` barf/slurp, `A-left/right/up/down` drag/raise/splice, `<Space>l` full structural Lisp menu (`:slurp-*`, `:barf-*`, `:drag-*`, `:raise-*`, `:splice-form`, `:paredit-split/join`) |
| **`extend-sibling.hx`** | Tree-sitter (`ts-utils.hx`) | Normal & Select `A-N` / `A-P`, `<Space>ln` / `<Space>lN` (`:extend_next_sibling`, `:extend_prev_sibling`) accreting neighbouring AST sibling nodes |
| **`smith.hx`** | Pre-seeded `registry.scm` | `<Space>m` menu (`:smith-list`, `:smith-lock`, `:smith-restore`, `:smith-update`, `:smith-install`) — pre-populated on first launch for offline inspection |
| **`vim.hx`** | Pure Steel | `:set-vim-keybindings!` (`vim-*` motions/operators; enabled automatically at startup when `helix.vimMode = true` / `vmLib.mixins.helixVimMode`) |
| **`helix-file-watcher`** | `libhelix_file_watcher.so` | `(spawn-watcher)` auto-started in `init.scm` to reload buffers live when external AI coding agents (`ante`, `herdr`) edit files on disk |
| **`grove.hx`** | Pure Steel | `<Space>e` (`:grove-focus!`), `<Space>E` (`:grove-visibility-toggle!`) monochrome left project tree sidebar (auto-shown with `hx -w <dir>`) |
| **`codesnap.hx`** | `codesnap`, `silicon`, `wl-clipboard` | Select `<Space>x` (`:codesnap-menu`), `<Space>X` (`:codesnap-copy`) — pre-configured for `#121212` `vim-preto` monochrome output with zero drop-shadow or macOS window dots |
| **`hx-tmux-navigator`** | `tmux` | `C-h/j/k/l` (`:tmux-move-left/down/up/right`) seamless directional focus across Helix splits and outer Tmux panes |
| **`context.hx`** | `+ clojure/janet/fennel.tsq` | `(context-enable 'right)` live Tree-sitter enclosing function/form scope in the right statusline |
| **`breadcrumbs.hx`** | Pure Steel | `<Space>B` (`:breadcrumbs`) interactive symbol/scope hierarchy popup |
| **`scooter.hx`** | `libscooter_hx.so`, `scooter` | `<Space>S` (`:scooter`), `<Space>R` (`:scooter-new`) interactive project-wide search-and-replace TUI overlay |
| **`smooth-scroll.hx`** | Pure Steel | `C-d` / `C-u` (`:half-page-down/up-smooth`), `PageDown` / `PageUp` (`:page-down/up-smooth`) animated viewport scrolling |
| **`matte.hx`** | Pure Steel | `<Space>z` menu (`z` `:zen`, `m` `:matte` optical centered 100-col measure, `o` / `<Space>Z` `:zoom` focused split zoom, `w` / `n` `:matte_widen` / `:matte_narrow` with count support) |
| **`flash.hx`** | Pure Steel | `g /` (`:flash`), `g ?` (`:flash-backward`), Select `g /` (`:flash-extend`) 2D character-label jump and selection extension |

---

## 5. Multiplexers (`tmux` / `zellij`), `zellij-send-keys`, XDG Base Directory Layout & Multi-Shell Suite

### NixOS vs. Hjem Separation of Concerns
See **[docs/nix-and-hjem.md](./nix-and-hjem.md)** for the complete architectural walkthrough. In brief:
* **NixOS (`modules/{host,guest,cli}/default.nix`)** owns immutable system-level realization: packages (`environment.systemPackages`, `/bin` & `/usr/bin` FHS `systemd-tmpfiles` symlinks), Polkit-free system/session plumbing (`services.seatd`, `services.pipewire` with `security.rtkit.enable = false`, `xdg.portal` + `xdg-desktop-portal-hyprland`, `programs.hyprland` with `withUWSM = false`, `programs.gnupg.agent`, `programs.fish.enable`), `environment.sessionVariables` (`commonMonochromeCliEnv`), `systemd.user.tmpfiles.rules` (mutable `$XDG_STATE_HOME` / `$XDG_DATA_HOME` / `$XDG_CACHE_HOME` directory scaffolding), and Gomplate/AOT `nfnl`/Steel build derivations.
* **Hjem (`mkHjemUserConfig` in [`modules/host/default.nix`](../modules/host/default.nix))** owns pure per-user XDG projection (`hjem.users.<user>.files = {}` — zero legacy `$HOME` dotfile clutter):
  * `xdg.config.files` (`~/.config/...`), `xdg.data.files` (`~/.local/share/nvim/nix-plugins`), `xdg.cache.files` (`~/.cache/tealdeer/pages`), and `xdg.mime-apps.default-applications` (`~/.config/mimeapps.list` on Host).
  * `systemd.{targets,sockets,services}` (`hostDesktopUserSystemd` for Host `admin` and `dev` only, omitting `root` and Guest VMs): `kikko-hyprland-session.target` (`BindsTo = [ "graphical-session.target" ]`), `swaybg`, `waybar`, `fnott`, `hypridle`, `hyprsunset` (on-demand via `kikko-nightlight`), `cliphist-text`, `cliphist-image`, and `wob.socket` + `wob.service` (`kikko-osd`).

### `smart-splits.nvim` v3, `hx-tmux-navigator` & Native `zellij-send-keys` Across Zellij, Vim, Neovim & Helix
* **Tmux (`~/.config/tmux/tmux.conf`)**: Hardcodes zero-plugin split navigation checking `@pane-is-vim` / `@IS_NVIM` and TTY process names (`vim`, `nvim`, `hx`, `.hx-wrapped`, `vi`, `view`, `nfnl`) so `<C-h/j/k/l>` and `<A-h/j/k/l>` work seamlessly inside **Guest Neovim**, **Guest Helix (`hx-tmux-navigator`)**, and **Host/Guest standalone Vim** (`~/.config/vim/vimrc`, state in `$XDG_STATE_HOME/vim/{undo,swap,backup,view,viminfo}`). Also enables `allow-passthrough on` + `set-clipboard on` (OSC 52 clipboard bridging from Guest VM -> `vmshell` -> Host Wayland clipboard), `extended-keys on` (`CSI u` modifier sequences), and `Smulx` / `Setulc` undercurls.
* **Zellij 0.44+ (`~/.config/zellij/config.kdl` + [`zellij.rs`](../rust/bins/kikko-sys-cli/src/zellij.rs))**: Boots into `default_mode "locked"` (`Ctrl-g` toggle) so Neovim and Helix receive `<C-...>` and `<A-...>` chords unobstructed, using native Zellij 0.44+ CLI actions (`zellij action list-panes --json`, bracketed `paste --pane-id`, `write-chars --pane-id`, and `send-keys --pane-id`) with **zero WebAssembly plugins** and **zero `permissions.kdl` activation scripts**. Pressing `Ctrl-g` then `Alt+Shift+S` (or running `zellij-send-keys pick --floating`) opens a self-closing monochrome floating `fzf` target-pane selector configured directly in Hjem's `~/.config/zellij/config.kdl`. Offline documentation ships via `man 1 zellij-send-keys` ([`zellij-send-keys.1.scd.tmpl`](../resources/docs/man/zellij-send-keys.1.scd.tmpl)) and `tldr zellij-send-keys` ([`zellij-send-keys.page.md.tmpl`](../resources/docs/tldr/custom-pages/zellij-send-keys.page.md.tmpl)). The `zellij-send-keys` CLI (`send`, `list`, `target`, `pick`; per-session sticky target in `$XDG_STATE_HOME/zellij-send-keys/`) powers uniform stdin-safe pane dispatch across all three editors:
  * **Standalone Vim (Host & Guest — [`vimrc.tmpl`](../resources/dotfiles/vim/vimrc.tmpl))**: `<Leader>zl` (`:ZellijSendLine`), Visual `<Leader>zs` (`:ZellijSendSelection`), `<Leader>zb` (`:ZellijSendBuffer`), `<Leader>zp` (`:ZellijSendCommand`), `<Leader>zt` (`:ZellijTargetPane`), `<Leader>zL` (`:ZellijListPanes`), `<Leader>zf` (`:ZellijPickPane`).
  * **Neovim (Guest Only — [`fnl/plugins/zellij.fnl`](../resources/dotfiles/nvim/fnl/plugins/zellij.fnl))**: `<leader>zl` (`:ZellijSendLine`), Visual `<leader>zs` (characterwise/linewise/blockwise `getregion`), `<leader>zb` (`:ZellijSendBuffer`), `<leader>zp` (`:ZellijSendPrompt`), `<leader>zt` (`:ZellijSelectPane` interactive `vim.ui.select` picker), `<leader>zL` (`:ZellijListPanes`), `<leader>zf` (`:ZellijPickPane`).
  * **Helix (Guest Only — [`helix.scm`](../resources/dotfiles/helix/helix.scm) & [`config.toml.tmpl`](../resources/dotfiles/helix/config.toml.tmpl))**: `<Space>t` menu (`l` `:zellij-send-line`, `s` `:zellij-send-selection`, `b` `:zellij-send-buffer`, `p` `:zellij-send-prompt`, `t` `:zellij-target-pane`, `L` `:zellij-list-panes`, `f` `:zellij-pick-pane`).

### Multi-Shell Suite (`Fish` #1, `Bash`, Optional Host `Nushell` / `Elvish`) & Modern XDG CLI Rewrites
* **Multi-Shell Support**: `bash` (`~/.config/bash/{bashrc,aliases.sh}`, `$XDG_STATE_HOME/bash/history`) remains `users.defaultUserShell` for POSIX login predictability, while **Fish** (`~/.config/fish/config.fish`, `$XDG_DATA_HOME/fish/fish_history` — ranked #1 with `vim-preto` 24-step grayscale syntax/pager colors, inline abbreviations, `--wraps` aliases, `fzf --fish`, and per-VM Fish vendor completions) is enabled by default on both Host (`Super + Ctrl + Return` opens `foot -e fish`) and Guest VMs. **Nushell** (`~/.config/nushell/{env.nu,config.nu}`) and **Elvish** (`~/.config/elvish/rc.elv`) ship in Sandbox Guest VMs and are cleanly opt-in on Host via `host.extraShells = [ "nushell" "elvish" ]`.
* **Modern CLI Tools**: `bat` (`~/.config/bat/config`), `dust` (`~/.config/dust/config.toml`), `eza` (`~/.config/eza/theme.yml`), `fd` (`~/.config/fd/ignore`), `fzf` (`~/.config/fzf/fzfrc`), `glow` (`~/.config/glow/{glow.yml,preto.json}`), `ripgrep` (`~/.config/ripgrep/ripgreprc`), `bottom` (`~/.config/bottom/bottom.toml`), `procs` (`~/.config/procs/config.toml`), `git` + `delta` (`~/.config/git/config`), `readline` (`~/.config/readline/inputrc`), and `wget` (`~/.config/wget/wgetrc`, HSTS in `$XDG_CACHE_HOME/wget/hsts`) share consistent ignore rules, XDG paths, and `vim-preto` grayscale aesthetics across Host and Guest VMs.
