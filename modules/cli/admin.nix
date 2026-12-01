# modules/cli/admin.nix
# =============================================================================
# Kikko Workstation Control Center, Doctor, Alignment & WireGuard Admin CLIs
# =============================================================================
/**
  Defines Kikko's Host system-administration CLI derivations: the static-PIE
  `musl` `kikko-sys-cli` multicall wrappers (`kikko-ctl`, `kikko-ssh`, `kikko-sftp`,
  `kikko-lan`, `kikko-tmp`, `ai-vm-ctl`, `alignment-validator`, `kikko-doctor`)
  and the Voidvault-ported `kikko-wg-server-up` / `kikko-wg-server-down` helpers.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, repoRoot ? ../..
}:

let
  /**
    Storage stack alignment verifier (`alignment-validator`) checking 4096-byte
    alignment across NVMe/block LBA, GPT partitions, LUKS1 `/boot` + LUKS2 `/`, and `bcachefs`
    via the static-PIE `musl` `kikko-sys-cli` multicall binary (`./resources/bin/kikko-doctor.janet`
    + `./resources/c/kikko-sys-cli-main.c`).

    # Type

    ```nix
    Derivation
    ```
  */
  alignmentValidatorCli = pkgs.runCommand "alignment-validator" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/alignment-validator"
  '';

  /**
    Read-only Host post-boot security, 4096-byte storage alignment, provenance,
    and flake verification health audit CLI (`kikko-doctor`), backed by the
    static-PIE `musl` `kikko-sys-cli` multicall binary (`./resources/bin/kikko-doctor.janet`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoDoctorCli = pkgs.runCommand "kikko-doctor" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-doctor"
  '';

  /**
    Unified static-PIE `musl` Janet+C Workstation Control Center (`kikko-ctl`),
    full SSH+SFTP airlock controller (`kikko-ssh`), strict SFTP-only dropbox
    controller (`kikko-sftp`), LAN app port airlock controller (`kikko-lan`),
    `/tmp` `noexec` airlock controller (`kikko-tmp`), and Sandbox Guest VM
    lifecycle & resolver CLI (`ai-vm-ctl`), reading root-owned `/etc/kikko/ctl.jdn`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoCtlCli = pkgs.runCommand "kikko-ctl" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-ctl"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-ssh"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-sftp"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-lan"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-tmp"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/ai-vm-ctl"
  '';

  /**
    Host lifecycle CLI (`ai-vm-ctl`) supporting `list`, `start`, `stop`, `restart`,
    `restart-updated`, `status`, and `logs` across configured Sandbox Guest VMs
    (implemented by the unified Janet `kikkoCtlCli` multicall bundle).

    # Type

    ```nix
    Derivation
    ```
  */
  aiVmAdminCli = kikkoCtlCli;

  /**
    Voidvault-ported Host WireGuard server `PostUp` / `PostDown` helpers
    (`kikko-wg-server-up` and `kikko-wg-server-down`), implemented directly inside
    the static-PIE `musl` `kikko-sys-cli` multicall binary (`kikko-ctl wg {up|down|status}`),
    activating `/etc/nftables/wireguard` includes, writing `/proc/sys/net/*` forwarding
    knobs directly, reloading `nftables` in-process while preserving live `@ssh_allowed_ports`
    and `@app_*_allowed_ports` Netlink sets, and rewriting `dnscrypt-proxy` TOML via
    built-in Janet PEG without Bash.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoWgCli = pkgs.runCommand "kikko-wg-cli" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-wg-server-up"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/kikko-wg-server-down"
  '';

  /**
    Custom kernel advisor, algorithmic Kconfig differ, and binary-cache matrix
    publisher CLI (`kikko-kernel`), invoking `./resources/bin/kikko-kernel.janet`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoKernelCli = pkgs.writeShellScriptBin "kikko-kernel" ''
    export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.git ]}:$PATH"
    exec ${pkgs.janet}/bin/janet ${repoRoot}/resources/bin/kikko-kernel.janet "$@"
  '';

  /**
    Air-gapped sneakernet USB update bundle export, fail-closed signature/SHA-256
    verification, and offline apply CLI (`kikko-sync-bundle`), invoking
    `./resources/bin/kikko-sync-bundle.janet`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoSyncBundleCli = pkgs.writeShellScriptBin "kikko-sync-bundle" ''
    export PATH="${lib.makeBinPath ([ pkgs.coreutils pkgs.openssh pkgs.git ] ++ lib.optional ((pkgs ? minisign) && (builtins.tryEval pkgs.minisign).success) pkgs.minisign)}:$PATH"
    exec ${pkgs.janet}/bin/janet ${repoRoot}/resources/bin/kikko-sync-bundle.janet "$@"
  '';

  /**
    Phase-2 post-install on-disk hydration and decoupled Guest/App VM closure
    materialization CLI (`kikko-hydrate`), invoking `./resources/bin/kikko-hydrate.janet`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoHydrateCli = pkgs.writeShellScriptBin "kikko-hydrate" ''
    export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.git pkgs.jq ]}:$PATH"
    exec ${pkgs.janet}/bin/janet ${repoRoot}/resources/bin/kikko-hydrate.janet "$@"
  '';
in
{
  inherit
    alignmentValidatorCli
    kikkoDoctorCli
    kikkoCtlCli
    aiVmAdminCli
    kikkoWgCli
    kikkoKernelCli
    kikkoSyncBundleCli
    kikkoHydrateCli;
}
