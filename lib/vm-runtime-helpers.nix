# lib/vm-runtime-helpers.nix
# =============================================================================
# Shared Pure-Nix Runtime Helpers for Sandbox, App, and Windows VMs
# =============================================================================
/**
  Shared pure-Nix helper library deduplicating VM runtime network and share
  compilation (`compileVmNetAndShares`) across `modules/cli/vm-runtime.nix`
  and `modules/microvm/default.nix`.

  # Type

  ```nix
  { lib :: AttrSet } -> AttrSet
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`pkgs.lib`).
*/
{ lib }:

let
  /**
    Compiles a normalized VM specification's `network` (`mode`, `forwardPorts`)
    and `extraShares` into both structured pure-Nix argument lists (`netArgsList`,
    `passtFwdArgsList`, `extraShareArgsList`, `chSharesList`) for JDN manifests
    and shell-escaped legacy strings (`netArg`, `passtFwdArgs`, `extraShareArgs`,
    `chShareDirs`).

    # Type

    ```nix
    compileVmNetAndShares :: { vm :: AttrSet, runDir :: String } -> {
      netMode :: String,
      fwdTcpCsv :: String,
      fwdUdpCsv :: String,
      fwdRules :: String,
      passtFwdArgsList :: [String],
      netArgsList :: [String],
      extraShareArgsList :: [String],
      chSharesList :: [AttrSet],
      passtFwdArgs :: String,
      netArg :: String,
      extraShareArgs :: String,
      chShareDirs :: String,
    }
    ```

    # Inputs

    `args`
    : Attribute set `{ vm, runDir }` where `vm` is a normalized Sandbox or App VM
      record and `runDir` is its `/run/<vm-dir>` socket directory path.
  */
  compileVmNetAndShares = { vm, runDir }:
    let
      netMode      = vm.network.mode or "passt";
      fwdPortsList = vm.network.forwardPorts or [];
      extractGuestPorts = wantProto:
        lib.concatStringsSep "," (lib.concatMap (
          f:
            if builtins.isString f then
              if wantProto == "tcp" then
                let
                  parts = lib.splitString ":" f;
                  last  = builtins.elemAt parts ((builtins.length parts) - 1);
                in
                lib.optional (last != "") last
              else
                []
            else
              let
                proto = f.proto or "tcp";
                guest = toString (f.guest or f.host);
              in
              lib.optional (proto == wantProto) guest
        ) fwdPortsList);
      fwdTcpCsv = extractGuestPorts "tcp";
      fwdUdpCsv = extractGuestPorts "udp";
      fwdRules = lib.concatMapStrings (
        f:
          if builtins.isString f then
            ",hostfwd=tcp:127.0.0.1:${f}"
          else
            let
              proto = f.proto or "tcp";
              bind  = f.bind or "127.0.0.1";
              host  = toString f.host;
              guest = toString (f.guest or f.host);
            in
            ",hostfwd=${proto}:${bind}:${host}-:${guest}"
      ) fwdPortsList;
      passtExplicitArgPairs = lib.concatMap (
        f:
          if builtins.isString f then
            [ "-t" "127.0.0.1/${builtins.replaceStrings [ "-:" ] [ ":" ] f}" ]
          else
            let
              proto = f.proto or "tcp";
              flag  = if proto == "udp" then "-u" else "-t";
              bind  = f.bind or "127.0.0.1";
              host  = toString f.host;
              guest = toString (f.guest or f.host);
            in
            [ flag "${bind}/${host}:${guest}" ]
      ) fwdPortsList;
      passtFwdArgsList =
        passtExplicitArgPairs
        ++ lib.optionals (fwdTcpCsv == "") [ "-t" "none" ]
        ++ lib.optionals (fwdUdpCsv == "") [ "-u" "none" ];
      passtFwdArgs = lib.concatStringsSep " " (map lib.escapeShellArg passtFwdArgsList);
      netArgsList =
        if netMode == "offline" || netMode == "airgap" || netMode == "none" then
          [ "-nic" "none" ]
        else if netMode == "tap" then
          [
            "-netdev"
            "tap,id=net0,ifname=${vm.network.tapIface or "ktap0"},script=no,downscript=no"
            "-device"
            "virtio-net-pci,netdev=net0"
          ]
        else if netMode == "passt" then
          [
            "-netdev"
            "stream,id=net0,server=off,addr.type=unix,addr.path=${runDir}/passt.sock"
            "-device"
            "virtio-net-pci,netdev=net0"
          ]
        else
          [ "-nic" "user,model=virtio-net-pci,ipv6=off${fwdRules}" ];
      netArg = lib.concatStringsSep " " (map lib.escapeShellArg netArgsList);
      extraShareArgsList = builtins.concatLists (lib.imap0 (idx: share:
        let
          tag     = "kikko_share_${toString idx}";
          roFlag  = if (share.readOnly or true) then ",readonly=on" else "";
          escPath = builtins.replaceStrings [ "," ] [ ",," ] share.hostPath;
        in
        [
          "-fsdev"
          "local,id=${tag},path=${escPath},security_model=mapped-xattr${roFlag}"
          "-device"
          "virtio-9p-pci,fsdev=${tag},mount_tag=${tag}"
        ]
      ) (vm.extraShares or []));
      extraShareArgs = lib.concatStringsSep " " (map lib.escapeShellArg extraShareArgsList);
      chSharesList = lib.imap0 (idx: share: {
        tag      = "kikko_share_${toString idx}";
        mode     = if (share.readOnly or true) then "ro" else "rw";
        hostPath = share.hostPath;
      }) (vm.extraShares or []);
      chShareDirs = lib.concatStringsSep " " (map (s:
        lib.escapeShellArg "${s.tag}:${s.mode}:${s.hostPath}"
      ) chSharesList);
    in
    {
      inherit
        netMode
        fwdTcpCsv
        fwdUdpCsv
        fwdRules
        passtFwdArgsList
        netArgsList
        extraShareArgsList
        chSharesList
        passtFwdArgs
        netArg
        extraShareArgs
        chShareDirs;
    };
in
{
  inherit
    compileVmNetAndShares;
}
