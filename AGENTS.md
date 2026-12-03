# AGENTS.md — Kikko Engineering & Verification Guide

**Kikko** (亀甲) is a security-hardened, declarative NixOS workstation hypervisor (`btrfs` on 4K LUKS2 with early-boot Confidentiality Lockdown, monochrome `vim-preto` Hyprland desktop) paired with privilege-separated QEMU/KVM Guest VMs (`ai-vm@<name>.service`) for polyglot software engineering and AI coding agents.

---

## 1. Operating Principles (Clanker Constitution)

Adapted from Wes McKinney's *Agentic Engineering* and *Clanker Constitution*:

1. **Honor the request**: Answer questions without unrequested edits; keep diffs scoped strictly to what was asked. Do not drive-by refactor unrelated modules or reformat untouched lines.
2. **Act with judgment**: Follow existing Nix, Janet, Fennel, and Bash idioms in this repository before inventing new abstractions. Ask when requirements have genuine architectural ambiguity.
3. **Finish the job**: Trace changes end-to-end across `./lib/`, `./guests/`, `./modules/`, `./kikko.nix`, [`tests/eval.nix`](./tests/eval.nix), and `./docs/`. Handle edge cases rather than leaving partial wiring.
4. **Protect existing work**: Never run destructive Git commands (`git reset --hard`, `git clean -f`, `git checkout --`) or pass `--no-verify`. Preserve all unrelated `#` comments and every RFC 145 `/** ... */` docstring.
5. **Verify reality**: Never claim code parses, evaluates, or stays in sync by inspection alone. Run `janet ./scripts/verify.janet` after every change set and inspect its actual output before concluding a turn.
6. **Communicate for humans**: Lead with outcomes, concrete file references, and verification results; surface trade-offs and residual risks plainly.
7. **Learn in the right place**: Encode durable repository invariants in [`tests/eval.nix`](./tests/eval.nix), [`scripts/check-docs.janet`](./scripts/check-docs.janet), or this file—not only in transient chat prose.

---

## 2. Architectural Invariants & Boundaries

- **Single Source of Truth ([`kikko.nix`](./kikko.nix) & [`flake.nix`](./flake.nix))**: User-facing workstation configuration lives in [`kikko.nix`](./kikko.nix) (`storage`, `bootstrap`, `system`, `host`, `rootfs`, `vmTemplate`, `appVms`, `defaultVm`, `vms`).
- **Pure Combinator Engine ([`lib/`](./lib/)) vs. Blueprint Catalog ([`guests/`](./guests/))**:
  - [`lib/engine.nix`](./lib/engine.nix) and [`lib/mixins.nix`](./lib/mixins.nix) must remain pure Nix (`lib` + optional lazy `pkgs`) so fleet normalization, curried `mkVm` functors, `install*` directives, and `patchPkg` evaluate in milliseconds without realizing derivations.
  - Every `./guests/<name>/default.nix` directory is auto-discovered by [`guests/default.nix`](./guests/default.nix) as `guests.<name>` and may co-locate `./files/` and `./patches/` assets.
