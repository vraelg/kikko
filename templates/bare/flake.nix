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
    # single files into `./bricks/` and list their names in `bricks` below).
    # kikko = {
    #   url = "github:vraelg/kikko";
    #   inputs.nixpkgs.follows = "nixpkgs";
    #   inputs.disko.follows = "disko";
    # };
  };

  outputs = { nixpkgs, disko, ... }@inputs:
    let
      # --- config.h ---
      hostName = "myhost";
      system   = "x86_64-linux";
      bricks   = []; # Vendored ./bricks/<name>.nix basenames (e.g. [ "polkit-ban" "pam-hardening" ])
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
        ] ++ map (b: ./. + "/bricks/${b}.nix") bricks;
      };
    };
}
