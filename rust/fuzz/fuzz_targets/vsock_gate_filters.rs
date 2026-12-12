#![no_main]

use libfuzzer_sys::fuzz_target;

#[allow(dead_code, unused_imports)]
#[path = "../../bins/kikko-vsock-gate/src/main.rs"]
mod vsock_gate_bin;

fuzz_target!(|data: &[u8]| {
    vsock_gate_bin::fuzz_target_entry(data);
});