- **Strict Host vs. Guest Separation ([`modules/`](./modules/))**:
  - **Host ([`modules/host/default.nix`](./modules/host/default.nix), [`modules/kernel/default.nix`](./modules/kernel/default.nix), [`modules/cli/default.nix`](./modules/cli/default.nix), [`modules/microvm/default.nix`](./modules/microvm/default.nix))**: Strictly forbids Polkit (`security.polkit.enable = false`) and IPv6; omits compilers, C headers, `nix-ld`, LSP servers, Wine, `binfmt_misc`, Neovim, Helix, Steel, QuickShell/Qt6, Lua/LuaJIT/Fennel, ImageMagick (`swaybg` renders solid theme colors via `-c` with custom wallpaper `-i` fallback), terminal browser/dev debuggers (`chawan`, `strace`, `socat`, `ast-grep`, `shellcheck`, `bubblewrap`, `sqlite-interactive`, `watchexec`, `groff`, `scdoc`, `texinfo`, `proxychains-ng`), and AI coding agents from the default Host closure for Qubes-style compartmentalization (discouraged on Host, opt-in via `host.extraPackages` / `host.extraShells`). Defaults to in-tree `storage.filesystem = "btrfs"` (`--csum xxhash`, 10 Softpanorama subvolumes with zero self-bind mounts, `chattr +C`, `squota`, monthly `autoScrub`, and early-boot `LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY`; optional 5-LV Thin-LVM + `dmeventd` + `lvcreate -s`, `bcachefs`, `zfs`, `xfs`, `ext4`), `workspaceBackend = "virtiofs"` (dedicated per-VM `kikko-virtiofs-{vm,app}@.service` units running `virtiofsd --sandbox=namespace --seccomp=kill` with `PrivateNetwork=true`, `DevicePolicy=closed`, minimal `virtiofsd`-only `/nix/store`, and `pivot_root` per share so QEMU/VMM units keep `ProtectKernelTunables=true`, `ProtectProc=invisible`, `~@mount` on offline VMs, and zero workspace bind-mounts; `9p` opt-in via `vmLib.mixins.ninepWorkspace`), `system.isolateVmUids = true`, `system.blockVmLanEgress = true`, `system.disableThunderbolt = false` (opt-out), `system.allowPrebuiltBinaries = false`, `system.allowUnfree = false`, `host.kernelToolchain = "gcc"` (opt-in `"clang-cfi"` works directly on default in-tree `btrfs`), `host.enableKernelRust = false` (opt-in), `host.memoryAllocator = "graphene-hardened-light"`, `host.enableIntelMei = false`, `host.usbGuard.enable = false` (opt-in Polkit-free `services.usbguard` with `dbus.enable = false`), and `i18n.enable = false` (opt-in). Renders all `/etc`, dotfile, and offline doc `.tmpl` templates at Nix build time via real upstream Go `pkgs.gomplate` ([`modules/host/gomplate.nix`](./modules/host/gomplate.nix): `--missing-key error`, zero custom templating engine, zero Host runtime `gomplate`). Isolates every VM unit (`ai-vm@`, `kikko-app-vm@`, `kikko-win-vm@`) to its own minimal `/nix/.kikko-vmm-stores/<slot>:/nix/store` closure with per-VM `~@mount` seccomp drop-ins and `nftables` loopback/CGNAT/UID isolation. Enforces via NixOS runtime `assertions` that unprivileged `devUser` **never** belongs to the `proc` group (preserving `/proc` `hidepid=2` isolation) and validates customizable `system.winVmUser` (default `"kikko-win"`, locked `isSystemUser = true` with `nologin` shell), `system.winVmUid` (default `20999`, range `20700..59999`), and `system.vmUserPrefix` (default `"kikko-vm-"`, generating `<prefix><vmUid>` & `<prefix>ws`). Ships standalone **Vim**, `bash` + `fish`, core CLI utilities (`just`, `peru`, `git-prole`, `prek`), and all 9 zero-crate static-PIE `musl` Rust boundary daemons, Guest IPC & Host operator CLIs (`rust/bins/*`, `allowedReferences = []`, zero `resources/c/`, declarative RFC 8259 JSON manifests under `/etc/kikko/*.json`).
  - **Guest VMs ([`modules/guest/default.nix`](./modules/guest/default.nix))**: Provide the 48 gated language toolchains (`languages.<lang>`, defaulting to lean `lua`/`fennel` and including the 3 native/cross-host Clojure dialects `carp`/`clojuredart`/`letgo`), 41 gated LSPs (`lsp.servers.<lang>`), 15 gated VM-isolated domain stacks (`domains.*`, including 23 vendored `/usr/share/kikko/templates/webdev` starter templates with a full Rails 8 + SQLite3 + Hotwire starter, enriched DefCon `pentest`, `ai`/`robotics`/`embedded`, and userspace `remote` mesh/sync), 49 `./guests` blueprints (including `guests.sandbox`, `guests.app-antigravity`, and hardware-hacking `guests.pentest-hw`), ephemeral RAM-only DispVMs (`ephemeral = true`), opt-in hardware passthrough (`hardware.{usb,serial,vfioPci}`) + L2 `tap` networking + `re-hardware` Guest kernel, cross-compilation sysroots (`cross`), Guest-to-Host `waypipe` / Wine GUI forwarding (`gui`), AOT-compiled `nfnl` Fennel Neovim (`nvim` with `fzf-lua`, `oil.nvim`, stateful `:GeminiToggle`), opt-in Steel-enabled Helix (`hx`, `helix.enable = false` default, 15 Steel plugins + `paredit.hx`/`extend-sibling.hx`/`nrepl.hx`), and declaratively Nix-packaged AI agent harnesses (Apache-2.0 `gemini-cli` default, opt-in `ante`, `herdr`, `kwt`).
