#![no_main]

use libfuzzer_sys::fuzz_target;

#[allow(dead_code, unused_imports)]
#[path = "../../bins/kikko-fido2-broker/src/main.rs"]
mod fido2_broker_bin;

fuzz_target!(|data: &[u8]| {
    fido2_broker_bin::fuzz_target_entry(data);
});
