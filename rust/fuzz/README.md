# Kikko Boundary Parser Fuzzing (`rust/fuzz/`)

Kikko provides two complementary layers of fuzzing for its Host-side Guest-to-Host boundary parsers:

1. **Offline deterministic mutation/property fuzzing (runs on every CI/verify invocation)**:
   - `kikko-wayland-relay` (`tests::fuzz_wayland_relay_frames_10k`): 10,000 mutated Wayland frames, blocked/unadvertised `wl_registry.bind` attempts, title/`app_id` prefix sanitization, and non-`S_ISREG` `SCM_RIGHTS` FD bursts.
   - `kikko-fido2-broker` (`tests::fuzz_fido2_cbor_ctaphid_and_hid_rd_10k`): 10,000 mutated CTAPHID 64-byte packets, CTAP2 `ClientPIN` / `MakeCredential` / `GetAssertion` CBOR payloads, USB HID 1.11 report descriptors, and `--prompt-server` UDS lines.
   - `kikko-vsock-gate` (`tests::fuzz_vsock_gate_scrub_and_url_10k`): 10,000 mutated UTF-8/ANSI/OSC/C0/C1/bidi clipboard payloads (`--scrub-clip`) and RFC 3986 / SSRF URL candidates (`--validate-url`).

   Run offline with zero external network access:
   ```bash
   cargo test --manifest-path rust/Cargo.toml --workspace --offline
   ```

2. **Coverage-guided `libFuzzer` harnesses (`cargo-fuzz`, kept outside workspace `members` via `exclude = ["fuzz"]`)**:
   - `wayland_relay`: directly imports `rust/bins/kikko-wayland-relay/src/main.rs` via `#[path = ...]` (zero parser duplication) and calls `fuzz_target_entry`.
   - `fido2_cbor`: directly imports `rust/bins/kikko-fido2-broker/src/main.rs` and calls `fuzz_target_entry`.
   - `vsock_gate_filters`: directly imports `rust/bins/kikko-vsock-gate/src/main.rs` and calls `fuzz_target_entry`.

   Run with a nightly Rust toolchain and `cargo-fuzz`:
   ```bash
   cd rust
   cargo +nightly fuzz run wayland_relay -- -max_total_time=300
   cargo +nightly fuzz run fido2_cbor -- -max_total_time=300
   cargo +nightly fuzz run vsock_gate_filters -- -max_total_time=300
   ```
