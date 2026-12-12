# Kikko Security Audit Guide & Trust Boundary Reference

This document defines the exact **audit scope**, **trust boundaries**, **Host parser attack surface**, and **machine-checked invariant ledger** for independent adversarial security audits of Kikko's two-realm "bricks" architecture.

---

## 1. Audit Scope Boundary

### In-Scope (Active Brick & Isolation Architecture)

| Component | Paths | Exact LoC | Role |
| :--- | :--- | ---: | :--- |
| Bare Encrypted Starter | [`templates/bare/`](../templates/bare/INSTALL.md) (`flake.nix`, `disko.nix`, `configuration.nix`) | 180 Nix (+ 92 guide) | Plain `nixpkgs` + locked `disko` starter; zero `kikkoVars`, zero templating |
| Foundation Bricks (8) | [`bricks/`](../bricks/default.nix) (`polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `wifi-iwd-impala`, `net-dnscrypt-nftables`, `ssh-sftp-airlock`, `kernel-hardened`, `desktop-hyprland-seatd`) | 1,667 Nix | Bare-metal Host OS hardening, network, kernel, and Polkit-free Wayland/TTY desktop |
| Dual-Mode Disko Layouts (4) | [`bricks/disko/`](../bricks/disko/default.nix) (`btrfs-luks2`, `ext4-luks2`, `xfs-thin-lvm`, `zfs-native`) | 426 Nix | 4K LUKS2 / native ZFS storage + LiveUSB recovery specs |
| Isolation Bricks (3) | [`bricks/vm-isolated-host.nix`](../bricks/vm-isolated-host.nix), [`bricks/vm-gui-wayland.nix`](../bricks/vm-gui-wayland.nix), [`bricks/vm-app-guests.nix`](../bricks/vm-app-guests.nix) | 2,259 Nix | Per-VM UID/QEMU/`vhost-user` vsock/`virtiofsd`/`passt`, isolated `waypipe`, declarative App Guests |
| Kernel Helpers | [`lib/kernels.nix`](../lib/kernels.nix), [`modules/kernel/kconfig.nix`](../modules/kernel/kconfig.nix) | Transitive (`kernel-hardened`) | Pinned `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + KSPP/PlagueOS Kconfig |
| Static-PIE Rust Host/Guest Tools (7) | `rust/bins/{kikko-wayland-relay,kikko-fido2-broker,kikko-vsock-gate,kikko-guest-ipc,kikko-fido2-guest,kikko-serial-hub,kikko-mcast-join}` + `rust/crates/{kikko-sys,kikko-secbuf,kikko-json}` | 14,951 Rust (incl. tests) | Zero-crate static-PIE `musl` boundary daemons (`allowedReferences = []`) built by [`pkgs/ipc-helpers.nix`](../pkgs/ipc-helpers.nix) |
| Catalog & Reference CLI | [`bricks/appliances.nix`](../bricks/appliances.nix), [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) | 793 Nix + 1,242 Janet | Pure-JSON `flake.lib.brickCatalog` (`schemaVersion = 2`) and zero-runtime-footprint emit/verify/seal CLI |

### Out-of-Scope (Frozen Reference Monolith)

The legacy pre-assembled workstation (`kikko.nix`, `modules/{host,cli,guest,microvm,storage}/`, `lib/engine.nix`, `guests/`, `resources/` + `gomplate`, and `rust/bins/{kikko-sys-cli,kikko-vm-cli}`) is **frozen in place as a CI-verified salvage yard** and is not part of the brick security boundary.

---

## 2. Conceptual Boundary: What "Bricks" Are (and Are Not)

Auditors validating the "bricks" concept should distinguish the two realms honestly:

1. **Copy-Paste Standalone Foundation (`foundation`)**: Seven of the eight Host foundation bricks (`55–295` LoC) and all four Disko layouts (`88–119` LoC) are genuinely single-file, zero-coupling NixOS modules that an operator can read line-by-line, vendor into `/etc/nixos/bricks/`, and maintain without Kikko as a flake input. (`kernel-hardened.nix` adds two transitive Nix files: `lib/kernels.nix` and `modules/kernel/kconfig.nix`.)
2. **Flake-Linked Containment Stack (`isolation`)**: `vm-isolated-host` (551 LoC) is standalone-copyable, whereas `vm-gui-wayland` (871 LoC) and `vm-app-guests` (837 LoC) depend on the static-PIE Rust boundary workspace (`pkgs/ipc-helpers.nix`). [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) explicitly enforces this distinction: it refuses `--mode vendored` for Rust-backed isolation bricks and emits `app-hypervisor` in `--mode flake-linked` (plain `flake.nix` + `disko.nix` + `configuration.nix` + `kikko-bricks.nix`).
3. **Scope of `# --- config.h ---` & `bodySha256`**: Redacting the single `# --- config.h ---` literal header to compute `bodySha256` catches unintended logic edits, copy-paste corruption, and expression smuggling (`${...}` / `import`) inside vendored files. Because `PROVENANCE.json` is an unsigned local file (and `/boot` is an unencrypted FAT32 ESP), `bodySha256` is **not** a substitute for offline/hardware-signed attestation or UEFI Secure Boot. Under `--strict-sealed`, `kikko-brick.janet verify` checks full-file `localSha256`, exact `allowedKeys` parity, 64-hex `bootAssetSha256`, and fail-closed `flake.lock` `rev` + `narHash` matching.

---

## 3. Trust Boundary Matrix

Every Host/Guest boundary in `app-hypervisor` is enumerated below with exact identities, filesystem permissions, authentication mechanisms, and residual trust:

| Component / Unit | Execution Identity | Socket / Path & Mode | Peer Auth & Containment | Residual Trust / Escalation Surface |
| :--- | :--- | :--- | :--- | :--- |
| **`kikko-vm-<name>`** (QEMU) | Static locked `kikko-vm-<uid>` (`>= 10000`, `extraGroups = []`) | `/run/kikko-vsock-<name>/vhost.sock` (`0700` VM dir), `/run/kikko-vfs-<name>/workspace.sock`, `/run/kikko-net-<name>/passt.sock` | Headless `pkgs.qemu_test`, `-nodefaults`, `-sandbox`, `DeviceAllow = [ "/dev/kvm rw" ]` (**zero `/dev/vhost-vsock`**), `IPAddressDeny = "any"`, `PrivatePIDs = true`, `RestrictNamespaces = true`, `~@mount` | Linux KVM + QEMU virtio device emulation |
| **`kikko-vsock-<name>`** (`vhost-device-vsock`) | Static locked `kikko-vm-<uid>` | `/run/kikko-vsock-bridge-<name>/vsock.sock` inside root-owned **`3770 root kikko-vm-<uid>`** dir | Per-VM isolated CID & UDS bridge; sticky bit prevents peer unlinking; `PrivateNetwork = true`, `DevicePolicy = "closed"`, `NoNewPrivileges = true` | Can squat peer filenames inside shared `3770` dir (DoS, not auth bypass; Host verifies `SO_PEERCRED`) |
| **`kikko-vfs-preflight-<name>`** + **`kikko-virtiofs-<name>`** | Preflight: `root` (oneshot); Daemon: `kikko-vm-<uid>` | `/run/kikko-vfs-<name>/workspace.sock` (`0700` VM dir) | Pre-namespace ancestor symlink & secret-dir blocklist (`~/.ssh`, `~/.gnupg`, etc.) + `virtiofsd --sandbox=namespace --seccomp=kill --translate-uid=squash-host:...` + opt-in `--readonly` (`BindReadOnlyPaths`) | Writable `sharedDir` allows repo poisoning (`.git/hooks`, `flake.nix`); tiny TOCTOU window between preflight and `BindPaths=` |
| **`kikko-passt-<name>`** | Static locked `kikko-vm-<uid>` | `/run/kikko-net-<name>/passt.sock` | Explicit private addressing (`10.0.2.15/24`, optional `fd00::2` — never leaks Host global `/64`); egress filtered by `table inet kikko_vm_egress` (blocks RFC1918, `0.0.0.0/8`, `169.254/16`, `198.18/15`, `240/4`, `64:ff9b::/96`, `64:ff9b:1::/48`, `fec0::/10`, `local`/`multicast`, allowing only `127.0.0.1:53`) | Requires Host `allowUnprivilegedUserns = true` |
| **`kikko-waypipe-<name>`** (Host `waypipe --no-gpu client`) | Dedicated locked **`kikko-wp-<40000+cid>`** (outside `30000..31000` `nixbld`, `extraGroups = []`) | `/run/kikko-wp-<name>/waypipe.sock` & `relay.sock` inside root-owned **`3770 root kikko-wp-*`** dir | `AssertPathExists = relay.sock`, `ProtectHome = "tmpfs"`, `DevicePolicy = "closed"`, `PrivateNetwork = true`, `ProtectProc = "invisible"`, `InaccessiblePaths = [ "-/run/dbus" "-/run/systemd" ]`, `NoNewPrivileges = true` | Compromised `waypipe` has zero `$HOME`/`fido`/`sudo`, talks only to `kikko-wayland-relay` |
| **`kikko-vm-wayland-<name>`** (`kikko-wayland-relay` + `kikko-vsock-gate`) | Host desktop user (e.g. `admin`) | Connects upstream to `XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` (`0700` owned); listens on `/run/kikko-wp-<name>/relay.sock` | Both Rust daemons call `harden_process()` (`PR_SET_NO_NEW_PRIVS`, `PR_SET_DUMPABLE=0`, `RLIMIT_CORE=0`) before parsing bytes; `--peer-uid <waypipeUid>`, `--upstream-uid <vmUid>` (full ancestor `lstat` symlink check + `SO_PEERCRED`), `--allowlist`, `--no-fullscreen`, `--secctx`, `--no-gpu`, `--no-clipboard`, 28-FD `sendmsg` cap | Wrapper unit drops systemd `NoNewPrivileges` solely so its Bash supervisor can run narrow `NOPASSWD systemctl start/stop/restart kikko-waypipe-<name>.service`; `kikko-wayland-relay` itself locks `PR_SET_NO_NEW_PRIVS` at process start |
| **`kikko-vm-fido2-<name>`** (`kikko-fido2-broker`) | Host desktop user (in `fido` group when any VM enables `fido2`) | `/dev/hidraw*` (`0660 root fido`) <-> per-VM `vsock.sock_<port>` | `harden_process()` (`PR_SET_NO_NEW_PRIVS`, `RLIMIT_CORE=0`), `LimitCORE=0`, `SO_PEERCRED` (`KIKKO_EXPECTED_UID`), canonical CBOR validator, `Deny`-first Fuzzel ceremony showing `rpId`/`permissions`, `0x0B`/WINK gate, 2s `Allow` / 35s `Ceremony` lock timeout, 5s denial cooldown (`O_NOFOLLOW`) | Desktop user membership in `fido` allows raw `/dev/hidraw*` access from any desktop-UID compromise |
| **`kikko-vm-url-gate-<name>`** (`kikko-vsock-gate --validate-url`) | Host desktop user | Per-VM `vsock.sock_<port>` | `SO_PEERCRED`, 4096-byte / 10s cap, linear Rust RFC 3986 + IPv4/IPv6/decimal/hex SSRF validator, `flock` 2s cooldown, `Deny`-first Fuzzel showing full host + path/query, `systemd-run --user --quiet --collect` transient unit browser launch | Host browser still resolves DNS after approval (DNS rebinding possible for public domain names) |
| **`kikko-vm-audio-<name>`** *(opt-in)* | Host desktop user | `%t/pulse/native` <-> per-VM `vsock.sock_<port>` | `SO_PEERCRED`, rate/child-capped `kikko-vsock-gate` | Grants Guest access to desktop PulseAudio/PipeWire-Pulse (mic & monitor sources); off by default |
| **Guest `kikko-guest-wayland-clip`** (`wl_clip.rs`) | **Untrusted Guest** UID `1000` | `/run/kikko-wayland/wayland-0` <-> `wayland-upstream` | **Not a security boundary** — runs inside untrusted Guest solely for intra-VM `Ctrl+C`/`Ctrl+V` when Host enforces `--no-clipboard` | Host `kikko-wayland-relay --no-clipboard` independently blocks Guest access to Host clipboard |
| **Guest `kikko-fido2-guest`** | Guest locked `kikko-uhid` UID | `/dev/uhid` (`0660 root kikko-uhid`) <-> `AF_VSOCK` | Separates `/dev/uhid` from Guest app UID `1000`; Guest apps see only virtual `/dev/hidraw*` | All security decisions enforced on Host `kikko-fido2-broker` |
| **Host `NOPASSWD` `sudo`/`doas` rules** | Desktop user -> `root` | Exact store paths only | Restricted strictly to `systemctl start/stop/restart kikko-waypipe-<name>.service` (when `isolateWaypipeUid = true`) and `kikko-vm-app-<name>.service` (from `vm-app-guests`); never wildcards | Compromised desktop user can start/stop configured VM/waypipe units, not arbitrary services |

---

## 4. Host Parser Attack-Surface Inventory

All custom binary and text protocol parsers that cross a Host trust boundary live in zero-crate Rust (`allowedReferences = []`) compiled with `-D warnings`, Full RELRO, `BIND_NOW`, non-executable `PT_GNU_STACK`, `-Wl,--build-id=none`, and compile-time C11 `_Static_assert` ABI verification against real Linux/musl headers ([`pkgs/ipc-helpers.nix`](../pkgs/ipc-helpers.nix)):

| Binary | Boundary Side | Source LoC | Untrusted Input Parsed | Hardening & Bounds |
| :--- | :--- | ---: | :--- | :--- |
| **`kikko-wayland-relay`** | **Host** (desktop UID, `PR_SET_NO_NEW_PRIVS`) | 2,082 | Wayland wire frames + `SCM_RIGHTS` FDs from isolated `kikko-wp-*` `waypipe` | Strict 25-global **`--allowlist`** (default in `vm-gui-wayland`), **`--no-fullscreen`** (strips `xdg_toplevel` op 11), `--no-gpu`, `--no-clipboard`, `--secctx`, frame-0 `xdg_toplevel` title/app_id rewrite, **`LIBWAYLAND_MAX_FDS_OUT = 28`** per `sendmsg`, full ancestor-symlink `connect_unix_stream_verified`, strict `0700` `XDG_RUNTIME_DIR` (no `/tmp` fallback). Negative unit tests + malformed frame corpus (`--self-test`). |
| **`kikko-fido2-broker`** | **Host** (desktop UID, `PR_SET_NO_NEW_PRIVS`) | 2,341 | CTAPHID packets + CTAP2 CBOR commands from Guest over `SO_PEERCRED` UDS | Strict canonical CBOR decoder (rejects duplicate keys, indefinite lengths, trailing bytes, `up: false`, `setPIN`/`changePIN`, elevated `ClientPIN` permissions, control/Pango chars), single-packet 57-byte `CTAPHID_PING` cap, `fstat`-verified HID lock (`2s` `Allow` / `35s` `Ceremony`), `rpId`/`permissions` surfaced in Fuzzel, `O_NOFOLLOW` cooldown file. Unit tests + `--self-test`. |
| **`kikko-vsock-gate`** | **Host** (desktop UID, `PR_SET_NO_NEW_PRIVS`) | 1,582 | Guest UDS/`AF_VSOCK` streams, clipboard pulls (`--scrub-clip`), URL requests (`--validate-url`) | Full ancestor `lstat` + `SO_PEERCRED` (`--upstream-uid` / `--peer-uid`), rate/child caps, `SIGTERM` tracked-child reaping, non-zero exit (`3`) on `--max-bytes` truncation, linear $O(N)$ `--scrub-clip` (ANSI CSI/OSC + C0/DEL/C1 + bidi + BOM + Tags + invalid UTF-8 drop), RFC 3986 + SSRF `--validate-url` (zero Bash regex/GNU `sed`). Unit tests + 256 KiB DoS vector test. |
| **`kikko-sys` / `kikko-secbuf` / `kikko-json`** | Shared FFI & utility crates | 4,427 | Raw Linux syscalls (`unsafe` FFI), zeroizing buffers, RFC 8259 JSON | Audited against C11 `_Static_assert` sizeof/offsetof/const checks on both `x86_64-linux` and `aarch64-linux` during `pkgs/ipc-helpers.nix` build; `harden_process()` forked test verifies live `NoNewPrivs:\t1` in `/proc/self/status` and `RLIMIT_CORE == 0`. |
| **`kikko-guest-ipc` (`wl_clip.rs`)** | **Untrusted Guest** | 3,198 | Guest Wayland clipboard proxy + `PUSH_LEN`/`LAUNCH_LEN` | Quarantined inside Guest UID `1000`. Fails closed on unknown synthetic IDs, invalid `wl_shm.create_pool` sizes, and over-long framing lines; tracks evicted stale offers cleanly for late `destroy`/EOF. |

---

## 5. Machine-Checked Invariant Ledger vs. Runtime Verification Gaps

Auditors should know exactly what the automated suite proves today vs. what requires live booted testing:

### Verified Automatically in CI / Offline Sandbox

1. **Real-Nixpkgs `.drvPath` & Rendered-Config Matrix ([`tests/flake-matrix.nix`](../tests/flake-matrix.nix), `janet ./scripts/verify.janet --flake`)**:
   - Evaluates `templates/bare`, all 4 dual-mode Disko layouts (including real `disko/cli.nix` mount scripts and `recovery.mounts` 1-to-1 parity), all 5 materialized appliances (`bare`, `server-airlock`, `laptop-minimal`, `hypervisor-minimal`, `app-hypervisor`), all 4 `displayManager` modes (`none`, `tuigreet`, `ly`, `agreety`) with `polkit-ban` + `pam-hardening`, `x86_64-linux` + `aarch64-linux` kernels (`ephemeral`, `reproducible-deferred`, `reproducible-external`), and `allowUnfreePredicate` Host-to-Guest leak isolation.
   - Asserts rendered `/etc/pam.d/login` contains `pam_securetty.so`, `pam_faillock.so`, and `pam_pwquality.so` even when `services.homed.enable = true`; asserts `greetd`/`ly` PAM stacks are hardened; asserts zero `/dev/vhost-vsock` in QEMU, isolated `kikko-wp-*` UIDs, and `packages.aarch64-linux.disko` without `x86_64` OVMF leakage.
2. **Rust Build, Static-PIE ELF & Unit-Test Gate (`cargo test --workspace --offline --locked`, `nix build .#kikko-*`)**:
   - Compiles all 9 binaries with `-D warnings`, executes all unit tests + forked `NoNewPrivs` check + `--self-test` modes, checks `C11 _Static_assert` ABI structs against Linux/musl headers, and enforces `allowedReferences = []`, `GNU_RELRO`, `BIND_NOW`, non-executable `PT_GNU_STACK` (fail-closed if absent), and zero `/nix/store/` string leaks.
3. **Inline Brick Shell & Catalog Provenance Gate (`janet ./scripts/verify.janet`, `janet ./scripts/kikko-brick.janet --self-test`)**:
   - Runs `shellcheck -s bash -S warning` on every inline shell script across all bricks, verifies byte-exact `sha256` + `bodySha256` parity on all 19 cataloged files, verifies `flake-linked` `app-hypervisor` emission + `guestUnfreeAllowlists`, verifies fail-closed `flake.lock` (`rev` + `narHash`), deleted `config.h` key rejection, and offline `cmd-seal` `RECOVERY.md` regeneration.
4. **Live Kernel Patch Zero-Fuzz Gate**:
   - `kikko-empty-module-sig-key.patch` is verified with `patch --dry-run -F 0 -p1` against real Linux `6.18.63` `certs/Kconfig`.

### Known Verification Gaps (Recommended for Live Audit Engagement)

1. **No Booted QEMU `nixosTest` (`runInLinuxVM`) Integration Suite Yet**: Current automated verification proves NixOS module evaluation, rendered unit/PAM/nftables outputs, ELF security flags, and socketpair Rust unit tests — it does **not** yet boot a live QEMU VM + `vhost-device-vsock` + `virtiofsd` + `waypipe` + `kikko-wayland-relay` + headless Wayland compositor to test real Firefox/Electron clients end-to-end.
2. **No Continuous `cargo-fuzz` / Differential Wayland-XML Harness Yet**: Negative wire frames and DoS payloads are tested deterministically inside `cargo test`, but multi-million-iteration coverage-guided fuzzing (`libFuzzer`/`AFL++`) against `kikko-wayland-relay` and `kikko-fido2-broker` should be run during the audit engagement.
3. **Manual FFI Audit Surface in `kikko-sys`**: `rust/crates/kikko-sys` implements ~2.5k LoC of zero-crate Linux syscall bindings guarded by C11 `_Static_assert`s; auditors should review its `unsafe` blocks directly (or evaluate replacing it with pinned/vendored `rustix`/`libc` if audit budget is tighter than zero-crate dependency minimalism).

---

## 6. Residual Threat Model Cross-Reference

See [`docs/bricks.md` — Residual Threat Model & Explicit Trade-Offs](./bricks.md#8-residual-threat-model--explicit-trade-offs) for the complete operator-facing list of explicit trade-offs (Host Hyprland compositor TCB, desktop-user `fido` group, writable `sharedDir` poisoning, `allowUnprivilegedUserns`, `signingMode` reproducibility vs. early Lockdown, unencrypted FAT32 ESP, and PipeWire audio).