- **Documentation & `nixdoc` Parity**:
  - Every imported `.nix` file (all `.nix` files except top-level [`flake.nix`](./flake.nix)) must carry valid RFC 145 `/** ... */` docstrings (`# Type`, `# Inputs`, `# Examples`, `# Notes`) attached directly to its module expression and public bindings.
  - Changes to language defaults (`defaultVmDict.languages` in [`lib/engine.nix`](./lib/engine.nix)), [`guests/sandbox/default.nix`](./guests/sandbox/default.nix), or `./guests/<name>/` blueprints must stay synchronized with [`README.md`](./README.md), [`docs/languages-and-editor.md`](./docs/languages-and-editor.md), [`docs/vm-profiles.md`](./docs/vm-profiles.md), and [`docs/cross-compilation.md`](./docs/cross-compilation.md).

---

## 3. Mandatory Verification & Hook Workflow

All repository verification scripts are written in zero-dependency **Janet** under `./scripts/` paired with pure-Nix assertions in [`tests/eval.nix`](./tests/eval.nix):

```bash
janet ./scripts/verify.janet            # Full 5-stage suite (< 500 ms; sandbox-safe)
janet ./scripts/check-nixdoc.janet      # RFC 145 nixdoc lexical & attachment verifier
janet ./scripts/check-gomplate.janet    # Upstream Go `gomplate` `.tmpl` render & syntax verifier
janet ./scripts/check-nvim.janet        # Fennel/Gomplate Neovim & LSP parity + headless nvim verifier
janet ./scripts/check-helix.janet       # Steel Scheme/Gomplate Helix, 15-plugin & monochrome theme verifier
janet ./scripts/check-docs.janet        # Markdown link/anchor + schema/doc drift verifier
nix-instantiate --store /tmp/kikko-nix-store --eval --strict --json -E 'import ./tests/eval.nix {}'
```

### Mechanical Enforcement ([`.agents/hooks.json`](./.agents/hooks.json))
1. **Shadow `PreToolUse` Gate (`.agents/hooks/pre-tool-gate.janet`)**: Intercepts `edit_file` and `write_file` before disk mutation, validating candidate `.nix` files (`nix-instantiate --parse` + `nixdoc`), `.janet` files (form reader), and `.sh` files (`bash -n`) in `/tmp` first. Also gates `git commit` on a passing verification stamp and blocks `--no-verify`.
2. **Turn-Completion `Stop` Gate (`.agents/hooks/stop-verify.janet`)**: Computes a SHA-256 working-tree digest (`HEAD` + dirty/untracked file contents) and blocks normal turn completion until [`scripts/verify.janet`](./scripts/verify.janet) has passed on that exact digest.
3. **Worktrees & Critic Review**: For invasive multi-file refactors, test inside an isolated Git worktree (`kwt` / `git-prole` / `git worktree`) before touching `main`, and run a fresh-context critic pass (`research` subagent or `roborev`) over `git diff` to catch semantic regressions tests might miss. See [`docs/agentic-workflow.md`](./docs/agentic-workflow.md) for the human reviewer architecture and checklist.
