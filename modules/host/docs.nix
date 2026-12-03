# modules/host/docs.nix
# =============================================================================
# Kikko Offline System Handbook, RFC 145 API Docs, HTML & Tealdeer Cache
# =============================================================================
/**
  Synthesizes Kikko's offline tri-format workstation & Guest VM documentation
  (`scdoc` man pages, Markdown guides + RFC 145 Nix API manuals, zero-JS `lowdown`
  `vim-preto` HTML, offline `tealdeer` cache, Host `/root/RECOVERY.md`, and the
  `kikko-docs` TUI/HTML viewer CLI).

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, repoRoot
, kikkoVars
, storagePlan
, normalizedVms
, normalizedAppVms ? (kikkoVars.normalizedAppVms or [])
, vmLib
, gomplateBaseContext
, renderGomplateTree
, privCmd
, defaultVmId
, vmRangeLabel
, totalVmCount
, hostEnableGuiForwarding
, hostName
, palette
}:

let
  /**
    JSON-serializable summary list of all configured Sandbox Guest VMs in
    `normalizedVms` injected into `gomplate` documentation and man-page templates.

    # Type

    ```nix
    [AttrSet]
    ```
  */
  docsVmSummaries = map (vm:
    let
      enabledLangs = builtins.attrNames (lib.filterAttrs (_k: v: v == true) (vm.languages or {}));
      rawDoms      = vm.domains or {};
      flatDoms     = builtins.attrNames (lib.filterAttrs (k: v: k != "remote" && v == true) rawDoms);
      remoteDoms   = map (r: "remote.${r}") (builtins.attrNames (lib.filterAttrs (_k: v: v == true) (rawDoms.remote or {})));
      enabledDoms  = flatDoms ++ remoteDoms;
    in {
      inherit (vm)
        id
        name
        description
        index
        guestCid
        vsockPort
        projId
        profileKey
        diskSizeGiB
        swapFileGiB
        workspaceQuotaGiB
        maxCpuPercent
        maxRamPercent;
      kernel = if builtins.isString (vm.kernel or "hardened-lts") then vm.kernel else "custom-kernel";
      networkMode = vm.network.mode or "passt";
      guiEnable = vm.gui.enable or true;
      windowsGui = vm.gui.windows.enable or false;
      crossEnable = vm.cross.enable or false;
      enabledLanguagesCsv =
        if enabledLangs == [] then "(none)" else lib.concatStringsSep ", " enabledLangs;
      enabledDomainsCsv =
        if enabledDoms == [] then "(none)" else lib.concatStringsSep ", " enabledDoms;
    }
  ) normalizedVms;

  /**
    JSON-serializable summary list of configured compartmentalized desktop App VMs
    (`kikkoVars.appVms`) injected into `gomplate` documentation templates.

    # Type

    ```nix
    [AttrSet]
    ```
  */
  docsAppVmSummaries =
    let
      normApps =
        if normalizedAppVms != [] then normalizedAppVms
        else
          let rawApps = kikkoVars.appVms or {}; in
          if rawApps == [] || rawApps == {} then []
          else vmLib.normalizeAppVms {
            appVmsInput = rawApps;
            baseVmDict  = kikkoVars.defaultVm or vmLib.defaultVmDict;
            inherit (kikkoVars) rootfs;
          };
    in
    map (vm:
      let
        shortAlias = vm.shortAlias or (lib.removePrefix "app-" vm.id);
        appKey     = vm.appKey or "app-${shortAlias}";
      in {
        inherit shortAlias appKey;
        description = vm.description or "Compartmentalized App VM '${appKey}'";
        networkMode = vm.network.mode or "passt";
      }
    ) normApps;

  /**
    Default Host-side placeholder record for `.guestProfile` when rendering shared
    `./resources/docs` templates on the Host hypervisor (`isHost = true`).

    # Type

    ```nix
    AttrSet
    ```
  */
  defaultDocsGuestProfile = {
    profileKey = "host";
    roleName = "host";
    kernel = "hardened-lts";
    matchingVmIdsCsv = "host";
    networkModesCsv = "host";
    diskSizeGiB = 0;
    swapFileGiB = 0;
    workspaceQuotaGiB = 0;
    guiEnable = false;
    windowsGui = false;
    headlessShot = false;
    crossEnable = false;
    enabledLanguagesCsv = "(none on Host)";
    enabledDomainsCsv = "(none on Host)";
    enabledLspServersCsv = "(none on Host)";
    enabledCrossTargetsCsv = "(none on Host)";
    extraShares = [];
  };

  # Narrow Nix source closure for `nixdocApiBundle` (excludes unrelated assets like
  # `docs/`, `resources/`, `rootfs/`, and `tests/` so doc/theme edits never bust API doc builds).
  nixdocApiSrc =
    if (lib ? fileset) && (lib.fileset ? toSource) then
      lib.fileset.toSource {
        root = repoRoot;
        fileset = lib.fileset.unions [
          (repoRoot + "/flake.nix")
          (repoRoot + "/kikko.nix")
          (repoRoot + "/configuration.nix")
          (repoRoot + "/disko-config.nix")
          (repoRoot + "/lib")
          (repoRoot + "/guests")
          (repoRoot + "/modules")
          (repoRoot + "/pkgs")
          (repoRoot + "/scripts/gen-api-docs.janet")
          (repoRoot + "/scripts/lib/common.janet")
        ];
      }
    else
      repoRoot;

  /**
    Build-time RFC 145 Nix API reference bundle (`lib.md`, `guests.md`, and
    `modules.md`) generated offline via `./scripts/gen-api-docs.janet` and shared
    across the Host and every Guest VM profile.

    # Type

    ```nix
    Derivation
    ```
  */
  nixdocApiBundle = pkgs.runCommand "kikko-nixdoc-api" {
    nativeBuildInputs = [ pkgs.janet ];
  } ''
    mkdir -p "$out"
    janet "${nixdocApiSrc}/scripts/gen-api-docs.janet" --repo-root "${nixdocApiSrc}" "$out"
  '';

  /**
    Pre-seeded offline `tealdeer` (`tldr`) page cache combining Kikko's bundled
    fallback system/scripting pages (`./resources/docs/tldr/cache/pages`) with
    upstream `pkgs.tldr-pages` when present in `nixpkgs`, so `tldr <cmd>` works
    offline on first boot and inside `network.mode = "airgap"` Guest VMs.

    # Type

    ```nix
    Derivation
    ```
  */
  tealdeerOfflineCache = pkgs.runCommand "kikko-tealdeer-offline-cache" {} ''
    mkdir -p "$out/pages/pages.en/common" "$out/pages/pages.en/linux"
    ${lib.optionalString ((pkgs ? tldr-pages) && (builtins.tryEval pkgs.tldr-pages).success) ''
      if [ -d "${pkgs.tldr-pages}/share/tldr/pages" ]; then
        cp -rn "${pkgs.tldr-pages}/share/tldr/pages/"* "$out/pages/pages.en/" 2>/dev/null || true
      elif [ -d "${pkgs.tldr-pages}/pages" ]; then
        cp -rn "${pkgs.tldr-pages}/pages/"* "$out/pages/pages.en/" 2>/dev/null || true
      fi
      chmod -R u+w "$out/pages"
    ''}
    cp -rf "${repoRoot}/resources/docs/tldr/cache/pages/pages.en/"* "$out/pages/pages.en/"
  '';

  /**
    Construct the JSON-serializable `gomplate` template context for `./resources/docs`
    (`mkKikkoDocsBundle`), parameterized on `isHost`, `profileTag`, and `guestProfile`.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  mkDocsGomplateContext =
    { isHost ? true
    , profileTag ? (if isHost then "host" else "guest")
    , guestProfile ? defaultDocsGuestProfile
    }:
    let
      targetDiskStr     = storagePlan.targetDisk;
      bootDiskStr       = if storagePlan.usesSeparateBootDisk then storagePlan.bootDisk else targetDiskStr;
      partSep           = if builtins.match ".*[0-9]$" targetDiskStr != null then "p" else "";
      bootPartSep       = if builtins.match ".*[0-9]$" bootDiskStr != null then "p" else "";
      luksOffsetSectors = storagePlan.luksRootPayloadOffset;
      fallbackRootIdx   =
        if storagePlan.usesSeparateBootDisk then 1
        else if (storagePlan.boot.isUnified || storagePlan.boot.isLimine) then 3
        else 4;
    in
    gomplateBaseContext // {
      inherit
        isHost
        profileTag
        privCmd
        defaultVmId
        vmRangeLabel
        totalVmCount
        hostEnableGuiForwarding
        guestProfile;
      efiMountPoint              = storagePlan.boot.efiMountPoint;
      bootDiskLabelPrefix        = if storagePlan.usesSeparateBootDisk then "disk-boot" else "disk-main";
      hasLuks                    = storagePlan.encryption.hasLuks;
      hasNativeEncryption        = storagePlan.encryption.hasNativeEncryption;
      zfsPoolName                = storagePlan.zfs.poolName;
      lvmVgName                  = storagePlan.lvm.vgName;
      lvmThinPoolName            = storagePlan.lvm.thinPoolName;
      luksBootMapperName         = storagePlan.luksBoot.mapperName or "crypted-boot";
      luksRootMapperName         = storagePlan.luksRoot.mapperName or "crypted-root";
      bootPassphrasePrompts      = storagePlan.promptCount;
      luksRootPayloadOffsetBytes = luksOffsetSectors * 512;
      consoleKeyMapDisplay =
        if (kikkoVars.consoleKeyMap or null) == null
        then "useXkbConfig (${kikkoVars.xkbLayout or "us"}${lib.optionalString ((kikkoVars.xkbVariant or "") != "") "(${kikkoVars.xkbVariant})"}, ${kikkoVars.xkbOptions or "caps:backspace"})"
        else kikkoVars.consoleKeyMap;
      espPartExample = "${bootDiskStr}${bootPartSep}2";
      luksBootPartExample =
        if storagePlan.boot.isLimine || storagePlan.boot.isUnified then "n/a" else "${bootDiskStr}${bootPartSep}3";
      luksRootPartExample =
        if storagePlan.detachedHeader then
          targetDiskStr
        else
          "${targetDiskStr}${partSep}${toString (if storagePlan.luksRootPartIndex != null then storagePlan.luksRootPartIndex else fallbackRootIdx)}";
      vms = docsVmSummaries;
      appVms = docsAppVmSummaries;
    };

  /**
    Synthesize Kikko's tri-format offline documentation bundle (`man` pages via
    `scdoc`, tailored Markdown + RFC 145 API reference in `/usr/share/doc/kikko/`,
    zero-JS `vim-preto` grayscale HTML via `lowdown`, custom `tldr` pages, and
    Host `/root/RECOVERY.md`) customized to the active `kikko.nix` options.

    # Type

    ```nix
    {
      isHost ? Bool,
      profileTag ? String,
      guestProfile ? AttrSet,
    } -> Derivation
    ```
  */
  mkKikkoDocsBundle =
    { isHost ? true
    , profileTag ? (if isHost then "host" else "guest")
    , guestProfile ? defaultDocsGuestProfile
    }:
    let
      docsContext = mkDocsGomplateContext { inherit isHost profileTag guestProfile; };
      renderedDocs = renderGomplateTree {
        name = "kikko-rendered-docs-${profileTag}";
        src = repoRoot + "/resources/docs";
        context = docsContext;
      };
      manSourceFiles =
        if isHost then [
          "kikko.7.scd"
          "vmshell.1.scd"
          "vmfind.1.scd"
          "zellij-send-keys.1.scd"
          "ai-vm-ctl.8.scd"
          "kikko-ctl.8.scd"
          "kikko.nix.5.scd"
          "kikko-docs.1.scd"
          "kikko-doctor.8.scd"
        ] else [
          "kikko-vm.7.scd"
          "zellij-send-keys.1.scd"
          "kikko.nix.5.scd"
          "kikko-docs.1.scd"
        ];
    in
    pkgs.runCommand "kikko-system-docs-${profileTag}" {
      nativeBuildInputs = [ pkgs.scdoc pkgs.lowdown pkgs.gnused pkgs.coreutils ];
    } ''
      mkdir -p \
        "$out/share/doc/kikko/guides" \
        "$out/share/doc/kikko/api" \
        "$out/share/doc/kikko/tldr" \
        "$out/share/doc/kikko/html/guides" \
        "$out/share/doc/kikko/html/api"

      # 1. Compile tailored scdoc man pages
      for scd in ${lib.escapeShellArgs manSourceFiles}; do
        base="''${scd%.scd}"
        sec="''${base##*.}"
        mkdir -p "$out/share/man/man''${sec}"
        scdoc < "${renderedDocs}/man/''${scd}" > "$out/share/man/man''${sec}/''${base}"
      done
      ${lib.optionalString isHost ''
        ln -sf kikko-ctl.8 "$out/share/man/man8/kikko-ssh.8"
        ln -sf kikko-ctl.8 "$out/share/man/man8/kikko-sftp.8"
        ln -sf kikko-ctl.8 "$out/share/man/man8/kikko-lan.8"
        ln -sf kikko-ctl.8 "$out/share/man/man8/kikko-tmp.8"
      ''}

      # 2. Stage tailored Markdown overview, guides, RFC 145 API reference & custom tldr pages
      cp "${renderedDocs}/system-overview.md" "$out/share/doc/kikko/index.md"
      cp -r "${renderedDocs}/tldr/custom-pages" "$out/share/doc/kikko/tldr/custom-pages"
      ${lib.optionalString (!(isHost && ((kikkoVars.host or {}).minimal or false))) ''
        ln -s "${tealdeerOfflineCache}" "$out/share/doc/kikko/tldr/cache"
      ''}

      sed 's|(\./docs/|(\./|g; s|(docs/|(|g' "${repoRoot}/README.md" > "$out/share/doc/kikko/guides/README.md"
      sed 's|(\./docs/|(\./|g; s|(docs/|(|g' "${repoRoot}/AGENTS.md" > "$out/share/doc/kikko/guides/AGENTS.md"
      for doc_md in "${repoRoot}/docs/"*.md; do
        sed 's|(\.\./AGENTS\.md|(\./AGENTS.md|g; s|(\.\./README\.md|(\./README.md|g' \
          "$doc_md" > "$out/share/doc/kikko/guides/$(basename "$doc_md")"
      done
      cp "${nixdocApiBundle}/"*.md "$out/share/doc/kikko/api/"

      # 3. Compile static zero-JS vim-preto monochrome HTML handbook
      cat > "$out/share/doc/kikko/html/style.css" <<'CSS_EOF'
      :root {
        color-scheme: dark;
        --bg: ${palette.gray01};
        --surface: ${palette.gray02};
        --border: ${palette.gray05};
        --fg: ${palette.gray21};
        --muted: ${palette.gray14};
        --strong: ${palette.white};
      }
      * { box-sizing: border-box; }
      body {
        margin: 0 auto;
        max-width: 62rem;
        padding: 1.5rem 1.25rem 4rem;
        background: var(--bg);
        color: var(--fg);
        font: 15px/1.6 ui-monospace, "Iosevka", "JetBrains Mono", monospace;
      }
      header.kikko-nav {
        padding: 0.75rem 0;
        margin-bottom: 1.75rem;
        border-bottom: 1px solid var(--border);
        font-size: 0.9rem;
      }
      header.kikko-nav a { margin-right: 1.1rem; font-weight: 700; }
      h1, h2, h3, h4, strong, th { color: var(--strong); }
      h1, h2 { border-bottom: 1px solid var(--border); padding-bottom: 0.35rem; }
      a { color: var(--strong); text-decoration: underline; }
      pre, code {
        background: var(--surface);
        font-family: inherit;
      }
      code { padding: 0.1rem 0.3rem; border: 1px solid ${palette.gray04}; }
      pre {
        padding: 0.9rem 1rem;
        overflow-x: auto;
        border: 1px solid var(--border);
      }
      pre code { padding: 0; border: 0; }
      table {
        width: 100%;
        border-collapse: collapse;
        margin: 1rem 0;
      }
      th, td {
        border: 1px solid var(--border);
        padding: 0.45rem 0.65rem;
        text-align: left;
        vertical-align: top;
      }
      th { background: var(--surface); }
      blockquote {
        margin: 1rem 0;
        padding: 0.5rem 1rem;
        border-left: 3px solid var(--strong);
        background: var(--surface);
      }
      hr { border: 0; border-top: 1px solid var(--border); margin: 2rem 0; }
      CSS_EOF

      render_html() {
        local src_md="$1"
        local dst_html="$2"
        local rel_root="$3"
        local title="$4"
        {
          printf '<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n'
          printf '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
          printf '<title>%s — Kikko (%s)</title>\n' "$title" "${hostName}"
          printf '<link rel="stylesheet" href="%sstyle.css">\n</head>\n<body>\n' "$rel_root"
          printf '<header class="kikko-nav">'
          printf '<a href="%sindex.html">KIKKO // %s</a>' "$rel_root" "${hostName}"
          printf '<a href="%sguides/README.html">Overview</a>' "$rel_root"
          printf '<a href="%sguides/vm-profiles.html">VM Profiles</a>' "$rel_root"
          printf '<a href="%sguides/languages-and-editor.html">Languages</a>' "$rel_root"
          printf '<a href="%sguides/nix-and-hjem.html">Nix/Hjem</a>' "$rel_root"
          printf '<a href="%sguides/cross-compilation.html">Cross/GUI</a>' "$rel_root"
          printf '<a href="%sapi/lib.html">API: lib</a>' "$rel_root"
          printf '<a href="%sapi/guests.html">API: guests</a>' "$rel_root"
          printf '<a href="%sapi/modules.html">API: modules</a>' "$rel_root"
          printf '</header>\n<main>\n'
          sed -E 's/(\]\([^):]+)\.md(\)|#[A-Za-z0-9_-]+\))/\1.html\2/g' "$src_md" | lowdown -t html
          printf '\n</main>\n</body>\n</html>\n'
        } > "$dst_html"
      }

      render_html "$out/share/doc/kikko/index.md" "$out/share/doc/kikko/html/index.html" "" "Workstation Handbook"
      for md in "$out/share/doc/kikko/guides/"*.md; do
        bn="$(basename "$md" .md)"
        render_html "$md" "$out/share/doc/kikko/html/guides/''${bn}.html" "../" "$bn"
      done
      for md in "$out/share/doc/kikko/api/"*.md; do
        bn="$(basename "$md" .md)"
        render_html "$md" "$out/share/doc/kikko/html/api/''${bn}.html" "../" "API: $bn"
      done

      ${lib.optionalString isHost ''
        mkdir -p "$out/share/kikko-recovery"
        cp "${renderedDocs}/RECOVERY.md" "$out/share/kikko-recovery/RECOVERY.md"
      ''}
    '';

  /**
    Tailored Host offline documentation, man-page (`man 7 kikko`), static HTML,
    and `/root/RECOVERY.md` derivation.

    # Type

    ```nix
    Derivation
    ```
  */
  hostDocsBundle = mkKikkoDocsBundle {
    isHost = true;
    profileTag = "host";
  };

  /**
    Construct the `kikko-docs` offline documentation TUI/HTML browser CLI against
    a given `pkgsSet` so it runs identically on the Host and inside airgapped Guest VMs.

    # Type

    ```nix
    AttrSet -> Package
    ```
  */
  mkKikkoDocsCli = arg:
    let
      isCfgAttr        = builtins.isAttrs arg && (arg ? pkgsSet);
      pkgsSet          = if isCfgAttr then arg.pkgsSet else arg;
      minimal          = if isCfgAttr then (arg.minimal or false) else false;
      allowChawan      = if isCfgAttr then (arg.allowChawan or false) else false;
      devUser          = kikkoVars.devUser or "dev";
      devWorkspacesDir = kikkoVars.devWorkspacesDir or "/home/dev/workspaces";
    in
    pkgsSet.writeShellScriptBin "kikko-docs" ''
      set -euo pipefail

      DOC_ROOT="/usr/share/doc/kikko"
      if [ ! -d "$DOC_ROOT" ]; then
        DOC_ROOT="/run/current-system/sw/share/doc/kikko"
      fi

      if [ ! -d "$DOC_ROOT" ]; then
        echo "kikko-docs: offline documentation directory not found at /usr/share/doc/kikko" >&2
        exit 1
      fi

      open_md() {
        local target="$1"
        local glow_style="''${XDG_CONFIG_HOME:-$HOME/.config}/glow/preto.json"
        ${if minimal then ''
          if [ -t 1 ] && command -v glow >/dev/null 2>&1; then
            if [ -r "$glow_style" ]; then
              exec glow -s "$glow_style" -p "$target"
            fi
            exec glow -p "$target"
          elif command -v bat >/dev/null 2>&1; then
            exec bat --style=plain "$target"
          else
            exec "''${PAGER:-${pkgsSet.less}/bin/less}" "$target"
          fi
        '' else ''
          if [ -t 1 ] && [ -x "${pkgsSet.glow}/bin/glow" ]; then
            if [ -r "$glow_style" ]; then
              exec "${pkgsSet.glow}/bin/glow" -s "$glow_style" -p "$target"
            fi
            exec "${pkgsSet.glow}/bin/glow" -p "$target"
          elif [ -x "${pkgsSet.bat}/bin/bat" ]; then
            exec "${pkgsSet.bat}/bin/bat" --style=plain "$target"
          else
            exec "''${PAGER:-${pkgsSet.less}/bin/less}" "$target"
          fi
        ''}
      }

      open_html_tui() {
        local html_target="$1"
        ${if (!allowChawan || minimal) then ''
          if command -v cha >/dev/null 2>&1; then
            exec cha "$html_target"
          fi
          echo "kikko-docs: terminal browser (chawan) is Guest-only on Kikko; view Markdown with 'kikko-docs <query>' or open HTML with 'kikko-docs --browser'." >&2
          exit 1
        '' else ''
          exec "${pkgsSet.chawan}/bin/cha" "$html_target"
        ''}
      }

      emit_browser_err() {
        local msg="$1"
        echo "kikko-docs: $msg" >&2
        if [ ! -t 2 ] && [ -n "''${WAYLAND_DISPLAY:-}" ] && command -v notify-send >/dev/null 2>&1; then
          notify-send -u normal "Kikko Offline Handbook" "$msg" || true
        fi
        exit 1
      }

      open_browser() {
        local html_target="$1"
        local rel_html="''${html_target#"$DOC_ROOT/html/"}"
        if [ "$rel_html" = "$html_target" ] || [ -z "$rel_html" ]; then
          rel_html="index.html"
        fi
        if [ ! -d "$DOC_ROOT/html" ]; then
          emit_browser_err "HTML documentation directory missing at $DOC_ROOT/html"
        fi
        if ! command -v kikko-app >/dev/null 2>&1 || [ ! -r /etc/kikko/app-vms/app-firefox.json ]; then
          emit_browser_err "Firefox App VM (app-firefox) is not declared on this host; run 'kikko-docs' in a terminal to browse Markdown guides."
        fi
        # Stage a clean copy of Host HTML docs into app-firefox's mounted workspace so
        # isolated Firefox can render offline docs without reading Host `/usr/share` or
        # colliding across Host users (`dev` vs `admin`).
        local ff_ws="${devWorkspacesDir}/app-firefox"
        if [ ! -d "$ff_ws" ] || [ ! -w "$ff_ws" ]; then
          emit_browser_err "Firefox App VM workspace '$ff_ws' is missing or not writable; start app-firefox once or run 'kikko-docs' in a terminal."
        fi
        local stage_dir="$ff_ws/.kikko-docs-html-''${USER:-${devUser}}"
        ${pkgsSet.coreutils}/bin/rm -rf "$stage_dir"
        ${pkgsSet.coreutils}/bin/mkdir -p "$stage_dir"
        ${pkgsSet.coreutils}/bin/cp -rL --no-preserve=mode "$DOC_ROOT/html/." "$stage_dir/"
        exec kikko-app firefox "file:///home/${devUser}/workspace/.kikko-docs-html-''${USER:-${devUser}}/$rel_html"
      }

      list_docs() {
        (
          cd "$DOC_ROOT"
          echo "index.md"
          ${pkgsSet.findutils}/bin/find guides api -maxdepth 1 -type f -name '*.md' | sort
        )
      }

      case "''${1:-}" in
        --help|-h)
          cat <<'EOF'
      Usage: kikko-docs [query | --html | --browser | --list]

      Offline Kikko Workstation & Guest VM Handbook Viewer:
        (no args)   Fuzzy-search Markdown guides & RFC 145 Nix API docs (fzf + glow)
        <query>     Open matching guide or API manual directly
        ${if (!allowChawan || minimal) then ''
        --html      Open static monochrome HTML handbook in Firefox App VM (alias of --browser on Host)
        --browser   Open HTML handbook in compartmentalized Firefox App VM (Host)
        '' else ''
        --html      Browse static monochrome HTML handbook in terminal (chawan / cha)
        --browser   Open HTML handbook in compartmentalized Firefox App VM (Host)
        ''}
        --list      List installed offline documentation paths
      EOF
          exit 0
          ;;
        --list|-l)
          list_docs | sed "s|^|$DOC_ROOT/|"
          exit 0
          ;;
        --html)
          ${if (!allowChawan || minimal) then ''
            open_browser "$DOC_ROOT/html/index.html"
          '' else ''
            open_html_tui "$DOC_ROOT/html/index.html"
          ''}
          ;;
        --browser)
          open_browser "$DOC_ROOT/html/index.html"
          ;;
      esac

      QUERY="''${1:-}"
      if [ -n "$QUERY" ]; then
        mapfile -t MATCHES < <(list_docs | grep -i -- "$QUERY" || true)
        if [ "''${#MATCHES[@]}" -eq 1 ]; then
          open_md "$DOC_ROOT/''${MATCHES[0]}"
        elif [ "''${#MATCHES[@]}" -eq 0 ]; then
          echo "kikko-docs: no manual matching '$QUERY' (run 'kikko-docs --list' to view all)" >&2
          exit 1
        fi
      fi

      if [ ! -t 0 ] || [ ! -t 1 ]; then
        open_md "$DOC_ROOT/index.md"
      fi

      ${if minimal then ''
        if command -v fzf >/dev/null 2>&1; then
          SELECTED="$(list_docs | fzf --prompt="KIKKO DOCS // " --query="$QUERY")" || exit 0
          [ -n "$SELECTED" ] || exit 0
          open_md "$DOC_ROOT/$SELECTED"
        else
          list_docs
          exit 0
        fi
      '' else ''
        GLOW_STYLE="''${XDG_CONFIG_HOME:-$HOME/.config}/glow/preto.json"
        SELECTED=$(
          list_docs | "${pkgsSet.fzf}/bin/fzf" \
            --prompt="KIKKO DOCS // " \
            --query="$QUERY" \
            --header="${if allowChawan then "Enter: read manual  |  Ctrl-H: open HTML in cha" else "Enter: read manual  |  Ctrl-H: open HTML in browser"}" \
            --expect="ctrl-h" \
            --preview="if [ -r \"$GLOW_STYLE\" ]; then ${pkgsSet.glow}/bin/glow -s \"$GLOW_STYLE\" \"$DOC_ROOT/{}\" 2>/dev/null; else ${pkgsSet.glow}/bin/glow -s dark \"$DOC_ROOT/{}\" 2>/dev/null; fi || ${pkgsSet.bat}/bin/bat --color=always --style=plain \"$DOC_ROOT/{}\"" \
            --preview-window="right:65%:wrap"
        ) || exit 0

        KEY=$(printf '%s\n' "$SELECTED" | sed -n '1p')
        REL=$(printf '%s\n' "$SELECTED" | sed -n '2p')
        if [ "$KEY" = "ctrl-h" ]; then
          HTML_REL="''${REL%.md}.html"
          if [ -f "$DOC_ROOT/html/$HTML_REL" ]; then
            ${if allowChawan then "open_html_tui" else "open_browser"} "$DOC_ROOT/html/$HTML_REL"
          fi
          ${if allowChawan then "open_html_tui" else "open_browser"} "$DOC_ROOT/html/index.html"
        fi
        [ -n "$REL" ] || exit 0
        open_md "$DOC_ROOT/$REL"
      ''}
    '';

  /**
    Host `kikko-docs` offline documentation viewer package.

    # Type

    ```nix
    Package
    ```
  */
  kikkoDocsCli = mkKikkoDocsCli {
    pkgsSet = pkgs;
    minimal = (kikkoVars.host or {}).minimal or false;
  };
in
{
  inherit
    docsVmSummaries
    docsAppVmSummaries
    defaultDocsGuestProfile
    nixdocApiBundle
    tealdeerOfflineCache
    mkDocsGomplateContext
    mkKikkoDocsBundle
    hostDocsBundle
    mkKikkoDocsCli
    kikkoDocsCli;
}
