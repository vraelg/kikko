# modules/host/gomplate.nix
# =============================================================================
# Kikko Gomplate Context Sanitization & Directory Tree Renderers
# =============================================================================
/**
  Constructs JSON-safe `gomplate` template contexts and build-time directory tree
  renderers (`renderGomplateTree`, `renderedEtcDir`, `mkRenderedDotfilesDir`)
  shared across the Kikko Host hypervisor and Guest VM profiles.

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
, pamCfg
, serialConsoleCfg
, privCmd
, grubUser
, tmpNoexec
, languages
, lsp
, helix
, gui
, cross
}:

let
  /**
    Predicate testing whether a Nix value can be serialized directly via `builtins.toJSON`
    for `gomplate` template contexts (excluding derivations, functions, functors, and
    internal provisioning directive records).

    # Type

    ```nix
    Any -> Bool
    ```
  */
  isJsonSafeValue = v:
    builtins.isString v
    || builtins.isInt v
    || builtins.isFloat v
    || builtins.isBool v
    || (builtins.isList v && builtins.all isJsonSafeValue v)
    || (
      builtins.isAttrs v
      && !(lib.isDerivation v)
      && !(v ? __functor)
      && !(v ? _kikkoDirectiveFn)
      && !(v ? _kikkoPartialDirective)
    );

  /**
    Recursively sanitize any Nix value (`AttrSet`, `List`, or JSON primitive)
    by stripping non-JSON-safe entries (`isJsonSafeValue`).

    # Type

    ```nix
    Any -> Any
    ```
  */
  sanitizeJsonValue = v:
    if builtins.isAttrs v then
      sanitizeForJson v
    else if builtins.isList v then
      map sanitizeJsonValue (builtins.filter isJsonSafeValue v)
    else
      v;

  /**
    Recursively filter an attribute set down to `isJsonSafeValue` entries suitable
    for `builtins.toJSON`.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  sanitizeForJson = attrs:
    lib.mapAttrs (
      _k: sanitizeJsonValue
    ) (lib.filterAttrs (_k: isJsonSafeValue) attrs);

  facterReportPath = repoRoot + "/hardware-facter.json";
  rawFacterData =
    if (storagePlan.portable or false) then
      null
    else if builtins.isAttrs (kikkoVars._facterReportOverride or null) then
      kikkoVars._facterReportOverride
    else if builtins.pathExists facterReportPath then
      let
        parsed = builtins.tryEval (builtins.fromJSON (builtins.readFile facterReportPath));
      in
      if parsed.success && builtins.isAttrs parsed.value then parsed.value else null
    else
      null;

  safeFacterStr = fallback: v:
    if builtins.isString v && v != "" then v
    else if builtins.isAttrs v && builtins.isString (v.name or null) && v.name != "" then v.name
    else if builtins.isList v && v != [] && builtins.isString (builtins.head v) then builtins.head v
    else fallback;

  hexDigitVal = {
    "0" = 0; "1" = 1; "2" = 2; "3" = 3; "4" = 4; "5" = 5; "6" = 6; "7" = 7;
    "8" = 8; "9" = 9; "a" = 10; "b" = 11; "c" = 12; "d" = 13; "e" = 14; "f" = 15;
  };

  hexToInt = s:
    builtins.foldl' (acc: ch: acc * 16 + (hexDigitVal.${ch} or 0)) 0
      (lib.stringToCharacters (lib.toLower s));

  sysfsBusIdToPrime = raw:
    if !(builtins.isString raw) || raw == "" then ""
    else
      let
        m = builtins.match "^([0-9A-Fa-f]{4}:)?([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2})\\.([0-9A-Fa-f])$" raw;
      in
      if m == null then ""
      else "PCI:${toString (hexToInt (builtins.elemAt m 1))}:${toString (hexToInt (builtins.elemAt m 2))}:${toString (hexToInt (builtins.elemAt m 3))}";

  /**
    Parse a raw `nixos-facter` JSON report attribute set (or `null`) into a
    deterministic, JSON-safe hardware summary consumed by both Host GPU auto-selection
    (`modules/host/default.nix`) and Gomplate templates (`RECOVERY.md.tmpl`).

    # Type

    ```nix
    (AttrSet | null) -> AttrSet
    ```

    # Inputs

    `report`
    : Parsed `hardware-facter.json` attribute set, or `null` when absent / portable mode.
  */
  parseFacterReport = report:
    if report == null || !(builtins.isAttrs report) then {
      hasFacter          = false;
      cpuVendor          = if (storagePlan.portable or false) then "auto" else (kikkoVars.cpuVendor or "intel");
      hasIntelGpu        = false;
      hasAmdGpu          = false;
      hasNvidiaGpu       = false;
      isHybridGpu        = false;
      detectedGpuSummary = "unknown";
      nvidiaPrimeBusId   = "";
      intelPrimeBusId    = "";
      amdPrimeBusId      = "";
      gpus               = [];
      blockDevices       = [];
    } else
      let
        hw = if builtins.isAttrs (report.hardware or null) then report.hardware else {};
        rawGpus = if builtins.isList (hw.graphics_card or null) then hw.graphics_card else [];
        rawDisks = if builtins.isList (hw.disk or null) then hw.disk else [];
        rawCpus = if builtins.isList (hw.cpu or null) then hw.cpu else [];
        firstCpuVendor =
          if rawCpus != [] && builtins.isAttrs (builtins.head rawCpus) then
            safeFacterStr (kikkoVars.cpuVendor or "intel") ((builtins.head rawCpus).vendor_name or null)
          else
            (kikkoVars.cpuVendor or "intel");

        classifyGpu = g:
          let
            vendor     = safeFacterStr "unknown" (g.vendor_name or (g.vendor or null));
            model      = safeFacterStr "unknown" (g.device_name or (g.model or null));
            driver     = safeFacterStr "unknown" (g.driver or (g.driver_modules or null));
            busId      = safeFacterStr "" (g.sysfs_bus_id or (g.bus_id or null));
            primeBusId = sysfsBusIdToPrime busId;
            vendorId   = if builtins.isInt (g.vendor_id or null) then g.vendor_id else 0;
            vLow       = lib.toLower vendor;
            dLow       = lib.toLower driver;
            isIntel =
              vendorId == 32902
              || lib.hasInfix "intel" vLow
              || builtins.elem dLow [ "i915" "xe" ];
            isAmd =
              vendorId == 4098
              || lib.hasInfix "amd" vLow
              || lib.hasInfix "advanced micro devices" vLow
              || lib.hasInfix "ati technologies" vLow
              || builtins.elem dLow [ "amdgpu" "radeon" ];
            isNvidia =
              vendorId == 4318
              || lib.hasInfix "nvidia" vLow
              || builtins.elem dLow [ "nvidia" "nouveau" ];
            vendorClass =
              if isNvidia then "nvidia"
              else if isAmd then "amd"
              else if isIntel then "intel"
              else "other";
          in {
            inherit vendor model driver busId primeBusId vendorClass;
          };

        gpus = map classifyGpu (builtins.filter builtins.isAttrs rawGpus);
        hasIntelGpu  = builtins.any (g: g.vendorClass == "intel") gpus;
        hasAmdGpu    = builtins.any (g: g.vendorClass == "amd") gpus;
        hasNvidiaGpu = builtins.any (g: g.vendorClass == "nvidia") gpus;
        isHybridGpu  =
          (hasNvidiaGpu && (hasIntelGpu || hasAmdGpu))
          || (hasIntelGpu && hasAmdGpu);
        detectedGpuSummary =
          if hasNvidiaGpu && hasIntelGpu then "hybrid-intel-nvidia"
          else if hasNvidiaGpu && hasAmdGpu then "hybrid-amd-nvidia"
          else if hasIntelGpu && hasAmdGpu then "hybrid-intel-amd"
          else if hasNvidiaGpu then "nvidia"
          else if hasAmdGpu then "amd"
          else if hasIntelGpu then "intel"
          else "unknown";
        firstPrimeFor = cls:
          let
            matches = builtins.filter (g: g.vendorClass == cls && g.primeBusId != "") gpus;
          in
          if matches != [] then (builtins.head matches).primeBusId else "";
      in {
        hasFacter          = true;
        cpuVendor          = firstCpuVendor;
        inherit hasIntelGpu hasAmdGpu hasNvidiaGpu isHybridGpu detectedGpuSummary gpus;
        nvidiaPrimeBusId   = firstPrimeFor "nvidia";
        intelPrimeBusId    = firstPrimeFor "intel";
        amdPrimeBusId      = firstPrimeFor "amd";
        blockDevices = map (d: {
          vendor = safeFacterStr "unknown" (d.vendor_name or (d.vendor or null));
          model  = safeFacterStr "unknown" (d.device_name or (d.model or null));
          driver = safeFacterStr "unknown" (d.driver or (d.driver_modules or null));
        }) (builtins.filter builtins.isAttrs rawDisks);
      };

  /**
    Active parsed `hardware-facter.json` summary for this workstation (`hasFacter = false`
    in portable mode or when no facter report is present).

    # Type

    ```nix
    AttrSet
    ```
  */
  hardwareReportSummary = parseFacterReport rawFacterData;

  /**
    Sanitized JSON-serializable `kikkoVars` context passed into `gomplate` renderers
    (stripping derivations, functors, and password hashes / SSH key lists).

    # Type

    ```nix
    AttrSet
    ```
  */
  gomplateBaseContext = (sanitizeForJson (removeAttrs kikkoVars [
    "vms"
    "normalizedVms"
    "normalizedAppVms"
    "rootfs"
    "vmTemplate"
    "appVms"
    "guests"
    "vmLib"
    "storagePlan"
    "grubPasswordHash"
    "adminPasswordHash"
    "devPasswordHash"
    "sftpPasswordHash"
    "rootPasswordHash"
    "sshAuthorizedKeys"
    "_rawUserConfig"
    "_facterReportOverride"
    "host"
  ])) // {
    inherit privCmd grubUser tmpNoexec;
    host = sanitizeForJson (removeAttrs (kikkoVars.host or {}) [ "kernel" "kernelPatches" "extraPackages" "packagePatches" "provision" ]);
    inherit (storagePlan)
      targetDisk
      portable
      rootPartitionSize
      filesystem
      luksBootType
      luksRootSectorSize
      luksRootPayloadOffset
      avoidDoublePassword
      enableWorkspaceQuota;
    storageSummary     = storagePlan.ctlSummary;
    pam                = pamCfg;
    serialConsole      = serialConsoleCfg;
    airgap             = kikkoVars.airgap or false;
    enableWifi         = (kikkoVars.enableWifi or true) && !(kikkoVars.airgap or false);
    hostMinimal        = (kikkoVars.host or {}).minimal or false;
    hostGpu            = { driver = "auto"; hardwareVideoAccel = true; } // sanitizeForJson ((kikkoVars.host or {}).gpu or {});
    effectiveCpuVendor = if (storagePlan.portable or false) then "auto" else (kikkoVars.cpuVendor or "intel");
    hardwareReport     = hardwareReportSummary;
  };

  /**
    Guest-scoped JSON-serializable `gomplate` context stripping Host-specific
    storage/disk/network/bootstrap/hostname fields (`targetDisk`, `storagePlan`,
    `cpuVendor`, `hostName`, `inetInterface`, `bootstrap`, etc.) so changing
    target disk or hostname during offline installation never invalidates Guest
    dotfile or AOT Neovim store caches.

    # Type

    ```nix
    AttrSet
    ```
  */
  gomplateGuestBaseContext = sanitizeForJson {
    inherit privCmd;
    serialConsole       = serialConsoleCfg;
    adminUser           = kikkoVars.adminUser or "admin";
    devUser             = kikkoVars.devUser or "dev";
    disableIpv6         = kikkoVars.disableIpv6 or true;
    useDoas             = kikkoVars.useDoas or false;
    enableDoasSudoShim  = kikkoVars.enableDoasSudoShim or true;
    timeZone            = kikkoVars.timeZone or "America/New_York";
    locale              = kikkoVars.locale or "en_US.UTF-8";
    gitPager            = kikkoVars.gitPager or "delta";
    xkbLayout           = kikkoVars.xkbLayout or "us";
    xkbVariant          = kikkoVars.xkbVariant or "";
    xkbOptions          = kikkoVars.xkbOptions or "caps:backspace";
    palette             = kikkoVars.palette or {};
  };

  /**
    Minimal 2-file store derivation holding `scripts/render-tmpl.janet` and
    `scripts/lib/json.janet` so `renderGomplateTree` never hashes the full
    `repoRoot` (`kikko.nix`, `docs/`, `tests/`, `hardware-configuration.nix`).

    # Type

    ```nix
    Derivation
    ```
  */
  renderTmplPkg = pkgs.linkFarm "kikko-render-tmpl" [
    { name = "render-tmpl.janet"; path = repoRoot + "/scripts/render-tmpl.janet"; }
    { name = "lib/json.janet";    path = repoRoot + "/scripts/lib/json.janet"; }
  ];

  /**
    Copy a directory tree into the Nix store while rendering every `<file>.tmpl`
    template via Kikko's zero-dependency `scripts/render-tmpl.janet` (`pkgs.janet`,
    `<% ... %>` delimiters, fail-closed missing-key checks — zero Go `gomplate`
    dependency in build or runtime closures) and stripping the `.tmpl` suffix.

    # Type

    ```nix
    { name :: String, src :: Path, context :: AttrSet } -> Derivation
    ```
  */
  renderGomplateTree = { name, src, context }:
    pkgs.runCommand name {
      nativeBuildInputs = [ pkgs.janet ];
      jsonData = builtins.toJSON context;
      passAsFile = [ "jsonData" ];
    } ''
      cp -r ${src} "$out"
      chmod -R u+w "$out"
      janet ${renderTmplPkg}/render-tmpl.janet --context "$jsonDataPath" --tree "$out"
    '';

  /**
    Strictly scoped firewall-only context for `/etc/nftables.conf` and WireGuard
    nftables snippets (excludes `targetDisk`, `storagePlan`, and `hostName` so
    disk or fleet changes never bust the firewall derivation cache).

    # Type

    ```nix
    AttrSet
    ```
  */
  etcGomplateContext =
    let
      inetIface = kikkoVars.inetInterface or "wlan0";
      winVmUid  = kikkoVars.winVmUid or 20999;
      dnscryptUid = if winVmUid == 20998 then 20997 else 20998;
      _checkIface =
        if builtins.match "^[A-Za-z0-9._-]+$" inetIface == null then
          throw "kikko.system.inetInterface: Invalid interface name '${inetIface}' (must match ^[A-Za-z0-9._-]+$)."
        else null;
    in
    builtins.seq _checkIface {
      inetInterface     = inetIface;
      disableIpv6       = kikkoVars.disableIpv6 or true;
      enableNftIncludes = kikkoVars.enableNftIncludes or false;
      sshAutoStart      = kikkoVars.sshAutoStart or false;
      sshPort           = kikkoVars.sshPort or 22;
      airgap            = kikkoVars.airgap or false;
      dnscryptUid       = dnscryptUid;
      falseBin          = "${pkgs.coreutils}/bin/false";
    };

  /**
    Pure-Nix rendered `./resources/etc` configuration tree (`nftables.conf` and
    modular WireGuard `nftables/wireguard` snippets) — zero `gomplate`, zero
    `targetDisk` cache-busting, and strictly validated `inetInterface`.

    # Type

    ```nix
    Derivation
    ```
  */
  renderedEtcDir =
    let
      c = etcGomplateContext;
      nftConf = pkgs.writeText "kikko-nftables.conf" (''
        #!/usr/bin/nft -f

        flush ruleset

        # ==============================================================================
        # constants {{{

        # pings to accept (IPv4)
        define ICMP_TYPES = {
          destination-unreachable,
          echo-reply,
          echo-request,
          parameter-problem,
          router-advertisement,
          router-solicitation,
          time-exceeded
        }
      '' + lib.optionalString (!c.disableIpv6) ''

        # pings to accept (IPv6)
        define ICMPV6_TYPES = {
          destination-unreachable,
          echo-reply,
          echo-request,
          mld-listener-query,
          mld-listener-reduction,
          mld-listener-report,
          mld2-listener-report,
          packet-too-big,
          parameter-problem,
          time-exceeded
        }

        # pings to accept with hop limits (IPv6)
        # see: https://www.ietf.org/rfc/rfc4890.txt
        define ICMPV6_TYPES_LIMIT = {
          ind-neighbor-advert,
          ind-neighbor-solicit,
          nd-neighbor-advert,
          nd-neighbor-solicit,
          nd-redirect,
          nd-router-advert,
          nd-router-solicit
        }
      '' + ''

        # primary internet-connected interface
        define INET_INTERFACE = "${c.inetInterface}"
      '' + lib.optionalString c.enableNftIncludes ''

        # everything else
        include "/etc/nftables/includes/constants/*.nft"
      '' + ''

        # end constants }}}
        # ==============================================================================

        table inet filter {
          # Dynamic on-demand SSH/SFTP airlock set managed by `kikko-ctl` / `kikko-ssh`
          # (default empty at boot when `system.sshAutoStart = false`)
          set ssh_allowed_ports {
            type inet_service
            flags timeout
      '' + lib.optionalString c.sshAutoStart ''
            elements = { ${toString c.sshPort} }
      '' + ''
          }

          # Dynamic on-demand LAN app airlock sets managed by `kikko-lan` / `kikko-ctl lan`
          # (e.g. LocalSend 53317/tcp+udp, direct LAN Syncthing 22000/tcp+udp + 21027/udp; empty at boot)
          set app_tcp_allowed_ports {
            type inet_service
            flags timeout
          }

          set app_udp_allowed_ports {
            type inet_service
            flags timeout
          }

          chain base-checks {
            # drop invalid connections early (rate-limited log to prevent journald/NVMe ring-buffer flood)
            ct state invalid limit rate 10/minute burst 5 packets log level info prefix "nft#inet#filter#base-checks (drop invalid packets): "
            ct state invalid counter drop

            # allow established/related connections without per-packet printk overhead
            ct state {established, related} counter accept
          }

          chain input {
            type filter hook input priority 0; policy drop;
      '' + (if c.airgap then ''

            # Permanently air-gapped Host (`system.airgap = true`): loopback only, zero silent RST/ICMP egress
            iifname "lo" accept
            counter comment "count dropped ingress packets on air-gapped Host"
      '' else (
        lib.optionalString c.disableIpv6 ''

            # defense-in-depth IPv6 drop (alongside runtime `ipv6.disable=1` + sysctls)
            meta nfproto ipv6 counter drop
        '' + ''

            # use jump to continue processing after the base checks
            jump base-checks

            # allow from loopback without per-packet logging
            iifname lo accept
            iifname != lo ip daddr 127.0.0.1/8 limit rate 10/minute burst 5 packets log level info prefix "nft#inet#filter#input (drop connections to loopback not coming from loopback): "
            iifname != lo ip daddr 127.0.0.1/8 counter drop
        '' + lib.optionalString (!c.disableIpv6) ''
            iifname != lo ip6 daddr ::1/128 limit rate 10/minute burst 5 packets log level info prefix "nft#inet#filter#input (drop connections to loopback not coming from loopback): "
            iifname != lo ip6 daddr ::1/128 counter drop
        '' + ''

            # mitigate ping floods
            ip protocol icmp icmp type {echo-reply, echo-request} limit rate over 7/second burst 4 packets drop
        '' + lib.optionalString (!c.disableIpv6) ''
            ip6 nexthdr icmpv6 icmpv6 type {echo-reply, echo-request} limit rate over 7/second burst 4 packets drop
        '' + ''

            # allow ICMP and IGMP
            ip protocol icmp icmp type $ICMP_TYPES counter accept
        '' + lib.optionalString (!c.disableIpv6) ''
            ip6 nexthdr icmpv6 icmpv6 type $ICMPV6_TYPES counter accept
            ip6 nexthdr icmpv6 ip6 hoplimit 1 icmpv6 type $ICMPV6_TYPES_LIMIT counter accept
            ip6 nexthdr icmpv6 ip6 hoplimit 255 icmpv6 type $ICMPV6_TYPES_LIMIT counter accept
        '' + ''
            ip protocol igmp counter accept

            # allow SSH/SFTP when port is present in @ssh_allowed_ports, mitigate brute force login attempts
            tcp dport @ssh_allowed_ports ct state new limit rate 7/minute counter log level info prefix "nft#inet#filter#input (accept ssh): " accept

            # allow compartmentalized LAN app ports explicitly opened via `kikko-lan` (`@app_{tcp,udp}_allowed_ports`)
            tcp dport @app_tcp_allowed_ports ct state new counter accept
            udp dport @app_udp_allowed_ports counter accept
        '' + lib.optionalString c.enableNftIncludes ''

            # everything else
            include "/etc/nftables/includes/table/inet/filter/input/*.nft"
        '' + ''

            counter comment "count dropped packets"
            limit rate 10/minute burst 5 packets log level info prefix "nft#inet#filter#input: "
            meta l4proto tcp reject with tcp reset
            meta l4proto udp reject
            reject with icmpx type port-unreachable
        ''
      )) + ''
          }

          chain forward {
            type filter hook forward priority 0; policy drop;
      '' + lib.optionalString c.disableIpv6 ''
            meta nfproto ipv6 counter drop
      '' + ''
            jump base-checks
      '' + lib.optionalString c.enableNftIncludes ''
            include "/etc/nftables/includes/table/inet/filter/forward/*.nft"
      '' + ''
            counter comment "count dropped packets"
            limit rate 10/minute burst 5 packets log level info prefix "nft#inet#filter#forward: "
          }

          chain output {
      '' + (if c.airgap then ''
            type filter hook output priority 0; policy drop;

            # Permanently air-gapped Host (`system.airgap = true`): loopback only
            oifname "lo" accept
            counter comment "count dropped egress packets on air-gapped Host"
      '' else ''
            type filter hook output priority 0; policy accept;

            # unrestricted Host <-> Guest loopback & kernel IGMP group management
            oifname "lo" accept
            ip protocol igmp accept

            # symmetric egress allow for LAN app ports explicitly opened via `kikko-lan`
            tcp dport @app_tcp_allowed_ports accept
            udp dport @app_udp_allowed_ports accept
            ct direction reply tcp sport @app_tcp_allowed_ports accept
            ct direction reply udp sport @app_udp_allowed_ports accept

            # bidirectional LAN radio silence when `kikko-lan` is closed (evaluated BEFORE `ct state established`
            # so `kikko-lan down` or TTL expiry immediately severs active LAN peer flows too):
            # suppress outbound LocalSend (224.0.0.167 / 53317) and Syncthing LAN discovery/peer beacons
            ip daddr 224.0.0.167 counter drop
            udp dport { 21027, 53317 } counter drop
            tcp dport 53317 reject with tcp reset
            ct direction reply tcp sport 53317 reject with tcp reset
            ct direction reply udp sport { 21027, 53317 } drop
            ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 255.255.255.255 } tcp dport 22000 reject with tcp reset
            ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 255.255.255.255 } udp dport 22000 drop
            ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } ct direction reply tcp sport 22000 reject with tcp reset
            ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } ct direction reply udp sport 22000 drop

            ct state {established, related} accept
      '' + lib.optionalString c.enableNftIncludes ''
            include "/etc/nftables/includes/table/inet/filter/output/*.nft"
      '' + ''
            counter comment "count accepted packets"
      '') + ''
          }
        }
      '' + lib.optionalString c.enableNftIncludes ''

        include "/etc/nftables/includes/table/*.nft"
      '' + ''

        # vim: set filetype=conf foldmethod=marker foldlevel=0 nowrap:
      '');

      wgConstants = pkgs.writeText "kikko-wg-constants.nft" ''
        define WIREGUARD_INTERFACE = "wg0"
        define WIREGUARD_PORT = 51820
      '';

      wgTable = pkgs.writeText "kikko-wg-table.nft" (''
        table ip nat {
          chain prerouting {
            type nat hook prerouting priority 0; policy accept;
            counter comment "count accepted packets"
          }

          chain input {
            type nat hook input priority 100; policy accept;
            counter comment "count accepted packets"
          }

          chain output {
            type nat hook output priority 0; policy accept;
            counter comment "count accepted packets"
          }

          chain postrouting {
            type nat hook postrouting priority 100; policy accept;
            # accept incoming packets from WireGuard VPN interface
            # alter outgoing packets to have server IP address
            iifname $WIREGUARD_INTERFACE oifname $INET_INTERFACE counter masquerade random,persistent
            counter comment "count accepted packets"
          }
        }
      '' + lib.optionalString (!c.disableIpv6) ''

        table ip6 nat6 {
          chain prerouting {
            type nat hook prerouting priority 0; policy accept;
            counter comment "count accepted packets"
          }

          chain input {
            type nat hook input priority 100; policy accept;
            counter comment "count accepted packets"
          }

          chain output {
            type nat hook output priority 0; policy accept;
            counter comment "count accepted packets"
          }

          chain postrouting {
            type nat hook postrouting priority 100; policy accept;
            # accept incoming packets from WireGuard VPN interface
            # alter outgoing packets to have server IP address
            iifname $WIREGUARD_INTERFACE oifname $INET_INTERFACE counter masquerade random,persistent
            counter comment "count accepted packets"
          }
        }
      '');

      wgForward = pkgs.writeText "kikko-wg-forward.nft" ''
        # forward WireGuard traffic
        iifname $WIREGUARD_INTERFACE counter accept
      '';

      wgInput = pkgs.writeText "kikko-wg-input.nft" ''
        # allow incoming WireGuard connections
        udp dport $WIREGUARD_PORT counter accept

        # allow DNS from WireGuard
        iifname $WIREGUARD_INTERFACE tcp dport 53 counter accept
        iifname $WIREGUARD_INTERFACE udp dport 53 counter accept
      '';
    in
    pkgs.linkFarm "kikko-rendered-etc" [
      { name = "nftables.conf";                                           path = nftConf; }
      { name = "nftables/wireguard/constants/wireguard.nft";              path = wgConstants; }
      { name = "nftables/wireguard/table/wireguard.nft";                  path = wgTable; }
      { name = "nftables/wireguard/table/inet/filter/forward/wireguard.nft"; path = wgForward; }
      { name = "nftables/wireguard/table/inet/filter/input/wireguard.nft";   path = wgInput; }
    ];

  /**
    Construct the JSON-serializable `gomplate` context for `./resources/dotfiles`
    for either the neutered Host (`isHost = true`) or a Guest VM profile (`isHost = false`).

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  mkDotfilesGomplateContext =
    { isHost ? false
    , pluginPackPath ? ""
    , vmLanguages ? languages
    , vmLsp ? lsp
    , vmHelix ? helix
    , vmGui ? gui
    , vmCross ? cross
    , vmGitPager ? null
    }:
    let
      effectiveGitPager =
        if vmGitPager != null then
          vmGitPager
        else
          (kikkoVars.gitPager or "delta");
    in
    (if isHost then gomplateBaseContext else gomplateGuestBaseContext) // {
      inherit isHost pluginPackPath;
      gitPager  = effectiveGitPager;
      languages = vmLanguages;
      gui = vmGui;
      cross = vmCross;
      lsp = vmLsp // {
        enable    = if isHost then false else vmLsp.enable;
        providers = (lsp.providers or {}) // (vmLsp.providers or {});
      };
      helix = {
        enable  = if isHost then false else (vmHelix.enable or true);
        vimMode = if isHost then false else (vmHelix.vimMode or false);
      };
    };

  /**
    Render `./resources/dotfiles` via `gomplate` for either the neutered Host
    (`isHost = true`: Vim + Hyprland, zero Neovim/Helix/LSP/AI agents) or a specific
    Guest VM profile (`isHost = false`: tailored to `vmLanguages`, `vmLsp`, `vmHelix`, `vmGui`, and `vmCross`).

    # Type

    ```nix
    {
      isHost ? Bool,
      pkgsSet ? AttrSet,
      profileTag ? String,
      pluginPackPath ? String,
      vmLanguages ? AttrSet,
      vmLsp ? AttrSet,
      vmHelix ? AttrSet,
      vmGui ? AttrSet,
      vmCross ? AttrSet,
      vmGitPager ? String | null,
    } -> Derivation
    ```
  */
  mkRenderedDotfilesDir =
    { isHost ? false
    , pkgsSet ? pkgs
    , profileTag ? (if isHost then "host" else "guest")
    , pluginPackPath ? ""
    , vmLanguages ? languages
    , vmLsp ? lsp
    , vmHelix ? helix
    , vmGui ? gui
    , vmCross ? cross
    , vmGitPager ? null
    }:
    let
      _ = pkgsSet;
      dotfilesRoot = repoRoot + "/resources/dotfiles";
      # Strip Host-only Hyprland desktop trees from Guest VM derivations and strip
      # Guest-only editor/AI trees (`nvim`, `helix`, `ante`, `herdr`, `kwt`) from Host derivations.
      excludedTopDirs =
        if isHost then
          [ "ante" "helix" "herdr" "kwt" "nvim" ]
        else
          [ "fnott" "foot" "fuzzel" "hypr" "imv" "satty" "waybar" "wob" "zathura" ];
      filteredSrc =
        if lib ? cleanSourceWith then
          lib.cleanSourceWith {
            src = dotfilesRoot;
            filter = path: _type:
              let
                rel = lib.removePrefix (toString dotfilesRoot + "/") (toString path);
                top = builtins.head (lib.splitString "/" rel);
              in
              !(builtins.elem top excludedTopDirs);
          }
        else
          dotfilesRoot;
    in
    renderGomplateTree {
      name = "kikko-rendered-dotfiles-${profileTag}";
      src  = filteredSrc;
      context = mkDotfilesGomplateContext {
        inherit isHost pluginPackPath vmLanguages vmLsp vmHelix vmGui vmCross vmGitPager;
      };
    };
in
{
  inherit
    isJsonSafeValue
    sanitizeForJson
    parseFacterReport
    hardwareReportSummary
    gomplateBaseContext
    renderGomplateTree
    etcGomplateContext
    renderedEtcDir
    mkDotfilesGomplateContext
    mkRenderedDotfilesDir;
}
