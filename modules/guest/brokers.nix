# modules/guest/brokers.nix
# =============================================================================
# Kikko Guest Wayland/Wine GUI Forwarding, Mediated Peripherals & Domain Daemons
# =============================================================================
/**
  Defines Kikko's Guest-side Wayland (`waypipe 0.11.0` `2:$PORT` server and
  `wayland-proxy-virtwl` with static build-time flags), Wine Wayland/DXVK
  (`wine-gui`, `wine-install`), headless screenshot (`gui-headless-shot`),
  cross-realm `AF_VSOCK` URL/clipboard/audio/CTAPHID bridges, unified transient
  hostname service (`kikko-guest-hostname`), and VM-isolated domain daemons.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ basePkgs
, lib
, vmLib
, devUser
, vmRangeLabel
}:

let
  /**
    Select the preferred WoW64 Wine Wayland derivation from a given `pkgsSet`.

    # Type

    ```nix
    AttrSet -> Package
    ```
  */
  mkGuestWinePkg = pkgsSet:
    pkgsSet.wineWow64Packages.waylandFull
    or pkgsSet.wineWow64Packages.staging
    or pkgsSet.wineWow64Packages.full
    or pkgsSet.wine64;

  /**
    Preferred WoW64 Wine Wayland package derivation (`wineWow64Packages.waylandFull`,
    falling back across `staging`, `full`, and `wine64`) installed in Guest VMs
    when `gui.windows.enable = true`.

    # Type

    ```nix
    Package
    ```
  */
  guestWinePkg = mkGuestWinePkg basePkgs;

  /**
    Headless Wayland/XWayland GUI screenshot capture utility (`gui-headless-shot`)
    running `cage` (`WLR_BACKENDS=headless`) + `grim` inside Guest VMs.

    # Type

    ```nix
    Derivation
    ```
  */
  guiHeadlessShotCli = basePkgs.writeShellScriptBin "gui-headless-shot" ''
    set -euo pipefail
    if [ "$#" -lt 2 ]; then
      echo "Usage: gui-headless-shot <output.png> <command> [args...]" >&2
      echo "Runs <command> inside an isolated headless Wayland+XWayland compositor (cage) and captures <output.png> via grim." >&2
      exit 1
    fi
    OUT_PNG="$(realpath -m "$1")"
    shift
    DELAY="''${GUI_SHOT_DELAY:-2}"
    export WLR_BACKENDS=headless
    export WLR_LIBINPUT_NO_DEVICES=1
    export WLR_RENDERER=pixman
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/tmp/kikko-gui-runtime-$$}"
    mkdir -p "$XDG_RUNTIME_DIR"
    chmod 0700 "$XDG_RUNTIME_DIR"
    INNER_SCRIPT=$(mktemp /tmp/gui-shot-XXXXXX.sh)
    cat > "$INNER_SCRIPT" <<EOF
    #!/usr/bin/env bash
    "\$@" &
    APP_PID=\$!
    sleep "$DELAY"
    ${basePkgs.grim}/bin/grim "$OUT_PNG"
    kill "\$APP_PID" 2>/dev/null || true
    EOF
    chmod +x "$INNER_SCRIPT"
    ${basePkgs.cage}/bin/cage -d -- "$INNER_SCRIPT" "$@"
    rm -f "$INNER_SCRIPT"
    echo "Saved headless GUI screenshot to $OUT_PNG"
  '';

  /**
    Construct per-VM Guest GUI wrappers, mediated peripheral brokers, and systemd
    units against `pkgs` and `vmSpec` with static CLI flags (zero `--help` probing).

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  mkGuestBrokersAndGui =
    { pkgs
    , vmSpec
    , guestWinePkg
    , guestExtraPackages
    , gui
    , cross
    , domains
    , remoteDomains
    , isCrosvmGpu
    , isAppVm
    , appCommand
    , enableGuestAudio
    , enableGuestFido2
    , enableGuestOpenUrls
    , enableGuestClipboard
    }:
    let
      enableGuiForwarding   = gui.enable or (cross.guiForwarding or true);
      enableGuiX11Bridge    = enableGuiForwarding && (gui.x11Bridge or true);
      enableGuiHeadlessShot = gui.headlessShot or true;
      enableGuestWine       = (gui.windows.enable or false) || (cross.enable && cross.targets.mingw && (cross.wine or false));
      enableGuestWineDxvk   = enableGuestWine && (gui.windows.dxvk or true);
      enableGuestWineBinfmt = enableGuestWine && (gui.windows.binfmt or true);
      enableGuestCage       = enableGuiX11Bridge || enableGuiHeadlessShot || enableGuestWine;

      hasLocalBrowser =
        (vmSpec.name or "") == "app-firefox"
        || builtins.any (p: (p.pname or p.name or "") == "firefox") guestExtraPackages;

      guiRunCli = pkgs.writeShellScriptBin "gui-run" ''
        set -euo pipefail
        USE_X11=0
        if [ "''${1:-}" = "--x11" ]; then
          USE_X11=1
          shift
        fi
        if [ "$#" -eq 0 ]; then
          echo "Usage: gui-run [--x11] <command> [args...]" >&2
          echo "Forwards a Guest Wayland (or --x11 via cage/Xwayland) window to the Host Hyprland desktop." >&2
          ${if isCrosvmGpu then ''
            echo "Running in GPU-accelerated virtio-gpu cross-domain mode (/run/kikko-wayland/wayland-0)." >&2
          '' else ''
            echo "Ensure 'vmgui [${vmRangeLabel}]' is running on the Host first." >&2
          ''}
          exit 1
        fi
        ${if isCrosvmGpu then ''
          export XDG_RUNTIME_DIR="/run/kikko-wayland"
          export WAYLAND_DISPLAY="wayland-0"
          if [ "$USE_X11" -eq 1 ]; then
            ${if enableGuestCage then ''
              exec ${pkgs.cage}/bin/cage -d -- "$@"
            '' else ''
              echo "Error: X11 GUI bridge is disabled. Set gui.x11Bridge = true in kikko.nix." >&2
              exit 1
            ''}
          else
            exec "$@"
          fi
        '' else ''
          PORT="$(${pkgs.gnused}/bin/sed -n 's/.*kikko\.vsock_port=\([0-9][0-9]*\).*/\1/p' /proc/cmdline 2>/dev/null || true)"
          PORT="''${PORT:-10000}"
          WAYLAND_DIR="/run/kikko-wayland"
          if [ ! -d "$WAYLAND_DIR" ] || [ ! -w "$WAYLAND_DIR" ]; then
            WAYLAND_DIR="''${XDG_RUNTIME_DIR:-/tmp}/kikko-wayland-''$(id -u)"
            mkdir -p "$WAYLAND_DIR"
            chmod 0700 "$WAYLAND_DIR" 2>/dev/null || true
          fi
          export XDG_RUNTIME_DIR="$WAYLAND_DIR"
          export WAYLAND_DISPLAY="wayland-0"
          (
            ${pkgs.util-linux}/bin/flock -x 9
            WP_PID=""
            [ -r "''${WAYLAND_DIR}/.waypipe.pid" ] && WP_PID="$(${pkgs.coreutils}/bin/cat "''${WAYLAND_DIR}/.waypipe.pid" 2>/dev/null || true)"
            if [ ! -S "''${WAYLAND_DIR}/wayland-0" ] || [ -z "$WP_PID" ] || ! kill -0 "$WP_PID" 2>/dev/null; then
              rm -f "''${WAYLAND_DIR}/wayland-0" "''${WAYLAND_DIR}/.waypipe.pid"
              (
                exec 9>&-
                exec ${pkgs.util-linux}/bin/setsid ${pkgs.waypipe}/bin/waypipe --vsock -s "2:''${PORT}" --display wayland-0 server -- ${pkgs.coreutils}/bin/sleep infinity </dev/null >/dev/null 2>&1
              ) &
              printf '%s\n' "$!" > "''${WAYLAND_DIR}/.waypipe.pid"
              for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
                [ -S "''${WAYLAND_DIR}/wayland-0" ] && break
                ${pkgs.coreutils}/bin/sleep 0.05
              done
            fi
          ) 9>"''${WAYLAND_DIR}/.waypipe.lock"
          if [ "$USE_X11" -eq 1 ]; then
            ${if enableGuestCage then ''
              exec ${pkgs.cage}/bin/cage -d -- "$@"
            '' else ''
              echo "Error: X11 GUI bridge is disabled. Set gui.x11Bridge = true in kikko.nix." >&2
              exit 1
            ''}
          else
            exec "$@"
          fi
        ''}
      '';

      guestBrokerEtcEntries = {
        "kikko/guest-broker.json" = {
          mode = "0644";
          text = builtins.toJSON {
            schemaVersion    = 1;
            inherit devUser isAppVm isCrosvmGpu appCommand;
            vmName           = vmSpec.name or "sandbox";
            brokerVsockPort       = vmLib.brokerVsockPort;
            defaultClipPort       = vmSpec.clipboardVsockPort or 8200;
            defaultVsockPort      = vmSpec.vsockPort or 6000;
            defaultAudioPort      = vmSpec.audioVsockPort or 6200;
            defaultDevPreviewPort = vmSpec.devPreviewVsockPort or 9200;
            devPreviewPorts       = vmSpec.network.devPreviewPorts or [];
            enableClipboard       = enableGuestClipboard;
            bins = {
              wlCopy  = "${pkgs.wl-clipboard}/bin/wl-copy";
              wlPaste = "${pkgs.wl-clipboard}/bin/wl-paste";
              waypipe = "${pkgs.waypipe}/bin/waypipe";
              sleep   = "${pkgs.coreutils}/bin/sleep";
              sh      = "${pkgs.bash}/bin/bash";
            };
          } + "\n";
        };
      };

      kikkoOpenCli = pkgs.runCommand "kikko-open" {} ''
        mkdir -p "$out/bin"
        ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-guest-ipc" "$out/bin/kikko-open"
      '';

      xdgOpenShimCli = pkgs.runCommand "xdg-open" {} ''
        mkdir -p "$out/bin"
        ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-guest-ipc" "$out/bin/xdg-open"
      '';

      kikkoGuestClipCli = pkgs.runCommand "kikko-clip" {} ''
        mkdir -p "$out/bin"
        ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-guest-ipc" "$out/bin/kikko-clip"
      '';

      kikkoFido2GuestDaemon = "${pkgs.kikko-ipc-helpers}/bin/kikko-fido2-guest";

      wineGuiCli = pkgs.writeShellScriptBin "wine-gui" ''
        set -euo pipefail
        MODE="wayland"
        if [ "''${1:-}" = "--x11" ]; then
          MODE="x11"
          shift
        elif [ "''${1:-}" = "--headless-shot" ]; then
          MODE="shot"
          OUT_PNG="''${2:-}"
          if [ -z "$OUT_PNG" ]; then
            echo "Usage: wine-gui --headless-shot <output.png> <app.exe> [args...]" >&2
            exit 1
          fi
          shift 2
        fi
        if [ "$#" -eq 0 ]; then
          echo "Usage: wine-gui [--x11 | --headless-shot <out.png>] <app.exe> [args...]" >&2
          exit 1
        fi
        export WINEDEBUG="''${WINEDEBUG:--all}"
        export WINEDLLOVERRIDES="''${WINEDLLOVERRIDES:-mscoree,mshtml=}"
        if [ "$MODE" = "wayland" ]; then
          ${guestWinePkg}/bin/wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /d wayland /f >/dev/null 2>&1 || true
          exec ${guiRunCli}/bin/gui-run ${guestWinePkg}/bin/wine "$@"
        elif [ "$MODE" = "x11" ]; then
          ${guestWinePkg}/bin/wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /d x11 /f >/dev/null 2>&1 || true
          exec ${guiRunCli}/bin/gui-run --x11 ${guestWinePkg}/bin/wine "$@"
        else
          ${guestWinePkg}/bin/wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /d x11 /f >/dev/null 2>&1 || true
          exec ${guiHeadlessShotCli}/bin/gui-headless-shot "$OUT_PNG" ${guestWinePkg}/bin/wine "$@"
        fi
      '';

      wineInstallCli = pkgs.writeShellScriptBin "wine-install" ''
        set -euo pipefail
        export WINEDEBUG="''${WINEDEBUG:--all}"
        export WINEDLLOVERRIDES="''${WINEDLLOVERRIDES:-mscoree,mshtml=}"
        WINE_PREFIX_DIR="''${WINEPREFIX:-$HOME/.wine}"
        VM_ID="$(${pkgs.gnused}/bin/sed -n 's/.*kikko\.vm_id=\([A-Za-z0-9._-]*\).*/\1/p' /proc/cmdline 2>/dev/null || true)"
        VM_ID="''${VM_ID:-${vmSpec.name or "wine-app"}}"

        prep_prefix() {
          local with_dotnet="''${1:-0}"
          echo "[wine-install] Initializing Wine Wayland prefix ($WINE_PREFIX_DIR) & ClearType font smoothing..."
          ${guestWinePkg}/bin/wineboot --init
          ${guestWinePkg}/bin/wineserver --wait || true
          ${guestWinePkg}/bin/wine reg add "HKCU\\Control Panel\\Desktop" /v FontSmoothing /t REG_SZ /d 2 /f >/dev/null 2>&1 || true
          ${guestWinePkg}/bin/wine reg add "HKCU\\Control Panel\\Desktop" /v FontSmoothingType /t REG_DWORD /d 2 /f >/dev/null 2>&1 || true
          ${guestWinePkg}/bin/wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /t REG_SZ /d "wayland,x11" /f >/dev/null 2>&1 || true
          if [ -f "$WINE_PREFIX_DIR/system.reg" ]; then
            ${lib.optionalString enableGuestWineDxvk ''
              if [ -x "${pkgs.dxvk}/bin/setup_dxvk.sh" ]; then
                WINEPREFIX="$WINE_PREFIX_DIR" PATH="${guestWinePkg}/bin:$PATH" \
                  "${pkgs.dxvk}/bin/setup_dxvk.sh" install --symlink --with-d3d10 -p "$WINE_PREFIX_DIR" >/dev/null 2>&1 || true
                ${guestWinePkg}/bin/wineserver --wait || true
              fi
            ''}
            mkdir -p "$WINE_PREFIX_DIR/drive_c/windows/Fonts"
            for fdir in "/usr/local/share/fonts" "$HOME/.local/share/fonts"; do
              if [ -d "$fdir" ]; then
                ${pkgs.findutils}/bin/find "$fdir" -type f \( -iname '*.ttf' -o -iname '*.otf' -o -iname '*.ttc' \) \
                  -exec ${pkgs.coreutils}/bin/ln -sf {} "$WINE_PREFIX_DIR/drive_c/windows/Fonts/" \; 2>/dev/null || true
              fi
            done
          fi
          if [ "$with_dotnet" -eq 1 ]; then
            echo "[wine-install] Installing Win32/.NET prerequisites via winetricks (corefonts gdiplus vcrun2022)..."
            ${pkgs.winetricks}/bin/winetricks -q corefonts gdiplus vcrun2022
            ${guestWinePkg}/bin/wineserver --wait || true
          fi
          echo "[wine-install] Wine prefix ready."
        }

        list_installed_exes() {
          [ -d "$WINE_PREFIX_DIR/drive_c" ] || return 0
          ${pkgs.findutils}/bin/find \
            "$WINE_PREFIX_DIR/drive_c/Program Files" \
            "$WINE_PREFIX_DIR/drive_c/Program Files (x86)" \
            "$WINE_PREFIX_DIR/drive_c/users" \
            -maxdepth 5 -type f -iname '*.exe' \
            ! -iname 'unins*.exe' ! -iname '*uninstall*.exe' ! -iname '*crash*.exe' ! -iname '*updater*.exe' \
            ! -ipath '*/Windows/*' ! -ipath '*/Common Files/*' ! -ipath '*/Internet Explorer/*' ! -ipath '*/Windows NT/*' \
            2>/dev/null | ${pkgs.coreutils}/bin/sort -u
        }

        CMD="''${1:-help}"
        case "$CMD" in
          prep|init)
            WITH_DOTNET=0
            if [ "''${2:-}" = "--dotnet" ] || [ "''${2:-}" = "--winetricks" ]; then
              WITH_DOTNET=1
            fi
            prep_prefix "$WITH_DOTNET"
            ;;
          apps|list)
            list_installed_exes
            ;;
          run|launch)
            shift || true
            if [ "$#" -ge 1 ]; then
              exec ${wineGuiCli}/bin/wine-gui "$@"
            fi
            SEL="$(list_installed_exes | ${pkgs.fzf}/bin/fzf --color=bw --prompt="WINE APP // " --height=45% --reverse || true)"
            [ -n "$SEL" ] || exit 0
            exec ${wineGuiCli}/bin/wine-gui "$SEL"
            ;;
          -h|--help|help)
            cat <<EOF
