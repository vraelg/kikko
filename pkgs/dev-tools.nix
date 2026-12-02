# pkgs/dev-tools.nix
# =============================================================================
# Upstream Developer CLI & LSP Overlays (`clj-pulse`, `comview`, `zigdoc`)
# =============================================================================
/**
  Constructs Kikko's pinned upstream release derivations not yet present in
  `nixos-26.05`: `clj-pulse` (`abogoyavlensky/clj-pulse` fast Rust Clojure &
  `let-go` LSP), `comview` (`rockorager/comview` interactive terminal diff
  viewer & Git pager), and `zigdoc` (`baskingspot/zigdoc` CLI Zig stdlib/module
  documentation browser).

  Every attribute defers cleanly to `prev.<name>` if a newer Nixpkgs channel
  already packages it, and exposes `passthru.extraFodSrcs` so `install-iso-offline`
  bakes its fixed-output release archive automatically.

  # Type

  ```nix
  { allowPrebuiltBinaries ? Bool } -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Context attribute set (`{ allowPrebuiltBinaries ? false }`). By default
    (`allowPrebuiltBinaries = false`), `clj-pulse`, `comview`, and `zigdoc`
    compile directly from audited upstream source (`buildRustPackage`,
    `buildGoModule`, and `zig_0_16.hook`).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ allowPrebuiltBinaries ? false, ... }:
final: prev:
let
  hasPkg = set: attr:
    builtins.isAttrs set && (set ? ${attr}) && (builtins.tryEval set.${attr}).success;

  cljPulseVersion = "0.5.7";
  cljPulseBinSrc = final.fetchurl {
    url = "https://github.com/abogoyavlensky/clj-pulse/releases/download/v${cljPulseVersion}/clj-pulse-x86_64-unknown-linux-gnu.tar.gz";
    hash = "sha256-x1ywv1gXwZpDlOdGFtDnklGIhH3aJwZ/tC8bO+IVZR0=";
  };
  cljPulseSourceSrc = final.fetchFromGitHub {
    owner = "abogoyavlensky";
    repo  = "clj-pulse";
    tag   = "v${cljPulseVersion}";
    hash  = "sha256-JB5vWcdgiBAKLNGT/DX0jyp/9UAAEnN/BuxJJMzPmUA=";
  };

  comviewVersion = "0.2.0";
  comviewBinSrc = final.fetchurl {
    url = "https://github.com/rockorager/comview/releases/download/v${comviewVersion}/comview_${comviewVersion}_linux_amd64.tar.gz";
    hash = "sha256-ky+sIUYfyctFQfMeVXt0y5WEtIkdpqFpOqbJTzamFKk=";
  };
  comviewSourceSrc = final.fetchFromGitHub {
    owner = "rockorager";
    repo  = "comview";
    tag   = "v${comviewVersion}";
    hash  = "sha256-j2lyNhid0BBbwTwyzOkqSg3KN7BD1UKVqbDoQzbXoR4=";
  };

  zigdocVersion = "0.5.1";
  zigdocBinSrc = final.fetchurl {
    url = "https://github.com/baskingspot/zigdoc/releases/download/v${zigdocVersion}/zigdoc-v${zigdocVersion}-linux-x64.tar.gz";
    hash = "sha256-W/Na0dvWDuDqpu24O475UHlrM0iHmx8d89Bxn/ydDfI=";
  };
  zigdocSourceSrc = final.fetchFromGitHub {
    owner = "baskingspot";
    repo  = "zigdoc";
    tag   = "v${zigdocVersion}";
    hash  = "sha256-OC84SxB0N+QbyXGAfdHDSWde16IwdCkIPbU699wnvY0=";
  };
  zigPkg =
    if hasPkg final "zig_0_16" then final.zig_0_16
    else final.zig;
in
{
  clj-pulse =
    if hasPkg prev "clj-pulse" then prev.clj-pulse
    else if allowPrebuiltBinaries then final.stdenv.mkDerivation {
      pname = "clj-pulse";
      version = cljPulseVersion;
      src = cljPulseBinSrc;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      buildInputs = [ final.stdenv.cc.cc.lib ];
      passthru = {
        isPrebuiltBinary = true;
        extraFodSrcs = [ cljPulseBinSrc ];
      };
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
    }
    else final.rustPlatform.buildRustPackage {
      pname = "clj-pulse";
      version = cljPulseVersion;
      src = cljPulseSourceSrc;
      cargoHash = "sha256-dATOKzjTCL8YRlTQ2r7C+JHvJp0O6RzC5/Fft/7B9Tw=";
      doCheck = false;
      passthru = {
        isPrebuiltBinary = false;
        extraFodSrcs = [ cljPulseSourceSrc ];
      };
      meta = {
        description = "Fast, low-memory Clojure and let-go Language Server Protocol (LSP) server written in Rust";
        homepage = "https://github.com/abogoyavlensky/clj-pulse";
        mainProgram = "clj-pulse";
        platforms = final.lib.platforms.linux;
      };
    };

  comview =
    if hasPkg prev "comview" then prev.comview
    else if allowPrebuiltBinaries then final.stdenv.mkDerivation {
      pname = "comview";
      version = comviewVersion;
      src = comviewBinSrc;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      passthru = {
        isPrebuiltBinary = true;
        extraFodSrcs = [ comviewBinSrc ];
      };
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
    }
    else final.buildGoModule {
      pname = "comview";
      version = comviewVersion;
      src = comviewSourceSrc;
      vendorHash = "sha256-f7Q4+Bd22xnxkOWjgv4TzPmgZTNHhYvMtoVyl9anGzc=";
      subPackages = [ "cmd/comview" ];
      ldflags = [ "-s" "-w" ];
      doCheck = false;
      passthru = {
        isPrebuiltBinary = false;
        extraFodSrcs = [ comviewSourceSrc ];
      };
      meta = {
        description = "Terminal-based unified diff viewer and interactive code-review Git pager";
        homepage = "https://github.com/rockorager/comview";
        mainProgram = "comview";
        platforms = final.lib.platforms.linux;
      };
    };

  zigdoc =
    if hasPkg prev "zigdoc" then prev.zigdoc
    else if allowPrebuiltBinaries then final.stdenv.mkDerivation {
      pname = "zigdoc";
      version = zigdocVersion;
      src = zigdocBinSrc;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      passthru = {
        isPrebuiltBinary = true;
        extraFodSrcs = [ zigdocBinSrc ];
      };
      installPhase = ''
        runHook preInstall
        install -Dm0755 "$(find . -maxdepth 2 -type f -name zigdoc | head -n 1)" "$out/bin/zigdoc"
        runHook postInstall
      '';
      meta = {
        description = "Command-line documentation browser for Zig standard library and build.zig modules";
        homepage = "https://github.com/baskingspot/zigdoc";
        mainProgram = "zigdoc";
        platforms = [ "x86_64-linux" ];
      };
    }
    else final.stdenv.mkDerivation {
      pname = "zigdoc";
      version = zigdocVersion;
      src = zigdocSourceSrc;
      nativeBuildInputs = [ zigPkg.hook ];
      zigBuildFlags = [ "-Doptimize=ReleaseSafe" ];
      passthru = {
        isPrebuiltBinary = false;
        extraFodSrcs = [ zigdocSourceSrc ];
      };
      meta = {
        description = "Command-line documentation browser for Zig standard library and build.zig modules";
        homepage = "https://github.com/baskingspot/zigdoc";
        mainProgram = "zigdoc";
        platforms = final.lib.platforms.linux;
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
