# Janet → KikkoScript (`kk`) Migration Inventory

Kikko currently splits its non-Nix code cleanly into two layers:

1. **Keep in Rust (`rust/bins/*`, `rust/crates/*`)**: The 9 single-crate (`libc 0.2.180`) static-PIE `musl` security-boundary daemons & low-level CLIs (`kikko-vm-cli`, `kikko-sys-cli`, `kikko-guest-ipc`, `kikko-fido2-broker`, `kikko-fido2-guest`, `kikko-mcast-join`, `kikko-serial-hub`, `kikko-vsock-gate`, `kikko-wayland-relay`). These talk directly to Linux kernel UAPI (`NETLINK_NETFILTER`, `uhid`/CTAPHID/CBOR, `AF_VSOCK`, `wp_security_context_v1`, `mlock` SecBuf, `openat` + `O_NOFOLLOW`, `ioctl(FICLONE)`) and stay static-PIE Rust permanently.
2. **Replace with KikkoScript (`kk`)**: All **22 Janet scripts** (including [`scripts/kikko-plan.janet`](../scripts/kikko-plan.janet), [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet), shared [`scripts/lib/policy.janet`](../scripts/lib/policy.janet), and [`scripts/gen-wl-proto.janet`](../scripts/gen-wl-proto.janet)) plus the frozen Bash LiveUSB installer ([`resources/bin/kikko-install.sh`](../resources/bin/kikko-install.sh), 1,812 lines) — high-level orchestration, desktop menu/theming, binary-cache publishing, CLI/TUI bootstrap, Wayland XML codegen, repository verification, and agent hooks.

---

## 1. Pure-JSON Contracts (Zero `.nix` Scraping Required)

Before writing any KikkoScript replacement, Kikko exposes stable RFC 8259 JSON contracts so `kk` never parses Nix syntax with regexes:

| Contract | Source | Consumer Role |
| :--- | :--- | :--- |
| **`flake.lib.tuiContract`** | `nix eval --json .#lib.tuiContract` ([`lib/default.nix`](../lib/default.nix)) | Reference workstation CLI/TUI installer: storage schema + constraints (`tuiSchema`), golden topologies, Host kernel tiers, GPU drivers, themes, default Host/System flags, and all auto-discovered Sandbox/App VM blueprints & presets. Writes strictly `./kikko-bootstrap.json`. |
| **`flake.lib.planContract`** | `nix eval --json .#lib.planContract` ([`flake.nix`](../flake.nix), [`lib/disko-builder.nix`](../lib/disko-builder.nix)) | Primary Option B unprivileged Stage-1 TUI planner (`kk plan` → Stage-2 inspection → Stage-3 `run-install.sh` / `run-hydrate.sh`): combines `lib/storage.nix` `tuiSchema`, bespoke `flake.lib.mkDiskoLayout` (`bcachefs-luks2`, custom `xfs-thin-lvm-luks2`, detached LUKS2 headers, GRUB unified LUKS1, Limine), and full two-realm `brickCatalog` (10 foundation + 6 isolation bricks, 7 appliances). |
| **`flake.lib.brickCatalog`** | `nix eval --json .#lib.brickCatalog` ([`bricks/appliances.nix`](../bricks/appliances.nix)) | Paranoid brick fallback CLI (`kk emit` / `kk verify` / `kk seal` / `kk recover`): two-realm open catalog (`foundation`: 10 Host bricks + 4 Disko layouts; `isolation`: 6 higher-TCB VM bricks + 7 static-PIE Rust tools + 4 `containedApps`), complete 16-brick `securityPolicy`, and 7 transparent appliances. |
| **`/etc/kikko/ctl.json`** | Rendered by [`modules/host/default.nix`](../modules/host/default.nix) | Host status, storage summary, VM list, App VM aliases, `privCmd`, `enablePolkit`, and pinned Nix store binary paths. |
| **`/etc/kikko/vm-runtime.json`** | Rendered by [`modules/host/default.nix`](../modules/host/default.nix) | VM directories, filesystem, quota mount, and App VM alias map. |
| **`/etc/kikko/{vms,app-vms}/*.json`** | Rendered by [`modules/cli/`](../modules/cli/default.nix) & [`modules/microvm/`](../modules/microvm/default.nix) | Per-VM profile keys, CIDs, vsock ports, network modes, and store paths. |
| **`flake.lib.kernelRecommendation`** | `nix eval --json .#lib.kernelRecommendation` ([`lib/kernels.nix`](../lib/kernels.nix)) | Recommended Host/Guest kernel targets, source bundles, and Kconfig diffs for `kikko-kernel`. |

