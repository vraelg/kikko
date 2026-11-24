# guests/netadmin/default.nix
/**
  Network Administration & protocol lab Guest VM definition (`guests.netadmin`: Wireshark,
  `tshark`, `termshark`, `tcpdump`, `nmap`, `mtr`, `iperf3`, `ipcalc`, `bandwhich`, `trippy`, `doggo`, FRR, WireGuard, SNMP).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.netadmin // {
    name        = "netadmin";
    description = "Network Administration VM (Wireshark, tshark, tcpdump, nmap, mtr, iperf3, trippy, FRR, SNMP)";
  };
}
