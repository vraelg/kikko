# lib/templates.nix
# =============================================================================
# Kikko Vendored & Reusable VM Templates (`vmLib.templates.<name>`)
# =============================================================================
# Corollary to Void Linux's `common/` shared build helpers: houses reusable
# `vmTemplate` dictionaries (`extraPackages`, `provision`, `userInitScript`,
# `bootScript`) that can be imported into `./guests/<name>/default.nix` or
# applied in `kikko.nix` (`(guests.systems vmLib.templates.fhsWorkdirs [ "alpha" "bravo" ])`).
# =============================================================================

/**
  Constructs Kikko's built-in library of reusable `vmTemplate` provisioning overlays (`vmLib.templates`).

  # Type

  ```nix
  templatesModule :: { engine :: AttrSet } -> AttrSet
  ```

  # Inputs

  `engine`
  : Evaluated `./lib/engine.nix` attribute set providing `install*` directive builders.
*/
{ engine }:

let
  inherit (engine) installDir;
in
{
  /**
    No-op empty `vmTemplate` dictionary (the default value of `kikkoVars.vmTemplate`).

    # Type

    ```nix
    empty :: AttrSet
    ```

    # Examples

    ```nix
    guests.sandbox vmLib.templates.empty
    ```
  */
  empty = {};

  /**
    Reusable `vmTemplate` overlay pre-creating `/var/cache/kikko` (`0750`) and `/usr/local/src` (`0775`) owned by `dev:users`.

    # Type

    ```nix
    fhsWorkdirs :: AttrSet
    ```

    # Examples

    ```nix
    vms.sys = guests.systems vmLib.templates.fhsWorkdirs [ "alpha" "bravo" ];
    ```
  */
  fhsWorkdirs = {
    provision = [
      (installDir "/var/cache/kikko" { mode = 750; user = "dev"; group = "users"; })
      (installDir "/usr/local/src"   { mode = 775; user = "dev"; group = "users"; })
    ];
  };

  /**
    Reusable `vmTemplate` overlay that syncs `./rootfs`, pre-initializes `~/.wine` headlessly on first boot, enables ClearType and Wine's native Wayland graphics driver, and symlinks `/usr/local/share/fonts` and `~/.local/share/fonts` into `C:\windows\Fonts`.

    # Type

    ```nix
    winePrewarm :: AttrSet
    ```

    # Examples

    ```nix
    vms.win = guests.windows-dev vmLib.templates.winePrewarm;
    ```
  */
  winePrewarm = {
    rootfs = true;
    userInitScript = ''
      if command -v wineboot >/dev/null 2>&1 && command -v wine >/dev/null 2>&1; then
        export DISPLAY=""
        export WAYLAND_DISPLAY=""
        export WINEDEBUG=-all
        export WINEDLLOVERRIDES="mscoree,mshtml="
        if [ ! -d "$HOME/.wine/drive_c" ]; then
          wineboot --init
          wineserver --wait
          wine reg add "HKCU\\Control Panel\\Desktop" /v FontSmoothing /t REG_SZ /d 2 /f
          wine reg add "HKCU\\Control Panel\\Desktop" /v FontSmoothingType /t REG_DWORD /d 2 /f
          wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /t REG_SZ /d "wayland,x11" /f
          wineserver --wait
        fi
        mkdir -p "$HOME/.wine/drive_c/windows/Fonts"
        for fdir in "/usr/local/share/fonts" "$HOME/.local/share/fonts"; do
          if [ -d "$fdir" ]; then
            find -L "$fdir" -type f \( -iname '*.ttf' -o -iname '*.otf' -o -iname '*.ttc' \) \
              -exec ln -sf {} "$HOME/.wine/drive_c/windows/Fonts/" \;
          fi
        done
      fi
    '';
  };
}