---

## 2. Exact Replacement Inventory (24 Files)

### A. Bootstrap & Phase-2 Hydration (Priority 1 — New `kk` CLI/TUI Bootstrapper)

| Current File | LoC | Role | Inputs / External Binaries | Self-Test |
| :--- | ---: | :--- | :--- | :--- |
| [`scripts/kikko-plan.janet`](../scripts/kikko-plan.janet) | 2,486 | Stage-1 unprivileged Option B monolithic TUI/CLI planner (`plan` / `verify` / `--non-interactive --spec`, unconditionally refusing UID/EUID `0`): reads `flake.lib.planContract` + `lib/disko-builder.nix`, enforces shared `policy.janet` 16-brick + per-VM/per-app `securityPolicy`, emits flat NixOS files + Day-2 `kikko-options.nix` + bespoke `disko.nix` (incl. detached LUKS2 headers) + `SHA256SUMS` + `RECOVERY.md` + `shellcheck`-clean `run-install.sh` / `run-hydrate.sh`, and disappears | `flake.lib.planContract`, `lib/disko-builder.nix`, `lsblk`, `nix-instantiate`, `sha256sum`, `shellcheck` | `--self-test` + `--eval-test` |
| [`scripts/kikko-plan-sandbox.sh`](../scripts/kikko-plan-sandbox.sh) | 186 | Linux empty-`tmpfs`-root `bwrap` cage wrapping Stage-1 planning & read-only Stage-2 `verify` (zero `/dev/nvme*`, zero `$HOME`, zero network, zero `/nix/var/nix/daemon-socket`, `--new-session` anti-`TIOCSTI`, unconditionally refusing UID/EUID `0`) | `bwrap`, `janet`, `realpath` | `bash -n` + `shellcheck` |
| [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) | 2,684 | Paranoid brick fallback CLI for `flake.lib.brickCatalog` (unconditionally refusing UID/EUID `0`): `list`, `inspect`, `patch`, `emit`, fail-closed `verify` (delegating shared policy/AST/manifest checks to `policy.janet`), `diff`, and `seal` | `flake.lib.brickCatalog`, `sha256sum`, `nix-instantiate`, `ssh-keygen`, `bsdtar`, `tar` | `--self-test` |
| [`scripts/lib/policy.janet`](../scripts/lib/policy.janet) | 1,136 | Shared unconditional non-root guard (`refuse-root!`), security-policy, strict positive Nix-subset grammar + `--restrict-eval` AST validation (`hardware-configuration.nix` & `kikko-options.nix`), full-graph `flake.lock` pin verification, strict positive `.git/config` audit, and stock-CLI `SHA256SUMS` primitives used by both `kikko-plan.janet` and `kikko-brick.janet` | `id`, `nix-instantiate`, `sha256sum` | Covered by `kikko-plan` & `kikko-brick` `--self-test` |
| [`resources/bin/kikko-install.sh`](../resources/bin/kikko-install.sh) | 1,812 | Frozen monolith LiveUSB 9-step installer (`workstation-phase1` / `--single-phase`, Disko, LUKS/TPM2, retry supervisor, Step `[0b/9]` cache gate, `--resume`, `--portable`) | `flake.lib.tuiContract` -> writes `./kikko-bootstrap.json`; invokes `nix`, `disko`, `cryptsetup`, `systemd-cryptenroll`, `nixos-install`, `nixos-enter`, `nixos-facter` | `bash -n` + `shellcheck` |
| [`resources/bin/kikko-hydrate.janet`](../resources/bin/kikko-hydrate.janet) | 1,304 | Frozen monolith on-NVMe resumable Phase-2 hydration (Stage 2a Desktop → 2b Custom Kernel → 2c Per-Profile GC-Rooted VMs → 2d Final Switch + rescue GC-root mgmt) | `nix eval --json`, `nix build`, `nixos-rebuild`, `/nix/var/nix/gcroots/kikko-*` | `--self-test` |

