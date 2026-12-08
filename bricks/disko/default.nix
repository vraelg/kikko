# bricks/disko/default.nix
/**
  Index of Kikko's standalone, single-file Disko storage layout bricks exported
  as `flake.diskoModules.*`.

  Each module takes plain `options.kikko.disko.*` alongside `disko.nixosModules.disko`
  with zero `specialArgs` and zero custom storage planner coupling.

  # Type

  ```nix
  AttrSet
  ```
*/
{
  btrfs-luks2  = ./btrfs-luks2.nix;
  ext4-luks2   = ./ext4-luks2.nix;
  xfs-thin-lvm = ./xfs-thin-lvm.nix;
  zfs-native   = ./zfs-native.nix;
}
