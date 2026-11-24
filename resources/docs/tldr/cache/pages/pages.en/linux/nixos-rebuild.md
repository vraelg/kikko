# nixos-rebuild

> Reconfigure a NixOS workstation from `/etc/nixos/flake.nix`.

- Build and activate the Kikko workstation configuration immediately:

`sudo nixos-rebuild switch --flake {{/etc/nixos#workstation}}`

- Build and test the configuration without updating GRUB boot defaults:

`sudo nixos-rebuild test --flake {{/etc/nixos#workstation}}`

- Roll back to the previous NixOS system generation:

`sudo nixos-rebuild switch --rollback`
