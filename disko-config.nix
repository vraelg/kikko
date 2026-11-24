/**
  Top-level Disko NixOS module entrypoint delegating to Kikko's composable
  multi-backend storage builder (`./modules/storage/disko.nix`).

  # Type

  ```nix
  NixOSModule
  ```
*/
args@{ lib, pkgs, kikkoVars, ... }:
import ./modules/storage/disko.nix args