Usage:
  wine-install prep [--dotnet]             Initialize ~/.wine, ClearType, synced fonts (+ optional winetricks corefonts/gdiplus/vcrun2022)
  wine-install <Setup.exe|App.msi> [...]   Run a Windows .exe/.msi installer over wine-gui ('vmgui $VM_ID' on Host)
  wine-install apps                        List installed third-party .exe binaries in ~/.wine
  wine-install run [app.exe]               Pick & launch an installed Windows app via fzf + wine-gui

Live zero-downtime CoW checkpoint (run on Host so you never re-run the installer):
  ai-vm-ctl checkpoint $VM_ID activated
EOF
            ;;
          *)
            INSTALLER="$1"
            shift || true
            if [ ! -f "$INSTALLER" ]; then
              echo "wine-install: installer file not found: $INSTALLER" >&2
              exit 1
            fi
            [ -f "$WINE_PREFIX_DIR/system.reg" ] || prep_prefix 0
            echo "[wine-install] Ensure 'vmgui $VM_ID' is listening on the Host, then complete setup in the forwarded window..."
            case "$INSTALLER" in
              *.msi|*.MSI)
                ${wineGuiCli}/bin/wine-gui msiexec /i "$INSTALLER" "$@"
                ;;
              *)
                ${wineGuiCli}/bin/wine-gui "$INSTALLER" "$@"
                ;;
            esac
            echo "[wine-install] Waiting for background Wine setup services to settle..."
            ${guestWinePkg}/bin/wineserver --wait || true
            echo ""
            echo "[wine-install] Installed applications in $WINE_PREFIX_DIR:"
            list_installed_exes | ${pkgs.gnused}/bin/sed 's/^/  wine-gui "/; s/$/"/'
            echo ""
            echo "[wine-install] Once license activation is complete, live-checkpoint this VM on the Host:"
            echo "  ai-vm-ctl checkpoint $VM_ID activated"
            ;;
        esac
      '';

      guestGuiAndBrokerPackages =
        lib.optionals enableGuiForwarding (
          [
            pkgs.waypipe
            guiRunCli
          ]
          ++ lib.optionals isCrosvmGpu [
            pkgs.wayland-proxy-virtwl
            pkgs.mesa
            pkgs.vulkan-loader
          ]
        )
        ++ lib.optionals enableGuestAudio [
          pkgs.pulseaudio
        ]
        ++ lib.optionals enableGuestFido2 [
          pkgs.libfido2
        ]
        ++ lib.optionals enableGuestOpenUrls (
          [
            kikkoOpenCli
          ]
          ++ lib.optional (!hasLocalBrowser) xdgOpenShimCli
        )
        ++ lib.optionals enableGuestClipboard [
          kikkoGuestClipCli
          pkgs.wl-clipboard
        ]
        ++ lib.optionals enableGuestCage [
          pkgs.cage
          pkgs.xwayland
        ]
        ++ lib.optionals (enableGuiHeadlessShot || enableGuestWine) [
          pkgs.grim
          guiHeadlessShotCli
        ]
        ++ lib.optionals enableGuestWine (
          [
            guestWinePkg
            pkgs.winetricks
            wineInstallCli
            wineGuiCli
          ]
          ++ lib.optionals enableGuestWineDxvk [ pkgs.dxvk pkgs.vkd3d ]
        );

      systemdServices = {
        kikko-virtwl-proxy = lib.mkIf isCrosvmGpu {
          description = "Kikko Guest virtio-gpu Cross-Domain Wayland Proxy (wayland-proxy-virtwl)";
          wantedBy = [ "multi-user.target" ];
          after = [ "systemd-udevd.service" ];
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "users";
            SupplementaryGroups = [ "video" "render" ];
            RuntimeDirectory = "kikko-wayland";
            RuntimeDirectoryMode = "0700";
            Restart = "always";
            RestartSec = 1;
          };
          script = ''
            set -euo pipefail
            export XDG_RUNTIME_DIR="/run/kikko-wayland"
            VM_TAG="$(${pkgs.gnused}/bin/sed -n 's/.*kikko\.vm_id=\([A-Za-z0-9._-]*\).*/\1/p' /proc/cmdline 2>/dev/null || true)"
            VM_TAG="''${VM_TAG:-${vmSpec.name or "app"}}"
            exec ${pkgs.wayland-proxy-virtwl}/bin/wayland-proxy-virtwl \
              --wayland-display=wayland-0 \
              --virtio-gpu \
              --tag="[''${VM_TAG}] "
          '';
        };

        kikko-guest-audio = lib.mkIf enableGuestAudio {
          description = "Kikko Guest Mediated PipeWire-Pulse over AF_VSOCK Bridge (static-PIE Rust, zero socat)";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" ];
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "users";
            RuntimeDirectory = "kikko-audio";
            RuntimeDirectoryMode = "0700";
            NoNewPrivileges = true;
            ExecStart = "${pkgs.kikko-ipc-helpers}/bin/kikko-guest-ipc --mode=audio-proxy";
            Restart = "always";
            RestartSec = 1;
          };
        };

        kikko-guest-dev-preview = lib.mkIf ((vmSpec.network.devPreviewPorts or []) != []) {
          description = "Kikko Guest Opt-In Localhost Dev-Preview TCP->AF_VSOCK Forwarder";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "network.target" ];
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "users";
            NoNewPrivileges = true;
            ExecStart = "${pkgs.kikko-ipc-helpers}/bin/kikko-guest-ipc --mode=dev-preview";
            Restart = "always";
            RestartSec = 1;
          };
        };

        kikko-guest-fido2 = lib.mkIf enableGuestFido2 {
          description = "Kikko Guest Virtual CTAPHID / FIDO2 Security-Key UHID Bridge";
          wantedBy = [ "multi-user.target" ];
          wants = [ "systemd-modules-load.service" ];
          after = [ "systemd-udevd.service" "systemd-modules-load.service" ];
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "fido";
            NoNewPrivileges = true;
            Restart = "always";
            RestartSec = 1;
          };
          script = ''
            set -euo pipefail
            exec ${kikkoFido2GuestDaemon}
          '';
        };

        kikko-guest-hostname = {
          description = "Set Transient Guest Hostname from kikko.vm_id Kernel Parameter";
          wantedBy = [ "multi-user.target" ];
          before = [ "network-pre.target" "kikko-guest-tailscaled.service" "kikko-guest-syncthing.service" ];
          wants = [ "network-pre.target" ];
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            VM_ID="$(${pkgs.gnused}/bin/sed -n 's/.*kikko\.vm_id=\([A-Za-z0-9._-]*\).*/\1/p' /proc/cmdline 2>/dev/null | ${pkgs.gnused}/bin/sed 's/_/-/g; s/^[.-]*//; s/[.-]*$//' | ${pkgs.coreutils}/bin/cut -c1-63 || true)"
            if [ -n "$VM_ID" ] && [ -w /proc/sys/kernel/hostname ]; then
              printf '%s\n' "$VM_ID" > /proc/sys/kernel/hostname || true
              # Keep `/etc/hosts` synchronized with the transient hostname when writable so local
              # tools resolving `$HOSTNAME` without nss_myhostname never stall or fail.
              VM_ID_RE="$(printf '%s' "$VM_ID" | ${pkgs.gnused}/bin/sed 's/[.[\*^$+?(){}|\\]/\\&/g')"
              if [ -w /etc/hosts ] && ! ${pkgs.gnugrep}/bin/grep -Eq "[[:space:]]''${VM_ID_RE}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
                printf '127.0.0.1 %s\n' "$VM_ID" >> /etc/hosts || true
              fi
            fi
          '';
        };

        kikko-guest-clip = lib.mkIf (!isAppVm || enableGuestClipboard || (isAppVm && appCommand != "")) {
          description = "Kikko Guest Control, Resize, Sync & Explicit Clipboard AF_VSOCK Endpoint";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" ];
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "users";
            RuntimeDirectory =
              if (enableGuiForwarding && !isCrosvmGpu) then [ "kikko-clip" "kikko-wayland" ] else "kikko-clip";
            RuntimeDirectoryMode = "0700";
            RuntimeDirectoryPreserve = "yes";
            NoNewPrivileges = true;
            LimitMEMLOCK = "64M";
            ExecStart = "${pkgs.kikko-ipc-helpers}/bin/kikko-guest-ipc --mode=clip-daemon";
            Restart = "always";
            RestartSec = 1;
          } // lib.optionalAttrs enableGuiForwarding {
            Environment = [
              "NIXOS_OZONE_WL=1"
              "ELECTRON_OZONE_PLATFORM_HINT=wayland"
              "MOZ_ENABLE_WAYLAND=1"
              "QT_QPA_PLATFORM=wayland;xcb"
              "SDL_VIDEODRIVER=wayland"
            ];
          };
        };

        kikko-guest-tailscaled = lib.mkIf (remoteDomains.tailscale or false) {
          description = "Kikko Guest Userspace-Networking Tailscale Mesh Daemon";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "network.target" ];
          serviceConfig = {
            Type = "simple";
            User = "tailscaled";
            Group = "tailscaled";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            PrivateTmp = true;
            StateDirectory = "tailscale";
            StateDirectoryMode = "0700";
            RuntimeDirectory = "tailscale";
            RuntimeDirectoryMode = "0755";
            Restart = "always";
            RestartSec = 2;
          };
          script = ''
            set -euo pipefail
            exec ${pkgs.tailscale}/bin/tailscaled \
              --tun=userspace-networking \
              --socks5-server=127.0.0.1:1055 \
              --outbound-http-proxy-listen=127.0.0.1:1055 \
              --statedir=/var/lib/tailscale \
              --socket=/run/tailscale/tailscaled.sock
          '';
        };

        kikko-guest-syncthing = lib.mkIf (remoteDomains.syncthing or false) {
          description = "Kikko Guest Continuous P2P Syncthing Daemon";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "network.target" ];
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "users";
            NoNewPrivileges = true;
            Restart = "on-failure";
            RestartSec = 2;
          };
          script = ''
            set -euo pipefail
            ST_DIR="/home/${devUser}/.local/state/syncthing"
            mkdir -p "$ST_DIR"
            GUI_ADDR="127.0.0.1:8384"
            if ${pkgs.gnugrep}/bin/grep -Eq '(^| )kikko\.fwd_tcp=([0-9]+,)*8384(,[0-9]+)*( |$)' /proc/cmdline 2>/dev/null; then
              GUI_ADDR="0.0.0.0:8384"
            fi
            exec ${pkgs.syncthing}/bin/syncthing serve \
              --no-browser \
              --no-restart \
              --gui-address="$GUI_ADDR" \
              --home="$ST_DIR"
          '';
        };

        kikko-guest-ollama = lib.mkIf (domains.ai or false) {
          description = "Kikko Guest Local LLM Inference Server (Ollama on 127.0.0.1:11434)";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "network.target" ];
          environment = {
            OLLAMA_HOST = "127.0.0.1:11434";
            OLLAMA_MODELS = "/home/${devUser}/.local/share/ollama/models";
          };
          serviceConfig = {
            Type = "simple";
            User = devUser;
            Group = "users";
            NoNewPrivileges = true;
            Restart = "on-failure";
            RestartSec = 2;
          };
          script = ''
            set -euo pipefail
            mkdir -p "/home/${devUser}/.local/share/ollama/models"
            exec ${pkgs.ollama}/bin/ollama serve
          '';
        };

        kikko-guest-wine-init = lib.mkIf enableGuestWine {
          description = "Kikko Guest Wine Wayland Prefix & ClearType Initializer";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "kikko-vm-boot-hook.service" ];
          before = [ "kikko-vm-user-hook.service" ];
          path = [ "/run/current-system/sw" ];
          serviceConfig = {
            Type = "oneshot";
            User = devUser;
            Group = "users";
            WorkingDirectory = "/home/${devUser}";
            RemainAfterExit = true;
          };
          script = ''
            if [ ! -f "$HOME/.wine/system.reg" ]; then
              ${wineInstallCli}/bin/wine-install prep >/dev/null 2>&1 || true
            fi
          '';
        };

        kikko-vm-boot-hook = lib.mkIf ((vmSpec.bootScript or "") != "") {
          description = "Kikko Per-VM Root Boot Provisioning Hook";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "network.target" ];
          path = [ "/run/current-system/sw" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = vmSpec.bootScript;
        };

        kikko-vm-user-hook = lib.mkIf ((vmSpec.userInitScript or "") != "") {
          description = "Kikko Per-VM Developer User Provisioning Hook";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" "kikko-vm-boot-hook.service" ];
          path = [ "/run/current-system/sw" ];
          serviceConfig = {
            Type = "oneshot";
            User = devUser;
            Group = "users";
            WorkingDirectory = "/home/${devUser}";
            RemainAfterExit = true;
          };
          script = vmSpec.userInitScript;
        };
      };
    in
    {
      inherit
        enableGuiForwarding
        enableGuiX11Bridge
        enableGuiHeadlessShot
        enableGuestWine
        enableGuestWineDxvk
        enableGuestWineBinfmt
        enableGuestCage
        hasLocalBrowser
        guiRunCli
        kikkoOpenCli
        xdgOpenShimCli
        kikkoGuestClipCli
        wineGuiCli
        wineInstallCli
        guestBrokerEtcEntries
        guestGuiAndBrokerPackages
        systemdServices;
    };
in
{
  inherit
    mkGuestWinePkg
    guestWinePkg
    guiHeadlessShotCli
    mkGuestBrokersAndGui;
}
