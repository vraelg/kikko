# guests/remote/default.nix
/**
  Omarchy-inspired VM-isolated remote mesh, LAN transfer, and E2EE cloud sync Guest VM
  definition (`guests.remote` / `guests.remoteDev`: userspace Tailscale, Syncthing, LocalSend, Filen).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.remoteDev // {
    name        = "remote";
    description = "VM-Isolated Remote Mesh & File Sync VM (Userspace Tailscale, Syncthing, LocalSend, Filen)";
  };
}
