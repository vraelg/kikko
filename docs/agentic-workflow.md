# Agentic Engineering, Verification & Human Review Workflow

This guide documents Kikko's multi-layered verification and review architecture **for human maintainers and reviewers**. While [`AGENTS.md`](../AGENTS.md) and [`.agents/skills/verify-kikko/SKILL.md`](../.agents/skills/verify-kikko/SKILL.md) give concise operational instructions to AI coding agents, this document explains **how the gates work mechanically, what they guarantee, what they do not guarantee, and how humans should review or operate them**.

---

## 1. Design Philosophy

Adapted from Wes McKinney's *Agentic Engineering* and *Clanker Constitution*, Kikko treats AI coding agents (Antigravity, `ante`, `herdr`, Codex, Claude Code) as fast but fallible collaborators whose output must pass deterministic, sub-second mechanical checks rather than self-certified prose:

1. **Test before mutating (`PreToolUse` shadow verification)**: Broken Nix syntax, malformed RFC 145 `nixdoc` comments, unbalanced Janet forms, and invalid Bash scripts are rejected in `/tmp` *before* they ever touch the working tree.
2. **Test before concluding (`Stop` & `git commit` digest stamps)**: An agent cannot end a turn or commit changes on a dirty working tree unless [`scripts/verify.janet`](../scripts/verify.janet) has passed on that exact SHA-256 content digest.
3. **Zero external dependencies & `< 450 ms` execution**: All verification and hook scripts are written in core **Janet** (no deprecated `jpm` or external packages) paired with pure-Nix assertions ([`tests/eval.nix`](../tests/eval.nix)), starting in `~1–2 ms` and running identically on the Kikko Host hypervisor, Guest VMs, and external developer hosts (including read-only sandboxes via `--store /tmp/kikko-nix-store`).

---

## 2. End-to-End Lifecycle & Gate Architecture

```text
  Agent proposes edit_file / write_file (.nix, .janet, .sh)
         │
         ▼
  ┌─────────────────────────────────────────────────────────────────────┐
  │ 1. PreToolUse Shadow Gate (.agents/hooks/pre-tool-gate.janet)       │
  │    • Reconstructs candidate file in /tmp/kikko-shadow-*             │
  │    • .nix   -> nix-instantiate --parse + check-nixdoc.janet         │
  │    • .janet -> janet -k compile check                               │
  │    • .sh    -> bash -n                                              │
  │    • .c     -> cc -std=c11 -fsyntax-only -Wall -Wextra -Werror      │
  │    • Denies broken edits BEFORE disk mutation                       │
  │    • Blocks `--no-verify` / `-n`; prompts on destructive Git wipes  │
  └──────────────────────────────┬──────────────────────────────────────┘
                                 │ allow
                                 ▼
                  Working tree updated on disk
                                 │
                                 ▼
  ┌─────────────────────────────────────────────────────────────────────┐
  │ 2. 5-Stage Verification Suite (janet ./scripts/verify.janet)        │
  │    • [1/5] janet -k compile + --self-test across scripts/ & bin/    │
  │    • [2/5] bash -n (+ shellcheck) & 9 static-PIE Rust musl binaries │
  │    • [3/5] nix-instantiate --parse across all *.nix files           │
  │    • [4/5] check-nixdoc.janet (RFC 145) + offline gen-api-docs      │
  │    • [5/5] tests/eval.nix (strict pure-Nix + mock-module suite)     │
  │            + check-nvim.janet (13 Fennel/LSP templates + nvim check)│
  │            + check-helix.janet (15 Steel plugins + monochrome TOML) │
  │            + check-hypr.janet (Hyprland 0.55 Lua harness + themes)  │
  │            + check-gomplate.janet (upstream Go `gomplate` `.tmpl`)  │
  │            + check-docs.janet (links, #anchors, 48-lang/guest sync) │
  │    • Writes SHA-256 worktree digest -> /tmp/kikko-verify-stamp-*.json│
  └──────────────────────────────┬──────────────────────────────────────┘
                                 │
                                 ▼
  ┌─────────────────────────────────────────────────────────────────────┐
  │ 3. Turn-Completion Stop Gate (.agents/hooks/stop-verify.janet)      │
  │    • Fires on normal turn end (`terminationReason == NO_TOOL_CALL`) │
  │    • Recomputes SHA-256 over HEAD + git status + dirty file bytes   │
  │    • Stamp matches -> {"decision": "allow"}                         │
  │    • Stamp missing/stale -> {"decision": "continue"} (max 3x)       │
  └─────────────────────────────────────────────────────────────────────┘
```

### Component Reference

