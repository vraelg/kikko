# pkgs/default.nix
# =============================================================================
# Kikko Modular Nixpkgs Overlay Aggregator (`overlays.default`)
# =============================================================================
/**
  Constructs Kikko's modular `nixpkgs` overlay combining static-PIE `musl` IPC
  binaries (`./ipc-helpers.nix`), Guest Janet LSP/nREPL tools (`./janet-tools.nix`),
  Steel Helix + AI harnesses (`./editors-and-ai.nix`), the three native/cross-host
  Clojure dialects (`./clojure-dialects.nix`), and pinned upstream CLI/LSP tools
  (`./dev-tools.nix`: `clj-pulse`, `comview`, `zigdoc`).

  By default (`allowPrebuiltBinaries = false`), all open-source overlay tools
  (`kwt`, `comview`, `clj-pulse`, `zigdoc`, `let-go`) compile directly from
  audited upstream source, while closed-source binary-preview `ante` fails closed.

  # Type

  ```nix
  { inputs :: AttrSet, repoRoot :: Path, allowPrebuiltBinaries ? Bool } -> (AttrSet -> AttrSet -> AttrSet)
  ```

  # Inputs

  `ctx`
  : Flake inputs, repository root, and binary-policy flag (`{ inputs, repoRoot, allowPrebuiltBinaries ? false }`).
*/
{ inputs, repoRoot, allowPrebuiltBinaries ? false }:
final: prev:
  (import ./ipc-helpers.nix        { inherit repoRoot; }                       final prev)
  // (import ./janet-tools.nix     { inherit inputs; }                         final prev)
  // (import ./editors-and-ai.nix  { inherit inputs allowPrebuiltBinaries; }   final prev)
  // (import ./clojure-dialects.nix { inherit inputs allowPrebuiltBinaries; }  final prev)
  // (import ./dev-tools.nix       { inherit allowPrebuiltBinaries; }          final prev)
