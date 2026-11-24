# guests/app-localsend/default.nix
/**
  Compartmentalized LocalSend peer-to-peer file transfer App Guest VM definition
  (`guests.app-localsend` / `guests.appLocalsend`) isolating LAN file drops inside a dedicated VM.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.localsend ];
    name          = "app-localsend";
    description   = "Compartmentalized LocalSend LAN File Transfer App VM (`waypipe --vsock`)";
    appCommand    = "localsend_app";
    desktopName   = "LocalSend (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 35;
    maxRamPercent = 20;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    network = {
      mode = "passt";
      forwardPorts = [
        { bind = "0.0.0.0"; proto = "tcp"; host = 53317; guest = 53317; }
        { bind = "0.0.0.0"; proto = "udp"; host = 53317; guest = 53317; }
      ];
    };
  };
}