| Path | Role |
| :--- | :--- |
| [`AGENTS.md`](../AGENTS.md) | Repository-wide agent constitution, Host/Guest boundaries, and verification rules auto-discovered by Antigravity, `ante`, Codex, and Claude Code. |
| [`.agents/hooks.json`](../.agents/hooks.json) | Antigravity lifecycle hook wiring (`SessionStart`, `PreToolUse`, `Stop`). |
| [`.agents/hooks/session-start.janet`](../.agents/hooks/session-start.janet) | Injects a concise startup `systemMessage` advertising active hooks. |
| [`.agents/hooks/pre-tool-gate.janet`](../.agents/hooks/pre-tool-gate.janet) | Shadow-tests proposed `.nix`/`.janet`/`.sh`/`.c` file mutations in `/tmp` and guards `run_command` against `--no-verify` / `git commit -n`, unverified commits, and destructive Git wipes. |
| [`.agents/hooks/stop-verify.janet`](../.agents/hooks/stop-verify.janet) | Blocks normal turn completion when uncommitted changes lack a matching verification stamp (includes a 3-retry circuit breaker and never blocks `USER_CANCELED` or errors). |
| [`.agents/skills/verify-kikko/SKILL.md`](../.agents/skills/verify-kikko/SKILL.md) | On-demand procedural skill covering verification flags, worktree isolation (`kwt` / `git-prole`), and fresh-context adversarial diff review. |
| [`scripts/verify.janet`](../scripts/verify.janet) | Top-level 5-stage runner (`< 450 ms`) and verification stamp writer. |
| [`scripts/check-nixdoc.janet`](../scripts/check-nixdoc.janet) | Dual-mode Janet module & CLI Nix lexer validating RFC 145 `/** ... */` docstrings and catching orphaned docblocks. |
| [`scripts/check-nvim.janet`](../scripts/check-nvim.janet) | Verifies balanced Fennel forms/strings across all 13 `resources/dotfiles/nvim/fnl/` files, 1:1 `.languages.<k>` & `.lsp.servers.<k>` parity with `lib/engine.nix`, and runs a headless `nvim` check. |
| [`scripts/check-helix.janet`](../scripts/check-helix.janet) | Verifies balanced Steel Scheme forms, 15 required Steel plugins, quote-safe Lisp `auto-pairs`, monochrome `vim-preto` theme tokens, and 1:1 `.languages.<k>` / `.lsp.servers.<k>` / `.helix.<k>` parity across `resources/dotfiles/helix/`. |
| [`scripts/check-hypr.janet`](../scripts/check-hypr.janet) | Executes rendered `resources/dotfiles/hypr/hyprland.lua.tmpl` inside a mock Hyprland 0.55 Lua compositor harness (checking key chords, same-desktop swap guard, and terminal clipboard translation) and validates all 16 bundled `resources/themes/*/colors.toml` palettes. |
| [`scripts/check-gomplate.janet`](../scripts/check-gomplate.janet) & [`modules/host/gomplate.nix`](../modules/host/gomplate.nix) | Renders all 51 `.tmpl` files across `resources/{etc,dotfiles,docs}` at Nix build time (and in Stage 5 CI) using real upstream Go `gomplate` (`--missing-key error`, zero Host runtime `gomplate`). |
| [`scripts/check-docs.janet`](../scripts/check-docs.janet) | Verifies relative Markdown links, GFM `#heading` anchors, 48-language parity (`lib/engine.nix` ↔ `guests/sandbox/default.nix` ↔ `docs/languages-and-editor.md`), and Guest blueprint docs. |
| [`scripts/lib/json.janet`](../scripts/lib/json.janet) & [`scripts/lib/common.janet`](../scripts/lib/common.janet) | Self-contained RFC 8259 PEG JSON codec, fiber-safe subprocess runner, sandbox `--store` fallback, and SHA-256 worktree digest helpers. |
| [`tests/eval.nix`](../tests/eval.nix), [`tests/mini-lib.nix`](../tests/mini-lib.nix), [`tests/mock-pkgs.nix`](../tests/mock-pkgs.nix) | Offline pure-Nix & mock-module evaluation suite covering `lib/`, all 49 `guests/` blueprints, all `guests.presets.*`, `kikko.nix`, `kconfig.nix`, and all NixOS modules. |

---

## 3. Human Reviewer Guide: What Is Guaranteed vs. What to Inspect

