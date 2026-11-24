# guests/gamedev/default.nix
/**
  Game Development Guest VM definition (`guests.gamedev`: Godot 4, Raylib, SDL2/SDL3, LÖVE,
  Tiled, LibreSprite, Blender, SPIR-V/glslang/shaderc, mediated audio, and optional Wine/DXVK).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.gamedev // {
    name        = "gamedev";
    description = "Game Development VM (Godot 4, Raylib, SDL2/3, LÖVE, Tiled, LibreSprite, Blender, SPIR-V)";
  };
}
