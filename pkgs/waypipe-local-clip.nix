# pkgs/waypipe-local-clip.nix
# =============================================================================
# Guest-only Waypipe 0.11.0 with `--local-clipboard` intra-VM clipboard hub
# =============================================================================
/**
  Builds the Guest-side `waypipe` binary patched with `--local-clipboard`,
  serving `wl_data_device_manager`, `zwlr_data_control_manager_v1`, and
  `ext_data_control_manager_v1` locally between Guest Wayland clients without
  forwarding clipboard traffic upstream to the Host compositor.

  Host `waypipe client` instances continue using stock Hydra-cached `pkgs.waypipe`.

  # Type

  ```nix
  { pkgs :: AttrSet } -> Derivation
  ```

  # Inputs

  `pkgs`
  : Nixpkgs package set providing `waypipe`.

  # Notes

  - Reuses `pkgs.waypipe.cargoDeps` verbatim (zero new crates, zero network fetch).
  - Disables video & DMABUF features (`-Dwith_video=disabled -Dwith_dmabuf=disabled`)
    since Guest App VMs always run `waypipe --no-gpu`.
*/
{ pkgs }:
pkgs.waypipe.overrideAttrs (old: {
  # Preserve upstream `cargoDeps` verbatim so offline Nix builds reuse the
  # stock vendored crate store path without re-fetching.
  cargoDeps = pkgs.waypipe.cargoDeps;
  patches = (old.patches or [ ]) ++ [
    ./patches/waypipe-local-clipboard.patch
  ];
  mesonFlags = (old.mesonFlags or [ ]) ++ [
    "-Dwith_video=disabled"
    "-Dwith_dmabuf=disabled"
  ];
})
