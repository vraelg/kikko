# modules/host/rootfs.nix
# =============================================================================
# Kikko Declarative Rootfs Compiler, Shared CLI Base & FUSE-Free Host FHS Farm
# =============================================================================
/**
  Compiles `./rootfs` and Chimera/Void-style `provision = [ install* ... ]`
  directives into declarative `environment.etc` entries and `systemd.tmpfiles.rules`
  (reserving `rsync` strictly for genuinely mutable state paths under `/var`, `/srv`,
  `/opt`, `/home`, and `/root`), defines the shared Host/Guest CLI & scripting quartet
  package base, and synthesizes the FUSE-free Host `/bin` + `/usr/bin` symlink farm
  directly from `config.system.path` and `config.security.wrappers`.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ config
, pkgs
, lib
, repoRoot
, kikkoVars
, vmLib
, hostConfig
, mkKikkoDocsCli
, devUser
, adminUser
, useDoas
, enableDoasSudoShim
}:

let
  /**
    Resolve a mixed package specification (derivations, dotted `pkgs` attribute paths
    like `"libreoffice-fresh"`, `pkgs -> [Package]` functions, `vmLib.patchPkg` functors,
    or nested lists) against an explicit `pkgsSet`.

    # Type

    ```nix
    AttrSet -> ([Any] | (AttrSet -> [Package]) | Package | String) -> [Package]
    ```
  */
  resolvePackageListFor = pkgsSet: pkgSpecs:
    let
      rawList =
        if lib.isFunction pkgSpecs then pkgSpecs pkgsSet
        else if builtins.isList pkgSpecs then pkgSpecs
        else [ pkgSpecs ];
    in
    lib.flatten (map (
      p:
        if builtins.isString p then
          lib.attrByPath (lib.splitString "." p) (throw "Kikko: Package '${p}' not found in pkgs.") pkgsSet
        else if lib.isFunction p then
          p pkgsSet
        else
          p
    ) rawList);

  /**
    Resolve a mixed package specification against the Host `pkgs` package set.

    # Type

    ```nix
    ([Any] | (AttrSet -> [Package]) | Package | String) -> [Package]
    ```
  */
  resolvePackageList = resolvePackageListFor pkgs;

  rootfsConfig = kikkoVars.rootfs or {
    enable       = true;
    source       = repoRoot + "/rootfs";
    targets      = [ "host" ];
    rsyncFlags   = [ "-rlptDc" ];
    autoPatchelf = false;
    compileScdoc = true;
    build        = null;
    routes       = {};
  };

  /**
    Resolve a patch path, derivation, or repository-relative string into a concrete
    Nix path or derivation for `realizeFileAsset` and `mkRootfsSyncBundle`.

    # Type

    ```nix
    (Path | Derivation | String) -> Path | Derivation
    ```
  */
  resolvePatchSource = rawPatch:
    if builtins.isPath rawPatch || lib.isDerivation rawPatch then
      rawPatch
    else if builtins.isString rawPatch then
      let
        rel        = vmLib.cleanRelPath rawPatch;
        rootfsBase = rootfsConfig.source or (repoRoot + "/rootfs");
        candRoot   = repoRoot + "/${rel}";
        candRootfs = rootfsBase + "/${rel}";
      in
      if builtins.pathExists candRoot then candRoot
      else if builtins.pathExists candRootfs then candRootfs
      else throw "Kikko patches: Patch file '${rawPatch}' not found in './${rel}' or './rootfs/${rel}'."
    else
      rawPatch;

  /**
    Realize a provisioning file or directory asset from a `source` path/derivation,
    inline `text` string, or custom `build` script/function, optionally applying
    unified diff `patches` (both single-file and directory `-p<strip>` diffs) at build time.

    # Type

    ```nix
    AttrSet -> Path | Derivation
    ```
  */
  realizeFileAsset = spec:
    let
      name       = spec.name or (builtins.baseNameOf (toString (spec.target or "asset")));
      patchSpecs = if (spec.skipPatches or false) then [] else (spec.patches or []);
      baseAsset  =
        if (spec.build or null) != null then
          if lib.isFunction spec.build then
            let
              r1 = spec.build pkgs;
            in
            if lib.isFunction r1 then r1 (spec.source or null) else r1
          else if builtins.isString spec.build then
            pkgs.runCommand "kikko-asset-${name}" {
              src = spec.source or null;
              nativeBuildInputs = with pkgs; [
                unzip gnutar xz zstd gzip bzip2 p7zip findutils coreutils patchelf patch
              ];
            } spec.build
          else
            spec.build
        else if (spec.text or null) != null then
          pkgs.writeText "kikko-inline-${name}" spec.text
        else if (spec.source or null) != null then
          spec.source
        else
          throw "Kikko: File asset '${name}' (target '${spec.target or ""}') must specify `source`, `text`, or `build`.";
    in
    if patchSpecs == [] then
      baseAsset
    else
      pkgs.runCommand "kikko-patched-${name}" {
        nativeBuildInputs = [ pkgs.patch pkgs.coreutils ];
      } ''
        cp -rL "${baseAsset}" "$out"
        chmod -R u+w "$out"
        ${lib.concatMapStringsSep "\n" (rawP:
          let
            norm       = vmLib.normalizePatchSpec rawP;
            pFile      = resolvePatchSource norm.patch;
            strip      = toString (norm.strip or 1);
            extraFlags = lib.escapeShellArgs (norm.flags or []);
          in ''
            if [ -d "$out" ]; then
              patch --batch --forward -d "$out" -p${strip} ${extraFlags} < "${pFile}"
            else
              patch --batch --forward ${extraFlags} "$out" < "${pFile}"
            fi
          ''
        ) patchSpecs}
      '';

  /**
    Resolve the backing source path or derivation for a normalized `install*`
    provisioning directive, searching `./rootfs/<relPath>` and `./<relPath>` when
    `source` is given as a relative string.

    # Type

    ```nix
    AttrSet -> Path | Derivation | null
    ```
  */
  resolveDirectiveSource = d:
    let
      rawSrc = d.source or null;
      rel    = d.relPath or "";
      rootfsBase = rootfsConfig.source or (repoRoot + "/rootfs");
    in
    if rawSrc == null then
      null
    else if builtins.isPath rawSrc || lib.isDerivation rawSrc then
      rawSrc
    else if builtins.isString rawSrc then
      let
        candRootfs = rootfsBase + "/${rel}";
        candRoot   = repoRoot + "/${rel}";
      in
      if builtins.pathExists candRootfs then candRootfs
      else if builtins.pathExists candRoot then candRoot
      else throw "Kikko ${d._kikkoDirective or "installFile"}: Source path '${rawSrc}' not found in './${rel}' or './rootfs/${rel}'."
    else
      rawSrc;

  /**
    Recursively enumerate static files inside a path-backed `./rootfs/etc` tree
    so they compile into declarative `environment.etc` entries instead of `rsync`.

    # Type

    ```nix
    Path -> String -> [AttrSet]
    ```
  */
  walkStaticEtcDir = dirPath: prefix:
    let
      entries = builtins.readDir dirPath;
    in
    lib.concatMap (
      name:
        if name == ".keep" || name == ".gitignore" then
          []
        else
          let
            kind = entries.${name};
            rel  = if prefix == "" then name else "${prefix}/${name}";
            sub  = dirPath + "/${name}";
          in
          if kind == "directory" then
            walkStaticEtcDir sub rel
          else
            [ { inherit rel; source = sub; } ]
    ) (builtins.attrNames entries);

  /**
    Compile `./rootfs` routing and `provision` `install*` directives into declarative
    `etcEntries` (`environment.etc`) and `tmpfilesRules` (`systemd.tmpfiles.rules`),
    while staging genuinely mutable state paths (`/var`, `/srv`, `/opt`, `/home`,
    `/root`), archive extractions, and globs into `stagedDestTree` + `syncScript`.

    # Type

    ```nix
    {
      targetLabel :: String,
      targetTags :: [String],
      directives ? [Any],
      vmRootfsOverride ? Bool | Path | Derivation | null,
    } -> {
      stagedDestTree :: Derivation,
      syncScript :: String,
      etcEntries :: AttrSet,
      tmpfilesRules :: [String],
    }
    ```
  */
  mkRootfsSyncBundle =
    { targetLabel
    , targetTags
    , directives ? []
    , vmRootfsOverride ? null
    }:
    let
      enabled = rootfsConfig.enable or true;
      baseSrc =
        if builtins.isPath vmRootfsOverride || lib.isDerivation vmRootfsOverride then
          vmRootfsOverride
        else
          (rootfsConfig.source or (repoRoot + "/rootfs"));
      matchesTarget = entryTargets:
        lib.any (t: builtins.elem t targetTags) entryTargets;

      includeFullRootfs =
        if builtins.isBool vmRootfsOverride then
          vmRootfsOverride
        else if vmRootfsOverride != null then
          true
        else
          enabled && matchesTarget (rootfsConfig.targets or [ "host" ]);

      matchedSubtreeRoutes =
        lib.filterAttrs (
          _subpath: routeCfg:
            enabled && matchesTarget (routeCfg.targets or [])
        ) (rootfsConfig.routes or {});

      parsedDirectives = builtins.filter (
        d: (d.targets or null) == null || matchesTarget d.targets
      ) (vmLib.parseProvisionDirectives directives);

      # Normalize each directive and classify it as declarative (`etc` or `tmpfiles`) vs mutable (`rsync`)
      classifiedDirectives = map (
        d:
          let
            kind         = d._kikkoDirective or "installFile";
            rawTarget    = d.target or "/${d.relPath or "asset"}";
            isHomeTarget = lib.hasPrefix "~/" rawTarget;
            targetPath0  =
              if isHomeTarget then
                "/home/${devUser}/${lib.removePrefix "~/" rawTarget}"
              else if lib.hasPrefix "/" rawTarget then
                rawTarget
              else
                "/${rawTarget}";
            mode     = vmLib.normalizeMode (d.mode or "0644");
            owner    = d.user or (if isHomeTarget then devUser else null);
            group    = d.group or (if isHomeTarget then "users" else null);
            ownerStr = if owner != null then owner else "root";
            groupStr = if group != null then group else "root";
            hasGlob  = (d.glob or null) != null && (d.glob or false) != false;
            rawSrc   =
              if kind == "installDir" || kind == "installLink" || (d.text or null) != null then
                null
              else if (d.build or null) != null && !(builtins.isPath (d.source or null) || lib.isDerivation (d.source or null)) then
                null
              else
                resolveDirectiveSource d;
            isDirectorySrc =
              rawSrc != null
              && builtins.isPath rawSrc
              && builtins.pathExists rawSrc
              && (builtins.readFileType rawSrc) == "directory";
            isSingleFile =
              kind != "installDir"
              && kind != "installLink"
              && kind != "installFiles"
              && (d.build or null) == null
              && !(rawSrc != null && lib.isDerivation rawSrc)
              && !(d.extract or false)
              && !hasGlob
              && !isDirectorySrc
              && !(d.autoPatchelf or false);
            isScdocFile =
              isSingleFile
              && (d.compileScdoc or false)
              && (
                lib.hasSuffix ".scd" targetPath0
                || (rawSrc != null && lib.hasSuffix ".scd" (toString rawSrc))
              );
            finalTargetPath =
              if isScdocFile then lib.removeSuffix ".scd" targetPath0 else targetPath0;
            isEtcTarget =
              lib.hasPrefix "/etc/" finalTargetPath && finalTargetPath != "/etc/";
            isDefaultRootOwner =
              (owner == null || owner == "root")
              && (group == null || group == "root");
            isImmutableUsrTarget =
              isDefaultRootOwner
              && lib.hasPrefix "/usr/" finalTargetPath
              && !(lib.hasPrefix "/usr/local/share/fonts/" finalTargetPath);
            placement =
              if kind == "installDir" then "tmpfiles-dir"
              else if kind == "installLink" then (if isEtcTarget then "etc-link" else "tmpfiles-link")
              else if isSingleFile && isEtcTarget then "etc-file"
              else if isSingleFile && isImmutableUsrTarget then "tmpfiles-file"
              else "mutable-rsync";
          in
          {
            inherit
              d
              kind
              targetPath0
              finalTargetPath
              mode
              owner
              group
              ownerStr
              groupStr
              hasGlob
              rawSrc
              isScdocFile
              placement;
          }
      ) parsedDirectives;

      realizeSingleDirectiveFile = item:
        let
          d = item.d;
          rawBuilt = realizeFileAsset {
            name        = d.name or "install-asset";
            source      = item.rawSrc;
            text        = d.text or null;
            build       = d.build or null;
            patches     = d.patches or [];
            skipPatches = false;
          };
          needsTransform = item.isScdocFile || (d.strip or false) || item.placement == "tmpfiles-file";
        in
        if !needsTransform then
          rawBuilt
        else
          pkgs.runCommand "kikko-file-${builtins.baseNameOf item.finalTargetPath}" {
            nativeBuildInputs =
              [ pkgs.coreutils ]
              ++ lib.optional item.isScdocFile pkgs.scdoc
              ++ lib.optional (d.strip or false) pkgs.binutils;
          } ''
            ${if item.isScdocFile then ''
              scdoc < "${rawBuilt}" > "$out"
            '' else ''
              cp -fL "${rawBuilt}" "$out"
            ''}
            ${lib.optionalString (d.strip or false) ''
              chmod u+w "$out"
              strip "$out" 2>/dev/null || true
            ''}
            chmod ${item.mode} "$out"
          '';

      canLiftStaticRootfsEtc =
        includeFullRootfs
        && (rootfsConfig.build or null) == null
        && builtins.isPath baseSrc
        && builtins.pathExists (baseSrc + "/etc");

      staticRootfsEtcList =
        if canLiftStaticRootfsEtc then walkStaticEtcDir (baseSrc + "/etc") "" else [];

      staticRootfsEtcAttrs = builtins.listToAttrs (
        map (e: {
          name  = e.rel;
          value = { source = e.source; };
        }) staticRootfsEtcList
      );

      directiveEtcAttrs = builtins.listToAttrs (
        lib.concatMap (
          item:
            let
              etcRel = lib.removePrefix "/etc/" item.finalTargetPath;
              ownerAttrs =
                (lib.optionalAttrs (item.owner != null) { user = item.owner; })
                // (lib.optionalAttrs (item.group != null) { group = item.group; });
            in
            if item.placement == "etc-link" then [
              {
                name  = etcRel;
                value = { source = toString (item.d.linkTarget or ""); } // ownerAttrs;
              }
            ] else if item.placement == "etc-file" then [
              {
                name  = etcRel;
                value = {
                  source = realizeSingleDirectiveFile item;
                  mode   = item.mode;
                } // ownerAttrs;
              }
            ] else []
        ) classifiedDirectives
      );

      etcEntries = staticRootfsEtcAttrs // directiveEtcAttrs;

      tmpfilesRules = lib.concatMap (
        item:
          if item.placement == "tmpfiles-dir" then [
            "d ${item.finalTargetPath} ${item.mode} ${item.ownerStr} ${item.groupStr} -"
          ] else if item.placement == "tmpfiles-link" then [
            "L+ ${item.finalTargetPath} - ${item.ownerStr} ${item.groupStr} - ${toString (item.d.linkTarget or "")}"
          ] else if item.placement == "tmpfiles-file" then [
            "L+ ${item.finalTargetPath} - ${item.ownerStr} ${item.groupStr} - ${realizeSingleDirectiveFile item}"
          ] else []
      ) classifiedDirectives;

      mutableItems = builtins.filter (item: item.placement == "mutable-rsync") classifiedDirectives;

      serviceEnableCommands = lib.concatStringsSep "\n" (
        lib.concatMap (
          item:
            let d = item.d; in
            if item.kind == "installService" && ((d.enable or false) || (d.start or false)) then [
              (if (d.isUserService or false) then
                "${pkgs.systemd}/bin/systemctl --user --global enable ${lib.escapeShellArg (d.unitName or "")} 2>/dev/null || true"
              else
                "if [ -d /run/systemd/system ]; then ${pkgs.systemd}/bin/systemctl daemon-reload 2>/dev/null || true; ${pkgs.systemd}/bin/systemctl enable ${lib.optionalString (d.start or false) "--now "}${lib.escapeShellArg (d.unitName or "")} 2>/dev/null || true; else ${pkgs.systemd}/bin/systemctl enable ${lib.escapeShellArg (d.unitName or "")} 2>/dev/null || true; fi")
            ] else []
        ) classifiedDirectives
      );

      hasNonEmptyStaticRootfs =
        if !includeFullRootfs then
          false
        else if (rootfsConfig.build or null) != null || !(builtins.isPath baseSrc) then
          true
        else if !(builtins.pathExists baseSrc) then
          false
        else
          let
            topEntries = removeAttrs (builtins.readDir baseSrc) (
              [ ".keep" ".gitignore" ] ++ lib.optional canLiftStaticRootfsEtc "etc"
            );
          in
          builtins.attrNames topEntries != [];

      hasMutablePayload =
        hasNonEmptyStaticRootfs
        || (builtins.attrNames matchedSubtreeRoutes != [])
        || (mutableItems != []);

      hasMutableEtcPayload =
        builtins.any (item: lib.hasPrefix "/etc/" item.finalTargetPath || item.finalTargetPath == "/etc") mutableItems
        || builtins.any (rel: rel == "etc" || lib.hasPrefix "etc/" rel) (builtins.attrNames matchedSubtreeRoutes)
        || (includeFullRootfs && ((rootfsConfig.build or null) != null || !(builtins.isPath baseSrc)));

      needsAutoPatchelf =
        (includeFullRootfs && (rootfsConfig.autoPatchelf or false))
        || (lib.any (r: r.autoPatchelf or false) (builtins.attrValues matchedSubtreeRoutes))
        || (lib.any (item: item.d.autoPatchelf or false) mutableItems);

      baseRootfsTree =
        if (rootfsConfig.build or null) != null then
          realizeFileAsset {
            name   = "rootfs-built-${targetLabel}";
            source = baseSrc;
            build  = rootfsConfig.build;
          }
        else
          baseSrc;

      directiveInstallCommands = lib.concatMapStringsSep "\n" (
        item:
          let
            d               = item.d;
            kind            = item.kind;
            targetPath      = item.targetPath0;
            finalTargetPath =
              if (d.compileScdoc or false) && lib.hasSuffix ".scd" targetPath then
                lib.removeSuffix ".scd" targetPath
              else
                targetPath;
            destInOut   = "$out${targetPath}";
            parentInOut = builtins.dirOf destInOut;
            mode        = item.mode;
            owner       = item.owner;
            group       = item.group;
            ownerStr    = item.ownerStr;
            groupStr    = item.groupStr;
            hasGlob     = item.hasGlob;
            globPattern = if builtins.isString (d.glob or null) then d.glob else "*";
            cpTreeFlag  = if (d.symlinks or true) then "-rP" else "-rL";
            builtSrc    = realizeFileAsset {
              name        = d.name or "install-asset";
              source      = item.rawSrc;
              text        = d.text or null;
              build       = d.build or null;
              patches     = d.patches or [];
              skipPatches = d.extract or false;
            };
            postExtractPatchCommands = lib.concatMapStringsSep "\n" (rawP:
              let
                norm       = vmLib.normalizePatchSpec rawP;
                pFile      = resolvePatchSource norm.patch;
                strip      = toString (norm.strip or 1);
                extraFlags = lib.escapeShellArgs (norm.flags or []);
              in ''
                chmod -R u+w "${destInOut}"
                patch --batch --forward -d "${destInOut}" -p${strip} ${extraFlags} < "${pFile}"
              ''
            ) (d.patches or []);
          in ''
            mkdir -p "${parentInOut}"
            if [ "${lib.boolToString (d.extract or false)}" = "true" ] && [ ! -d "${builtSrc}" ]; then
              mkdir -p "${destInOut}"
              case "${builtSrc}" in
                *.zip) 7z x "${builtSrc}" -o"${destInOut}" >/dev/null 2>&1 || unzip -q "${builtSrc}" -d "${destInOut}" ;;
                *.7z)  7z x "${builtSrc}" -o"${destInOut}" >/dev/null 2>&1 ;;
                *.tar*) tar -xf "${builtSrc}" -C "${destInOut}" ;;
                *) cp -rL "${builtSrc}" "${destInOut}/" ;;
              esac
              ${postExtractPatchCommands}
              find "${destInOut}" -type d -exec chmod 0755 {} +
              ${if (d ? mode) then ''
                find "${destInOut}" -type f -exec chmod ${mode} {} +
              '' else ''
                # Preserve executable bits (`+x`) on extracted binaries/scripts while ensuring readable perms
                find "${destInOut}" -type f -exec chmod u+rw,go+r,go-w {} +
              ''}
            elif [ "${lib.boolToString (d.compileScdoc or false)}" = "true" ] && [[ "${toString builtSrc}" == *.scd ]]; then
              scdoc < "${builtSrc}" > "${lib.removeSuffix ".scd" destInOut}"
              chmod ${mode} "${lib.removeSuffix ".scd" destInOut}"
            elif [ "${lib.boolToString hasGlob}" = "true" ] && [ -d "${builtSrc}" ]; then
              mkdir -p "${destInOut}"
              find "${builtSrc}" -maxdepth 1 -mindepth 1 -name ${lib.escapeShellArg globPattern} -exec cp ${cpTreeFlag} {} "${destInOut}/" \;
              find "${destInOut}" -type d -exec chmod 0755 {} +
              find "${destInOut}" -type f -exec chmod ${mode} {} +
            elif [ -d "${builtSrc}" ]; then
              mkdir -p "${destInOut}"
              cp ${cpTreeFlag} "${builtSrc}/." "${destInOut}/"
              find "${destInOut}" -type d -exec chmod 0755 {} +
              find "${destInOut}" -type f -exec chmod ${mode} {} +
            else
              cp -fL "${builtSrc}" "${destInOut}"
              chmod ${mode} "${destInOut}"
            fi
            ${lib.optionalString (d.strip or false) ''
              strip "${destInOut}" 2>/dev/null || true
            ''}
            if [ ! -d "${destInOut}" ]; then
              printf '%s\n' ${lib.escapeShellArg "${pkgs.coreutils}/bin/chmod ${mode} ${lib.escapeShellArg finalTargetPath} 2>/dev/null || true"} >> "$out/.kikko-chown-manifest"
            fi
            ${lib.optionalString (owner != null || group != null) ''
              printf '%s\n' ${lib.escapeShellArg "${pkgs.coreutils}/bin/chown -R ${ownerStr}:${groupStr} ${lib.escapeShellArg finalTargetPath} 2>/dev/null || true"} >> "$out/.kikko-chown-manifest"
            ''}
            ${lib.optionalString (kind == "installTmpfiles") ''
              printf '%s\n' ${lib.escapeShellArg "${pkgs.systemd}/bin/systemd-tmpfiles --create ${lib.escapeShellArg finalTargetPath} 2>/dev/null || true"} >> "$out/.kikko-chown-manifest"
            ''}
            ${lib.optionalString (kind == "installSysusers") ''
              printf '%s\n' ${lib.escapeShellArg "${pkgs.systemd}/bin/systemd-sysusers ${lib.escapeShellArg finalTargetPath} 2>/dev/null || true"} >> "$out/.kikko-chown-manifest"
            ''}
          ''
      ) mutableItems;

      subtreeInstallCommands = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          subpath: _routeCfg:
            let
              cleanSub = vmLib.cleanRelPath subpath;
            in ''
              if [ -e "${baseRootfsTree}/${cleanSub}" ]; then
                mkdir -p "$(dirname "$out/${cleanSub}")"
                cp -rL "${baseRootfsTree}/${cleanSub}" "$out/${cleanSub}"
              fi
            ''
        ) matchedSubtreeRoutes
      );

      stagedDestTree = pkgs.stdenv.mkDerivation {
        pname = "kikko-rootfs-${targetLabel}";
        version = "1.0.0";
        dontUnpack = true;
        dontStrip = true;
        nativeBuildInputs =
          (with pkgs; [ rsync scdoc unzip p7zip gnutar xz zstd gzip bzip2 findutils coreutils patch ])
          ++ lib.optional needsAutoPatchelf pkgs.autoPatchelfHook;
        buildInputs =
          lib.optionals needsAutoPatchelf (with pkgs; [
            stdenv.cc.cc.lib zlib openssl glib libuv curl
          ]);
        installPhase = ''
          mkdir -p "$out"
          touch "$out/.kikko-chown-manifest"

          ${lib.optionalString hasNonEmptyStaticRootfs ''
            if [ -d "${baseRootfsTree}" ]; then
              rsync -rlptD \
                --exclude='.keep' \
                --exclude='.gitignore' \
                ${lib.optionalString canLiftStaticRootfsEtc "--exclude='/etc'"} \
                "${baseRootfsTree}/" "$out/"
            fi
          ''}

          ${subtreeInstallCommands}
          ${directiveInstallCommands}

          # Automatically unpack any font archives (*.zip, *.7z, *.tar.*) dropped into font directories inside rootfs
          for fdir in "$out/usr/local/share/fonts" "$out/usr/share/fonts" "$out/home/${devUser}/.local/share/fonts"; do
            if [ -d "$fdir" ]; then
              while IFS= read -r -d ''' arch; do
                dest_sub="''${arch%.*}"
                mkdir -p "$dest_sub"
                case "$arch" in
                  *.zip) 7z x "$arch" -o"$dest_sub" >/dev/null 2>&1 || unzip -q "$arch" -d "$dest_sub" ;;
                  *.7z)  7z x "$arch" -o"$dest_sub" >/dev/null 2>&1 ;;
                  *.tar*) tar -xf "$arch" -C "$dest_sub" ;;
                esac
                rm -f "$arch"
              done < <(find "$fdir" -type f \( -iname '*.zip' -o -iname '*.7z' -o -iname '*.tar.*' -o -iname '*.tgz' \) -print0)
            fi
          done

          # Automatically compile any *.scd man page sources inside mutable rootfs subtrees
          ${lib.optionalString (rootfsConfig.compileScdoc or true) ''
            while IFS= read -r -d ''' scd_file; do
              scdoc < "$scd_file" > "''${scd_file%.scd}"
              rm -f "$scd_file"
            done < <(find "$out" -type f -name '*.scd' -print0)
          ''}

          rm -f "$out/.keep" "$out/.gitignore"
          (cd "$out" && find . -mindepth 1 \( -type f -o -type l \) ! -name '.kikko-chown-manifest' ! -name '.kikko-files-manifest' | sed 's|^\./||' | sort -u > "$out/.kikko-files-manifest")
        '';
      };

      rsyncFlagsStr = lib.escapeShellArgs (rootfsConfig.rsyncFlags or [ "-rlptDc" ]);

      mutableSyncBody = lib.optionalString hasMutablePayload ''
        if [ -d "${stagedDestTree}" ]; then
          for _home_pair in "/home/${devUser}:${devUser}" "/home/${adminUser}:${adminUser}"; do
            _hdir="''${_home_pair%%:*}"
            _husr="''${_home_pair##*:}"
            if [ ! -d "$_hdir" ]; then
              ${pkgs.coreutils}/bin/install -d -m 0700 -o "$_husr" -g users "$_hdir" 2>/dev/null || true
            fi
          done
          mkdir -p /var/lib/kikko

          BACKUP_ROOT="/var/lib/kikko/rootfs-backups"
          BACKUP_DIR="''${BACKUP_ROOT}/$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)-$$"

          prune_empty_parents() {
            local dir="$1"
            while [ -n "$dir" ] && [ "$dir" != "/" ] && [ "$dir" != "." ]; do
              case "$dir" in
                /etc|/usr|/usr/local|/usr/local/bin|/usr/local/lib|/usr/local/include|/usr/local/share|/usr/local/share/fonts|/usr/local/share/man|/usr/local/share/doc|/usr/local/share/licenses|/usr/share|/usr/share/fonts|/home|"/home/${devUser}"|"/home/${adminUser}"|/var|/var/lib|/srv|/opt|/bin|/sbin|/lib|/lib64)
                  break
                  ;;
              esac
              ${pkgs.coreutils}/bin/rmdir "$dir" 2>/dev/null || break
              dir="$(${pkgs.coreutils}/bin/dirname "$dir")"
            done
          }

          if [ -f /var/lib/kikko/rootfs-manifest ] && [ -f "${stagedDestTree}/.kikko-files-manifest" ]; then
            while IFS= read -r old_rel; do
              [ -n "$old_rel" ] || continue
              if ! ${pkgs.gnugrep}/bin/grep -Fxq "$old_rel" "${stagedDestTree}/.kikko-files-manifest"; then
                if [ -e "/$old_rel" ] || [ -L "/$old_rel" ]; then
                  ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "''${BACKUP_DIR}/''${old_rel}")"
                  ${pkgs.coreutils}/bin/mv -f "/$old_rel" "''${BACKUP_DIR}/''${old_rel}" 2>/dev/null || rm -f "/$old_rel" 2>/dev/null || true
                fi
                prune_empty_parents "$(${pkgs.coreutils}/bin/dirname "/$old_rel")"
              fi
            done < /var/lib/kikko/rootfs-manifest
          fi

          if [ -n "$(${pkgs.findutils}/bin/find "${stagedDestTree}" -mindepth 1 ! -name '.kikko-chown-manifest' ! -name '.kikko-files-manifest' -print -quit 2>/dev/null)" ]; then
            ${pkgs.rsync}/bin/rsync ${rsyncFlagsStr} \
              --backup \
              --backup-dir="''${BACKUP_DIR}" \
              ${lib.optionalString (!hasMutableEtcPayload) "--exclude='/etc' --exclude='/etc/**'"} \
              --exclude='.keep' \
              --exclude='.gitignore' \
              --exclude='.kikko-chown-manifest' \
              --exclude='.kikko-files-manifest' \
              "${stagedDestTree}/" "/"
            if [ -d "${stagedDestTree}/home/${devUser}" ]; then
              (cd "${stagedDestTree}" && ${pkgs.findutils}/bin/find "home/${devUser}" -mindepth 1 -print0) | while IFS= read -r -d ''' rel; do
                ${pkgs.coreutils}/bin/chown -h ${devUser}:users "/$rel" 2>/dev/null || true
              done
            fi
            if [ -d "${stagedDestTree}/home/${adminUser}" ]; then
              (cd "${stagedDestTree}" && ${pkgs.findutils}/bin/find "home/${adminUser}" -mindepth 1 -print0) | while IFS= read -r -d ''' rel; do
                ${pkgs.coreutils}/bin/chown -h ${adminUser}:users "/$rel" 2>/dev/null || true
              done
            fi
            if [ -s "${stagedDestTree}/.kikko-chown-manifest" ]; then
              ${pkgs.bash}/bin/bash "${stagedDestTree}/.kikko-chown-manifest"
            fi
            if [ -d "${stagedDestTree}/usr/local/share/fonts" ] || [ -d "${stagedDestTree}/usr/share/fonts" ] || [ -d "${stagedDestTree}/home/${devUser}/.local/share/fonts" ]; then
              ${pkgs.fontconfig}/bin/fc-cache -f >/dev/null 2>&1 || true
            fi
          fi

          if [ -d "''${BACKUP_ROOT}" ]; then
            ${pkgs.findutils}/bin/find "''${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d | ${pkgs.coreutils}/bin/sort -r | ${pkgs.coreutils}/bin/tail -n +11 | while IFS= read -r old_bkp; do
              [ -n "$old_bkp" ] && rm -rf "$old_bkp" 2>/dev/null || true
            done
          fi

          if [ -f "${stagedDestTree}/.kikko-files-manifest" ]; then
            cp -f "${stagedDestTree}/.kikko-files-manifest" /var/lib/kikko/rootfs-manifest
          fi
        fi
      '';

      syncScript =
        lib.concatStringsSep "\n" (builtins.filter (s: s != "") [
          mutableSyncBody
          serviceEnableCommands
        ]);
    in
    {
      inherit stagedDestTree syncScript etcEntries tmpfilesRules;
    };

  /**
    Staged `./rootfs` and `host.provision` overlay bundle for the Host hypervisor.

    # Type

    ```nix
    {
      stagedDestTree :: Derivation,
      syncScript :: String,
      etcEntries :: AttrSet,
      tmpfilesRules :: [String],
    }
    ```
  */
  hostRootfsBundle = mkRootfsSyncBundle {
    targetLabel = "host";
    targetTags  = [ "host" "all" ];
    directives  = hostConfig.provision or [];
  };

  /**
    Resolved list of extra Host packages declared via `kikkoVars.host.extraPackages`.

    # Type

    ```nix
    [Package]
    ```
  */
  hostResolvedExtraPackages = resolvePackageList (hostConfig.extraPackages or []);

  /**
    Construct the lean minimal Guest VM package base used by compartmentalized
    desktop GUI App VMs (`isAppVm = true`) and stripped-down minimal Guests.
    Omits extra shells, Host storage/firewall admin tools, terminal multiplexers,
    and the Host scripting quartet so App VM SquashFS/EROFS closures stay compact.

    # Type

    ```nix
    AttrSet -> [Package]
    ```
  */
  mkGuestMinimalPackages = pkgsSet:
    (with pkgsSet; [
      cacert
      coreutils
      curl
      diffutils
      file
      findutils
      gawk
      gnugrep
      gnused
      gnutar
      gzip
      iproute2
      iputils
      kbd
      less
      ncurses
      openresolv
      openssh
      procps
      psmisc
      util-linux
      vim
      which
      xz
      zstd
    ])
    ++ lib.optionals (useDoas && enableDoasSudoShim) [ pkgsSet.doas-sudo-shim ];

  /**
    Construct the Sandbox developer Guest VM CLI base paired with the shared
    scripting quartet gated explicitly on `vmLanguages` (never coupled to Host
    defaults or another VM's `primaryVm`).

    # Type

    ```nix
    { pkgsSet ? AttrSet, vmLanguages :: AttrSet } -> [Package]
    ```
  */
  mkGuestDevPackages = { pkgsSet ? pkgs, vmLanguages }:
    (with pkgsSet; [
      alacritty.terminfo
      aria2
      ast-grep
      bat
      bc
      bottom
      bubblewrap
      bzip2
      cacert
      chawan
      choose
      coreutils
      curl
      delta
      diffr
      diffutils
      dnsutils
      dos2unix
      duf
      dust
      ed
      elvish
      eza
      fd
      file
      findutils
      fish
      foot.terminfo
      fzf
      gawk
      gettext
      git
      git-prole
      glow
      gnugrep
      gnupg
      gnused
      gnutar
      groff
      gzip
      htop
      icdiff
      iproute2
      iputils
      jq
      just
      kbd
      (mkKikkoDocsCli pkgsSet)
      kitty.terminfo
      less
      lsof
      lz4
      man-pages
      man-pages-posix
      moreutils
      ncurses
      nushell
      openresolv
      openssh
      openssl
      ouch
      p7zip
      patch
      peru
      pinentry-tty
      prek
      procps
      procs
      prose
      proxychains-ng
      psmisc
      pv
      pwgen
      ripgrep
      rlwrap
      rsync
      scdoc
      sd
      shellcheck
      socat
      spleen
      sqlite-interactive
      strace
      tealdeer
      texinfo
      tmux
      tree
      units
      unzip
      util-linux
      vim
      watchexec
      wezterm.terminfo
      wget
      which
      whois
      xz
      zellij
      zellij-send-keys
      zip
      zstd
    ])
    # Guest-scoped scripting quartet strictly honoring this VM's `languages.*`
    ++ lib.optionals (vmLanguages.lua or false) (with pkgsSet; [
      lua lua5_5 luajit
    ])
    ++ lib.optionals (vmLanguages.fennel or false) [
      pkgsSet.luaPackages.fennel
    ]
    ++ lib.optionals (vmLanguages.janet or false) [
      pkgsSet.janet
    ]
    ++ lib.optionals (vmLanguages.perl or false) (with pkgsSet; [
      perl perlPackages.Appcpanminus perlPackages.PerlCritic perlPackages.PerlTidy
      rakudo zef
    ])
    ++ lib.optionals (useDoas && enableDoasSudoShim) [ pkgsSet.doas-sudo-shim ]
    ++ lib.optional ((pkgsSet ? comview) && (builtins.tryEval pkgsSet.comview).success) pkgsSet.comview
    ++ lib.optional ((kikkoVars.gitPager or "delta") == "difftastic" && (pkgsSet ? difftastic) && (builtins.tryEval pkgsSet.difftastic).success) pkgsSet.difftastic
    ++ lib.optional ((kikkoVars.gitPager or "delta") == "diff-so-fancy" && (pkgsSet ? diff-so-fancy) && (builtins.tryEval pkgsSet.diff-so-fancy).success) pkgsSet.diff-so-fancy;

  /**
    Construct the Desktop Host core CLI and unconditional Host scripting quartet
    (`lua`, `lua5_5`, `luajit`, `fennel`, `janet`, `perl`, `cpanm`, `perlcritic`,
    `perltidy`, `rakudo`, `zef`) — strictly decoupled from any Guest VM's `languages`.

    Note: eBPF kprobe tracers (`pwru`) are intentionally omitted here because the
    Host kernel enforces `KPROBES = no`; `pwru` lives in Guest `domains.netadmin`/`pentest`.

    # Type

    ```nix
    AttrSet -> [Package]
    ```
  */
  mkCommonPackages = pkgsSet:
    (with pkgsSet; [
      alacritty.terminfo
      aria2
      ast-grep
      bat
      bc
      borgbackup
      bottom
      bubblewrap
      bzip2
      cacert
      chawan
      choose
      chrony
      coreutils
      cryptsetup
      curl
      delta
      diffr
      diffutils
      dnscrypt-proxy
      dnsutils
      dos2unix
      duf
      dust
      ed
      elvish
      exfatprogs
      eza
      fd
      file
      findutils
      fish
      foot.terminfo
      fzf
      gawk
      gettext
      git
      git-prole
      glow
      gnugrep
      gnupg
      gnused
      gnutar
      gptfdisk
      groff
      gzip
      htop
      icdiff
      iproute2
      iputils
      jq
      just
      kbd
      (mkKikkoDocsCli pkgsSet)
      kitty.terminfo
      kmod
      ldns
      less
      linuxquota
      lsof
      lz4
      man-pages
      man-pages-posix
      moreutils
      multipath-tools
      ncurses
      nftables
      nushell
      nvme-cli
      openresolv
      openssh
      openssl
      ouch
      p7zip
      patch
      pciutils
      peru
      pinentry-tty
      prek
      procps
      procs
      prose
      proxychains-ng
      psmisc
      pv
      pwgen
      ripgrep
      rlwrap
      rsync
      scdoc
      sd
      shellcheck
      socat
      spleen
      sqlite-interactive
      strace
      tealdeer
      texinfo
      tmux
      tree
      units
      unzip
      usbutils
      util-linux
      vim
      watchexec
      wezterm.terminfo
      wget
      which
      whois
      wireguard-tools
      xz
      zellij
      zellij-send-keys
      zip
      zstd
      # Unconditional Host scripting quartet: Lua, Fennel, Janet, Perl + Raku
      lua
      lua5_5
      luajit
      luaPackages.fennel
      janet
      perl
      perlPackages.Appcpanminus
      perlPackages.PerlCritic
      perlPackages.PerlTidy
      rakudo
      zef
    ])
    ++ lib.optionals (useDoas && enableDoasSudoShim) [ pkgsSet.doas-sudo-shim ]
    ++ lib.optional ((pkgsSet ? comview) && (builtins.tryEval pkgsSet.comview).success) pkgsSet.comview
    ++ lib.optional ((kikkoVars.gitPager or "delta") == "difftastic" && (pkgsSet ? difftastic) && (builtins.tryEval pkgsSet.difftastic).success) pkgsSet.difftastic
    ++ lib.optional ((kikkoVars.gitPager or "delta") == "diff-so-fancy" && (pkgsSet ? diff-so-fancy) && (builtins.tryEval pkgsSet.diff-so-fancy).success) pkgsSet.diff-so-fancy;

  /**
    Core CLI and scripting package set shared between the neutered Host hypervisor
    and unpatched Sandbox Guest VMs (including Lua, Fennel, Janet, and Perl/Raku when enabled).

    # Type

    ```nix
    [Package]
    ```
  */
  commonPackages = mkCommonPackages pkgs;

  /**
    Stripped-down minimal Host CLI package set active when `host.minimal = true`
    (omits extra shells, modern CLI UX wrappers, and desktop utilities while preserving
    standalone Vim, core POSIX/crypto/storage/network/airlock tooling, and Janet).

    # Type

    ```nix
    [Package]
    ```
  */
  minimalHostPackages =
    (with pkgs; [
      cacert
      coreutils
      cryptsetup
      curl
      diffutils
      dosfstools
      e2fsprogs
      efibootmgr
      ethtool
      file
      findutils
      gawk
      git
      gnugrep
      gnupg
      gnused
      gnutar
      gptfdisk
      gzip
      iproute2
      iputils
      janet
      jq
      kbd
      (mkKikkoDocsCli { pkgsSet = pkgs; minimal = true; })
      kmod
      less
      linuxquota
      ncurses
      nftables
      nvme-cli
      openresolv
      openssh
      openssl
      parted
      pciutils
      pinentry-tty
      procps
      psmisc
      rsync
      smartmontools
      spleen
      tmux
      usbutils
      util-linux
      vim
      which
      wireguard-tools
      xz
      zstd
    ])
    ++ lib.optionals (useDoas && enableDoasSudoShim) [ pkgs.doas-sudo-shim ];
in
{
  inherit
    resolvePackageListFor
    resolvePackageList
    realizeFileAsset
    mkRootfsSyncBundle
    hostRootfsBundle
    hostResolvedExtraPackages
    mkCommonPackages
    commonPackages
    mkGuestMinimalPackages
    mkGuestDevPackages
    minimalHostPackages;
}