### B. Host Runtime Desktop & Ops CLIs (Priority 2 — Removes `pkgs.janet` from Host Closure)

| Current File | LoC | Role | Inputs / External Binaries | Self-Test |
| :--- | ---: | :--- | :--- | :--- |
| [`resources/bin/kikko-menu.janet`](../resources/bin/kikko-menu.janet) | 575 | Hierarchical Omarchy-style Fuzzel launcher (`Super+Space`: Apps, Capture, Style, Share/Airlocks, Toggles, System) + `hyprlock` guard | `fuzzel`, `hyprctl`, `systemctl`, `kikko-{app,theme,hypr,capture,clip,ctl}`, `vmfind` | `--self-test` |
| [`resources/bin/kikko-theme.janet`](../resources/bin/kikko-theme.janet) | 1,239 | Cross-app color theme & wallpaper switcher across 16 `colors.toml` themes + live PTY OSC sequences (`foot`, `waybar`, `hyprland`, `hyprlock`, `fuzzel`, `fnott`, `wob`, `tmux`, `vim`) | `resources/themes/*/colors.toml`, `fuzzel`, `notify-send`, `hyprctl`, `tmux`, `systemctl` | `--self-test` |
| [`resources/bin/kikko-kernel.janet`](../resources/bin/kikko-kernel.janet) | 1,029 | Kernel advisor, algorithmic Kconfig diff, and binary-cache builder/publisher (`recommend`, `diff`, `list`, `build`, `build-sources`, `publish-matrix`) | `nix eval --json .#lib.kernelRecommendation`, `nix build`, `nix copy`, `attic`, `cachix` | `--self-test` |
| [`resources/bin/kikko-sync-bundle.janet`](../resources/bin/kikko-sync-bundle.janet) | 704 | Air-gapped sneakernet USB bundle `export` / `verify` / `apply` (`minisign` / `nix store sign`) | `nix copy`, `minisign`, `sha256sum`, `nixos-rebuild` | `--self-test` |

*Removing these 5 `resources/bin/*.janet` scripts drops `pkgs.janet` completely from the default Host runtime closure (note `modules/host/default.nix` `ctl.json` `bins.janet` and `modules/cli/desktop.nix` / `modules/cli/admin.nix` wrappers switch to `kk`).*

### C. Repo Verification Suite & Agent Hooks (Priority 3 — Dev-Shell Only)

