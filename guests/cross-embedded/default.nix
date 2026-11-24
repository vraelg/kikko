# guests/cross-embedded/default.nix
/**
  Bare-metal and embedded cross-compilation Guest VM definition
  (`guests.cross-embedded` / `guests.crossEmbedded`) targeting ARM Cortex-M,
  RISC-V, AVR, MIPS, and WASI alongside systems languages.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimal;
  delta = (vmLib.combineDicts {} [ vmLib.mixins.systems vmLib.mixins.crossEmbedded ]) // {
    name        = "cross-embedded";
    description = "Bare-metal & embedded cross-compilation VM (ARM Cortex-M, RISC-V, AVR, MIPS)";
  };
}
