# modules/host/desktop.nix
# =============================================================================
# Kikko Role-Separated Hjem XDG, Monochrome CLI Env & Hyprland User Services
# =============================================================================
/**
  Defines Kikko's shared XDG Base Directory and `vim-preto` monochrome CLI
  environment variables, user `tmpfiles` directories, geometric grayscale
  wallpaper builder, Hjem-supervised `systemd --user` Hyprland Wayland daemons,
  and role-separated `mkHjemUserConfig` constructor.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, repoRoot
, kikkoCli
, hostExtraShells ? []
, mkRenderedDotfilesDir
, tealdeerOfflineCache
, languages
, lsp
, helix
, gui
, cross
, palette
, enableInputMethod ? false
, hostFcitx5Pkg ? null
}:

let
  /**
    Minimal `swaybg` launcher supporting user-supplied theme wallpapers
    (`~/.local/state/kikko/current/background`) with a clean zero-codec solid-color
    fallback (`swaybg -c <hex>`) — zero ImageMagick and zero bespoke PNG encoder.

    # Type

    ```nix
    Derivation
    ```
  */
  swaybgLauncher = pkgs.writeShellScript "kikko-swaybg" ''
    bg="$HOME/.local/state/kikko/current/background"
    if [ -r "$bg" ]; then
      exec ${pkgs.swaybg}/bin/swaybg -i "$bg" -m fill
    fi
    col="${palette.gray01}"
    if [ -r "$HOME/.local/state/kikko/current/theme/bg-color" ]; then
      read -r col < "$HOME/.local/state/kikko/current/theme/bg-color" || true
    fi
    exec ${pkgs.swaybg}/bin/swaybg -c "''${col:-${palette.gray01}}"
  '';

  /**
    Shared XDG Base Directory paths (`XDG_CONFIG_HOME`, `XDG_DATA_HOME`,
    `XDG_STATE_HOME`, `XDG_CACHE_HOME`), legacy state/history redirections, and
    orthodox `vim-preto` grayscale CLI environment variables applied across Host and Guest VMs.

    # Type

    ```nix
    AttrSet
    ```
  */
  commonMonochromeCliEnv = {
    XDG_CONFIG_HOME       = "$HOME/.config";
    XDG_DATA_HOME         = "$HOME/.local/share";
    XDG_STATE_HOME        = "$HOME/.local/state";
    XDG_CACHE_HOME        = "$HOME/.cache";
    HISTFILE              = "$HOME/.local/state/bash/history";
    LESSHISTFILE          = "$HOME/.local/state/less/history";
    INPUTRC               = "$HOME/.config/readline/inputrc";
    WGETRC                = "$HOME/.config/wget/wgetrc";
    SQLITE_HISTORY        = "$HOME/.local/state/sqlite/history";
    BAT_CONFIG_PATH       = "$HOME/.config/bat/config";
    BAT_THEME             = "ansi";
    EZA_CONFIG_DIR        = "$HOME/.config/eza";
    FZF_DEFAULT_COMMAND   = "fd --type f --hidden --follow --exclude .git";
    FZF_DEFAULT_OPTS_FILE = "$HOME/.config/fzf/fzfrc";
    GLOW_STYLE            = "$HOME/.config/glow/preto.json";
    RIPGREP_CONFIG_PATH   = "$HOME/.config/ripgrep/ripgreprc";
    ZELLIJ_CONFIG_DIR     = "$HOME/.config/zellij";
  };

  /**
    Shared `systemd.user.tmpfiles.rules` entries pre-creating writable per-user
    XDG config, data, state, and cache subdirectories (`0700` for state/history)
    across both Host and Sandbox Guest VMs.

    # Type

    ```nix
    [String]
    ```
  */
  commonUserXdgTmpfilesRules = [
    "d %h/.config 0700 - - -"
    "d %h/.config/git 0700 - - -"
    "d %h/.config/nvim-local 0700 - - -"
    "d %h/.config/nvim-local/lua 0700 - - -"
    "f %h/.gitconfig 0600 - - -"
    "d %h/.local 0755 - - -"
    "d %h/.local/bin 0755 - - -"
    "d %h/.local/share 0700 - - -"
    "d %h/.local/state 0700 - - -"
    "d %h/.local/state/bash 0700 - - -"
    "d %h/.local/state/less 0700 - - -"
    "d %h/.local/state/sqlite 0700 - - -"
    "d %h/.local/state/vim 0700 - - -"
    "d %h/.local/state/vim/undo 0700 - - -"
    "d %h/.local/state/vim/swap 0700 - - -"
    "d %h/.local/state/vim/backup 0700 - - -"
    "d %h/.local/state/vim/view 0700 - - -"
    "d %h/.local/state/zellij-send-keys 0700 - - -"
    "d %h/.cache 0700 - - -"
    "d %h/.cache/wget 0700 - - -"
    "d %h/.cache/zellij 0700 - - -"
  ];

  /**
    Hjem-managed `systemd --user` Wayland session target (`kikko-hyprland-session.target`)
    and supervised desktop workflow daemons (`swaybg`, `waybar`, `fnott`, `hypridle`,
    `hyprsunset`, `cliphist-text`, `cliphist-image`, and socket-activated `wob` OSD).

    # Type

    ```nix
    AttrSet
    ```
  */
  hostDesktopUserSystemd = {
    targets.kikko-hyprland-session = {
      unitConfig = {
        Description = "Kikko Hyprland Wayland Compositor Session";
        BindsTo     = [ "graphical-session.target" ];
        Wants       = [ "graphical-session-pre.target" ];
        After       = [ "graphical-session-pre.target" ];
      };
    };

    sockets.wob = {
      unitConfig = {
        Description = "Kikko Wob Monochrome OSD FIFO Socket";
        PartOf      = [ "kikko-hyprland-session.target" ];
      };
      socketConfig = {
        ListenFIFO = "%t/wob.sock";
        SocketMode = "0600";
      };
      wantedBy = [ "kikko-hyprland-session.target" ];
    };

    services = {
      kikko-theme-init = {
        unitConfig = {
          Description = "Initialize Kikko Cross-Application Theme State";
          PartOf      = [ "kikko-hyprland-session.target" ];
          Before      = [ "swaybg.service" "waybar.service" "fnott.service" "wob.service" ];
        };
        serviceConfig = {
          Type            = "oneshot";
          RemainAfterExit = true;
          ExecStart       = "${kikkoCli.kikkoThemeCli}/bin/kikko-theme init";
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      swaybg = {
        unitConfig = {
          Description = "Kikko Theme-Synced Wallpaper / Solid-Color Backdrop Daemon (swaybg)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" "kikko-theme-init.service" ];
        };
        serviceConfig = {
          ExecStart  = "${swaybgLauncher}";
          Restart    = "on-failure";
          RestartSec = 1;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      waybar = {
        unitConfig = {
          Description = "Kikko Theme-Synced Status & VM Telemetry Bar (waybar)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" "kikko-theme-init.service" ];
        };
        serviceConfig = {
          ExecStart  = "${pkgs.waybar}/bin/waybar -s %h/.local/state/kikko/current/theme/waybar.css";
          ExecReload = "${pkgs.coreutils}/bin/kill -SIGUSR2 $MAINPID";
          Restart    = "on-failure";
          RestartSec = 1;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      fnott = {
        unitConfig = {
          Description = "Kikko Theme-Synced Wayland Notification Daemon (fnott)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" "kikko-theme-init.service" ];
        };
        serviceConfig = {
          ExecStart  = "${pkgs.fnott}/bin/fnott -c %h/.local/state/kikko/current/theme/fnott.ini";
          Restart    = "on-failure";
          RestartSec = 1;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      hypridle = {
        unitConfig = {
          Description = "Kikko Wayland Idle Lock & DPMS Manager (hypridle)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          ExecStart  = "${pkgs.hypridle}/bin/hypridle";
          Restart    = "on-failure";
          RestartSec = 1;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      hyprsunset = {
        unitConfig = {
          Description = "Kikko Warm 4300K Night-Light Filter (hyprsunset)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          ExecStart  = "${pkgs.hyprsunset}/bin/hyprsunset";
          Restart    = "on-failure";
          RestartSec = 1;
        };
      };

      cliphist-text = {
        unitConfig = {
          Description = "Kikko Wayland Text Clipboard History Watcher (RAM tmpfs cliphist)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          UMask      = "0077";
          ExecStart  = "${pkgs.wl-clipboard}/bin/wl-paste --type text --watch ${pkgs.cliphist}/bin/cliphist -db-path %t/cliphist/db store";
          Restart    = "on-failure";
          RestartSec = 2;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      cliphist-image = {
        unitConfig = {
          Description = "Kikko Wayland Image Clipboard History Watcher (RAM tmpfs cliphist)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          UMask      = "0077";
          ExecStart  = "${pkgs.wl-clipboard}/bin/wl-paste --type image --watch ${pkgs.cliphist}/bin/cliphist -db-path %t/cliphist/db store";
          Restart    = "on-failure";
          RestartSec = 2;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      wob = {
        unitConfig = {
          Description = "Kikko Theme-Synced Wob Audio & Backlight OSD";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" "kikko-theme-init.service" ];
        };
        serviceConfig = {
          StandardInput = "socket";
          ExecStart     = "${pkgs.wob}/bin/wob -c %h/.local/state/kikko/current/theme/wob.ini";
          Restart       = "on-failure";
        };
      };

      kikko-url-broker = {
        unitConfig = {
          Description = "Kikko Mediated Cross-Realm AF_VSOCK URL Broker (kikko-broker)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          ExecStart  = "${kikkoCli.kikkoBrokerCli}/bin/kikko-broker daemon";
          KillMode   = "process";
          Restart    = "on-failure";
          RestartSec = 2;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };

      "kikko-vm-sidecar@" = {
        unitConfig = {
          Description = "Kikko Supervised Host Sidecars for VM %i (audio, FIDO2, Wayland, CID-verified waypipe)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          Type       = "simple";
          ExecStart  = "${kikkoCli.kikkoVmSidecarCli}/bin/kikko-vm-sidecar %i";
          UMask      = "0007";
          KillMode   = "control-group";
          Restart    = "on-failure";
          RestartSec = 2;
        };
      };
    } // lib.optionalAttrs (enableInputMethod && hostFcitx5Pkg != null) {
      fcitx5 = {
        unitConfig = {
          Description = "Kikko Wayland Multilingual Input Method Daemon (fcitx5)";
          PartOf      = [ "kikko-hyprland-session.target" ];
          After       = [ "kikko-hyprland-session.target" ];
        };
        serviceConfig = {
          ExecStart  = "${hostFcitx5Pkg}/bin/fcitx5 --replace";
          Restart    = "on-failure";
          RestartSec = 2;
        };
        wantedBy = [ "kikko-hyprland-session.target" ];
      };
    };
  };

  /**
    Construct the role-separated `hjem.users.<name>` module configuration using
    Hjem's structured `xdg.{config,data,cache,mime-apps}` and `systemd` submodules
    for either the Host (`isHost = true`: Vim + shells + CLI + optional Hyprland
    Wayland desktop & user services when `isDesktopUser = true`) or a Guest VM
    (`isHost = false`: AOT-compiled `nfnl` Neovim + Steel Helix + Vim + shells + Ante/Herdr/kwt).

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  mkHjemUserConfig =
    { isHost ? false
    , isDesktopUser ? isHost
    , isMinimalHost ? false
    , isAppVm ? false
    , pkgsSet ? pkgs
    , profileTag ? (if isHost then "host" else "guest")
    , nvimPluginPack ? null
    , mkCompiledNvimConfig ? null
    , vmLanguages ? languages
    , vmLsp ? lsp
    , vmHelix ? helix
    , vmGui ? gui
    , vmCross ? cross
    , vmGitPager ? null
    }:
    let
      isSlimUser = isMinimalHost || isAppVm;
      renderedDotfiles = mkRenderedDotfilesDir {
        inherit isHost pkgsSet profileTag vmLanguages vmLsp vmHelix vmGui vmCross;
        vmGitPager     = if isSlimUser then "less" else vmGitPager;
        pluginPackPath = if nvimPluginPack != null then "${nvimPluginPack}" else "";
      };
      compiledNvimConfig =
        if !isHost && mkCompiledNvimConfig != null then
          mkCompiledNvimConfig { inherit renderedDotfiles profileTag; }
        else
          null;
      effectiveDesktop = isHost && isDesktopUser && !isMinimalHost;
    in
    {
      enable = true;
      files  = {};
      xdg = {
        config.files =
          {
            "vim/vimrc".source                = "${renderedDotfiles}/vim/vimrc";
            "vim/colors/preto.vim".source     = "${renderedDotfiles}/vim/colors/preto.vim";
            "tmux/tmux.conf".source           = "${renderedDotfiles}/tmux/tmux.conf";
            "bash/bashrc".source              = "${renderedDotfiles}/bash/bashrc";
            "bash/aliases.sh".source          = "${renderedDotfiles}/bash/aliases.sh";
            "readline/inputrc".source         = "${renderedDotfiles}/readline/inputrc";
            "git/config".source               = "${renderedDotfiles}/git/config";
          }
          // (lib.optionalAttrs (!isSlimUser) (
            {
              "zellij/config.kdl".source        = "${renderedDotfiles}/zellij/config.kdl";
              "fish/config.fish".source         = "${renderedDotfiles}/fish/config.fish";

              "bat/config".source               = "${renderedDotfiles}/bat/config";
              "bottom/bottom.toml".source       = "${renderedDotfiles}/bottom/bottom.toml";
              "dust/config.toml".source         = "${renderedDotfiles}/dust/config.toml";
              "eza/theme.yml".source            = "${renderedDotfiles}/eza/theme.yml";
              "fd/ignore".source                = "${renderedDotfiles}/fd/ignore";
              "fzf/fzfrc".source                = "${renderedDotfiles}/fzf/fzfrc";
              "glow/glow.yml".source            = "${renderedDotfiles}/glow/glow.yml";
              "glow/preto.json".source          = "${renderedDotfiles}/glow/preto.json";
              "procs/config.toml".source        = "${renderedDotfiles}/procs/config.toml";
              "ripgrep/ripgreprc".source        = "${renderedDotfiles}/ripgrep/ripgreprc";
              "tealdeer/config.toml".source     = "${renderedDotfiles}/tealdeer/config.toml";
              "wget/wgetrc".source              = "${renderedDotfiles}/wget/wgetrc";
            }
            // lib.optionalAttrs (!isHost || builtins.elem "nushell" hostExtraShells) {
              "nushell/env.nu".source           = "${renderedDotfiles}/nushell/env.nu";
              "nushell/config.nu".source        = "${renderedDotfiles}/nushell/config.nu";
            }
            // lib.optionalAttrs (!isHost || builtins.elem "elvish" hostExtraShells) {
              "elvish/rc.elv".source            = "${renderedDotfiles}/elvish/rc.elv";
            }
          ))
          // (lib.optionalAttrs (!isHost && !isAppVm) (
            {
              "zellij/layouts/ante-kwt.kdl".source      = "${renderedDotfiles}/zellij/layouts/ante-kwt.kdl";
              "ante/settings.json".source               = "${renderedDotfiles}/ante/settings.json";
              "herdr/config.toml".source                = "${renderedDotfiles}/herdr/config.toml";
              "herdr/agent-detection/ante.toml".source  = "${renderedDotfiles}/herdr/agents/ante.toml";
              "kwt/config.toml".source                  = "${renderedDotfiles}/kwt/config.toml";
            }
            // lib.optionalAttrs (compiledNvimConfig != null) {
              "nvim".source = compiledNvimConfig;
            }
          ))
          // (lib.optionalAttrs (!isHost && !isAppVm && (vmHelix.enable or false)) {
            "helix/config.toml".source       = "${renderedDotfiles}/helix/config.toml";
            "helix/languages.toml".source    = "${renderedDotfiles}/helix/languages.toml";
            "helix/helix.scm".source         = "${renderedDotfiles}/helix/helix.scm";
            "helix/init.scm".source          = "${renderedDotfiles}/helix/init.scm";
            "helix/themes/preto.toml".source = "${renderedDotfiles}/helix/themes/preto.toml";
          })
          // (lib.optionalAttrs effectiveDesktop {
            "hypr/hyprland.lua".source    = "${renderedDotfiles}/hypr/hyprland.lua";
            "hypr/hyprlock.conf".source   = "${renderedDotfiles}/hypr/hyprlock.conf";
            "hypr/hypridle.conf".source   = "${renderedDotfiles}/hypr/hypridle.conf";
            "hypr/hyprsunset.conf".source = "${renderedDotfiles}/hypr/hyprsunset.conf";
            "hypr/xdph.conf".source       = "${renderedDotfiles}/hypr/xdph.conf";
            "waybar/config.jsonc".source  = "${renderedDotfiles}/waybar/config.jsonc";
            "waybar/style.css".source     = "${renderedDotfiles}/waybar/style.css";
            "fnott/fnott.ini".source      = "${renderedDotfiles}/fnott/fnott.ini";
            "wob/wob.ini".source          = "${renderedDotfiles}/wob/wob.ini";
            "foot/foot.ini".source        = "${renderedDotfiles}/foot/foot.ini";
            "fuzzel/fuzzel.ini".source    = "${renderedDotfiles}/fuzzel/fuzzel.ini";
            "satty/config.toml".source    = "${renderedDotfiles}/satty/config.toml";
            "imv/config".source           = "${renderedDotfiles}/imv/config";
            "zathura/zathurarc".source    = "${renderedDotfiles}/zathura/zathurarc";
            "user-dirs.dirs".source       = "${renderedDotfiles}/user-dirs.dirs";
            "user-dirs.locale".source     = "${renderedDotfiles}/user-dirs.locale";
          })
          // (lib.optionalAttrs (effectiveDesktop && enableInputMethod) {
            # Suppress `/etc/xdg/autostart/org.fcitx.Fcitx5.desktop` so Hyprland's XDG autostart
            # never races against Hjem's supervised `systemd --user` `fcitx5.service`.
            "autostart/org.fcitx.Fcitx5.desktop".text = ''
              [Desktop Entry]
              Type=Application
              Name=Fcitx 5
              Hidden=true
            '';
          });

        data.files = lib.optionalAttrs (!isHost && nvimPluginPack != null) {
          "nvim/nix-plugins".source = nvimPluginPack;
        };

        cache.files = lib.optionalAttrs (!isSlimUser) {
          "tealdeer/pages".source      = "${tealdeerOfflineCache}/pages";
          "tealdeer/tldr-pages".source = "${tealdeerOfflineCache}/pages";
        };
      } // lib.optionalAttrs effectiveDesktop {
        mime-apps.default-applications = {
          "application/pdf" = [ "org.pwmt.zathura.desktop" ];
          "image/png"       = [ "imv.desktop" ];
          "image/jpeg"      = [ "imv.desktop" ];
          "image/gif"       = [ "imv.desktop" ];
          "image/webp"      = [ "imv.desktop" ];
          "image/svg+xml"   = [ "imv.desktop" ];
        };
      };
    } // lib.optionalAttrs effectiveDesktop {
      systemd = hostDesktopUserSystemd;
    };
in
{
  inherit
    swaybgLauncher
    commonMonochromeCliEnv
    commonUserXdgTmpfilesRules
    hostDesktopUserSystemd
    mkHjemUserConfig;
}