| Current File | LoC | Role | External Binaries |
| :--- | ---: | :--- | :--- |
| [`scripts/lib/common.janet`](../scripts/lib/common.janet) | 269 | Shared repo-root discovery, tree walker, process runner, SHA-256 tree digest | `git`, `sha256sum` |
| [`scripts/lib/json.janet`](../scripts/lib/json.janet) | 191 | Pure-Janet RFC 8259 JSON parser/serializer | — |
| [`scripts/verify.janet`](../scripts/verify.janet) | 667 | 5-stage master verification runner (`--flake`, stamp writer for `Stop` / `git commit` gate) | `nix-instantiate`, `nix`, `cargo`, `rustc`, `bash`, `shellcheck`, `gomplate`, `nvim`, `lua` |
| [`scripts/gen-wl-proto.janet`](../scripts/gen-wl-proto.janet) | 606 | Deterministic upstream Wayland XML protocol codegen & `--check` drift gate for `rust/crates/kikko-wl-proto` | — |
| [`scripts/check-nixdoc.janet`](../scripts/check-nixdoc.janet) | 385 | RFC 145 `/** ... */` docstring lexical & attachment validator across all `.nix` files | — |
| [`scripts/gen-api-docs.janet`](../scripts/gen-api-docs.janet) | 380 | Compiles inline RFC 145 docstrings into offline Markdown (`lib.md`, `guests.md`, `modules.md`) | — |
| [`scripts/check-docs.janet`](../scripts/check-docs.janet) | 352 | Markdown relative link & `#anchor` validator, scdoc header/fence check, language/guest doc sync | — |
| [`scripts/check-gomplate.janet`](../scripts/check-gomplate.janet) | 244 | Renders all `resources/{etc,dotfiles,docs}/**/*.tmpl` via real `gomplate` & verifies zero stray `<%` | `gomplate` |
| [`scripts/check-nvim.janet`](../scripts/check-nvim.janet) | 298 | Balanced Fennel form check, language/LSP template parity, headless `nvim` check | `nvim` |
| [`scripts/check-helix.janet`](../scripts/check-helix.janet) | 443 | Balanced Steel Scheme forms, 15-plugin & monochrome `preto.toml` verifier | — |
| [`scripts/check-hypr.janet`](../scripts/check-hypr.janet) | 320 | Evaluates rendered `hyprland.lua` inside mock Lua 5.5 compositor harness + 16 theme checks | `lua` |
| [`.agents/hooks/pre-tool-gate.janet`](../.agents/hooks/pre-tool-gate.janet) | 685 | Shadow pre-mutation gate (`nix-instantiate --parse`, `nixdoc`, `bash -n`, `git commit` stamp check) | `nix-instantiate`, `bash` |
| [`.agents/hooks/stop-verify.janet`](../.agents/hooks/stop-verify.janet) | 81 | Turn-completion working-tree digest stamp gate | `git`, `sha256sum` |
| [`.agents/hooks/session-start.janet`](../.agents/hooks/session-start.janet) | 17 | Session startup orientation hook | — |

---

## 3. Clean Migration Order

1. **Wave KK-1 (Option B Planner + Shared Policy Engine & Brick Fallback — Blessed Path First)**: Port [`scripts/kikko-plan.janet`](../scripts/kikko-plan.janet), [`scripts/lib/policy.janet`](../scripts/lib/policy.janet), and [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) into `kk plan` / `kk verify` / `kk emit` / `kk seal` / `kk recover` against `flake.lib.planContract` and `flake.lib.brickCatalog`, centering UX on the blessed afternoon-scannable `tty-hardened` path for hardened personal hosts and disposable physical AI boxes (keeping higher-TCB `hyprland-vms` strictly secondary behind explicit disclaimers). **Hard contracts for KK-1**: unconditional non-root refusal (`uid == 0 || euid == 0` with zero `--allow-root` override, matching Arch `makepkg` & Void `xbps-src`), shell-free `Exec-Proc` (`--forbid-shell`) + jailed `Dir-Cap` + built-in `sha256-hex`/`Csprng-Bytes`, Raku strict-positive Nix/Git grammars (`Qr:rule:a` / `Qr:token:a`), full-graph `flake.lock` verification, locked `.#disko` execution, zero-runtime disappearance, and **stretch goal**: zero-Nix cross-OS Stage-1 planning on arbitrary Linux distros (Alpine, Arch, Chimera, Void, Gentoo) + FreeBSD (`capsicum`) + OpenBSD (`unveil` + `pledge`) via pre-exported SHA-256-verified `catalog.json` + pure-KK storage compiler. The legacy monolithic `tuiContract` / `kikko-install.sh` / `kikko-hydrate.janet` path stays frozen as a reference / salvage yard.
2. **Wave KK-2 (Host Runtime CLIs — Frozen Monolith Optional)**: If maintaining the legacy reference workstation, port `kikko-menu`, `kikko-theme`, `kikko-kernel`, and `kikko-sync-bundle` to `kk` and drop `pkgs.janet` from the Host runtime closure.
3. **Wave KK-3 (Verification & Hooks)**: Port `scripts/*.janet` + `.agents/hooks/*.janet` to `kk`, updating `Justfile`, `flake.nix` (`devShells.verify`), and `.agents/hooks.json` in one cutover commit.