### Mechanically Guaranteed (Already Verified Before You Review)
When `janet ./scripts/verify.janet` passes, human reviewers do **not** need to manually hunt for:
- Nix syntax errors (`nix-instantiate --parse`), Janet compile errors (`janet -k`), or Bash syntax errors (`bash -n`).
- Missing, malformed, or orphaned RFC 145 `/** ... */` docstrings or unbalanced code fences.
- Broken relative Markdown links, renamed `#heading` anchors, or drift between default-enabled languages in [`lib/engine.nix`](../lib/engine.nix), [`guests/sandbox/default.nix`](../guests/sandbox/default.nix), and [`docs/languages-and-editor.md`](./languages-and-editor.md).
- Regressions in `mkVm` functor currying, `normalizeFleet` SquashFS `profileKey` deduplication, `projId`/`cid` range bounds, `install*` / `patchPkg` normalization, or Guest blueprint evaluation.

### What Human Reviewers Should Focus On
1. **Privilege & Hardening Boundaries**:
   - Did a change accidentally introduce compilers, C headers, `nix-ld`, Polkit, IPv6, LSPs, Wine, or AI agents onto the **Host** ([`modules/host/default.nix`](../modules/host/default.nix), [`modules/kernel/default.nix`](../modules/kernel/default.nix))?
   - Are `sudo` / `doas` rules, `nftables` chains, `bcachefs` quotas, and `virtio-vsock` listeners preserving least privilege?
2. **Upstream `nixpkgs` Realization & Runtime Semantics**:
   - [`tests/mock-pkgs.nix`](../tests/mock-pkgs.nix) intentionally stubs Nixpkgs derivations so structural module evaluation finishes in ~150 ms offline. It does **not** prove that a newly added package name exists in upstream `nixos-26.05` or builds cleanly from source.
   - On a networked NixOS / Guest VM with `flake.lock`, run `janet ./scripts/verify.janet --flake` (or `nixos-rebuild dry-build --flake .#workstation`) to validate against real `nixpkgs`.
3. **Scope Discipline & Durable Tests**:
   - Check `git diff --stat` to confirm the diff stayed scoped strictly to what was asked (*Honor the request*).
   - If a bug or subtle invariant was discovered during review, ensure a regression assertion was added to [`tests/eval.nix`](../tests/eval.nix) or [`scripts/check-docs.janet`](../scripts/check-docs.janet) (*Learn in the right place*).

---

## 4. Running, Enforcing Outside Antigravity & Troubleshooting

### Provisioning the Verification Toolchain with Nix (`x86_64-linux` & `aarch64-linux`)
All tools needed for the 5-stage suite (`janet`, `gomplate`, `gcc`, `rustc` + `cargo` static-musl, `shellcheck`, `lua 5.5`, `neovim`, `just`, `jq`) and local `x86_64` VM bootstrap testing (`qemu`, `swtpm`, `expect`, `socat`, `xorriso`, `mtools`, `x86_64` `OVMFFull.fd`) are exported declaratively from [`flake.nix`](../flake.nix):

```bash
# Ephemeral reviewer shell (verification tools only; no QEMU download):
nix --extra-experimental-features "nix-command flakes" develop .#verify

# Full local dev + QEMU/UEFI/TPM2 shell:
nix --extra-experimental-features "nix-command flakes" develop

# Or install persistently into `~/.nix-profile` (so Antigravity hooks also see Nix `janet`):
nix --extra-experimental-features "nix-command flakes" profile add .#verify-tools
nix --extra-experimental-features "nix-command flakes" profile add .#dev-tools
```

### Running Verifiers & Git Hooks

```bash
# Run the full 5-stage suite (works via `janet` or `just`)
janet ./scripts/verify.janet
just verify                       # Aliases: `just check`, `just test`

# Run individual verifiers
just check-nixdoc
just check-docs
just check-hypr
just test-eval

# Include real-Nixpkgs `.drvPath` matrix (`tests/flake-matrix.nix`) when `flake.lock` is present
janet ./scripts/verify.janet --flake

# Enforce the exact same gate on `git commit` for CLI agents (`ante`, `herdr`, Codex, humans)
just install-git-hook
```

### Inspecting or Temporarily Disabling Hooks
- **Inspect active verification stamp**: `cat /tmp/kikko-verify-stamp-*.json` shows the last verified `repoRoot`, `head`, `digest`, and `timestamp`.
- **Temporarily disable an Antigravity hook**: Set `"enabled": false` on `"kikko-shadow-pre-tool-gate"` or `"kikko-stop-verify-gate"` inside [`.agents/hooks.json`](../.agents/hooks.json) while debugging hook scripts themselves.
- **Test a hook manually from the shell**:
  ```bash
  cd .agents
  printf '%s' '{"conversationId":"debug","executionNum":1,"terminationReason":"NO_TOOL_CALL"}' \
    | janet ./hooks/stop-verify.janet
  ```
