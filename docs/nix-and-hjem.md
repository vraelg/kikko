# NixOS & Hjem Separation of Concerns: Pure XDG, Multi-Shell Suite & `systemd --user` Desktop Architecture

Kikko pairs **NixOS** with **[Hjem](https://github.com/feel-co/hjem)** (`feel-co/hjem`) rather than Home Manager so user-space configuration stays fast to evaluate, free of duplicate `programs.<app>` option layers, and strictly aligned with Host vs. Sandbox Guest VM privilege separation.

This guide explains how NixOS and Hjem divide responsibilities across the monochrome **Hyprland** desktop, modal editors (**Vim**, **Neovim**, **Helix**), terminal multiplexers (**Tmux**, **Zellij**), modern sysadmin CLI rewrites (`bat`, `dust`, `eza`, `fd`, `fzf`, `glow`, `ripgrep`, `bottom`, `procs`), the four-shell suite (**Fish** #1, **Bash**, **Nushell**, **Elvish**), and **`systemd --user`** services.

---

## 1. High-Level Overview: How NixOS & Hjem Thread the Needle

Rather than letting Hjem install packages or synthesize ad-hoc wrapper scripts—or letting NixOS scatter mutable dotfiles in `/etc`—Kikko enforces a strict five-part division of labor across [`modules/host/default.nix`](../modules/host/default.nix), [`modules/guest/default.nix`](../modules/guest/default.nix), and [`modules/cli/default.nix`](../modules/cli/default.nix):

| Concern | Owner | Mechanism & Architectural Rationale |
| :--- | :--- | :--- |
| **Binaries, libraries, `/bin` + `/usr/bin` FHS links, fonts** | **NixOS** | `environment.systemPackages` (`mkCommonPackages` / `mkGuestMinimalPackages` / `mkGuestDevPackages`), native NixOS `/run/current-system/sw/bin` + `security.wrappers` on the FUSE-free Host, `services.envfs.enable = true` on Dev Guest VMs, and `fonts.packages`. Hjem never installs packages, avoiding per-user store duplication and preserving content-addressed Guest SquashFS/EROFS deduplication (`profileKey`). |
| **Build-time templating & AOT compilation** | **NixOS** | `renderGomplateTree` ([`modules/host/gomplate.nix`](../modules/host/gomplate.nix): real upstream Go `pkgs.gomplate` with `--missing-key error` strictly at Nix build time; zero custom templating engine, zero Host runtime `gomplate`), `mkCompiledNvimConfig` (`nfnl` AOT compilation + headless `nvim` startup verification), and Steel Helix cog/dylib compilation ([`pkgs/editors-and-ai.nix`](../pkgs/editors-and-ai.nix)) realize immutable, verified store trees once per system/VM profile rather than once per user account. |
| **Global XDG & monochrome session env + mutable XDG state dirs** | **NixOS** | `commonMonochromeCliEnv` (`environment.sessionVariables`) exports `$XDG_CONFIG_HOME`, `$XDG_DATA_HOME`, `$XDG_STATE_HOME`, `$XDG_CACHE_HOME`, and legacy-tool overrides (`HISTFILE`, `LESSHISTFILE`, `INPUTRC`, `WGETRC`, `RIPGREP_CONFIG_PATH`, `GLOW_STYLE`, etc.); `commonUserXdgTmpfilesRules` (`systemd.user.tmpfiles.rules`) creates mutable `0700` state and cache directories on login. |
| **Per-user XDG config, data, cache & MIME associations** | **Hjem** | `mkHjemUserConfig` sets `hjem.users.<user>.files = {}` (**zero `$HOME` root dotfiles**) and projects strictly through `xdg.config.files`, `xdg.data.files`, `xdg.cache.files`, and `xdg.mime-apps.default-applications`. |
| **User-session `systemd --user` services** | **NixOS** *(system-coupled plumbing)* + **Hjem** *(Hyprland session daemons)* | NixOS owns system-coupled session plumbing (`pipewire`, `wireplumber`, `xdg-desktop-portal-hyprland`, `gpg-agent`), while Hjem's `hostDesktopUserSystemd` owns the 12 Hyprland desktop units strictly for Host desktop users (`admin`, `dev`)—never `root` and never headless Guest VMs. |

### Role & Account Scoping Matrix

`mkHjemUserConfig` (`{ isHost, isDesktopUser, ... }`) projects distinct XDG trees for each security principal without duplicating shared CLI/editor/shell definitions:

| Target Principal | `isHost` | `isDesktopUser` | Editors & Multiplexers | Shells (`fish`, `bash`, optional `nu`/`elvish`) & Modern CLIs | Hyprland Configs, `mimeapps.list` & `systemd --user` Desktop Units | Neovim, Steel Helix & AI Harnesses (`gemini-cli`, opt-in `ante`, `herdr`, `kwt`) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Host `admin` & `dev`** *(full desktop)* | `true` | `true` | `vim`, `tmux`, `zellij` | `bash` + `fish` *(+ `host.extraShells`)* | **Yes** (`kikko-hyprland-session.target`) | Omitted by default *(discouraged)* |
| **Host `admin` & `dev`** *(`host.minimal = true`)* | `true` | `false` | `vim`, `tmux`, `zellij` | Bash only | Omitted | Omitted by default *(discouraged)* |
| **Host `root`** | `true` | `false` | `vim`, `tmux`, `zellij` | `bash` + `fish` *(Bash only if `host.minimal`)* | Omitted | Omitted by default *(discouraged)* |
| **Guest VM `root`, `admin`, `dev`** | `false` | `false` | `nvim`, opt-in `hx` (`helix.enable`), `vim`, `tmux`, `zellij` | All 4 shells | Omitted | **Yes** |

---

## 2. Pure XDG Base Directory Compliance (Zero `$HOME` Root Clutter)

Every user account across Host and Guest VMs maintains `hjem.users.<user>.files == {}` (enforced by `zeroLegacyHomeClutter` in [`tests/eval.nix`](../tests/eval.nix)). Configuration, immutable plugin packs, offline caches, and mutable runtime histories are routed cleanly into XDG directories:

### A. Modal Editors & Terminal Multiplexers

| Tool | Scope | XDG Config (`$XDG_CONFIG_HOME`) | XDG Data / State / Cache / Runtime | How NixOS & Hjem Cooperate |
| :--- | :--- | :--- | :--- | :--- |
| **Vim** | Host & Guest | `~/.config/vim/vimrc`, `~/.config/vim/colors/preto.vim` | `$XDG_STATE_HOME/vim/{undo,swap,backup,view,viminfo}` | Vim 9.1+ natively loads `$XDG_CONFIG_HOME/vim/vimrc` once `~/.vimrc` is absent; [`vimrc.tmpl`](../resources/dotfiles/vim/vimrc.tmpl) redirects swap, backup, view, undo, and `viminfofile` into `$XDG_STATE_HOME/vim/` and wires `<Leader>z*` (`:ZellijSend*`) to `zellij-send-keys`. |
| **Tmux** | Host & Guest | `~/.config/tmux/tmux.conf` | `$XDG_RUNTIME_DIR` (`TMUX_TMPDIR`) | Tmux 3.2+ natively discovers `$XDG_CONFIG_HOME/tmux/tmux.conf`; interactive shells export `TMUX_TMPDIR="$XDG_RUNTIME_DIR"` and [`aliases.sh.tmpl`](../resources/dotfiles/bash/aliases.sh.tmpl) passes `-f` explicitly as defense-in-depth. |
| **Neovim** | Guest Only | `~/.config/nvim` (AOT Lua + `init.lua`) | `$XDG_DATA_HOME/nvim/nix-plugins`, `$XDG_STATE_HOME/nvim` | NixOS AOT-compiles 13 Fennel modules (including [`fnl/plugins/zellij.fnl`](../resources/dotfiles/nvim/fnl/plugins/zellij.fnl) `<leader>z*` pane picker & stdin dispatch) and builds the offline `nvimPluginPack` `linkFarm`; Hjem links `xdg.config.files."nvim"` and `xdg.data.files."nvim/nix-plugins"`. |
| **Helix (`hx`)** | Guest Only | `~/.config/helix/{config.toml,languages.toml,helix.scm,init.scm,themes/preto.toml}` | `$XDG_DATA_HOME/steel/{cogs,native}` (`STEEL_HOME`), `$XDG_CACHE_HOME/helix` | NixOS builds `helix-steel`, `steel-helix`, 20 cogs (15 Steel plugins + 5 shared libraries), and 3 ABI-matched Rust `cdylib`s; Hjem links individual files under `~/.config/helix/` so `~/.config/helix/steel/plugins/` stays writable at runtime for `smith.hx` and `codesnap.hx`. |
| **Zellij** | Host & Guest | `~/.config/zellij/config.kdl` (+ Guest `layouts/ante-kwt.kdl`) | `$XDG_STATE_HOME/zellij-send-keys`, `$XDG_CACHE_HOME/zellij` | NixOS packages native Zellij 0.44+ static-PIE Rust [`zellij.rs`](../rust/bins/kikko-sys-cli/src/zellij.rs) (`man 1 zellij-send-keys`, `tldr zellij-send-keys`, zero WASM plugins and zero `permissions.kdl` seeding) and exports `ZELLIJ_CONFIG_DIR="$HOME/.config/zellij"`; Hjem projects `config.kdl` (including the `Alt+Shift+S` floating `fzf` target selector) under `xdg.config.files`. |

### B. Modern Sysadmin CLI Rewrites & Legacy Utility Redirections

All tools share Kikko's orthodox 24-step grayscale `vim-preto` palette (`#000000`..`#ffffff`) and ignore rules:

- **`bat`**: `~/.config/bat/config` (`BAT_CONFIG_PATH`, `BAT_THEME="ansi"` mapped to grayscale by `foot.ini`).
- **`dust`**: [`resources/dotfiles/dust/config.toml`](../resources/dotfiles/dust/config.toml) -> `~/.config/dust/config.toml` (`no-colors = true`, `bars-on-right = false`).
- **`eza`**: [`resources/dotfiles/eza/theme.yml.tmpl`](../resources/dotfiles/eza/theme.yml.tmpl) -> `~/.config/eza/theme.yml` (`EZA_CONFIG_DIR="$HOME/.config/eza"`).
- **`fd`**: [`resources/dotfiles/fd/ignore`](../resources/dotfiles/fd/ignore) -> `~/.config/fd/ignore` (native XDG ignore file).
- **`fzf`**: [`resources/dotfiles/fzf/fzfrc.tmpl`](../resources/dotfiles/fzf/fzfrc.tmpl) -> `~/.config/fzf/fzfrc` (`FZF_DEFAULT_OPTS_FILE`, `FZF_DEFAULT_COMMAND`).
- **`glow`**: [`resources/dotfiles/glow/glow.yml`](../resources/dotfiles/glow/glow.yml) & [`preto.json.tmpl`](../resources/dotfiles/glow/preto.json.tmpl) -> `~/.config/glow/{glow.yml,preto.json}` (shared by `kikko-docs` and shell `md` wrappers).
- **`ripgrep`**: [`resources/dotfiles/ripgrep/ripgreprc`](../resources/dotfiles/ripgrep/ripgreprc) -> `~/.config/ripgrep/ripgreprc` (`RIPGREP_CONFIG_PATH`).
- **`bottom` (`btm`) & `procs`**: [`bottom.toml.tmpl`](../resources/dotfiles/bottom/bottom.toml.tmpl) -> `~/.config/bottom/bottom.toml` and [`procs/config.toml`](../resources/dotfiles/procs/config.toml) -> `~/.config/procs/config.toml`.
- **`git` + `delta` & `tealdeer`**: `~/.config/git/config`, `~/.config/tealdeer/config.toml` (`auto_update = false`), and Hjem `xdg.cache.files."tealdeer/pages"` pre-seeded offline from `tealdeerOfflineCache`.
- **Legacy State & Guest Toolchain Paths**:
  - `HISTFILE="$HOME/.local/state/bash/history"`, `LESSHISTFILE="$HOME/.local/state/less/history"`, `SQLITE_HISTORY="$HOME/.local/state/sqlite/history"`, `INPUTRC="$HOME/.config/readline/inputrc"` ([`inputrc`](../resources/dotfiles/readline/inputrc)), and `WGETRC="$HOME/.config/wget/wgetrc"` ([`wgetrc`](../resources/dotfiles/wget/wgetrc) + shell `wget --hsts-file="$XDG_CACHE_HOME/wget/hsts"` wrapper).
  - Guest VMs additionally export `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `GOMODCACHE`, `PYTHON_HISTORY`, `NODE_REPL_HISTORY`, `NPM_CONFIG_USERCONFIG`, and `NPM_CONFIG_CACHE` under `$XDG_DATA_HOME`, `$XDG_STATE_HOME`, `$XDG_CACHE_HOME`, and `$XDG_CONFIG_HOME`.

---

## 3. Multi-Shell Suite (`Fish` #1 > `Bash`, Optional Host `Nushell` / `Elvish`)

`users.defaultUserShell` remains `pkgs.bashInteractive` across Host and Guest VMs so POSIX login scripts, VirtIO serial consoles, and non-interactive automation stay deterministic, while `programs.fish.enable = true` (`documentation.man.cache.enable = false`) pairs `bash` + `fish` on the default lean Host (`Super + Return` launches `foot`; `Super + Ctrl + Return` launches `foot -e fish`), with `nushell` and `elvish` built into Sandbox Guest VMs and opt-in on Host via `host.extraShells = [ "nushell" "elvish" ]`:

1. **Fish — Ranked #1 ([`resources/dotfiles/fish/config.fish.tmpl`](../resources/dotfiles/fish/config.fish.tmpl))**:
   - Native XDG `~/.config/fish/config.fish` and `~/.local/share/fish/fish_history`.
   - Complete 24-step `vim-preto` grayscale syntax and pager palette (`fish_color_*`, `fish_pager_color_*`).
   - Role-aware `[host // user@host]` vs. `[vm // dev@sandbox.alpha]` prompt (preserving full dotted Guest VM hostnames), Git branch/dirty indicator, non-zero exit badge, and command duration right-prompt (`>= 500 ms`).
   - `--wraps` wrapper functions (`ls`/`ll`/`la`/`lt`/`tree`, `catp`, `md`, `wget`, `v`) preserving full tab-completion, inline `abbr -a` abbreviations (`gs`, `gd`, `vms`, `vmf`, `kctl`, `kssh`, `ksftp`, `nv`, `a`, `kw`, `hr`, ...), `fzf --fish | source`, and dynamic per-VM Fish vendor completions (`kikkoVmCompletions` on Host; `guestCliCompletions` in Guest VMs).
2. **Bash ([`resources/dotfiles/bash/bashrc.tmpl`](../resources/dotfiles/bash/bashrc.tmpl) & [`aliases.sh.tmpl`](../resources/dotfiles/bash/aliases.sh.tmpl))**:
   - Sourced directly from `~/.config/bash/bashrc` via `programs.bash.interactiveShellInit` (zero `~/.bashrc` or `~/.bash_profile` in `$HOME`), storing history in `$XDG_STATE_HOME/bash/history` (`HISTSIZE=50000`, `ignoreboth:erasedups`), with full `\H` dotted-VM prompt, XDG/CLI aliases, `fzf --bash`, and `bash-completion`.
3. **Nushell ([`resources/dotfiles/nushell/env.nu.tmpl`](../resources/dotfiles/nushell/env.nu.tmpl) & [`config.nu.tmpl`](../resources/dotfiles/nushell/config.nu.tmpl))**:
   - Native XDG `~/.config/nushell/{env.nu,config.nu}`, 24-step grayscale `$env.config.color_config` (`table.mode = "thin"`), external `^eza`/`^bat`/`^btm`/`^procs`/`^glow`/`^wget` wrappers preserving Nushell's structured `ls`/`ps` tables, Escape-safe `Ctrl+R` `fzf` history binding, and typed `extern` completions for Kikko CLIs.
4. **Elvish ([`resources/dotfiles/elvish/rc.elv.tmpl`](../resources/dotfiles/elvish/rc.elv.tmpl))**:
   - Native XDG `~/.config/elvish/rc.elv` (history database in `$XDG_STATE_HOME/elvish/db.bolt`), monochrome `styled` `[host]`/`[vm]` prompt, `fn` CLI/XDG wrappers, `Ctrl-R` `edit:command-history` -> `fzf` binding, and `edit:completion:arg-completer` definitions.

---

## 4. `systemd --user` Ownership & Polkit-Free Hyprland Desktop

Both **NixOS** and **Hjem** can generate `systemd --user` units, and Kikko splits them cleanly according to whether a service is coupled to privileged system/D-Bus plumbing or to a user's graphical Wayland session:

### A. NixOS-Owned System-Coupled User Plumbing (`/etc/systemd/user/`)
- **`pipewire.service`, `pipewire-pulse.service`, `wireplumber.service`**: Enabled via `services.pipewire` with `security.rtkit.enable = false` by default so low-latency audio and media controls work while keeping `security.polkit.enable = false` (opt in via `host.enablePolkit = true; host.rtkit = true;`, or `vmLib.applyHostPreset vmLib.hostPresets.desktopConvenience` alongside `networkBackend = "networkmanager"` and `udisks2 = true`; for Polkit-free Omarchy-style `iwd` + `impala` Wi-Fi, set `host.networkBackend = "iwd"` or use `vmLib.hostPresets.omarchyWifi`). When any Guest or App VM sets `audio.enable = true` (default on `guests.app-firefox`), `services.pipewire.extraConfig.pipewire-pulse."20-kikko-vm-playback"` exposes a restricted socket (`$XDG_RUNTIME_DIR/pulse/kikko-vm-playback` with `client.access = "kikko-vm-playback"` and `pulse.allow-module-loading = false`), and WirePlumber's `client/find-kikko-vm-access.lua` `PermissionManager` policy strips `Audio/Source*`, `Stream/Input/Audio*`, and `Video/Source*` permissions unless `audio.mic = true`.
- **`xdg-desktop-portal.service` & `xdg-desktop-portal-hyprland.service`**: Enabled via `xdg.portal` (paired with `~/.config/hypr/xdph.conf`) for native Wayland screen sharing, `grim` capture, and `wf-recorder`.
- **`gpg-agent.service` & sockets**: Enabled via `programs.gnupg.agent` (`enableSSHSupport = true`, `pinentry-tty`).

### B. Hjem-Owned Hyprland Session Supervision (`~/.config/systemd/user/`)
Defined in `hostDesktopUserSystemd` inside [`modules/host/desktop.nix`](../modules/host/desktop.nix) and attached strictly when `isHost && isDesktopUser`:

1. **`kikko-hyprland-session.target`**: Bound to `graphical-session.target` (`BindsTo = [ "graphical-session.target" ]`). Activated at compositor startup in [`hyprland.lua.tmpl`](../resources/dotfiles/hypr/hyprland.lua.tmpl) right after `kikko-theme init` and `dbus-update-activation-environment --systemd WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XDG_SESSION_DESKTOP`.
2. **`kikko-theme-init.service` & `swaybg.service`**: Seeds `~/.local/state/kikko/current/theme/*` (defaulting to `host.theme = "preto"`) before supervising `swaybg` (rendering custom wallpaper images via `-i ... -m fill` or solid theme color via `-c` with zero ImageMagick; `Restart=on-failure`).
3. **`waybar.service`**: Supervised top status bar (`waybar -s ~/.local/state/kikko/current/theme/waybar.css`, `SIGUSR2` live reload, `custom/vms`, `custom/desktop` `REC`/`NIGHT`/`CAFF`/`SCROLL` badges, `wireplumber`, `backlight`, `cpu`, `memory`, `network`, `battery`, `clock`).
4. **`fnott.service`**: Supervised theme-synced Wayland notification daemon ([`fnott.ini`](../resources/dotfiles/fnott/fnott.ini)).
5. **`hypridle.service`**: Supervised idle lock (`hyprlock`) and DPMS daemon, cleanly toggled via `kikko-caffeine` (`Super + Ctrl + I`).
6. **`hyprsunset.service`**: On-demand 4300K blue-light filter ([`hyprsunset.conf`](../resources/dotfiles/hypr/hyprsunset.conf)), toggled via `kikko-nightlight` (`Super + Ctrl + N`).
7. **`cliphist-text.service` & `cliphist-image.service`**: Supervised `wl-paste --watch cliphist store` clipboard history daemons (`Super + Ctrl + V`, paired with Omarchy's universal `Super + A` / `Super + X` / `Super + C` / `Super + V` shortcuts in [`hyprland.lua.tmpl`](../resources/dotfiles/hypr/hyprland.lua.tmpl)).
8. **`wob.socket` + `wob.service`**: Zero-idle-RAM socket-activated `%t/wob.sock` FIFO rendering theme-synced volume, microphone, and brightness OSD bars ([`wob.ini`](../resources/dotfiles/wob/wob.ini)) driven by `kikko-osd` (`XF86Audio*`, `XF86MonBrightness*`).
9. **`kikko-url-broker.service`**: Supervised cross-realm `AF_VSOCK` URL broker (`kikko-broker daemon` on port `9900`), prompting via Fuzzel before opening Guest `kikko-open` URLs inside `kikko-app firefox`.

### C. Companion Desktop Utilities (`modules/cli/default.nix`)
- **`kikko-menu` & `kikko-hypr`**: Omarchy-style hierarchical Fuzzel menu (`Super + Space` root menu, `Super + Alt + Space` Apps launcher, `Super + Escape` System menu, `Super + Ctrl + O` live-checked Toggle menu) and Hyprland layout/posture helper (`Super + \` toggling `dwindle` <-> horizontal `scrolling`, `Super + O` pop-out pin, `Super + Shift + Backspace` zero-gaps).
- **`kikko-theme`**: Cross-application color theme & wallpaper switcher (`Super + Shift + Ctrl + Space` or `kikko-menu theme`, defaulting to orthodox 24-step grayscale `preto` alongside 15 curated `colors.toml` palettes and `~/.config/{kikko,omarchy}/themes/` overlays) updating Hyprland, Hyprlock, Waybar, Foot (with live PTY OSC 10/11/12/17/19 & 4;0..15 sequences), Fuzzel, Fnott, Wob, Tmux, and Vim simultaneously.
- **`kikko-capture`**: Unified capture pipeline (`Print` / `Super + F11` region, `Shift + Print` Satty annotation via [`satty/config.toml`](../resources/dotfiles/satty/config.toml), `Super + F10` active window, `Super + Shift + Print` / `Super + F12` full output, `Alt + Print` / `Super + Shift + R` `wf-recorder` MP4 screencast toggle, plus `Super + Print` / `kikko-capture color` via `hyprpicker`).
- **`kikko-clip`**: Explicit, user-initiated Host <-> Guest clipboard transfer (`Super + Alt + V` -> `kikko-clip push --gui`, `Super + Alt + Shift + V` -> `kikko-clip pull --gui`) over `AF_VSOCK` (`mixins.explicitClipboard`), paired with `wp_security_context_v1` (`waypipe client --secctx`).
- **`kikko-keybindings`**: Instant Fuzzel keybinding cheatsheet (`Super + /` or `Super + ?`) backed by a Nix build-time pre-generated TSV table compiled from `_G.KIKKO_BINDS` in `hyprland.lua` (`nativeBuildInputs = [ pkgs.lua5_5 ]`, zero Host runtime Lua dependency).
- **MIME Defaults (`xdg.mime-apps`)**: Associates images with monochrome `imv` ([`imv/config`](../resources/dotfiles/imv/config)) in `~/.config/mimeapps.list` (PDF viewing lives in compartmentalized App VMs such as `kikko-app firefox` or `kikko-app libreoffice` to keep PDF parsers off the Host).
- **`kikko-tmp` & Softpanorama Protective Mount Regimen**: Host `/proc` (`hidepid=2`), `/dev/shm`, `/tmp`, `/boot`, `/boot/efi`, `/.snapshots`, `/srv`, `/var`, `/var/{log,opt,spool,tmp}`, `/var/lib/sftp`, and `/var/lib/ai-vms` enforce `nodev,nosuid,noexec`, while `/nix`, `/home`, `/root`, `/opt`, and `/mnt` enforce `nodev,nosuid`. Because `noexec` on `/tmp` (`storage.tmpNoexec = true`) blocks tools that `execve()` or `dlopen()` (`PROT_EXEC`) directly from `/tmp` (`mise`, `cpanm`, `zef`, AppImages, PyInstaller binaries, and unsandboxed `nix build --option sandbox false` — standard sandboxed `nix-daemon` builds are unaffected), `sudo kikko-tmp window 15m` (`kikko-ctl tmp`) remounts `/tmp` `nodev,nosuid,exec` via `MS_REMOUNT | MS_BIND` and automatically restores `noexec` when the timer expires.
- **Declarative Linux-PAM & `sshd` `UsePAM` Hardening (`pam` in [`kikko.nix`](../kikko.nix))**: Enforces NixOS-rendered `/etc/securetty` (`pam_securetty.so noconsole`) + `/etc/security/access.conf` (`pam_access.so`), `:wheel`-only `su` (`pam_wheel.so`), `pam_faillock.so` (`/etc/security/faillock.conf`), `pam_faildelay.so`, `pam_umask.so`, and opt-in `pam_u2f.so` MFA, while keeping OpenSSH `UsePAM no` by default (`pam.sshUsePam = false`, with explicit NixOS `SetEnv PATH`).

### D. Upgrading a Headless `host.minimal` Host to the Full Hyprland Desktop
When `host.minimal = true` (or `vmLib.hostPresets.{minimal,hypervisor}`) is active, NixOS omits Hyprland, `seatd`, PipeWire, `xdg-desktop-portal-hyprland`, `fcitx5`, and the extra interactive shells (`fish`/`nushell`/`elvish`), while `mkHjemUserConfig` sets `isDesktopUser = false` so zero desktop dotfiles or `kikko-hyprland-session.target` units are projected. Because the underlying encrypted storage layout and `/etc/nixos/kikko.nix` flake are identical, you can upgrade in-place at any time by flipping `host.minimal = false` (removing `hostPresets.*`, configuring `host.gpu.driver` and at least one Sandbox VM in `vms`) and running either `sudo kikko-hydrate --force` or `sudo nixos-rebuild switch --flake path:/etc/nixos#workstation` — followed by a TTY re-login (or reboot if changing GPU driver/kernel) and launching `kikko-hyprland`. See **[docs/bootstrap.md — Section 5](./bootstrap.md#5-upgrading-a-hostminimal-installation-to-the-full-hyprland-desktop)** for the full step-by-step runbook.

---

## Related Guides

- [Multi-Phase Bootstrap, Hydration & Minimal-to-Hyprland Upgrade](./bootstrap.md)
- [Languages, Fennel Neovim, Steel Helix & Editor Integration](./languages-and-editor.md)
- [Guest VM Profiles, Mixins & Fleet Combinators](./vm-profiles.md)
- [Cross-Compilation, Wine & GUI Forwarding](./cross-compilation.md)
- [Agentic Verification & Human Review Workflow](./agentic-workflow.md)
