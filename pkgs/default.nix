# pkgs/default.nix
# =============================================================================
# Kikko Modular Nixpkgs Overlay Aggregator (`overlays.default`)
# =============================================================================
/**
  Constructs Kikko's modular `nixpkgs` overlay combining static-PIE `musl` IPC
  binaries (`./ipc-helpers.nix`), Guest Janet LSP/nREPL tools (`./janet-tools.nix`),
  Steel Helix + AI harnesses (`./editors-and-ai.nix`), the five native/cross-host
  Clojure dialects (`./clojure-dialects.nix`), and pinned upstream CLI/LSP tools
  (`./dev-tools.nix`: `clj-pulse`, `comview`, `zigdoc`).

  # Type

  ```nix
  { inputs :: AttrSet, repoRoot :: Path } -> (AttrSet -> AttrSet -> AttrSet)
  ```

  # Inputs

  `ctx`
  : Flake inputs and repository root (`{ inputs, repoRoot }`).
*/
{ inputs, repoRoot }:
final: prev:
  (import ./ipc-helpers.nix      { inherit inputs repoRoot; } final prev)
  // (import ./janet-tools.nix   { inherit inputs; }          final prev)
  // (import ./editors-and-ai.nix { inherit inputs; }         final prev)
  // (import ./clojure-dialects.nix { inherit inputs; }       final prev)
  // (import ./dev-tools.nix     {}                           final prev)
