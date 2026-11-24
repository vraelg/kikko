# guests/app-syncthing/default.nix
/**
  Compartmentalized Syncthing continuous P2P synchronization App Guest VM definition
  (`guests.app-syncthing` / `guests.appSyncthing`), keeping sync daemons strictly off the Host.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.syncthing ];
    name          = "app-syncthing";
    description   = "Compartmentalized Syncthing P2P Sync App VM (`syncthingtray` + `127.0.0.1:8384` Web UI)";
    appCommand    = "syncthingtray --windowed --wait";
    desktopName   = "Syncthing (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 35;
    maxRamPercent = 20;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
    network = {
      mode = "passt";
      forwardPorts = [
        # Web UI stays strictly bound to Host loopback `127.0.0.1:8384` (never exposed to LAN)
        { bind = "127.0.0.1"; proto = "tcp"; host = 8384;  guest = 8384; }
        # Direct LAN peer sync & discovery (blocked by Host nftables until opened via `kikko-lan up syncthing`)
        { bind = "0.0.0.0";   proto = "tcp"; host = 22000; guest = 22000; }
        { bind = "0.0.0.0";   proto = "udp"; host = 22000; guest = 22000; }
        { bind = "0.0.0.0";   proto = "udp"; host = 21027; guest = 21027; }
      ];
    };
  };
}
