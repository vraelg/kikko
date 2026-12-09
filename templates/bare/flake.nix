/**
  Radically simple, auditable bare NixOS starter flake (`nix flake init -t github:vraelg/kikko#bare`).

  Zero custom DSL, zero wrapper installers — edit `# --- config.h ---` below
  directly (or let a CLI/TUI patch it), lock inputs (`nix flake lock`), run the
  locked `.#disko` package, and run `nixos-install`.

  # Type

  ```nix
  Flake
  ```
*/
{
  description = "Bare encrypted NixOS starter (manual, auditable)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Optional: uncomment to import Kikko bricks from the flake (or vendor
    # single files into `./bricks/` and omit this input completely).
    # kikko = {
    #   url = "github:vraelg/kikko";
    #   inputs.nixpkgs.follows = "nixpkgs";
    #   inputs.disko.follows = "disko";
    # };
  };

  outputs = { nixpkgs, disko, ... }:
    let
      # --- config.h ---
      hostName = "myhost";
      system   = "x86_64-linux";
      # --- /config.h ---
    in
    {
      # Locked Disko CLI using this flake's pinned `disko` + `nixpkgs` inputs.
      packages.${system}.disko = disko.packages.${system}.disko;

      nixosConfigurations.${hostName} = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          disko.nixosModules.disko
          ./disko.nix
          ./configuration.nix
          # Vendored local bricks (edit `# --- config.h ---` at the top of each copied file):
          # ./bricks/polkit-ban.nix
          # ./bricks/mounts-softpanorama.nix
          # ./bricks/pam-hardening.nix
          # ./bricks/wifi-iwd-impala.nix
          # ./bricks/net-dnscrypt-nftables.nix
          # ./bricks/ssh-sftp-airlock.nix
          # ./bricks/kernel-hardened.nix
          # ./bricks/desktop-hyprland-seatd.nix
          # ./bricks/vm-isolated-host.nix
          # ./bricks/vm-gui-wayland.nix
          # ./bricks/vm-app-guests.nix
        ];
      };
    };
}
