# modules/host/i18n.nix
# =============================================================================
# Kikko Multilingual Fonts, UTF-8 Locales, Fontconfig & Wayland Fcitx5 IME
# =============================================================================
/**
  Synthesizes Kikko's declarative multilingual language support across the Host
  Hyprland desktop and Guest/App VMs from `kikkoVars.i18n`, covering Asian
  languages (CJK: Chinese Simplified/Traditional, Japanese, Korean; Southeast
  Asian: Thai, Burmese/Myanmar, Lao, Vietnamese, Bahasa Indonesia; Tibetan;
  South Asian: Hindi, Bengali/Bangla, Marathi, Sinhala, Tamil, Gujarati, Urdu,
  Kannada, Malayalam, Punjabi, Kashmiri, Nepali), Hebrew (RTL), Arabic (RTL),
  and Russian (Cyrillic).

  Produces `tryEval`-safe font lists (`mkI18nFonts`), verified glibc `SUPPORTED`
  UTF-8 locales (`i18nLocales`), Latin-first multilingual `fontconfig` fallback
  chains (`i18nFontconfigDefaults`), Host Wayland `fcitx5` IME configuration
  (`fcitx5InputMethodConfig`), and LibreOffice `hunspellDicts` (`mkI18nHunspellDicts`).

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, kikkoVars
, vmLib
}:

let
  hasPkg = set: attr:
    builtins.isAttrs set && (set ? ${attr}) && (builtins.tryEval set.${attr}).success;

  optPkg = set: attr:
    lib.optional (hasPkg set attr) set.${attr};

  /**
    Normalized `i18n` configuration derived from `kikkoVars.i18n` and `vmLib.defaultI18nDict`.

    # Type

    ```nix
    AttrSet
    ```
  */
  i18nCfg = vmLib.normalizeI18nConfig (kikkoVars.i18n or {});

  packs = i18nCfg.packs;

  anyPackEnabled =
    i18nCfg.enable
    && (
      (packs.cjk or false)
      || (packs.southeastAsian or false)
      || (packs.tibetan or false)
      || (packs.southAsian or false)
      || (packs.hebrew or false)
      || (packs.arabic or false)
      || (packs.russian or false)
    );

  enableInputMethod = i18nCfg.enable && (i18nCfg.inputMethod or true) && anyPackEnabled;

  /**
    Construct the multilingual font package list for enabled `i18n.packs` against
    a given `pkgsSet`, shared by the Host desktop and GUI-enabled Guest/App VMs
    (Firefox, LibreOffice, Signal, Obsidian, headless screenshots).

    # Type

    ```nix
    AttrSet -> [Package]
    ```
  */
  mkI18nFonts = pkgsSet:
    if !anyPackEnabled then
      []
    else
      let
        lohitSet = if hasPkg pkgsSet "lohit-fonts" then pkgsSet.lohit-fonts else {};
      in
      lib.unique (
        # Core Pan-Unicode Noto (Latin/Vietnamese, Cyrillic, Hebrew, Arabic, Nastaliq Urdu,
        # Devanagari, Bengali, Sinhala, Tamil, Gujarati, Gurmukhi, Kannada, Malayalam, Thai,
        # Lao, Myanmar, Tibetan) + monochrome emoji + broad DejaVu fallback
        optPkg pkgsSet "noto-fonts"
        ++ optPkg pkgsSet "noto-fonts-monochrome-emoji"
        ++ optPkg pkgsSet "dejavu_fonts"
        # CJK: Chinese (Simplified & Traditional), Japanese, Korean (+ monospace CJK for terminals/editors)
        ++ lib.optionals (packs.cjk or false) (
          optPkg pkgsSet "noto-fonts-cjk-sans"
          ++ optPkg pkgsSet "noto-fonts-cjk-serif"
          ++ optPkg pkgsSet "sarasa-gothic"
        )
        # Southeast Asian: Burmese/Myanmar OpenType shaping (Thai, Lao, Vietnamese, Bahasa Indonesia covered by Noto/IBM Plex)
        ++ lib.optionals (packs.southeastAsian or false) (
          optPkg pkgsSet "sil-padauk"
        )
        # Tibetan
        ++ lib.optionals (packs.tibetan or false) (
          optPkg pkgsSet "tibetan-machine"
        )
        # South Asian: Hindi, Bengali/Bangla, Marathi, Sinhala, Tamil, Gujarati, Urdu, Kannada, Malayalam, Punjabi, Kashmiri, Nepali
        ++ lib.optionals (packs.southAsian or false) (
          optPkg pkgsSet "lklug-sinhala"
          ++ optPkg pkgsSet "amiri"
          ++ optPkg pkgsSet "scheherazade-new"
          ++ lib.concatMap (k: optPkg lohitSet k) [
            "devanagari"
            "bengali"
            "marathi"
            "tamil"
            "gujarati"
            "kannada"
            "malayalam"
            "gurmukhi"
            "kashmiri"
            "nepali"
          ]
        )
        # Hebrew (RTL)
        ++ lib.optionals (packs.hebrew or false) (
          optPkg pkgsSet "culmus"
        )
        # Arabic (RTL)
        ++ lib.optionals (packs.arabic or false) (
          optPkg pkgsSet "amiri"
          ++ optPkg pkgsSet "scheherazade-new"
          ++ optPkg pkgsSet "vazir-fonts"
        )
      );

  /**
    Verified glibc `SUPPORTED` UTF-8 locale list installed via `i18n.extraLocales`
    on both Host and Guest VMs for every enabled `i18n.packs` group.

    # Type

    ```nix
    [String]
    ```
  */
  i18nLocales =
    if !anyPackEnabled then
      []
    else
      lib.unique (
        lib.optionals (packs.cjk or false) [
          "zh_CN.UTF-8/UTF-8"
          "zh_TW.UTF-8/UTF-8"
          "ja_JP.UTF-8/UTF-8"
          "ko_KR.UTF-8/UTF-8"
        ]
        ++ lib.optionals (packs.southeastAsian or false) [
          "th_TH.UTF-8/UTF-8"
          "my_MM/UTF-8"
          "lo_LA/UTF-8"
          "vi_VN/UTF-8"
          "id_ID.UTF-8/UTF-8"
        ]
        ++ lib.optionals (packs.tibetan or false) [
          "bo_CN/UTF-8"
        ]
        ++ lib.optionals (packs.southAsian or false) [
          "hi_IN/UTF-8"
          "bn_BD/UTF-8"
          "bn_IN/UTF-8"
          "mr_IN/UTF-8"
          "si_LK/UTF-8"
          "ta_IN/UTF-8"
          "gu_IN/UTF-8"
          "ur_PK/UTF-8"
          "ur_IN/UTF-8"
          "kn_IN/UTF-8"
          "ml_IN/UTF-8"
          "pa_IN/UTF-8"
          "pa_PK/UTF-8"
          "ks_IN/UTF-8"
          "ks_IN@devanagari/UTF-8"
          "ne_NP/UTF-8"
        ]
        ++ lib.optionals (packs.hebrew or false) [
          "he_IL.UTF-8/UTF-8"
        ]
        ++ lib.optionals (packs.arabic or false) [
          "ar_SA.UTF-8/UTF-8"
          "ar_EG.UTF-8/UTF-8"
        ]
        ++ lib.optionals (packs.russian or false) [
          "ru_RU.UTF-8/UTF-8"
        ]
      );

  /**
    Latin-first multilingual `fonts.fontconfig.defaultFonts` cascade keeping Kikko's
    crisp JetBrains Mono / IBM Plex primary typography while falling back seamlessly
    through CJK, Southeast Asian, Tibetan, South Asian, Hebrew, Arabic, and Cyrillic scripts.

    # Type

    ```nix
    AttrSet
    ```
  */
  i18nFontconfigDefaults =
    if !anyPackEnabled then
      {
        monospace = [ "JetBrainsMono Nerd Font" "JetBrains Mono" "IBM Plex Mono" ];
        sansSerif = [ "IBM Plex Sans" ];
        serif     = [ "IBM Plex Serif" ];
      }
    else
      {
        monospace = lib.unique (
          [ "JetBrainsMono Nerd Font" "JetBrains Mono" "IBM Plex Mono" ]
          ++ lib.optionals (packs.cjk or false) [ "Sarasa Mono SC" "Sarasa Mono TC" "Sarasa Mono J" "Sarasa Mono K" "Noto Sans Mono CJK SC" ]
          ++ [ "Noto Sans Mono" "DejaVu Sans Mono" ]
          ++ lib.optionals (packs.southeastAsian or false) [ "Noto Sans Thai" "Noto Sans Lao" "Padauk" "Noto Sans Myanmar" ]
          ++ lib.optionals (packs.tibetan or false) [ "Noto Serif Tibetan" "Tibetan Machine Uni" ]
          ++ lib.optionals (packs.southAsian or false) [
            "Noto Sans Devanagari" "Noto Sans Bengali" "Noto Sans Sinhala"
            "Noto Sans Tamil" "Noto Sans Gujarati" "Noto Sans Gurmukhi"
            "Noto Sans Kannada" "Noto Sans Malayalam" "Noto Nastaliq Urdu"
          ]
          ++ lib.optionals (packs.hebrew or false) [ "Noto Sans Hebrew" "Frank Ruehl CLM" ]
          ++ lib.optionals (packs.arabic or false) [ "Noto Sans Arabic" "Vazirmatn" "Noto Naskh Arabic" "Amiri" ]
          ++ [ "Noto Sans" ]
        );
        sansSerif = lib.unique (
          [ "IBM Plex Sans" ]
          ++ lib.optionals (packs.cjk or false) [ "Noto Sans CJK SC" "Noto Sans CJK TC" "Noto Sans CJK JP" "Noto Sans CJK KR" ]
          ++ lib.optionals (packs.southeastAsian or false) [ "Noto Sans Thai" "Noto Sans Lao" "Padauk" "Noto Sans Myanmar" ]
          ++ lib.optionals (packs.tibetan or false) [ "Noto Serif Tibetan" "Tibetan Machine Uni" ]
          ++ lib.optionals (packs.southAsian or false) [
            "Noto Sans Devanagari" "Noto Sans Bengali" "Noto Sans Sinhala"
            "Noto Sans Tamil" "Noto Sans Gujarati" "Noto Sans Gurmukhi"
            "Noto Sans Kannada" "Noto Sans Malayalam" "Noto Nastaliq Urdu"
          ]
          ++ lib.optionals (packs.hebrew or false) [ "Noto Sans Hebrew" "Frank Ruehl CLM" ]
          ++ lib.optionals (packs.arabic or false) [ "Noto Sans Arabic" "Vazirmatn" "Noto Naskh Arabic" "Amiri" ]
          ++ [ "Noto Sans" "DejaVu Sans" ]
        );
        serif = lib.unique (
          [ "IBM Plex Serif" ]
          ++ lib.optionals (packs.cjk or false) [ "Noto Serif CJK SC" "Noto Serif CJK TC" "Noto Serif CJK JP" "Noto Serif CJK KR" ]
          ++ lib.optionals (packs.southeastAsian or false) [ "Noto Serif Thai" "Noto Serif Lao" "Noto Serif Myanmar" ]
          ++ lib.optionals (packs.tibetan or false) [ "Noto Serif Tibetan" "Tibetan Machine Uni" ]
          ++ lib.optionals (packs.southAsian or false) [
            "Noto Serif Devanagari" "Noto Serif Bengali" "Noto Serif Sinhala"
            "Noto Serif Tamil" "Noto Serif Gujarati" "Noto Serif Gurmukhi"
            "Noto Serif Kannada" "Noto Serif Malayalam" "Noto Nastaliq Urdu"
          ]
          ++ lib.optionals (packs.hebrew or false) [ "Noto Serif Hebrew" "David CLM" ]
          ++ lib.optionals (packs.arabic or false) [ "Amiri" "Scheherazade New" "Noto Naskh Arabic" ]
          ++ [ "Noto Serif" "DejaVu Serif" ]
        );
        emoji = [ "Noto Emoji" ];
      };

  /**
    Construct the Host Wayland `fcitx5` addon package list matching all enabled
    `i18n.packs` against `pkgsSet`.

    # Type

    ```nix
    AttrSet -> [Package]
    ```
  */
  mkFcitx5Addons = pkgsSet:
    if !enableInputMethod then
      []
    else
      let
        qt6Set = if hasPkg pkgsSet "qt6Packages" then pkgsSet.qt6Packages else {};
        needsM17n =
          (packs.southeastAsian or false)
          || (packs.tibetan or false)
          || (packs.southAsian or false)
          || (packs.hebrew or false)
          || (packs.arabic or false)
          || (packs.russian or false);
        needsTableOther =
          (packs.southeastAsian or false)
          || (packs.southAsian or false)
          || (packs.arabic or false)
          || (packs.russian or false);
      in
      lib.unique (
        # Note: `qt6Packages.fcitx5-with-addons` already bundles `fcitx5-gtk` and
        # `fcitx5-configtool` (with `kcmSupport = false` via `pkgs/dev-tools.nix`).
        optPkg pkgsSet "fcitx5-black-simplicity"
        ++ lib.optionals (packs.cjk or false) (
          optPkg qt6Set "fcitx5-chinese-addons"
          ++ optPkg pkgsSet "fcitx5-rime"
          ++ optPkg pkgsSet "fcitx5-chewing"
          ++ optPkg pkgsSet "fcitx5-mozc"
          ++ optPkg pkgsSet "fcitx5-hangul"
        )
        ++ lib.optionals (packs.southeastAsian or false) (
          optPkg qt6Set "fcitx5-unikey"
          ++ optPkg pkgsSet "fcitx5-bamboo"
        )
        ++ lib.optionals (packs.southAsian or false) (
          optPkg pkgsSet "fcitx5-openbangla-keyboard"
        )
        ++ lib.optionals needsM17n (optPkg pkgsSet "fcitx5-m17n")
        ++ lib.optionals needsTableOther (optPkg pkgsSet "fcitx5-table-other")
      );

  hostFcitx5Addons = mkFcitx5Addons pkgs;

  /**
    Resolved `fcitx5` package wrapped with `hostFcitx5Addons` for Hjem `systemd --user`
    supervision on the Host Hyprland desktop (`null` when `inputMethod = false`).

    # Type

    ```nix
    Package | null
    ```
  */
  hostFcitx5Pkg =
    if !enableInputMethod then
      null
    else if (hasPkg pkgs "qt6Packages") && (hasPkg pkgs.qt6Packages "fcitx5-with-addons") && (pkgs.qt6Packages.fcitx5-with-addons ? override) then
      pkgs.qt6Packages.fcitx5-with-addons.override { addons = hostFcitx5Addons; }
    else if hasPkg pkgs "fcitx5" then
      pkgs.fcitx5
    else
      null;

  defaultXkbLayout =
    let
      raw = kikkoVars.xkbLayout or "us";
      first = builtins.head (lib.splitString "," raw);
    in
    if first == "" then "us" else first;

  defaultXkbVariant =
    let
      raw = kikkoVars.xkbVariant or "";
      first = builtins.head (lib.splitString "," raw);
    in
    first;

  defaultFcitx5Layout =
    if defaultXkbVariant != "" then "${defaultXkbLayout}-${defaultXkbVariant}" else defaultXkbLayout;

  defaultKeyboardIm = "keyboard-${defaultFcitx5Layout}";
  extraIms = i18nCfg.extraInputMethods or [];

  fcitx5ProfileSettings =
    if extraIms == [] then
      {}
    else
      let
        allIms = lib.unique ([ defaultKeyboardIm ] ++ extraIms);
        itemSections = builtins.listToAttrs (lib.imap0 (idx: imName: {
          name = "Groups/0/Items/${toString idx}";
          value = {
            Name   = imName;
            Layout = "";
          };
        }) allIms);
      in
      {
        "Groups/0" = {
          Name             = "Default";
          "Default Layout" = defaultFcitx5Layout;
          DefaultIM        = defaultKeyboardIm;
        };
        "GroupOrder" = {
          "0" = "Default";
        };
      } // itemSections;

  /**
    Declarative NixOS `i18n.inputMethod` module value configuring Wayland-native
    `fcitx5` (`waylandFrontend = true`) on the Host Hyprland desktop without Polkit.

    # Type

    ```nix
    AttrSet
    ```
  */
  fcitx5InputMethodConfig =
    if !enableInputMethod then
      { enable = false; }
    else
      {
        enable = true;
        type   = "fcitx5";
        fcitx5 = {
          waylandFrontend = true;
          addons          = hostFcitx5Addons;
          ignoreUserConfig = false;
          settings = {
            globalOptions = {
              "Hotkey/TriggerKeys" = {
                "0" = "Control+space";
              };
              Behavior = {
                ShareInputState = "Program";
              };
            };
            addons.classicui.globalSection = {
              Theme        = "Black-Simplicity";
              DarkTheme    = "Black-Simplicity";
              UseDarkTheme = "True";
              Font         = "JetBrainsMono Nerd Font 11";
            };
          } // lib.optionalAttrs (fcitx5ProfileSettings != {}) {
            inputMethod = fcitx5ProfileSettings;
          };
        };
      };

  /**
    Construct available `hunspellDicts` packages matching enabled `i18n.packs` for
    Guest `domains.office` (LibreOffice spellchecking alongside `en_US`).

    # Type

    ```nix
    AttrSet -> [Package]
    ```
  */
  mkI18nHunspellDicts = pkgsSet:
    if !anyPackEnabled || !(hasPkg pkgsSet "hunspellDicts") then
      []
    else
      let
        hd = pkgsSet.hunspellDicts;
      in
      lib.unique (
        lib.optionals (packs.cjk or false) (optPkg hd "ko_KR")
        ++ lib.optionals (packs.southeastAsian or false) (
          optPkg hd "th_TH"
          ++ optPkg hd "id_ID"
        )
        ++ lib.optionals (packs.hebrew or false) (optPkg hd "he_IL")
        ++ lib.optionals (packs.russian or false) (optPkg hd "ru_RU")
      );
in
{
  inherit
    i18nCfg
    anyPackEnabled
    enableInputMethod
    mkI18nFonts
    i18nLocales
    i18nFontconfigDefaults
    mkFcitx5Addons
    hostFcitx5Addons
    hostFcitx5Pkg
    fcitx5InputMethodConfig
    mkI18nHunspellDicts;

  /**
    Evaluated Host multilingual font package list (`mkI18nFonts pkgs`).

    # Type

    ```nix
    [Package]
    ```
  */
  hostI18nFonts = mkI18nFonts pkgs;
}
