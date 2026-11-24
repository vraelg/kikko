# pkgs/dev-tools.nix
# =============================================================================
# Upstream Developer CLI & LSP Overlays (`clj-pulse`, `comview`, `zigdoc`)
# =============================================================================
/**
  Constructs Kikko's pinned upstream release derivations not yet present in
  `nixos-26.05`: `clj-pulse` (`abogoyavlensky/clj-pulse` fast Rust Clojure &
  `let-go` LSP), `comview` (`rockorager/comview` interactive terminal diff
  viewer & Git pager), and `zigdoc` (`rockorager/zigdoc` CLI Zig stdlib/module
  documentation browser).

  Every attribute defers cleanly to `prev.<name>` if a newer Nixpkgs channel
  already packages it, and exposes `passthru.extraFodSrcs` so `install-iso-offline`
  bakes its fixed-output release archive automatically.

  # Type

  ```nix
  {} -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Context attribute set (reserved for future overlay parameters).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ ... }:
final: prev:
let
  hasPkg = set: attr:
    builtins.isAttrs set && (set ? ${attr}) && (builtins.tryEval set.${attr}).success;

  cljPulseVersion = "0.5.7";
  cljPulseSrc = final.fetchurl {
    url = "https://github.com/abogoyavlensky/clj-pulse/releases/download/v${cljPulseVersion}/clj-pulse-x86_64-unknown-linux-gnu.tar.gz";
    hash = "sha256-x1ywv1gXwZpDlOdGFtDnklGIhH3aJwZ/tC8bO+IVZR0=";
  };

  comviewVersion = "0.2.0";
  comviewSrc = final.fetchurl {
    url = "https://github.com/rockorager/comview/releases/download/v${comviewVersion}/comview_${comviewVersion}_linux_amd64.tar.gz";
    hash = "sha256-ky+sIUYfyctFQfMeVXt0y5WEtIkdpqFpOqbJTzamFKk=";
  };

  zigdocVersion = "0.5.1";
  zigdocSrc = final.fetchurl {
    url = "https://github.com/rockorager/zigdoc/releases/download/v${zigdocVersion}/zigdoc-v${zigdocVersion}-linux-x64.tar.gz";
    hash = "sha256-W/Na0dvWDuDqpu24O475UHlrM0iHmx8d89Bxn/ydDfI=";
  };
in
{
  clj-pulse =
    if hasPkg prev "clj-pulse" then prev.clj-pulse
    else final.stdenv.mkDerivation {
      pname = "clj-pulse";
      version = cljPulseVersion;
      src = cljPulseSrc;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      buildInputs = [ final.stdenv.cc.cc.lib ];
      passthru.extraFodSrcs = [ cljPulseSrc ];
      installPhase = ''
        runHook preInstall
        install -Dm0755 "$(find . -maxdepth 2 -type f -name clj-pulse | head -n 1)" "$out/bin/clj-pulse"
        runHook postInstall
      '';
      meta = {
        description = "Fast, low-memory Clojure and let-go Language Server Protocol (LSP) server written in Rust";
        homepage = "https://github.com/abogoyavlensky/clj-pulse";
        mainProgram = "clj-pulse";
        platforms = [ "x86_64-linux" ];
      };
    };

  comview =
    if hasPkg prev "comview" then prev.comview
    else final.stdenv.mkDerivation {
      pname = "comview";
      version = comviewVersion;
      src = comviewSrc;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      passthru.extraFodSrcs = [ comviewSrc ];
      installPhase = ''
        runHook preInstall
        install -Dm0755 "$(find . -maxdepth 2 -type f -name comview | head -n 1)" "$out/bin/comview"
        runHook postInstall
      '';
      meta = {
        description = "Terminal-based unified diff viewer and interactive code-review Git pager";
        homepage = "https://github.com/rockorager/comview";
        mainProgram = "comview";
        platforms = [ "x86_64-linux" ];
      };
    };

  zigdoc =
    if hasPkg prev "zigdoc" then prev.zigdoc
    else final.stdenv.mkDerivation {
      pname = "zigdoc";
      version = zigdocVersion;
      src = zigdocSrc;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      passthru.extraFodSrcs = [ zigdocSrc ];
      installPhase = ''
        runHook preInstall
        install -Dm0755 "$(find . -maxdepth 2 -type f -name zigdoc | head -n 1)" "$out/bin/zigdoc"
        runHook postInstall
      '';
      meta = {
        description = "Command-line documentation browser for Zig standard library and build.zig modules";
        homepage = "https://github.com/rockorager/zigdoc";
        mainProgram = "zigdoc";
        platforms = [ "x86_64-linux" ];
      };
    };

  # Strip KDE Plasma 6 KCM (`libplasma`, `kirigami`, `kio`, `kauth`, `kwallet`,
  # `polkit-qt-1`) from `qt6Packages.fcitx5-configtool` while preserving the
  # standalone Qt6 `fcitx5-config-qt` / `fcitx5-configtool` GUI on Hyprland.
  # Kept as a static overlay key so `prev.qt6Packages` is only forced lazily.
  qt6Packages =
    if (prev ? qt6Packages) && (prev.qt6Packages ? overrideScope) then
      prev.qt6Packages.overrideScope (_qFinal: qPrev: {
        fcitx5-configtool =
          if (qPrev ? fcitx5-configtool) && (qPrev.fcitx5-configtool ? override) then
            qPrev.fcitx5-configtool.override { kcmSupport = false; }
          else
            qPrev.fcitx5-configtool;
      })
    else
      prev.qt6Packages or {};
}
