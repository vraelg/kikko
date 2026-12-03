# guests/sandbox/default.nix
# =============================================================================
# Baseline Kikko Sandbox Guest VM Definition (`guests.sandbox` / `defaultVm`)
# =============================================================================
# Inherits Kikko's complete canonical VM schema (`vmLib.defaultVmDict` in
# `lib/engine.nix`: 48 gated languages defaulting to `lua` + `fennel`, 41 gated
# LSPs, 15 gated domain stacks, Wayland/X11 `waypipe` forwarding, AOT `nfnl`
# Neovim, `gemini-cli`, opt-in Steel Helix, and cross-compilation toggles).
#
# Co-locate custom files or patches in `./files/` or `./patches/` and compose
# capabilities cleanly via `vmLib.mixins.*` (see `docs/vm-profiles.md`).
# =============================================================================
/**
  Baseline daily-driver Kikko Sandbox Guest VM definition (`guests.sandbox` / `guests.default`),
  inheriting `vmLib.defaultVmDict` (Wayland/X11 GUI forwarding, AOT `nfnl` Neovim,
  `tmux`, `gemini-cli`, and the lean `lua`/`fennel` scripting core).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:

vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    name        = "sandbox";
    description = "Lean Kikko Sandbox Guest VM (Wayland GUI + Lua/Fennel + Neovim + Gemini CLI)";
  };
}
