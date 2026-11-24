# guests/embedded/default.nix
/**
  Embedded Firmware & Single-Board Computer (SBC) Guest VM definition (`guests.embedded`:
  OpenOCD, `probe-rs-tools`, `dfu-util`, `esptool`, `picotool`, `avrdude`, `stm32flash`, PlatformIO,
  Zephyr `west`, `dtc`, U-Boot tools, `sigrok-cli`/PulseView, `tio`/`minicom`/`picocom`, and ARM/RISC-V/AVR/MIPS sysroots).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```

  # Notes

  Hardened VirtIO Guest kernels omit direct USB passthrough (`USB = no`); JTAG/SWD
  and UART tools (`openocd`, `probe-rs`, `esptool`, `tio`) build firmware images and
  connect to network-bridged debug probes (`remote_bitbang` / `gdbserver` / TCP serial)
  rather than raw Host USB devices.
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.embedded // {
    name        = "embedded";
    description = "Embedded Firmware & SBC Dev VM (OpenOCD, probe-rs, esptool, picotool, PlatformIO, Zephyr west, ARM/RISC-V/AVR)";
  };
}
