---
name: verify-kikko
description: Run Kikko's fast Janet & pure-Nix verification suite (`scripts/verify.janet`, `tests/eval.nix`, `check-nixdoc.janet`, `check-docs.janet`), isolate multi-file experiments in Git worktrees, and perform adversarial diff review before concluding changes.
---

# Verifying Changes in Kikko

Always follow [AGENTS.md](../../../AGENTS.md) and verify reality before proposing, committing, or reporting repository changes.

## 1. Fast Verification Suite (< 400 ms, Sandbox-Safe)

Run the unified Janet verification suite from the repository root:

```bash
janet ./scripts/verify.janet
```

What [scripts/verify.janet](../../../scripts/verify.janet) checks and stamps:
1. **Janet Compile (`janet -k`)**: Compiles all `.janet` modules and hook handlers without side effects.
2. **Shell Syntax (`bash -n` + optional `shellcheck`)**: Checks all `.sh` scripts (`bootstrap-liveusb.sh`, `resources/bin/kikko-install.sh`).
3. **Nix AST Parse (`nix-instantiate --parse`)**: Parses every `.nix` file in the repository (automatically passing `--store /tmp/kikko-nix-store` when `/nix/store` is absent or read-only).
4. **RFC 145 `nixdoc` Coverage & Attachment ([scripts/check-nixdoc.janet](../../../scripts/check-nixdoc.janet))**: Verifies all `/** ... */` docstrings have non-empty summaries, balanced code fences, valid RFC 145 `#` headings, and attached Nix targets (zero orphaned docstrings).
5. **Pure-Nix & Mock-Module Evaluation + Gomplate, Neovim, Helix, Hyprland & Doc Sync ([tests/eval.nix](../../../tests/eval.nix), [scripts/check-gomplate.janet](../../../scripts/check-gomplate.janet), [scripts/check-nvim.janet](../../../scripts/check-nvim.janet), [scripts/check-helix.janet](../../../scripts/check-helix.janet), [scripts/check-hypr.janet](../../../scripts/check-hypr.janet) & [scripts/check-docs.janet](../../../scripts/check-docs.janet))**:
   - Strictly evaluates `lib/`, all 47 `guests/` blueprints, all 11 `guests.presets.*`, `kikko.nix`, `modules/kernel/kconfig.nix`, and smoke-evaluates `modules/{cli,host,guest,kernel,microvm}/default.nix`, `configuration.nix`, `hardware-configuration.nix`, and `disko-config.nix`.
   - Verifies all 69 Gomplate `.tmpl` files across `resources/{etc,dotfiles,docs}` against live Nix-evaluated contexts (`check-gomplate.janet`), all 13 Fennel/Gomplate Neovim files (`check-nvim.janet`), all 5 Steel/Gomplate Helix files (`check-helix.janet`), Hyprland Lua 5.5 + 16 theme palettes (`check-hypr.janet`), relative Markdown links, `#heading` anchors, 51-language default/optional tables, and Guest blueprint docs remain in lockstep.

When `flake.lock` is present, pass `--flake` to additionally evaluate the 12-closure real-Nixpkgs `.drvPath` matrix ([tests/flake-matrix.nix](../../../tests/flake-matrix.nix)):

```bash
janet ./scripts/verify.janet --flake
```

## 2. Hook Enforcement ([.agents/hooks.json](../../hooks.json))

- **`PreToolUse` (`pre-tool-gate.janet`)**: Shadow-verifies proposed `edit_file` and `write_file` changes to `.nix`, `.janet`, and `.sh` files in `/tmp` **before** they touch disk, blocks `--no-verify`, prompts before destructive Git commands, and gates `git commit` on a passing verification stamp.
- **`Stop` (`stop-verify.janet`)**: Blocks turn completion (`"decision": "continue"`) whenever the working tree has uncommitted edits whose content digest does not match the latest passing `janet ./scripts/verify.janet` stamp.

## 3. Worktree Isolation & Adversarial Diff Review

- **Isolate risky multi-file refactors**: Test invasive module or schema experiments inside an ephemeral Git worktree (`kwt` / `git-prole` / `git worktree add /tmp/kikko-wt-<topic> -b exp/<topic>`) and run `janet ./scripts/verify.janet` inside the worktree before merging back.
- **Fresh-context critic pass**: For non-trivial changes across `lib/` or `modules/`, inspect `git diff` via a read-only `research` subagent (or `roborev` inside Guest VMs) instructed to look solely for subtle regressions, broken invariants, and documentation drift.
