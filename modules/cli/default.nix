# modules/cli/default.nix
# =============================================================================
# Kikko Host VM Orchestration, Fuzzy Finder & Storage Alignment CLI Tools
# =============================================================================
/**
  Kikko Host CLI orchestrator composing `./desktop.nix`, `./admin.nix`,
  `./vm-runtime.nix`, and `./vm-tools.nix` into a single NixOS module while
  publishing all Host CLI derivations under `config.kikko.cli` (`options.kikko.cli`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ config, pkgs, lib, kikkoVars, ... }:

let
  repoRoot = ../..;

  inherit (kikkoVars)
    adminUser
    devUser
    vmIds
    vmBaseStateDir
    devWorkspacesDir
    vmLib;

  normalizedAppVms  = kikkoVars.normalizedAppVms or [];
  storageLib        = vmLib.storage or (import (repoRoot + "/lib/storage.nix") { inherit lib; });
  storagePlan       = storageLib.resolveStoragePlan kikkoVars;
  enableWindowsKvm  = (kikkoVars.host or {}).windowsKvm or false;
  hostMinimal       = (kikkoVars.host or {}).minimal or false;
  isPhase1          = ((kikkoVars.bootstrap or {}).phase or "full") == "phase1";
  defaultHostTheme  = (kikkoVars.host or {}).theme or "preto";
  vmCgroupCpuWeight     = kikkoVars.vmCgroupCpuWeight     or 100;
  vmCgroupMemoryHigh    = kikkoVars.vmCgroupMemoryHigh    or "70%";
  vmCgroupMemoryMax     = kikkoVars.vmCgroupMemoryMax     or "75%";
  vmCgroupMemorySwapMax = kikkoVars.vmCgroupMemorySwapMax or "16G";
  vmCgroupTasksMax      = kikkoVars.vmCgroupTasksMax      or 16384;

  inherit (config.kikko.host)
    normalizedVms
    totalVmCount
    hostEnableGuiForwarding
    privCmd
    mkRenderedDotfilesDir
    kikkoVirtiofsSupervisor;

  inherit (config.kikko.guest)
    uniqueVmProfiles;

  desktopClis = import ./desktop.nix {
    inherit
      pkgs
      lib
      repoRoot
      adminUser
      devUser
      privCmd
      defaultHostTheme
      hostEnableGuiForwarding
      mkRenderedDotfilesDir
      storagePlan
      vmIds
      totalVmCount
      normalizedVms
      normalizedAppVms;
  };

  adminClis = import ./admin.nix {
    inherit pkgs lib repoRoot;
  };

  vmRuntime = import ./vm-runtime.nix {
    inherit
      pkgs
      lib
      vmLib
      devUser
      privCmd
      vmBaseStateDir
      devWorkspacesDir
      storagePlan
      normalizedVms
      uniqueVmProfiles
      enableWindowsKvm
      vmCgroupCpuWeight
      vmCgroupMemoryHigh
      vmCgroupMemoryMax
      vmCgroupMemorySwapMax
      vmCgroupTasksMax;
    disableIpv6 = kikkoVars.disableIpv6 or true;
    isolateVmUids = kikkoVars.isolateVmUids or true;
    winVmUser = kikkoVars.winVmUser or "kikko-win";
    ldPreloadSource =
      if (config.environment.etc or {}) ? "ld-nix.so.preload" then
        config.environment.etc."ld-nix.so.preload".source
      else
        null;
    inherit kikkoVirtiofsSupervisor;
    inherit (adminClis) kikkoCtlCli;
  };

  vmTools = import ./vm-tools.nix {
    inherit
      pkgs
      lib
      vmIds
      normalizedVms
      normalizedAppVms;
  };

  inherit (desktopClis)
    kikkoThemesBundle
    kikkoThemeCli
    kikkoHyprCli
    kikkoHyprlandWrapper
    kikkoMenuCli
    waybarVmStatusCli
    waybarDesktopStatusCli
    kikkoOsdCli
    kikkoCaptureCli
    kikkoNightlightCli
    kikkoCaffeineCli
    kikkoKeybindingsCli;

  inherit (adminClis)
    alignmentValidatorCli
    kikkoDoctorCli
    kikkoCtlCli
    aiVmAdminCli
    kikkoWgCli
    kikkoKernelCli
    kikkoSyncBundleCli
    kikkoHydrateCli;

  hasAnyVm = (normalizedVms ++ normalizedAppVms) != [] || enableWindowsKvm;

  inherit (vmRuntime)
    vmSlotEtcEntries
    startAiVmInstance
    startWindowsKvmInstance
    kikkoWinVmCli;

  inherit (vmTools)
    vmshellCli
    vmfindCli
    vmguiCli
    kikkoVmSidecarCli
    kikkoBrokerCli
    kikkoClipCli
    kikkoVmCompletions;
in
{
  kikko.cli = {
    inherit
      startAiVmInstance
      aiVmAdminCli
      vmshellCli
      vmfindCli
      vmguiCli
      kikkoVmSidecarCli
      kikkoBrokerCli
      kikkoClipCli
      kikkoMenuCli
      kikkoThemeCli
      kikkoThemesBundle
      kikkoHyprCli
      kikkoHyprlandWrapper
      kikkoOsdCli
      kikkoCaptureCli
      kikkoNightlightCli
      kikkoCaffeineCli
      kikkoKeybindingsCli
      kikkoCtlCli
      startWindowsKvmInstance
      kikkoWinVmCli
      kikkoVmCompletions
      waybarVmStatusCli
      waybarDesktopStatusCli
      alignmentValidatorCli
      kikkoDoctorCli
      kikkoWgCli
      kikkoKernelCli
      kikkoSyncBundleCli
      kikkoHydrateCli;
  };

  environment.etc    = vmSlotEtcEntries;
  systemd.services   = vmRuntime.systemdServices;
  systemd.generators = vmRuntime.systemdGenerators;

  environment.systemPackages =
    [
      kikkoHydrateCli
      kikkoKernelCli
      kikkoSyncBundleCli
    ]
    ++ lib.optionals (!isPhase1) [
      alignmentValidatorCli
      kikkoCtlCli
      kikkoDoctorCli
      kikkoWgCli
    ]
    ++ lib.optionals hasAnyVm [
      kikkoVmCompletions
      kikkoWinVmCli
      vmfindCli
      vmshellCli
    ]
    ++ lib.optionals (!hostMinimal) [
      kikkoBrokerCli
      kikkoCaffeineCli
      kikkoCaptureCli
      kikkoClipCli
      kikkoHyprCli
      kikkoHyprlandWrapper
      kikkoKeybindingsCli
      kikkoMenuCli
      kikkoNightlightCli
      kikkoOsdCli
      kikkoThemeCli
      kikkoVmSidecarCli
      waybarDesktopStatusCli
      waybarVmStatusCli
    ]
    ++ lib.optionals (hostEnableGuiForwarding && !hostMinimal && hasAnyVm) [
      pkgs.waypipe
      vmguiCli
    ];
}
