# guests/cross-linux/default.nix
/**
  Multi-architecture Linux and WASI cross-compilation Guest VM definition
  (`guests.cross-linux` / `guests.crossLinux`) with `aarch64`, `riscv64`, `armv7l`,
  `x86_64-musl`, `wasi`, and `qemu-user-static` `binfmt_misc` emulation.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = (vmLib.combineDicts {} [ vmLib.mixins.systems vmLib.mixins.crossLinux { languages.go = true; } ]) // {
    name        = "cross-linux";
    description = "Multi-arch Linux & WASI cross-compilation VM (aarch64, riscv64, armv7l, musl, wasi + qemu-user)";
  };
}
