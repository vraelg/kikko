#![no_main]

use libfuzzer_sys::fuzz_target;

#[allow(dead_code, unused_imports)]
#[path = "../../bins/kikko-wayland-relay/src/main.rs"]
mod wayland_relay_bin;

fuzz_target!(|data: &[u8]| {
    wayland_relay_bin::fuzz_target_entry(data);
});
