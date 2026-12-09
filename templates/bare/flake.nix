/**
  Radically simple, auditable bare NixOS starter flake (`nix flake init -t github:vraelg/kikko#bare`).

  Zero custom DSL, zero global specialArgs, zero wrapper installers — just plain
  `nixpkgs`, `disko`, and an optional `kikko` input ready for snapping on standalone
  `nixosModules.*` or `diskoModules.*` bricks one at a time.

  # Type

  ```nix
  Flake
  ```
*/
{
  description = "Bare encrypted NixOS starter (clunky, manual, auditable)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Optional: uncomment once you are ready to snap on individual Kikko bricks
    # (or copy single files straight out of `bricks/` and delete this input).
    # kikko = {
    #   url = "github:vraelg/kikko";
    #   inputs.nixpkgs.follows = "nixpkgs";
    #   inputs.disko.follows = "disko";
    # };
  };

  outputs = { nixpkgs, disko, ... }@inputs:
    let
      system = "x86_64-linux";
    in
    {
      nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = { inherit inputs; };
        modules = [
          disko.nixosModules.disko
          ./disko.nix
          ./configuration.nix
          # Snap on standalone Kikko bricks here (see `docs/bricks.md` & `lib.brickCatalog`):
          # inputs.kikko.nixosModules.polkit-ban
          # inputs.kikko.nixosModules.mounts-softpanorama
          # inputs.kikko.nixosModules.pam-hardening
          # inputs.kikko.nixosModules.wifi-iwd-impala
          # inputs.kikko.nixosModules.net-dnscrypt-nftables
          # inputs.kikko.nixosModules.ssh-sftp-airlock
          # inputs.kikko.nixosModules.kernel-hardened
          # inputs.kikko.nixosModules.desktop-hyprland-seatd
          # inputs.kikko.nixosModules.vm-isolated-host
          # inputs.kikko.nixosModules.vm-gui-wayland
          # inputs.kikko.nixosModules.vm-app-guests
        ];
      };
    };
}
