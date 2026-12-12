//! Kikko Host CTAPHID / FIDO2 Security-Key Broker (`kikko-fido2-broker`).
//!
//! Pure static-PIE `musl` Rust (zero embedded scripting VM):
//!   - Fast-path `--match-hidraw-rd <sysfs_path>` USB HID 1.11 item-tag matcher (< 50 us).
//!   - Kernel-enforced `AF_VSOCK` `svm_cid` authentication (fail-closed on empty `KIKKO_EXPECTED_CID`
//!     unless `KIKKO_ALLOW_UNIX_PEER=1` with `kernel_cid == None`).
//!   - Per-session CTAPHID Channel ID isolation (`owned_cids` + `CTAPHID_INIT` nonce binding).
//!   - Strict single- and multi-packet CTAP2 `ClientPIN` (0x06) CBOR map validation rejecting
//!     duplicate keys, trailing bytes, `0x04` (`pinUvAuthParam`), `0x05` (`newPinEnc`),
//!     `setPIN` (`0x03`), `changePIN` (`0x04`), and all admin/vendor CTAP2 commands.
//!   - Explicit Host Hyprland `fuzzel --dmenu` confirmation before every security-key ceremony
//!     (no silent grace window) with FD-isolated subprocess execution.

use std::collections::VecDeque;
use std::ffi::{CString, c_int, c_void};
use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::process;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, EINTR, EINVAL, EIO, EWOULDBLOCK, LOCK_EX, LOCK_NB, O_CLOEXEC, O_CREAT,
    O_NOFOLLOW, O_NONBLOCK, O_RDONLY, O_RDWR, POLLERR, POLLHUP, POLLIN, POLLNVAL, POLLOUT, PollFd,
    RLIMIT_CORE, SIGCHLD, SIGINT, SIGKILL, SIGPIPE, SIGTERM, SOCK_CLOEXEC, SOCK_NONBLOCK,
    STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO, WNOHANG,
};

const CTAPHID_PACKET_LEN: usize = 64;
const CTAPHID_BROADCAST_CID: [u8; 4] = [0xFF, 0xFF, 0xFF, 0xFF];
const CTAPHID_PING: u8 = 0x01;
const CTAPHID_MSG: u8 = 0x03;
const CTAPHID_INIT: u8 = 0x06;
const CTAPHID_WINK: u8 = 0x08;
const CTAPHID_CBOR: u8 = 0x10;
const CTAPHID_CANCEL: u8 = 0x11;
const CTAPHID_KEEPALIVE: u8 = 0x3B;
const CTAPHID_ERROR: u8 = 0x3F;

const CTAPHID_KEEPALIVE_PROCESSING: u8 = 0x01;
const CTAPHID_KEEPALIVE_UPNEEDED: u8 = 0x02;

const CTAPHID_ERR_INVALID_CMD: u8 = 0x01;
const CTAPHID_ERR_INVALID_LEN: u8 = 0x03;
const CTAPHID_ERR_INVALID_SEQ: u8 = 0x04;
const CTAPHID_ERR_INVALID_CHANNEL: u8 = 0x0B;
const CTAPHID_ERR_OTHER: u8 = 0x7F;
const CTAP2_ERR_INVALID_CBOR: u8 = 0x12;
const CTAP2_ERR_OP_DENIED: u8 = 0x2D;

const MAX_PENDING_NONCES: usize = 32;
const MAX_OWNED_CIDS: usize = 64;
const MAX_CLIENT_PIN_CBOR_LEN: usize = 1024;
const MAX_CEREMONY_CBOR_LEN: usize = 7609;
const MAX_CBOR_DEPTH: usize = 16;

// =============================================================================
// USB HID 1.11 Report Descriptor Parser
// =============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FidoHidInfo {
    report_id: u8,
}

/// Parse USB HID 1.11 short/long items per HID 1.11 §6.2.2:
///   - Maintains Global state stack (`Push` 0xA4 / `Pop` 0xB4) for `Usage Page` and `Report ID`.
///   - Clears Local `Usage` state on every Main item (`btype == 0`).
///   - Requires an explicit `Collection (Application)` (`btype == 0, btag == 0xA, val == 0x01`)
///     bound to FIDO Alliance Usage Page `0xF1D0` + Usage `0x01`.
///   - Extracts the active `Report ID` (`0x00` if omitted) for the FIDO Application Collection.
fn inspect_fido_hid_descriptor(buf: &[u8]) -> Option<FidoHidInfo> {
    let mut usage_page: u32 = 0;
    let mut report_id: u8 = 0;
    let mut global_stack: Vec<(u32, u8)> = Vec::new();
    let mut local_has_fido_usage = false;
    let mut in_fido_app = false;
    let mut fido_depth: usize = 0;
    let mut fido_report_id: u8 = 0;
    let mut fido_report_id_set = false;
    let mut i = 0usize;

    while i < buf.len() {
        let b = buf[i];
        i += 1;
        if b == 0xFE {
            // Long item: bDataSize (1B), bLongItemTag (1B), data[bDataSize]
            if i + 2 > buf.len() {
                break;
            }
            let dsz = buf[i] as usize;
            i += 2;
            if i + dsz > buf.len() {
                break;
            }
            i += dsz;
            continue;
        }
        let bsize = b & 0x03;
        let dlen: usize = if bsize == 3 { 4 } else { bsize as usize };
        let btype = (b >> 2) & 0x03;
        let btag = (b >> 4) & 0x0F;
        if i + dlen > buf.len() {
            break;
        }
        let mut val: u32 = 0;
        for k in 0..dlen {
            val |= (buf[i + k] as u32) << (8 * k);
        }
        i += dlen;

        match btype {
            // Main item: consumes Local state, then clears Local state.
            0 => {
                if btag == 0xA {
                    // Collection
                    if in_fido_app {
                        fido_depth = fido_depth.saturating_add(1);
                    } else if val == 0x01 && local_has_fido_usage {
                        in_fido_app = true;
                        fido_depth = 1;
                        if report_id != 0 {
                            fido_report_id = report_id;
                            fido_report_id_set = true;
                        }
                    }
                } else if btag == 0xC && in_fido_app {
                    // End Collection
                    fido_depth = fido_depth.saturating_sub(1);
                    if fido_depth == 0 {
                        return Some(FidoHidInfo {
                            report_id: fido_report_id,
                        });
                    }
                }
                local_has_fido_usage = false;
            }
            // Global item
            1 => match btag {
                0x0 => usage_page = val,
                0x8 => {
                    let rid = (val & 0xFF) as u8;
                    report_id = rid;
                    if in_fido_app && !fido_report_id_set {
                        fido_report_id = rid;
                        fido_report_id_set = true;
                    }
                }
                0xA => {
                    if global_stack.len() < 16 {
                        global_stack.push((usage_page, report_id));
                    }
                }
                0xB => {
                    if let Some((up, rid)) = global_stack.pop() {
                        usage_page = up;
                        report_id = rid;
                    }
                }
                _ => {}
            },
            // Local item
            2 => {
                if btag == 0x0 {
                    if dlen == 4 {
                        if (val >> 16) == 0xF1D0 && (val & 0xFFFF) == 0x01 {
                            local_has_fido_usage = true;
                        }
                    } else if usage_page == 0xF1D0 && val == 0x01 {
                        local_has_fido_usage = true;
                    }
                }
            }
            _ => {}
        }
    }

    if in_fido_app {
        Some(FidoHidInfo {
            report_id: fido_report_id,
        })
    } else {
        None
    }
}

fn has_fido_usage_bytes(buf: &[u8]) -> bool {
    inspect_fido_hid_descriptor(buf).is_some()
}

fn match_hidraw_rd_file(path: &str) -> i32 {
    let Ok(bytes) = fs::read(path) else {
        return 1;
    };
    let slice = &bytes[..bytes.len().min(4096)];
    if has_fido_usage_bytes(slice) { 0 } else { 1 }
}

fn parse_hidraw_index(name: &str) -> Option<u32> {
    let rest = name.strip_prefix("hidraw")?;
    if rest.is_empty() || !rest.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    rest.parse::<u32>().ok()
}

fn find_all_host_fido_hidraws(sys_root_opt: Option<&str>) -> Vec<(String, u8)> {
    let sys_root = sys_root_opt
        .map(String::from)
        .or_else(|| std::env::var("KIKKO_SYS_HIDRAW_DIR").ok().filter(|s| !s.is_empty()))
        .unwrap_or_else(|| "/sys/class/hidraw".to_string());

    if let Ok(ov) = std::env::var("KIKKO_FIDO2_HIDRAW") {
        if !ov.is_empty() && Path::new(&ov).exists() {
            let rid = Path::new(&ov)
                .file_name()
                .and_then(|n| n.to_str())
                .and_then(|name| {
                    let rd_path = format!("{}/{}/device/report_descriptor", sys_root, name);
                    fs::read(&rd_path)
                        .ok()
                        .and_then(|b| inspect_fido_hid_descriptor(&b[..b.len().min(4096)]))
                        .map(|info| info.report_id)
                })
                .unwrap_or(0);
            return vec![(ov, rid)];
        }
    }

    let Ok(rd) = fs::read_dir(&sys_root) else {
        return Vec::new();
    };
    let mut entries: Vec<(u32, String)> = Vec::new();
    for ent in rd.flatten() {
        let name = ent.file_name().to_string_lossy().to_string();
        if let Some(idx) = parse_hidraw_index(&name) {
            entries.push((idx, name));
        }
    }
    entries.sort_by_key(|(idx, _)| *idx);
    let mut matches = Vec::new();
    for (_, name) in entries {
        let rd_path = format!("{}/{}/device/report_descriptor", sys_root, name);
        let dev_path = format!("/dev/{}", name);
        if let Ok(bytes) = fs::read(&rd_path) {
            if let Some(info) = inspect_fido_hid_descriptor(&bytes[..bytes.len().min(4096)]) {
                if Path::new(&dev_path).exists() {
                    matches.push((dev_path, info.report_id));
                }
            }
        }
    }
    matches
}

// =============================================================================
// Strict CTAP2 ClientPIN CBOR Validator & CTAPHID Classifier
// =============================================================================

fn allowed_client_pin_label(subcmd: u64, allow_ctap20_pin: bool) -> Option<&'static str> {
    match subcmd {
        0x01 => Some("ClientPIN (getRetries)"),
        0x02 => Some("ClientPIN (getKeyAgreement)"),
        0x05 if allow_ctap20_pin => Some("ClientPIN (getPinToken)"),
        0x06 => Some("ClientPIN (getPinUvAuthTokenUsingUvWithPermissions)"),
        0x07 => Some("ClientPIN (getUVRetries)"),
        0x09 => Some("ClientPIN (getPinUvAuthTokenUsingPinWithPermissions)"),
        _ => None,
    }
}

fn cbor_skip_item(buf: &[u8], pos: usize, depth: usize) -> Option<usize> {
    if depth > MAX_CBOR_DEPTH || pos >= buf.len() {
        return None;
    }
    let ib = buf[pos];
    let major = ib >> 5;
    let ai = ib & 0x1F;
    let mut p = pos + 1;
    let val: usize = if ai < 24 {
        ai as usize
    } else if ai == 24 {
        if p + 1 > buf.len() { return None; }
        let v = buf[p] as usize;
        if v < 24 { return None; } // Reject non-canonical encoding
        p += 1;
        v
    } else if ai == 25 {
        if p + 2 > buf.len() { return None; }
        let v = u16::from_be_bytes([buf[p], buf[p + 1]]) as usize;
        if v < 256 { return None; } // Reject non-canonical encoding
        p += 2;
        v
    } else if ai == 26 {
        if p + 4 > buf.len() { return None; }
        let v = u32::from_be_bytes([buf[p], buf[p + 1], buf[p + 2], buf[p + 3]]) as usize;
        if v < 65536 { return None; } // Reject non-canonical encoding
        p += 4;
        v
    } else {
        return None; // Reject 64-bit / indefinite-length items (fail closed)
    };

    match major {
        0 | 1 | 7 => Some(p),
        2 | 3 => p.checked_add(val).filter(|&end| end <= buf.len()),
        4 => {
            let mut cur = p;
            for _ in 0..val {
                cur = cbor_skip_item(buf, cur, depth + 1)?;
            }
            Some(cur)
        }
        5 => {
            let mut cur = p;
            for _ in 0..val {
                cur = cbor_skip_item(buf, cur, depth + 1)?;
                cur = cbor_skip_item(buf, cur, depth + 1)?;
            }
            Some(cur)
        }
        6 => cbor_skip_item(buf, p, depth + 1),
        _ => None,
    }
}

fn cbor_read_uint(buf: &[u8], pos: usize) -> Option<(u64, usize)> {
    if pos >= buf.len() {
        return None;
    }
    let ib = buf[pos];
    if (ib >> 5) != 0 {
        return None;
    }
    let ai = ib & 0x1F;
    let p = pos + 1;
    if ai < 24 {
        Some((ai as u64, p))
    } else if ai == 24 {
        if p + 1 > buf.len() { return None; }
        let v = buf[p] as u64;
        if v < 24 { return None; }
        Some((v, p + 1))
    } else if ai == 25 {
        if p + 2 > buf.len() { return None; }
        let v = u16::from_be_bytes([buf[p], buf[p + 1]]) as u64;
        if v < 256 { return None; }
        Some((v, p + 2))
    } else {
        None
    }
}

fn cbor_read_map_len(buf: &[u8], pos: usize) -> Option<(usize, usize)> {
    if pos >= buf.len() {
        return None;
    }
    let ib = buf[pos];
    if (ib >> 5) != 5 {
        return None;
    }
    let ai = ib & 0x1F;
    let p = pos + 1;
    if ai < 24 {
        Some((ai as usize, p))
    } else if ai == 24 {
        if p + 1 > buf.len() { return None; }
        let v = buf[p] as usize;
        if v < 24 { return None; }
        Some((v, p + 1))
    } else if ai == 25 {
        if p + 2 > buf.len() { return None; }
        let v = u16::from_be_bytes([buf[p], buf[p + 1]]) as usize;
        if v < 256 { return None; }
        Some((v, p + 2))
    } else {
        None
    }
}

fn cbor_read_text<'a>(buf: &'a [u8], pos: usize) -> Option<(&'a str, usize)> {
    if pos >= buf.len() {
        return None;
    }
    let ib = buf[pos];
    if (ib >> 5) != 3 {
        return None;
    }
    let ai = ib & 0x1F;
    let mut p = pos + 1;
    let len = if ai < 24 {
        ai as usize
    } else if ai == 24 {
        if p + 1 > buf.len() { return None; }
        let v = buf[p] as usize;
        if v < 24 { return None; }
        p += 1;
        v
    } else if ai == 25 {
        if p + 2 > buf.len() { return None; }
        let v = u16::from_be_bytes([buf[p], buf[p + 1]]) as usize;
        if v < 256 { return None; }
        p += 2;
        v
    } else {
        return None;
    };
    if len > 256 || p.checked_add(len)? > buf.len() {
        return None;
    }
    let s = std::str::from_utf8(&buf[p..p + len]).ok()?;
    Some((s, p + len))
}

/// Validate a CTAP2 Relying Party ID (RFC 1035 / WebAuthn hostname chars up to
/// 255 bytes; rejects whitespace, control chars, `<`, `>`, `&`, and Pango markup
/// characters that could inject formatting into Fuzzel or `notify-send`/`fnott`).
fn sanitize_rp_id(raw: &str) -> Option<String> {
    if raw.is_empty() || raw.len() > 255 {
        return None;
    }
    if !raw
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_' | b':'))
    {
        return None;
    }
    Some(raw.to_string())
}

/// Strict canonical CTAP2 `rpId` validator & extractor for `MakeCredential` (0x01,
/// map key 2 -> `{"id": tstr}`) and `GetAssertion` (0x02, map key 1 -> `tstr`).
///
/// Parses the ENTIRE top-level CBOR map (and nested `rp` map) end-to-end:
///   - Rejects indefinite-length items and non-canonical integer encodings.
///   - Rejects duplicate top-level integer keys (defeating first-match vs last-match
///     CBOR rpId smuggling against hardware authenticators).
///   - Rejects duplicate string keys or non-text keys inside `MakeCredential`'s `rp` map.
///   - Rejects any trailing bytes past the end of the top-level CBOR map.
///   - Fails closed (`None`) whenever `rpId` is absent or empty.
fn extract_ctap2_rp_id(ctap_cmd: u8, cbor: &[u8]) -> Option<String> {
    if cbor.is_empty() || cbor.len() > MAX_CEREMONY_CBOR_LEN {
        return None;
    }
    let (n_pairs, mut p) = cbor_read_map_len(cbor, 0)?;
    if n_pairs == 0 || n_pairs > 64 {
        return None;
    }
    let mut seen_keys: Vec<u64> = Vec::with_capacity(n_pairs);
    let mut found_rp: Option<String> = None;

    for _ in 0..n_pairs {
        let (k, val_p) = cbor_read_uint(cbor, p)?;
        if seen_keys.contains(&k) {
            return None;
        }
        seen_keys.push(k);

        if ctap_cmd == 0x02 && k == 0x01 {
            let (rp, after_val) = cbor_read_text(cbor, val_p)?;
            found_rp = Some(sanitize_rp_id(rp)?);
            p = after_val;
        } else if ctap_cmd == 0x02 && k == 0x05 {
            // Inspect GetAssertion `options` map: reject silent credential-presence probes
            // (`"up": false`, CBOR simple value 0xF4) and duplicate option keys.
            let (opt_pairs, mut opt_p) = cbor_read_map_len(cbor, val_p)?;
            if opt_pairs > 16 {
                return None;
            }
            let mut seen_opt_keys: Vec<&str> = Vec::with_capacity(opt_pairs);
            for _ in 0..opt_pairs {
                let (ok, oval_p) = cbor_read_text(cbor, opt_p)?;
                if seen_opt_keys.contains(&ok) {
                    return None;
                }
                seen_opt_keys.push(ok);
                if ok == "up" {
                    if oval_p >= cbor.len() || cbor[oval_p] == 0xF4 {
                        return None;
                    }
                    if cbor[oval_p] != 0xF5 {
                        return None;
                    }
                    opt_p = oval_p + 1;
                } else {
                    opt_p = cbor_skip_item(cbor, oval_p, 1)?;
                }
            }
            p = opt_p;
        } else if ctap_cmd == 0x01 && k == 0x02 {
            let (rp_pairs, mut rp_p) = cbor_read_map_len(cbor, val_p)?;
            if rp_pairs == 0 || rp_pairs > 32 {
                return None;
            }
            let mut seen_rp_keys: Vec<&str> = Vec::with_capacity(rp_pairs);
            let mut nested_id: Option<String> = None;
            for _ in 0..rp_pairs {
                let (rk, rval_p) = cbor_read_text(cbor, rp_p)?;
                if seen_rp_keys.contains(&rk) {
                    return None;
                }
                seen_rp_keys.push(rk);
                if rk == "id" {
                    let (id_str, after_id) = cbor_read_text(cbor, rval_p)?;
                    nested_id = Some(sanitize_rp_id(id_str)?);
                    rp_p = after_id;
                } else {
                    rp_p = cbor_skip_item(cbor, rval_p, 1)?;
                }
            }
            found_rp = Some(nested_id?);
            p = rp_p;
        } else {
            p = cbor_skip_item(cbor, val_p, 0)?;
        }
    }

    if p != cbor.len() {
        return None;
    }
    found_rp
}

fn format_ceremony_desc(base: &str, rp_id: Option<&str>) -> String {
    match rp_id {
        Some(rp) if !rp.is_empty() => {
            // Always preserve the trailing registrable-domain suffix so long subdomains
            // cannot push the real eTLD+1 off the right edge of the Fuzzel prompt.
            if rp.len() > 48 {
                format!("{} (...{})", base, &rp[rp.len() - 45..])
            } else {
                format!("{} ({})", base, rp)
            }
        }
        _ => base.to_string(),
    }
}

/// Validate complete CTAP2 ClientPIN (0x06) CBOR map payload (excluding leading 0x06 byte).
/// Rejects duplicate keys, trailing bytes, `0x04` (pinUvAuthParam), `0x05` (newPinEnc),
/// elevated `0x09` (`permissions` outside `0x01|0x02` mc/ga), disallowed `subCommand` (`0x02`),
/// and CTAP 2.0 unscoped `0x05` (`getPinToken`) unless `allow_ctap20_pin` is explicitly enabled.
/// Returns `(subCommand, optional_sanitized_rpId, optional_perms)` so Fuzzel prompts expose scope.
fn inspect_client_pin_cbor_detail_with_policy(
    cbor: &[u8],
    allow_ctap20_pin: bool,
) -> Option<(u64, Option<String>, Option<u64>)> {
    if cbor.len() < 3 || cbor.len() > MAX_CLIENT_PIN_CBOR_LEN {
        return None;
    }
    let ib = cbor[0];
    if (ib >> 5) != 5 {
        return None;
    }
    let n_pairs = (ib & 0x1F) as usize;
    if n_pairs == 0 || n_pairs >= 24 {
        return None;
    }
    let mut p = 1usize;
    let mut seen_keys: Vec<u64> = Vec::with_capacity(n_pairs);
    let mut subcmd: Option<u64> = None;
    let mut perms_opt: Option<u64> = None;
    let mut rp_opt: Option<String> = None;

    for _ in 0..n_pairs {
        let (k, next_p) = cbor_read_uint(cbor, p)?;
        if seen_keys.contains(&k) || k == 0x04 || k == 0x05 {
            return None;
        }
        seen_keys.push(k);
        if k == 0x02 {
            let (v, after) = cbor_read_uint(cbor, next_p)?;
            subcmd = Some(v);
            p = after;
        } else if k == 0x09 {
            // CTAP 2.1 permissions bitmask: allow ONLY mc (0x01) and ga (0x02).
            // Reject cm (0x04), be (0x08), lbw (0x10), acfg (0x20), or zero.
            let (perms, after) = cbor_read_uint(cbor, next_p)?;
            if perms == 0 || (perms & !0x03) != 0 {
                return None;
            }
            perms_opt = Some(perms);
            p = after;
        } else if k == 0x0A {
            // CTAP 2.1 permissionsRPID (0x0A): validate strictly via RFC 1035 / Pango sanitizer
            let (raw_rp, after) = cbor_read_text(cbor, next_p)?;
            let safe_rp = sanitize_rp_id(raw_rp)?;
            rp_opt = Some(safe_rp);
            p = after;
        } else {
            p = cbor_skip_item(cbor, next_p, 0)?;
        }
    }
    if p != cbor.len() {
        return None;
    }
    let sc = subcmd?;
    allowed_client_pin_label(sc, allow_ctap20_pin)?;
    Some((sc, rp_opt, perms_opt))
}

fn inspect_client_pin_cbor_with_policy(cbor: &[u8], allow_ctap20_pin: bool) -> Option<u64> {
    inspect_client_pin_cbor_detail_with_policy(cbor, allow_ctap20_pin).map(|(sc, _, _)| sc)
}

fn inspect_client_pin_cbor(cbor: &[u8]) -> Option<u64> {
    inspect_client_pin_cbor_with_policy(cbor, false)
}

fn parse_allowed_rpids_strict(raw: &str) -> Result<Vec<String>, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for tok in trimmed.split(',') {
        let item = tok.trim();
        if item.is_empty() {
            return Err("empty entry in KIKKO_FIDO2_ALLOWED_RPIDS".into());
        }
        let Some(clean) = sanitize_rp_id(item) else {
            return Err(format!("invalid RP ID '{}' in KIKKO_FIDO2_ALLOWED_RPIDS", item));
        };
        out.push(clean.to_ascii_lowercase());
    }
    if out.is_empty() {
        return Err("KIKKO_FIDO2_ALLOWED_RPIDS resolved to empty set".into());
    }
    Ok(out)
}

fn rpid_allowed(rp: &str, allowed: &[String]) -> bool {
    allowed.is_empty() || allowed.iter().any(|a| a.eq_ignore_ascii_case(rp))
}

fn format_client_pin_desc_with_policy_and_rpids(
    cbor: &[u8],
    allow_ctap20_pin: bool,
    allowed_rpids: &[String],
) -> Option<String> {
    let (sc, rp_opt, perms_opt) = inspect_client_pin_cbor_detail_with_policy(cbor, allow_ctap20_pin)?;
    if !allowed_rpids.is_empty() && matches!(sc, 0x05 | 0x06 | 0x09) {
        let rp = rp_opt.as_deref()?;
        if !rpid_allowed(rp, allowed_rpids) {
            return None;
        }
    }
    let lbl = allowed_client_pin_label(sc, allow_ctap20_pin)?;
    let perm_tag = match perms_opt {
        Some(0x01) => " [mc]",
        Some(0x02) => " [ga]",
        Some(0x03) => " [mc+ga]",
        _ => "",
    };
    let base = format!("{}{}", lbl, perm_tag);
    Some(format_ceremony_desc(&base, rp_opt.as_deref()))
}

fn format_client_pin_desc(cbor: &[u8]) -> Option<String> {
    format_client_pin_desc_with_policy_and_rpids(cbor, false, &[])
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PendingKind {
    ClientPin,
    MakeCredential,
    GetAssertion,
}

#[derive(Debug, PartialEq, Eq)]
enum PacketClass {
    Cont,
    Allow,
    Ceremony(String),
    ReassembleCbor(PendingKind, usize),
    DenyCmd,
    DenyLen,
    DenyCbor,
    DenyInvalidCbor,
}

fn is_allowed_ctaphid_cmd(cmd: u8) -> bool {
    matches!(
        cmd,
        CTAPHID_PING | CTAPHID_MSG | CTAPHID_INIT | CTAPHID_WINK | CTAPHID_CBOR | CTAPHID_CANCEL
    )
}

fn classify_ctaphid_packet_full(
    pkt: &[u8; CTAPHID_PACKET_LEN],
    allow_u2f: bool,
    allow_ctap20_pin: bool,
    allowed_rpids: &[String],
) -> PacketClass {
    let b4 = pkt[4];
    if (b4 & 0x80) == 0 {
        return PacketClass::Cont;
    }
    let cmd = b4 & 0x7F;
    if !is_allowed_ctaphid_cmd(cmd) {
        return PacketClass::DenyCmd;
    }
    let bcnt = u16::from_be_bytes([pkt[5], pkt[6]]) as usize;
    if cmd == CTAPHID_INIT {
        // CTAPHID spec §11.2.9.1.3: INIT request payload is strictly the 8-byte nonce.
        return if bcnt == 8 { PacketClass::Allow } else { PacketClass::DenyLen };
    }
    if cmd == CTAPHID_CANCEL {
        // CTAPHID spec §11.2.9.1.6: CANCEL carries zero payload bytes.
        return if bcnt == 0 { PacketClass::Allow } else { PacketClass::DenyLen };
    }
    if cmd == CTAPHID_MSG {
        // Legacy U2F carries SHA-256 appId hashes rather than cleartext RP-IDs; deny when RP-ID allowlist is active.
        if !allow_u2f || !allowed_rpids.is_empty() {
            return PacketClass::DenyCmd;
        }
        return if bcnt > 0 && bcnt <= MAX_CEREMONY_CBOR_LEN {
            PacketClass::Ceremony("U2F / FIDO1 Authenticate-Register".to_string())
        } else {
            PacketClass::DenyLen
        };
    }
    if cmd == CTAPHID_PING {
        // Bound unprompted PING to a single 57-byte packet to prevent cross-VM HID lock DoS.
        return if bcnt <= 57 { PacketClass::Allow } else { PacketClass::DenyCmd };
    }
    if cmd == CTAPHID_WINK {
        // CTAPHID spec §11.2.9.2.1: WINK carries zero payload bytes.
        return if bcnt == 0 {
            PacketClass::Ceremony("Wink (Locate Security Key)".to_string())
        } else {
            PacketClass::DenyLen
        };
    }
    if cmd == CTAPHID_CBOR {
        if bcnt < 1 {
            return PacketClass::DenyCbor;
        }
        return match pkt[7] {
            0x01 => {
                if bcnt < 2 || bcnt > MAX_CEREMONY_CBOR_LEN {
                    PacketClass::DenyInvalidCbor
                } else if bcnt > 57 {
                    PacketClass::ReassembleCbor(PendingKind::MakeCredential, bcnt)
                } else {
                    match extract_ctap2_rp_id(0x01, &pkt[8..7 + bcnt]) {
                        Some(rp) if rpid_allowed(&rp, allowed_rpids) => PacketClass::Ceremony(
                            format_ceremony_desc("MakeCredential (Register Passkey)", Some(&rp)),
                        ),
                        Some(_) => PacketClass::DenyCbor,
                        None => PacketClass::DenyInvalidCbor,
                    }
                }
            }
            0x02 => {
                if bcnt < 2 || bcnt > MAX_CEREMONY_CBOR_LEN {
                    PacketClass::DenyInvalidCbor
                } else if bcnt > 57 {
                    PacketClass::ReassembleCbor(PendingKind::GetAssertion, bcnt)
                } else {
                    match extract_ctap2_rp_id(0x02, &pkt[8..7 + bcnt]) {
                        Some(rp) if rpid_allowed(&rp, allowed_rpids) => PacketClass::Ceremony(
                            format_ceremony_desc("GetAssertion (Sign In with Passkey)", Some(&rp)),
                        ),
                        Some(_) => PacketClass::DenyCbor,
                        None => PacketClass::DenyInvalidCbor,
                    }
                }
            }
            0x04 => {
                if bcnt == 1 { PacketClass::Allow } else { PacketClass::DenyCbor }
            }
            0x06 => {
                if bcnt < 4 || bcnt > 1 + MAX_CLIENT_PIN_CBOR_LEN {
                    PacketClass::DenyCbor
                } else if bcnt > 57 {
                    PacketClass::ReassembleCbor(PendingKind::ClientPin, bcnt)
                } else {
                    let cbor = &pkt[8..7 + bcnt];
                    match format_client_pin_desc_with_policy_and_rpids(cbor, allow_ctap20_pin, allowed_rpids) {
                        Some(desc) => PacketClass::Ceremony(desc),
                        None => PacketClass::DenyCbor,
                    }
                }
            }
            0x08 => {
                if bcnt == 1 {
                    PacketClass::Ceremony("GetNextAssertion".to_string())
                } else {
                    PacketClass::DenyCbor
                }
            }
            0x0B => {
                if bcnt == 1 {
                    PacketClass::Ceremony("AuthenticatorSelection (Key Selection)".to_string())
                } else {
                    PacketClass::DenyCbor
                }
            }
            _ => PacketClass::DenyCbor,
        };
    }
    PacketClass::DenyCmd
}

fn classify_ctaphid_packet_with_policy(
    pkt: &[u8; CTAPHID_PACKET_LEN],
    allow_u2f: bool,
    allow_ctap20_pin: bool,
) -> PacketClass {
    classify_ctaphid_packet_full(pkt, allow_u2f, allow_ctap20_pin, &[])
}

fn classify_ctaphid_packet(pkt: &[u8; CTAPHID_PACKET_LEN]) -> PacketClass {
    classify_ctaphid_packet_with_policy(pkt, false, false)
}

fn build_ctaphid_error(cid4: [u8; 4], err_code: u8) -> [u8; CTAPHID_PACKET_LEN] {
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    out[..4].copy_from_slice(&cid4);
    out[4] = 0x80 | CTAPHID_ERROR;
    out[5] = 0x00;
    out[6] = 0x01;
    out[7] = err_code;
    out
}

fn build_ctaphid_keepalive(cid4: [u8; 4], status: u8) -> [u8; CTAPHID_PACKET_LEN] {
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    out[..4].copy_from_slice(&cid4);
    out[4] = 0x80 | CTAPHID_KEEPALIVE;
    out[5] = 0x00;
    out[6] = 0x01;
    out[7] = status;
    out
}

fn build_ctaphid_cbor_status(cid4: [u8; 4], status: u8) -> [u8; CTAPHID_PACKET_LEN] {
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    out[..4].copy_from_slice(&cid4);
    out[4] = 0x80 | CTAPHID_CBOR;
    out[5] = 0x00;
    out[6] = 0x01;
    out[7] = status;
    out
}

// =============================================================================
// Per-Session CID Capability Isolation & Peer Auth
// =============================================================================

struct CidState {
    owned_cids: VecDeque<[u8; 4]>,
    pending_nonces: VecDeque<[u8; 8]>,
}

impl CidState {
    fn new() -> Self {
        Self {
            owned_cids: VecDeque::with_capacity(MAX_OWNED_CIDS),
            pending_nonces: VecDeque::with_capacity(MAX_PENDING_NONCES),
        }
    }

    fn owns_cid(&self, cid: &[u8; 4]) -> bool {
        self.owned_cids.iter().any(|c| c == cid)
    }

    fn reset(&mut self) {
        self.owned_cids.clear();
        self.pending_nonces.clear();
    }

    fn guest_tx_allowed(&self, active_tx_cid: Option<[u8; 4]>, pkt: &[u8; CTAPHID_PACKET_LEN]) -> bool {
        let cid4: [u8; 4] = [pkt[0], pkt[1], pkt[2], pkt[3]];
        let b4 = pkt[4];
        if (b4 & 0x80) == 0 {
            active_tx_cid == Some(cid4) && self.owns_cid(&cid4)
        } else {
            let cmd = b4 & 0x7F;
            if cid4 == CTAPHID_BROADCAST_CID {
                cmd == CTAPHID_INIT
            } else {
                self.owns_cid(&cid4)
            }
        }
    }

    fn record_guest_init_nonce(&mut self, pkt: &[u8; CTAPHID_PACKET_LEN]) -> bool {
        let b4 = pkt[4];
        let bcnt = u16::from_be_bytes([pkt[5], pkt[6]]) as usize;
        if (b4 & 0x80) != 0 && (b4 & 0x7F) == CTAPHID_INIT && bcnt == 8 {
            let mut nonce = [0u8; 8];
            nonce.copy_from_slice(&pkt[7..15]);
            if !self.pending_nonces.iter().any(|n| n == &nonce) {
                if self.pending_nonces.len() >= MAX_PENDING_NONCES {
                    self.pending_nonces.pop_front();
                }
                self.pending_nonces.push_back(nonce);
            }
            true
        } else {
            false
        }
    }

    fn filter_hid_rx(&mut self, hpkt: &[u8; CTAPHID_PACKET_LEN]) -> bool {
        let rcid: [u8; 4] = [hpkt[0], hpkt[1], hpkt[2], hpkt[3]];
        if rcid == CTAPHID_BROADCAST_CID {
            let b4 = hpkt[4];
            let bcnt = u16::from_be_bytes([hpkt[5], hpkt[6]]) as usize;
            if b4 == (0x80 | CTAPHID_INIT) && bcnt >= 17 {
                let mut rnonce = [0u8; 8];
                rnonce.copy_from_slice(&hpkt[7..15]);
                let mut alloc_cid = [0u8; 4];
                alloc_cid.copy_from_slice(&hpkt[15..19]);
                if let Some(pos) = self.pending_nonces.iter().position(|n| n == &rnonce) {
                    self.pending_nonces.remove(pos);
                    if alloc_cid != CTAPHID_BROADCAST_CID && !self.owns_cid(&alloc_cid) {
                        if self.owned_cids.len() >= MAX_OWNED_CIDS {
                            self.owned_cids.pop_front();
                        }
                        self.owned_cids.push_back(alloc_cid);
                    }
                    return true;
                }
            }
            false
        } else {
            self.owns_cid(&rcid)
        }
    }
}

fn verify_peer_vsock_cid(
    expected: Option<&str>,
    kernel_cid: Option<u32>,
    verified_env: Option<&str>,
    allow_unix_peer: bool,
) -> bool {
    let exp = expected.unwrap_or("");
    if exp.is_empty() {
        return allow_unix_peer && kernel_cid.is_none();
    }
    if !exp.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let Ok(want) = exp.parse::<u32>() else {
        return false;
    };
    if let Some(kcid) = kernel_cid {
        kcid == want
    } else if let Some(venv) = verified_env.filter(|s| !s.is_empty()) {
        venv.bytes().all(|b| b.is_ascii_digit()) && venv.parse::<u32>().ok() == Some(want)
    } else {
        false
    }
}

fn verify_peer_unix_uid(expected_uid: Option<&str>, kernel_uid: Option<u32>) -> bool {
    let Some(exp) = expected_uid.filter(|s| !s.is_empty()) else {
        return true;
    };
    if !exp.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let Ok(want) = exp.parse::<u32>() else {
        return false;
    };
    kernel_uid == Some(want)
}

const FIDO2_DENIAL_COOLDOWN_SECS: u64 = 5;
const FIDO2_SAK_ARM_WINDOW_SECS: u64 = 10;

fn now_monotonic_secs() -> u64 {
    sys::boottime_ms() / 1000
}

fn read_monotonic_ts_nofollow(path: &str) -> Option<u64> {
    let fd = sys::open_fd(Path::new(path), O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0).ok()?;
    let mut buf = [0u8; 32];
    let n = unsafe { sys::read(fd.as_raw_fd(), buf.as_mut_ptr() as *mut c_void, buf.len()) };
    if n <= 0 {
        return None;
    }
    std::str::from_utf8(&buf[..n as usize]).ok()?.trim().parse::<u64>().ok()
}

fn denial_cooldown_path(vm_label: &str) -> Option<String> {
    let dir = std::env::var("KIKKO_FIDO2_COOLDOWN_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("XDG_RUNTIME_DIR").ok().filter(|s| !s.is_empty()))?;
    Some(format!("{}/.kikko-fido2-{}.deny", dir.trim_end_matches('/'), vm_label))
}

fn denial_cooldown_active(path: &str, now_sec: u64) -> bool {
    let Some(prev) = read_monotonic_ts_nofollow(path) else {
        return false;
    };
    now_sec >= prev && now_sec.saturating_sub(prev) < FIDO2_DENIAL_COOLDOWN_SECS
}

/// Optional Host-owned physical Secure Attention Key (SAK) arming check for headless `sys-gui`.
/// Fails closed if the file is missing, is a symlink (`O_NOFOLLOW`), or is older than 10 seconds.
fn sak_armed_active(path: &str, now_sec: u64) -> bool {
    let Some(armed) = read_monotonic_ts_nofollow(path) else {
        return false;
    };
    now_sec >= armed && now_sec.saturating_sub(armed) <= FIDO2_SAK_ARM_WINDOW_SECS
}

/// Bounds continuation (`Cont`) packets forwarded to `/dev/hidraw*` after a multi-packet
/// approved Init packet (currently only opt-in U2F `CTAPHID_MSG` with `bcnt > 57`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ActiveTxCont {
    remaining: usize,
    next_seq: u8,
}

impl ActiveTxCont {
    fn from_init_bcnt(bcnt: usize) -> Option<Self> {
        if bcnt > 57 {
            Some(Self { remaining: bcnt - 57, next_seq: 0 })
        } else {
            None
        }
    }

    fn consume(&mut self, seq: u8) -> Option<bool> {
        if self.remaining == 0 || seq != self.next_seq {
            return None;
        }
        self.remaining = self.remaining.saturating_sub(59);
        self.next_seq = self.next_seq.wrapping_add(1);
        Some(self.remaining > 0)
    }
}

fn sanitize_label(s: Option<&str>) -> String {
    let raw = s.unwrap_or("vm");
    let out: String = raw
        .bytes()
        .filter(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
        .take(64)
        .map(|b| b as char)
        .collect();
    if out.is_empty() { "vm".to_string() } else { out }
}

// =============================================================================
// Non-Blocking I/O & FD-Isolated UI Subprocess Runner
// =============================================================================

fn read_stdin_pkt() -> Option<[u8; CTAPHID_PACKET_LEN]> {
    let _ = sys::set_nonblock(STDIN_FILENO);
    let mut buf = [0u8; CTAPHID_PACKET_LEN];
    let mut off = 0usize;
    let deadline = Instant::now() + Duration::from_millis(2000);
    while off < CTAPHID_PACKET_LEN {
        let n = unsafe {
            sys::read(STDIN_FILENO, buf[off..].as_mut_ptr() as *mut c_void, CTAPHID_PACKET_LEN - off)
        };
        if n < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                let now = Instant::now();
                if now >= deadline {
                    return None;
                }
                let mut pfd = PollFd { fd: STDIN_FILENO, events: POLLIN, revents: 0 };
                let pr = loop {
                    pfd.revents = 0;
                    let cur = Instant::now();
                    if cur >= deadline {
                        break 0;
                    }
                    let rem = deadline.duration_since(cur).as_millis().min(i32::MAX as u128) as c_int;
                    let r = unsafe { sys::poll(&mut pfd, 1, rem) };
                    if r < 0 && sys::last_errno() == EINTR {
                        continue;
                    }
                    break r;
                };
                if pr <= 0 || (pfd.revents & POLLNVAL) != 0 {
                    return None;
                }
                continue;
            }
            return None;
        }
        if n == 0 {
            return None;
        }
        off += n as usize;
    }
    Some(buf)
}

fn write_stdout_all(bytes: &[u8]) -> bool {
    let _ = sys::set_nonblock(STDOUT_FILENO);
    let mut off = 0usize;
    let deadline = Instant::now() + Duration::from_millis(3000);
    while off < bytes.len() {
        let w = unsafe {
            sys::write(STDOUT_FILENO, bytes[off..].as_ptr() as *const c_void, bytes.len() - off)
        };
        if w < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                let now = Instant::now();
                if now >= deadline {
                    return false;
                }
                let mut pfd = PollFd { fd: STDOUT_FILENO, events: POLLOUT, revents: 0 };
                let pr = loop {
                    pfd.revents = 0;
                    let cur = Instant::now();
                    if cur >= deadline {
                        break 0;
                    }
                    let rem = deadline.duration_since(cur).as_millis().min(i32::MAX as u128) as c_int;
                    let r = unsafe { sys::poll(&mut pfd, 1, rem) };
                    if r < 0 && sys::last_errno() == EINTR {
                        continue;
                    }
                    break r;
                };
                if pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    return false;
                }
                continue;
            }
            return false;
        }
        if w == 0 {
            return false;
        }
        off += w as usize;
    }
    true
}

enum HidRead {
    Packet([u8; CTAPHID_PACKET_LEN]),
    Ignore,
    Again,
    Err,
}

fn read_hid_pkt(fd: RawFd, report_id: u8) -> HidRead {
    let mut raw = [0u8; 65];
    let n = loop {
        let r = unsafe { sys::read(fd, raw.as_mut_ptr() as *mut c_void, raw.len()) };
        if r < 0 && sys::last_errno() == EINTR {
            continue;
        }
        break r;
    };
    if n < 0 {
        let err = sys::last_errno();
        return if err == EAGAIN || err == EWOULDBLOCK {
            HidRead::Again
        } else {
            HidRead::Err
        };
    }
    if n == 0 {
        return HidRead::Err;
    }
    let n = n as usize;
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    if report_id != 0 {
        if n == 65 {
            if raw[0] != report_id {
                return HidRead::Ignore;
            }
            out.copy_from_slice(&raw[1..65]);
        } else if n > 1 && raw[0] == report_id {
            let take = (n - 1).min(CTAPHID_PACKET_LEN);
            out[..take].copy_from_slice(&raw[1..1 + take]);
        } else {
            return HidRead::Ignore;
        }
    } else if n == 65 && raw[0] == 0x00 {
        out.copy_from_slice(&raw[1..65]);
    } else if n >= CTAPHID_PACKET_LEN {
        out.copy_from_slice(&raw[..CTAPHID_PACKET_LEN]);
    } else {
        out[..n].copy_from_slice(&raw[..n]);
    }
    HidRead::Packet(out)
}

fn write_hid_pkt(fd: RawFd, pkt: &[u8; CTAPHID_PACKET_LEN], report_id: u8) -> bool {
    let mut framed = [0u8; 65];
    framed[0] = report_id;
    framed[1..65].copy_from_slice(pkt);

    for _ in 0..20 {
        let w = loop {
            let r = unsafe { sys::write(fd, framed.as_ptr() as *const c_void, framed.len()) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if w == framed.len() as isize {
            return true;
        }
        let mut saved_errno = if w < 0 { sys::last_errno() } else { EIO };
        if report_id == 0 && w < 0 && saved_errno == EINVAL {
            let w2 = loop {
                let r = unsafe { sys::write(fd, pkt.as_ptr() as *const c_void, pkt.len()) };
                if r < 0 && sys::last_errno() == EINTR {
                    continue;
                }
                break r;
            };
            if w2 == pkt.len() as isize {
                return true;
            }
            saved_errno = if w2 < 0 { sys::last_errno() } else { EIO };
        }
        if saved_errno == EAGAIN || saved_errno == EWOULDBLOCK {
            let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
            let _ = unsafe { sys::poll(&mut pfd, 1, 50) };
            continue;
        }
        break;
    }
    false
}

/// Acquire an exclusive cross-broker `flock(LOCK_EX)` lock file so concurrent VMs
/// serialize access to physical `/dev/hidrawN` transactions and Fuzzel prompts.
fn open_hid_lock_file() -> Option<OwnedFd> {
    let mut candidates = Vec::new();
    let uid = unsafe { sys::getuid() };
    // When `KIKKO_FIDO2_LOCK_PATH` is explicitly configured (e.g. shared `/run/kikko-fido2/hid.lock`
    // across `PrivateTmp=true` per-VM broker services), NEVER fall back to per-service `/tmp`.
    if let Ok(p) = std::env::var("KIKKO_FIDO2_LOCK_PATH") {
        if !p.is_empty() {
            candidates.push(p);
        }
    }
    if candidates.is_empty() {
        if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR") {
            if !dir.is_empty() {
                candidates.push(format!("{}/kikko-fido2-hid.lock", dir));
            }
        }
        candidates.push(format!("/tmp/kikko-fido2-hid-{}.lock", uid));
    }

    for path in candidates {
        if let Ok(fd) = sys::open_fd(
            Path::new(&path),
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600,
        ) {
            let file = fs::File::from(fd);
            use std::os::unix::fs::MetadataExt;
            let ok_owner = file
                .metadata()
                .map(|m| m.file_type().is_file() && m.uid() == uid)
                .unwrap_or(false);
            if ok_owner {
                return Some(OwnedFd::from(file));
            }
        }
    }
    None
}

enum LockResult {
    Acquired(OwnedFd),
    Unavailable,
    Busy,
}

fn acquire_hid_lock(keepalive_cid: Option<[u8; 4]>, timeout: Duration) -> LockResult {
    let Some(fd) = open_hid_lock_file() else {
        return LockResult::Unavailable;
    };
    let deadline = Instant::now() + timeout;
    let mut next_keepalive = Instant::now() + Duration::from_millis(500);
    loop {
        let r = unsafe { sys::flock(fd.as_raw_fd(), LOCK_EX | LOCK_NB) };
        if r == 0 {
            return LockResult::Acquired(fd);
        }
        let err = sys::last_errno();
        if err == EINTR {
            continue;
        }
        if err != EWOULDBLOCK && err != EAGAIN {
            return LockResult::Unavailable;
        }
        let now = Instant::now();
        if now >= deadline {
            return LockResult::Busy;
        }
        if let Some(cid4) = keepalive_cid {
            if cid4 != CTAPHID_BROADCAST_CID && now >= next_keepalive {
                let _ = write_stdout_all(&build_ctaphid_keepalive(cid4, CTAPHID_KEEPALIVE_PROCESSING));
                next_keepalive = now + Duration::from_millis(500);
            }
        }
        thread::sleep(Duration::from_millis(25));
    }
}

/// Fire-and-forget detached subprocess launcher (`notify-send`) via double-fork so
/// desktop notification latency never stalls CTAPHID packet forwarding or leaves zombies.
fn spawn_ui_cmd_detached(argv: &[String]) {
    if argv.is_empty() || argv.len() > 16 {
        return;
    }
    let Ok(c_argv) = argv
        .iter()
        .map(|s| CString::new(s.as_str()))
        .collect::<Result<Vec<_>, _>>()
    else {
        return;
    };
    let pid = unsafe { sys::fork() };
    if pid < 0 {
        return;
    }
    if pid == 0 {
        unsafe {
            let pid2 = sys::fork();
            if pid2 != 0 {
                sys::_exit(0);
            }
            sys::reset_signal_default(SIGPIPE);
            sys::reset_signal_default(SIGCHLD);
            let devnull = sys::open(b"/dev/null\0".as_ptr() as *const _, O_RDWR | O_CLOEXEC, 0);
            if devnull >= 0 {
                let _ = sys::dup2(devnull, STDIN_FILENO);
                let _ = sys::dup2(devnull, STDOUT_FILENO);
                let _ = sys::dup2(devnull, STDERR_FILENO);
                if devnull > STDERR_FILENO {
                    sys::close(devnull);
                }
            } else {
                sys::close(STDIN_FILENO);
                sys::close(STDOUT_FILENO);
                sys::close(STDERR_FILENO);
            }
            let mut ptrs = [ptr::null(); 17];
            for (i, a) in c_argv.iter().enumerate() {
                ptrs[i] = a.as_ptr();
            }
            ptrs[c_argv.len()] = ptr::null();
            sys::execvp(ptrs[0], ptrs.as_ptr());
            sys::_exit(127);
        }
    }
    let mut st: c_int = 0;
    loop {
        let r = unsafe { sys::waitpid(pid, &mut st, 0) };
        if r < 0 && sys::last_errno() == EINTR {
            continue;
        }
        break;
    }
}

/// Synchronous FD-isolated UI subprocess runner (`fuzzel --dmenu`).
/// Redirects child STDIN/STDOUT/STDERR away from the Guest AF_VSOCK FD 0/1,
/// and optionally emits CTAPHID_KEEPALIVE(UPNEEDED) frames every 500 ms so
/// Guest browsers / libfido2 do not time out while waiting for user confirmation.
fn run_ui_cmd_with_keepalive(
    argv: &[String],
    stdin_bytes: Option<&[u8]>,
    keepalive_cid: Option<[u8; 4]>,
) -> Option<String> {
    if argv.is_empty() || argv.len() > 16 {
        return None;
    }
    let c_argv: Vec<CString> = argv.iter().map(|s| CString::new(s.as_str()).ok()).collect::<Option<_>>()?;
    let (out_rd, out_wr) = sys::pipe2_cloexec().ok()?;
    let in_pipe = match stdin_bytes {
        Some(_) => Some(sys::pipe2_cloexec().ok()?),
        None => None,
    };

    let raw_out_wr = out_wr.as_raw_fd();
    let raw_in_rd = in_pipe.as_ref().map(|(r, _)| r.as_raw_fd()).unwrap_or(-1);

    let pid = unsafe { sys::fork() };
    if pid < 0 {
        return None;
    }
    if pid == 0 {
        unsafe {
            sys::reset_signal_default(SIGPIPE);
            sys::reset_signal_default(SIGCHLD);

            let mut out_w = raw_out_wr;
            if out_w <= STDERR_FILENO {
                match sys::dup_fd_cloexec(out_w, 3) {
                    Ok(m) => {
                        sys::close(out_w);
                        out_w = m;
                    }
                    Err(_) => sys::_exit(126),
                }
            }
            let mut devnull = sys::open(b"/dev/null\0".as_ptr() as *const _, O_RDWR | O_CLOEXEC, 0);
            if devnull >= 0 && devnull <= STDERR_FILENO {
                match sys::dup_fd_cloexec(devnull, 3) {
                    Ok(m) => {
                        sys::close(devnull);
                        devnull = m;
                    }
                    Err(_) => sys::_exit(126),
                }
            }

            if raw_in_rd >= 0 {
                if raw_in_rd == STDIN_FILENO {
                    if sys::clear_cloexec(raw_in_rd).is_err() {
                        sys::_exit(126);
                    }
                } else if sys::dup2(raw_in_rd, STDIN_FILENO) < 0 {
                    sys::_exit(126);
                }
            } else if devnull >= 0 {
                if sys::dup2(devnull, STDIN_FILENO) < 0 {
                    sys::_exit(126);
                }
            } else {
                sys::close(STDIN_FILENO);
            }

            if out_w == STDOUT_FILENO {
                if sys::clear_cloexec(out_w).is_err() {
                    sys::_exit(126);
                }
            } else if sys::dup2(out_w, STDOUT_FILENO) < 0 {
                sys::_exit(126);
            }
            if devnull >= 0 {
                let _ = sys::dup2(devnull, STDERR_FILENO);
                if devnull > STDERR_FILENO {
                    sys::close(devnull);
                }
            }

            let mut ptrs = [ptr::null(); 17];
            for (i, a) in c_argv.iter().enumerate() {
                ptrs[i] = a.as_ptr();
            }
            ptrs[c_argv.len()] = ptr::null();
            sys::execvp(ptrs[0], ptrs.as_ptr());
            sys::_exit(127);
        }
    }

    drop(out_wr);
    let mut in_wr: Option<OwnedFd> = in_pipe.map(|(r, w)| {
        drop(r);
        let _ = sys::set_nonblock(w.as_raw_fd());
        w
    });
    let _ = sys::set_nonblock(out_rd.as_raw_fd());

    let in_slice = stdin_bytes.unwrap_or(&[]);
    let mut in_off = 0usize;
    let mut out_buf = Vec::with_capacity(256);
    let mut out_open = true;
    let mut timed_out = false;
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut next_keepalive = Instant::now() + Duration::from_millis(500);

    while in_wr.is_some() || out_open {
        let now = Instant::now();
        if now >= deadline {
            timed_out = true;
            break;
        }
        if let Some(cid4) = keepalive_cid {
            if cid4 != CTAPHID_BROADCAST_CID && now >= next_keepalive {
                if !write_stdout_all(&build_ctaphid_keepalive(cid4, CTAPHID_KEEPALIVE_UPNEEDED)) {
                    timed_out = true;
                    break;
                }
                next_keepalive = Instant::now() + Duration::from_millis(500);
            }
        }

        let mut pfds = [PollFd { fd: -1, events: 0, revents: 0 }; 2];
        let mut nfds = 0usize;
        let mut in_idx = None;
        let mut out_idx = None;

        if in_wr.is_some() {
            if in_off >= in_slice.len() {
                in_wr = None;
            } else {
                in_idx = Some(nfds);
                pfds[nfds] = PollFd { fd: in_wr.as_ref().unwrap().as_raw_fd(), events: POLLOUT, revents: 0 };
                nfds += 1;
            }
        }
        if out_open {
            out_idx = Some(nfds);
            pfds[nfds] = PollFd { fd: out_rd.as_raw_fd(), events: POLLIN, revents: 0 };
            nfds += 1;
        }
        if nfds == 0 {
            break;
        }
        let rem_deadline = deadline.saturating_duration_since(now);
        let wait_dur = if keepalive_cid.is_some() {
            rem_deadline.min(next_keepalive.saturating_duration_since(now).max(Duration::from_millis(1)))
        } else {
            rem_deadline
        };
        let rem = wait_dur.as_millis().min(i32::MAX as u128) as c_int;
        let pr = unsafe { sys::poll(pfds.as_mut_ptr(), nfds as _, rem) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if pr == 0 {
            if Instant::now() >= deadline {
                timed_out = true;
                break;
            }
            continue;
        }
        if let Some(i) = in_idx {
            if (pfds[i].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                let fd = in_wr.as_ref().unwrap().as_raw_fd();
                let w = unsafe {
                    sys::write(fd, in_slice[in_off..].as_ptr() as *const c_void, in_slice.len() - in_off)
                };
                if w > 0 {
                    in_off += w as usize;
                    if in_off >= in_slice.len() {
                        in_wr = None;
                    }
                } else {
                    let err = if w < 0 { sys::last_errno() } else { 0 };
                    if w == 0 || (err != EINTR && err != EAGAIN && err != EWOULDBLOCK) {
                        in_wr = None;
                    }
                }
            }
        }
        if let Some(i) = out_idx {
            let rev = pfds[i].revents;
            if (rev & (POLLIN | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                if (rev & POLLNVAL) != 0 {
                    out_open = false;
                } else {
                    let mut tmp = [0u8; 256];
                    let n = unsafe { sys::read(out_rd.as_raw_fd(), tmp.as_mut_ptr() as *mut c_void, tmp.len()) };
                    if n > 0 {
                        let room = 4096usize.saturating_sub(out_buf.len());
                        let take = (n as usize).min(room);
                        out_buf.extend_from_slice(&tmp[..take]);
                    } else {
                        let err = if n < 0 { sys::last_errno() } else { 0 };
                        if n == 0 || (err != EINTR && err != EAGAIN && err != EWOULDBLOCK) {
                            out_open = false;
                        }
                    }
                }
            }
        }
    }
    drop(in_wr);
    drop(out_rd);

    let mut status: c_int = 0;
    let mut reaped = false;
    if timed_out {
        unsafe { sys::kill(pid, SIGTERM) };
        thread::sleep(Duration::from_millis(150));
        let w = loop {
            let r = unsafe { sys::waitpid(pid, &mut status, WNOHANG) };
            if r < 0 && sys::last_errno() == EINTR { continue; }
            break r;
        };
        if w > 0 {
            reaped = true;
        } else {
            unsafe { sys::kill(pid, SIGKILL) };
        }
    }
    let wr = if reaped {
        pid
    } else {
        loop {
            let r = unsafe { sys::waitpid(pid, &mut status, 0) };
            if r < 0 && sys::last_errno() == EINTR { continue; }
            break r;
        }
    };
    if timed_out || wr < 0 || !sys::w_if_exited(status) || sys::w_exit_status(status) != 0 {
        return None;
    }
    String::from_utf8(out_buf).ok()
}

fn run_ui_cmd(argv: &[String], stdin_bytes: Option<&[u8]>) -> Option<String> {
    run_ui_cmd_with_keepalive(argv, stdin_bytes, None)
}

static PROMPT_STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn prompt_stop_handler(_: c_int) {
    PROMPT_STOP.store(true, Ordering::SeqCst);
}

fn sanitize_prompt_desc(s: &str) -> String {
    let out: String = s
        .bytes()
        .filter(|&b| (0x20..=0x7E).contains(&b))
        .take(160)
        .map(|b| b as char)
        .collect();
    let trimmed = out.trim();
    if trimmed.is_empty() {
        "FIDO2 Ceremony".to_string()
    } else {
        trimmed.to_string()
    }
}

fn parse_prompt_request(raw: &[u8]) -> Option<(String, String)> {
    let line = std::str::from_utf8(raw).ok()?;
    let line = line.strip_suffix('\n')?.trim_end_matches('\r');
    let mut parts = line.split('\t');
    if parts.next()? != "CONFIRM" {
        return None;
    }
    let vm_raw = parts.next()?;
    let desc_raw = parts.next()?;
    if parts.next().is_some() || vm_raw.is_empty() || desc_raw.is_empty() {
        return None;
    }
    Some((sanitize_label(Some(vm_raw)), sanitize_prompt_desc(desc_raw)))
}

fn resolve_passwd_uids_from_str(passwd: &str, users_csv: &str, self_uid: u32) -> Vec<u32> {
    let wanted: Vec<&str> = users_csv
        .split(',')
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if wanted.is_empty() {
        return Vec::new();
    }
    let mut uids = Vec::new();
    for line in passwd.lines() {
        let mut fields = line.split(':');
        let Some(name) = fields.next() else { continue };
        let Some(_pw) = fields.next() else { continue };
        let Some(uid_s) = fields.next() else { continue };
        if wanted.contains(&name) {
            if let Ok(uid) = uid_s.parse::<u32>() {
                if uid != 0 && uid != self_uid && !uids.contains(&uid) {
                    uids.push(uid);
                }
            }
        }
    }
    uids
}

fn resolve_allowed_prompt_uids() -> Vec<u32> {
    if let Ok(s) = std::env::var("KIKKO_FIDO2_PROMPT_UID") {
        let mut out = Vec::new();
        for tok in s.split(',') {
            if let Ok(u) = tok.trim().parse::<u32>() {
                if !out.contains(&u) {
                    out.push(u);
                }
            }
        }
        if !out.is_empty() {
            return out;
        }
    }
    if let Ok(users) = std::env::var("KIKKO_FIDO2_PROMPT_USERS") {
        if let Ok(passwd) = fs::read_to_string("/etc/passwd") {
            let self_uid = unsafe { sys::getuid() };
            return resolve_passwd_uids_from_str(&passwd, &users, self_uid);
        }
    }
    Vec::new()
}

fn write_fd_all_timeout(fd: RawFd, data: &[u8], timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    let mut off = 0usize;
    while off < data.len() {
        let w = unsafe {
            sys::write(fd, data[off..].as_ptr() as *const c_void, data.len() - off)
        };
        if w > 0 {
            off += w as usize;
            continue;
        }
        if w < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                let now = Instant::now();
                if now >= deadline {
                    return false;
                }
                let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
                let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
                let r = unsafe { sys::poll(&mut pfd, 1, rem) };
                if r < 0 && sys::last_errno() == EINTR {
                    continue;
                }
                if r <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    return false;
                }
                continue;
            }
        }
        return false;
    }
    true
}

fn prompt_ceremony_local(vm_label: &str, ceremony_desc: &str, cid4: Option<[u8; 4]>) -> bool {
    if std::env::var("WAYLAND_DISPLAY").ok().unwrap_or_default().is_empty() {
        return false;
    }
    let fuzzel_bin = std::env::var("KIKKO_FUZZEL_BIN")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "fuzzel".to_string());
    let notify_bin = std::env::var("KIKKO_NOTIFY_BIN")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "notify-send".to_string());
    // Default line 1 to Deny so focus-stealing popups during typing never accidentally approve a touch.
    let menu = format!(
        "Deny Request       │ Block security-key access from {}\nAllow FIDO2 Touch  │ [{}] {}\n",
        vm_label, vm_label, ceremony_desc
    );
    let argv = vec![
        fuzzel_bin,
        "--dmenu".into(),
        "--width=84".into(),
        "--lines=2".into(),
        format!("--prompt=FIDO2 [{}] // ", vm_label),
    ];
    let out = run_ui_cmd_with_keepalive(&argv, Some(menu.as_bytes()), cid4).unwrap_or_default();
    if out.trim().starts_with("Allow FIDO2 Touch") {
        let n_argv = vec![
            notify_bin,
            format!("FIDO2 Ceremony Approved [{}]", vm_label),
            format!("{} — touch your hardware security key if blinking", ceremony_desc),
        ];
        spawn_ui_cmd_detached(&n_argv);
        true
    } else {
        false
    }
}

/// Request user confirmation from the privilege-separated desktop prompt server
/// (`kikko-fido2-broker --prompt-server`) over an `SO_PEERCRED`-verified `AF_UNIX`
/// socket while keeping the Guest alive with `CTAPHID_KEEPALIVE(UPNEEDED)`.
fn prompt_ceremony_via_socket(
    sock_path: &str,
    allowed_uids: &[u32],
    vm_label: &str,
    ceremony_desc: &str,
    cid4: Option<[u8; 4]>,
) -> bool {
    if allowed_uids.is_empty() {
        return false;
    }
    use std::os::unix::fs::MetadataExt;
    let Ok(meta) = fs::symlink_metadata(sock_path) else {
        return false;
    };
    let inode_uid = meta.uid();
    if !allowed_uids.contains(&inode_uid) {
        return false;
    }
    let Ok(fd) = sys::connect_unix_stream_verified(sock_path, true, 2000, Some(inode_uid)) else {
        return false;
    };
    let req = format!(
        "CONFIRM\t{}\t{}\n",
        sanitize_label(Some(vm_label)),
        sanitize_prompt_desc(ceremony_desc)
    );
    if !write_fd_all_timeout(fd.as_raw_fd(), req.as_bytes(), Duration::from_secs(2)) {
        return false;
    }

    let mut resp = Vec::with_capacity(16);
    let deadline = Instant::now() + Duration::from_secs(65);
    let mut next_keepalive = Instant::now() + Duration::from_millis(500);
    loop {
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        if let Some(c4) = cid4 {
            if c4 != CTAPHID_BROADCAST_CID && now >= next_keepalive {
                if !write_stdout_all(&build_ctaphid_keepalive(c4, CTAPHID_KEEPALIVE_UPNEEDED)) {
                    return false;
                }
                next_keepalive = Instant::now() + Duration::from_millis(500);
            }
        }
        let rem_dl = deadline.saturating_duration_since(now);
        let wait = if cid4.is_some() {
            rem_dl.min(next_keepalive.saturating_duration_since(now).max(Duration::from_millis(1)))
        } else {
            rem_dl
        };
        let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, wait.as_millis().min(i32::MAX as u128) as c_int) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return false;
        }
        if pr == 0 {
            continue;
        }
        if (pfd.revents & POLLNVAL) != 0 {
            return false;
        }
        let mut tmp = [0u8; 32];
        let n = unsafe { sys::read(fd.as_raw_fd(), tmp.as_mut_ptr() as *mut c_void, tmp.len()) };
        if n > 0 {
            let take = (n as usize).min(16usize.saturating_sub(resp.len()));
            resp.extend_from_slice(&tmp[..take]);
            if resp.contains(&b'\n') || resp.len() >= 16 {
                break;
            }
        } else if n == 0 {
            break;
        } else {
            let err = sys::last_errno();
            if err != EINTR && err != EAGAIN && err != EWOULDBLOCK {
                return false;
            }
        }
    }
    resp == b"ALLOW\n"
}

fn handle_prompt_conn(
    conn: OwnedFd,
    expected_peer_uid: u32,
    approve_fn: &mut dyn FnMut(&str, &str) -> bool,
) {
    let Ok(cred) = sys::get_peer_cred(conn.as_raw_fd()) else {
        return;
    };
    if cred.uid != expected_peer_uid {
        return;
    }
    let _ = sys::set_nonblock(conn.as_raw_fd());
    let mut buf = Vec::with_capacity(256);
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let now = Instant::now();
        if now >= deadline {
            return;
        }
        let mut pfd = PollFd { fd: conn.as_raw_fd(), events: POLLIN, revents: 0 };
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let pr = unsafe { sys::poll(&mut pfd, 1, rem) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return;
        }
        if pr == 0 {
            return;
        }
        let mut tmp = [0u8; 256];
        let n = unsafe { sys::read(conn.as_raw_fd(), tmp.as_mut_ptr() as *mut c_void, tmp.len()) };
        if n > 0 {
            let room = 512usize.saturating_sub(buf.len());
            if room == 0 {
                let _ = write_fd_all_timeout(conn.as_raw_fd(), b"DENY\n", Duration::from_secs(1));
                return;
            }
            buf.extend_from_slice(&tmp[..(n as usize).min(room)]);
            if buf.contains(&b'\n') {
                break;
            }
        } else if n == 0 {
            break;
        } else {
            let err = sys::last_errno();
            if err != EINTR && err != EAGAIN && err != EWOULDBLOCK {
                return;
            }
        }
    }
    let reply: &[u8] = match parse_prompt_request(&buf) {
        Some((vm, desc)) if approve_fn(&vm, &desc) => b"ALLOW\n",
        _ => b"DENY\n",
    };
    let _ = write_fd_all_timeout(conn.as_raw_fd(), reply, Duration::from_secs(2));
}

fn run_prompt_server(sock_path: &str, peer_uid: u32) -> i32 {
    if !sys::harden_process() {
        eprintln!("kikko-fido2-broker --prompt-server: harden_process() failed; refusing to run");
        return 1;
    }
    PROMPT_STOP.store(false, Ordering::SeqCst);
    let _ = sys::install_signal_handler(SIGINT, prompt_stop_handler, 0);
    let _ = sys::install_signal_handler(SIGTERM, prompt_stop_handler, 0);

    let listen_fd = match sys::bind_unix_listener(sock_path, 0o660, 8) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-fido2-broker --prompt-server: bind '{}' failed (errno={})", sock_path, e);
            return 1;
        }
    };
    use std::os::unix::fs::MetadataExt;
    let bound_id = fs::symlink_metadata(sock_path).ok().map(|m| (m.dev(), m.ino()));

    while !PROMPT_STOP.load(Ordering::SeqCst) {
        let mut pfd = PollFd { fd: listen_fd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, 250) };
        if pr <= 0 {
            continue;
        }
        if (pfd.revents & POLLIN) == 0 {
            continue;
        }
        let cfd = unsafe { sys::accept4(listen_fd.as_raw_fd(), ptr::null_mut(), ptr::null_mut(), SOCK_CLOEXEC) };
        if cfd < 0 {
            continue;
        }
        let conn = unsafe { OwnedFd::from_raw_fd(cfd) };
        handle_prompt_conn(conn, peer_uid, &mut |vm, desc| prompt_ceremony_local(vm, desc, None));
    }

    if let (Some((bdev, bino)), Ok(cur)) = (bound_id, fs::symlink_metadata(sock_path)) {
        if cur.dev() == bdev && cur.ino() == bino {
            if let Ok(cpath) = CString::new(sock_path) {
                unsafe { sys::unlink(cpath.as_ptr()) };
            }
        }
    }
    0
}

fn prompt_ceremony_approval(vm_label: &str, ceremony_desc: &str, cid4: Option<[u8; 4]>) -> bool {
    if let Some(sak_file) = std::env::var("KIKKO_FIDO2_SAK_FILE").ok().filter(|s| !s.is_empty()) {
        if !sak_armed_active(&sak_file, now_monotonic_secs()) {
            return false;
        }
    }
    if std::env::var("KIKKO_FIDO2_CONFIRM").ok().as_deref() == Some("0") {
        return true;
    }
    let cooldown_file = denial_cooldown_path(vm_label);
    if let Some(ref cp) = cooldown_file {
        if denial_cooldown_active(cp, now_monotonic_secs()) {
            return false;
        }
    }
    let approved = match std::env::var("KIKKO_FIDO2_PROMPT_SOCK").ok().filter(|s| !s.is_empty()) {
        Some(sock_path) => {
            let allowed_uids = resolve_allowed_prompt_uids();
            prompt_ceremony_via_socket(&sock_path, &allowed_uids, vm_label, ceremony_desc, cid4)
        }
        None => prompt_ceremony_local(vm_label, ceremony_desc, cid4),
    };
    if approved {
        true
    } else {
        if let Some(ref cp) = cooldown_file {
            if let Ok(cfd) = sys::open_fd(
                Path::new(cp),
                O_CREAT | sys::O_WRONLY | sys::O_TRUNC | O_CLOEXEC | O_NOFOLLOW,
                0o600,
            ) {
                let ts = format!("{}\n", now_monotonic_secs());
                let _ = unsafe {
                    sys::write(cfd.as_raw_fd(), ts.as_ptr() as *const c_void, ts.len())
                };
            }
        }
        false
    }
}

// =============================================================================
// Broker Main Loop
// =============================================================================

struct PendingCbor {
    kind: PendingKind,
    cid4: [u8; 4],
    need: usize,
    seq: u8,
    buf: Vec<u8>,
    pkts: Vec<[u8; CTAPHID_PACKET_LEN]>,
}

struct OpenHid {
    fd: OwnedFd,
    report_id: u8,
}

fn run_broker() -> i32 {
    if !sys::harden_process() {
        eprintln!("kikko-fido2-broker: harden_process() failed; refusing to run");
        return 1;
    }
    let kernel_cid = sys::getpeername_vsock_cid(STDIN_FILENO);
    let kernel_uid = sys::get_peer_cred(STDIN_FILENO).ok().map(|c| c.uid);
    let expected_cid = std::env::var("KIKKO_EXPECTED_CID").ok();
    let expected_uid = std::env::var("KIKKO_EXPECTED_UID").ok();
    let verified_env = std::env::var("KIKKO_VERIFIED_PEER_CID").ok();
    let allow_unix = std::env::var("KIKKO_ALLOW_UNIX_PEER").ok().as_deref() == Some("1");

    if expected_uid.as_deref().is_some_and(|s| !s.is_empty()) {
        if !allow_unix || !verify_peer_unix_uid(expected_uid.as_deref(), kernel_uid) {
            eprintln!("kikko-fido2-broker: rejected unauthorized AF_UNIX peer UID (SO_PEERCRED)");
            return 1;
        }
    } else if !verify_peer_vsock_cid(
        expected_cid.as_deref(),
        kernel_cid,
        verified_env.as_deref(),
        allow_unix,
    ) {
        eprintln!("kikko-fido2-broker: rejected unauthorized AF_VSOCK peer CID");
        return 1;
    }

    let vm_label = sanitize_label(std::env::var("KIKKO_VM_LABEL").ok().as_deref());
    let allow_u2f = std::env::var("KIKKO_FIDO2_ALLOW_U2F").ok().as_deref() == Some("1");
    let allow_ctap20_pin = std::env::var("KIKKO_FIDO2_ALLOW_CTAP20_PIN").ok().as_deref() == Some("1");
    let allowed_rpids = match std::env::var("KIKKO_FIDO2_ALLOWED_RPIDS") {
        Ok(s) => match parse_allowed_rpids_strict(&s) {
            Ok(v) => v,
            Err(e) => {
                eprintln!("kikko-fido2-broker: failing closed on invalid KIKKO_FIDO2_ALLOWED_RPIDS: {}", e);
                return 1;
            }
        },
        Err(_) => Vec::new(),
    };
    let mut cid_state = CidState::new();
    let mut hid: Option<OpenHid> = None;
    let mut hid_lock: Option<OwnedFd> = None;
    let mut tx_deadline: Option<Instant> = None;
    let mut rx_remaining: usize = 0;
    let mut active_tx_cid: Option<[u8; 4]> = None;
    let mut tx_cont: Option<ActiveTxCont> = None;
    let mut pending_cbor: Option<PendingCbor> = None;

    let ensure_hid = |hid: &mut Option<OpenHid>| -> bool {
        if hid.is_some() {
            return true;
        }
        for (dev, report_id) in find_all_host_fido_hidraws(None) {
            if let Ok(fd) = sys::open_fd(Path::new(&dev), O_RDWR | O_NONBLOCK | O_CLOEXEC, 0) {
                *hid = Some(OpenHid { fd, report_id });
                return true;
            }
        }
        false
    };

    let ensure_lock = |hid_lock: &mut Option<OwnedFd>,
                       tx_deadline: &mut Option<Instant>,
                       cid4: [u8; 4],
                       lock_secs: u64,
                       extend: bool|
     -> bool {
        if hid_lock.is_some() {
            if extend {
                *tx_deadline = Some(Instant::now() + Duration::from_secs(lock_secs));
            }
            return true;
        }
        match acquire_hid_lock(Some(cid4), Duration::from_secs(15)) {
            LockResult::Acquired(fd) => {
                *hid_lock = Some(fd);
                *tx_deadline = Some(Instant::now() + Duration::from_secs(lock_secs));
                true
            }
            // Fail closed if the Host lock directory/file is unavailable so two VMs
            // can never race or interleave CTAPHID transactions on a shared token.
            LockResult::Unavailable | LockResult::Busy => false,
        }
    };

    loop {
        if let Some(dl) = tx_deadline {
            if Instant::now() >= dl {
                active_tx_cid = None;
                tx_cont = None;
                hid_lock = None;
                tx_deadline = None;
                rx_remaining = 0;
            }
        }

        let mut pfds = [PollFd { fd: -1, events: 0, revents: 0 }; 2];
        pfds[0] = PollFd { fd: STDIN_FILENO, events: POLLIN, revents: 0 };
        let nfds = if let Some(ref h) = hid {
            pfds[1] = PollFd { fd: h.fd.as_raw_fd(), events: POLLIN, revents: 0 };
            2
        } else {
            1
        };

        let r = loop {
            pfds[0].revents = 0;
            if nfds == 2 { pfds[1].revents = 0; }
            let res = unsafe { sys::poll(pfds.as_mut_ptr(), nfds, 2000) };
            if res < 0 && sys::last_errno() == EINTR { continue; }
            break res;
        };

        let ev_stdin = r > 0 && (pfds[0].revents & POLLIN) != 0;
        let ev_stdin_hup = r > 0 && (pfds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0;
        let ev_hid = r > 0 && nfds == 2 && (pfds[1].revents & POLLIN) != 0;
        let ev_hid_err = r > 0 && nfds == 2 && (pfds[1].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0;

        if ev_stdin {
            let Some(pkt) = read_stdin_pkt() else {
                break;
            };
            let cid4: [u8; 4] = [pkt[0], pkt[1], pkt[2], pkt[3]];
            let kind = classify_ctaphid_packet_full(&pkt, allow_u2f, allow_ctap20_pin, &allowed_rpids);

            if kind != PacketClass::Cont {
                pending_cbor = None;
                tx_cont = None;
            }

            if !cid_state.guest_tx_allowed(active_tx_cid, &pkt) {
                if kind != PacketClass::Cont {
                    active_tx_cid = None;
                    tx_cont = None;
                    if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_CHANNEL)) {
                        break;
                    }
                }
            } else {
                match kind {
                    PacketClass::DenyCmd => {
                        active_tx_cid = None;
                        tx_cont = None;
                        if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_CMD)) {
                            break;
                        }
                    }
                    PacketClass::DenyLen => {
                        active_tx_cid = None;
                        tx_cont = None;
                        if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_LEN)) {
                            break;
                        }
                    }
                    PacketClass::DenyCbor => {
                        active_tx_cid = None;
                        tx_cont = None;
                        if !write_stdout_all(&build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)) {
                            break;
                        }
                    }
                    PacketClass::DenyInvalidCbor => {
                        active_tx_cid = None;
                        tx_cont = None;
                        if !write_stdout_all(&build_ctaphid_cbor_status(cid4, CTAP2_ERR_INVALID_CBOR)) {
                            break;
                        }
                    }
                    PacketClass::ReassembleCbor(pkind, bcnt) => {
                        let need = bcnt - 1;
                        let mut cbor_buf = Vec::with_capacity(need);
                        cbor_buf.extend_from_slice(&pkt[8..64]);
                        active_tx_cid = Some(cid4);
                        tx_cont = None;
                        pending_cbor = Some(PendingCbor {
                            kind: pkind,
                            cid4,
                            need,
                            seq: 0,
                            buf: cbor_buf,
                            pkts: vec![pkt],
                        });
                    }
                    PacketClass::Ceremony(desc) => {
                        if !ensure_lock(&mut hid_lock, &mut tx_deadline, cid4, 35, true) {
                            active_tx_cid = None;
                            tx_cont = None;
                            if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                break;
                            }
                        } else if !prompt_ceremony_approval(&vm_label, &desc, Some(cid4)) {
                            active_tx_cid = None;
                            tx_cont = None;
                            hid_lock = None;
                            tx_deadline = None;
                            let deny = if (pkt[4] & 0x7F) == CTAPHID_CBOR {
                                build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)
                            } else {
                                build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)
                            };
                            if !write_stdout_all(&deny) {
                                break;
                            }
                        } else {
                            let bcnt = u16::from_be_bytes([pkt[5], pkt[6]]) as usize;
                            active_tx_cid = Some(cid4);
                            tx_cont = ActiveTxCont::from_init_bcnt(bcnt);
                            tx_deadline = Some(Instant::now() + Duration::from_secs(35));
                            let ok = ensure_hid(&mut hid)
                                && hid
                                    .as_ref()
                                    .map(|h| write_hid_pkt(h.fd.as_raw_fd(), &pkt, h.report_id))
                                    .unwrap_or(false);
                            if !ok {
                                active_tx_cid = None;
                                tx_cont = None;
                                hid = None;
                                hid_lock = None;
                                tx_deadline = None;
                                rx_remaining = 0;
                                pending_cbor = None;
                                cid_state.reset();
                                if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                    break;
                                }
                            }
                        }
                    }
                    PacketClass::Allow => {
                        let is_init = (pkt[4] & 0x7F) == CTAPHID_INIT;
                        if is_init && !cid_state.record_guest_init_nonce(&pkt) {
                            active_tx_cid = None;
                            tx_cont = None;
                            if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_LEN)) {
                                break;
                            }
                        } else if !ensure_lock(&mut hid_lock, &mut tx_deadline, cid4, 2, false) {
                            active_tx_cid = None;
                            tx_cont = None;
                            if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                break;
                            }
                        } else {
                            active_tx_cid = if cid4 == CTAPHID_BROADCAST_CID { None } else { Some(cid4) };
                            tx_cont = None;
                            let ok = ensure_hid(&mut hid)
                                && hid
                                    .as_ref()
                                    .map(|h| write_hid_pkt(h.fd.as_raw_fd(), &pkt, h.report_id))
                                    .unwrap_or(false);
                            if !ok {
                                active_tx_cid = None;
                                tx_cont = None;
                                hid = None;
                                hid_lock = None;
                                tx_deadline = None;
                                rx_remaining = 0;
                                pending_cbor = None;
                                cid_state.reset();
                                if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                    break;
                                }
                            }
                        }
                    }
                    PacketClass::Cont => {
                        if let Some(mut pend) = pending_cbor.take() {
                            let seq_got = pkt[4] & 0x7F;
                            if cid4 != pend.cid4 || seq_got != pend.seq {
                                active_tx_cid = None;
                                tx_cont = None;
                                if !write_stdout_all(&build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)) {
                                    break;
                                }
                            } else {
                                let rem = pend.need.saturating_sub(pend.buf.len());
                                let take = rem.min(59);
                                pend.buf.extend_from_slice(&pkt[5..5 + take]);
                                pend.pkts.push(pkt);
                                pend.seq = pend.seq.wrapping_add(1);
                                if pend.buf.len() >= pend.need {
                                    let cbor = &pend.buf[..pend.need];
                                    let (ceremony_desc, deny_status): (Option<String>, u8) = match pend.kind {
                                        PendingKind::ClientPin => (
                                            format_client_pin_desc_with_policy_and_rpids(
                                                cbor,
                                                allow_ctap20_pin,
                                                &allowed_rpids,
                                            ),
                                            CTAP2_ERR_OP_DENIED,
                                        ),
                                        PendingKind::MakeCredential => match extract_ctap2_rp_id(0x01, cbor) {
                                            Some(rp) if rpid_allowed(&rp, &allowed_rpids) => (
                                                Some(format_ceremony_desc(
                                                    "MakeCredential (Register Passkey)",
                                                    Some(&rp),
                                                )),
                                                CTAP2_ERR_INVALID_CBOR,
                                            ),
                                            Some(_) => (None, CTAP2_ERR_OP_DENIED),
                                            None => (None, CTAP2_ERR_INVALID_CBOR),
                                        },
                                        PendingKind::GetAssertion => match extract_ctap2_rp_id(0x02, cbor) {
                                            Some(rp) if rpid_allowed(&rp, &allowed_rpids) => (
                                                Some(format_ceremony_desc(
                                                    "GetAssertion (Sign In with Passkey)",
                                                    Some(&rp),
                                                )),
                                                CTAP2_ERR_INVALID_CBOR,
                                            ),
                                            Some(_) => (None, CTAP2_ERR_OP_DENIED),
                                            None => (None, CTAP2_ERR_INVALID_CBOR),
                                        },
                                    };
                                    match ceremony_desc {
                                        None => {
                                            active_tx_cid = None;
                                            if !write_stdout_all(&build_ctaphid_cbor_status(
                                                cid4,
                                                deny_status,
                                            )) {
                                                break;
                                            }
                                        }
                                        Some(desc) => {
                                            if !ensure_lock(&mut hid_lock, &mut tx_deadline, cid4, 35, true) {
                                                active_tx_cid = None;
                                                if !write_stdout_all(&build_ctaphid_error(
                                                    cid4,
                                                    CTAPHID_ERR_OTHER,
                                                )) {
                                                    break;
                                                }
                                            } else if !prompt_ceremony_approval(&vm_label, &desc, Some(cid4)) {
                                                active_tx_cid = None;
                                                hid_lock = None;
                                                tx_deadline = None;
                                                if !write_stdout_all(&build_ctaphid_cbor_status(
                                                    cid4,
                                                    CTAP2_ERR_OP_DENIED,
                                                )) {
                                                    break;
                                                }
                                            } else if !ensure_hid(&mut hid) {
                                                active_tx_cid = None;
                                                hid_lock = None;
                                                tx_deadline = None;
                                                if !write_stdout_all(&build_ctaphid_error(
                                                    cid4,
                                                    CTAPHID_ERR_OTHER,
                                                )) {
                                                    break;
                                                }
                                            } else {
                                                tx_deadline = Some(Instant::now() + Duration::from_secs(35));
                                                let (hfd, rid) = {
                                                    let h = hid.as_ref().unwrap();
                                                    (h.fd.as_raw_fd(), h.report_id)
                                                };
                                                let mut ok_tx = true;
                                                for fpkt in &pend.pkts {
                                                    if !write_hid_pkt(hfd, fpkt, rid) {
                                                        ok_tx = false;
                                                        break;
                                                    }
                                                }
                                                if !ok_tx {
                                                    active_tx_cid = None;
                                                    tx_cont = None;
                                                    hid = None;
                                                    hid_lock = None;
                                                    tx_deadline = None;
                                                    rx_remaining = 0;
                                                    pending_cbor = None;
                                                    cid_state.reset();
                                                    if !write_stdout_all(&build_ctaphid_error(
                                                        cid4,
                                                        CTAPHID_ERR_OTHER,
                                                    )) {
                                                        break;
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    pending_cbor = Some(pend);
                                }
                            }
                        } else if hid_lock.is_some() {
                            // Only forward CONT frames when an active multi-packet transaction
                            // explicitly expects them in exact sequential order (`tx_cont`).
                            let seq_got = pkt[4] & 0x7F;
                            if let Some(mut tc) = tx_cont.take() {
                                if let Some(more) = tc.consume(seq_got) {
                                    tx_cont = if more { Some(tc) } else { None };
                                    let ok = hid
                                        .as_ref()
                                        .map(|h| write_hid_pkt(h.fd.as_raw_fd(), &pkt, h.report_id))
                                        .unwrap_or(false);
                                    if !ok {
                                        active_tx_cid = None;
                                        tx_cont = None;
                                        hid = None;
                                        hid_lock = None;
                                        tx_deadline = None;
                                        rx_remaining = 0;
                                        pending_cbor = None;
                                        cid_state.reset();
                                        if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                            break;
                                        }
                                    }
                                } else {
                                    active_tx_cid = None;
                                    tx_cont = None;
                                    if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_SEQ)) {
                                        break;
                                    }
                                }
                            } else {
                                active_tx_cid = None;
                                if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_SEQ)) {
                                    break;
                                }
                            }
                        } else {
                            // Never forward orphan CONT frames without an active cross-VM `hid_lock`
                            active_tx_cid = None;
                            tx_cont = None;
                            if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_SEQ)) {
                                break;
                            }
                        }
                    }
                }
            }
        }

        if hid.is_some() && (ev_hid || ev_hid_err) {
            let mut stdout_closed = false;
            while let Some(ref h) = hid {
                match read_hid_pkt(h.fd.as_raw_fd(), h.report_id) {
                    HidRead::Again => break,
                    HidRead::Ignore => continue,
                    HidRead::Err => {
                        active_tx_cid = None;
                        tx_cont = None;
                        hid = None;
                        hid_lock = None;
                        tx_deadline = None;
                        rx_remaining = 0;
                        pending_cbor = None;
                        cid_state.reset();
                        break;
                    }
                    HidRead::Packet(hpkt) => {
                        if cid_state.filter_hid_rx(&hpkt) {
                            if !write_stdout_all(&hpkt) {
                                stdout_closed = true;
                                break;
                            }
                            if (hpkt[4] & 0x80) != 0 {
                                let rcmd = hpkt[4] & 0x7F;
                                if rcmd == CTAPHID_KEEPALIVE {
                                    if hid_lock.is_some() {
                                        tx_deadline = Some(Instant::now() + Duration::from_secs(35));
                                    }
                                } else {
                                    let bcnt = u16::from_be_bytes([hpkt[5], hpkt[6]]) as usize;
                                    if bcnt <= 57 {
                                        rx_remaining = 0;
                                        active_tx_cid = None;
                                        tx_cont = None;
                                        hid_lock = None;
                                        tx_deadline = None;
                                    } else {
                                        rx_remaining = bcnt - 57;
                                        if hid_lock.is_some() {
                                            tx_deadline = Some(Instant::now() + Duration::from_secs(35));
                                        }
                                    }
                                }
                            } else if rx_remaining > 0 {
                                rx_remaining = rx_remaining.saturating_sub(59);
                                if rx_remaining == 0 {
                                    active_tx_cid = None;
                                    tx_cont = None;
                                    hid_lock = None;
                                    tx_deadline = None;
                                }
                            }
                        }
                    }
                }
            }
            if ev_hid_err {
                active_tx_cid = None;
                tx_cont = None;
                hid = None;
                hid_lock = None;
                tx_deadline = None;
                rx_remaining = 0;
                pending_cbor = None;
                cid_state.reset();
            }
            if stdout_closed {
                break;
            }
        }

        if ev_stdin_hup && !ev_stdin {
            break;
        }
    }
    0
}

// =============================================================================
// Self-Test
// =============================================================================

fn pad_pkt64(prefix: &[u8]) -> [u8; CTAPHID_PACKET_LEN] {
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    let n = prefix.len().min(CTAPHID_PACKET_LEN);
    out[..n].copy_from_slice(&prefix[..n]);
    out
}

fn run_self_test(require_sys: bool) -> Result<(), String> {
    let fido_rd = b"\x06\xd0\xf1\x09\x01\xa1\x01";
    let kbd_rd = b"\x05\x01\x09\x06\xa1\x01";
    let fake_long_rd = b"\xfe\x05\x00\x06\xd0\xf1\x09\x01\x05\x01\x09\x06\xa1\x01";
    // Stale Local Usage cleared by Main Input (0x81 0x02) must NOT match subsequent Application Collection
    let stale_local_rd = b"\x06\xd0\xf1\x09\x01\x81\x02\xa1\x01\xc0";
    // Physical Collection (0xA1 0x00) instead of Application Collection (0xA1 0x01) must NOT match
    let phys_coll_rd = b"\x06\xd0\xf1\x09\x01\xa1\x00\xc0";
    // Push (0xA4) saves FIDO Usage Page 0xF1D0 across keyboard collection, Pop (0xB4) restores it + Report ID 0x02
    let push_pop_rid_rd = b"\x06\xd0\xf1\xa4\x05\x01\x09\x06\xa1\x01\xc0\xb4\x09\x01\xa1\x01\x85\x02\x81\x02\xc0";

    if inspect_fido_hid_descriptor(fido_rd) != Some(FidoHidInfo { report_id: 0 }) {
        return Err("failed FIDO usage detection".into());
    }
    if has_fido_usage_bytes(kbd_rd) { return Err("falsely matched keyboard HID".into()); }
    if has_fido_usage_bytes(fake_long_rd) { return Err("falsely matched HID long-item payload".into()); }
    if has_fido_usage_bytes(stale_local_rd) { return Err("falsely matched stale Local Usage after Main item".into()); }
    if has_fido_usage_bytes(phys_coll_rd) { return Err("falsely matched non-Application Collection".into()); }
    if inspect_fido_hid_descriptor(push_pop_rid_rd) != Some(FidoHidInfo { report_id: 2 }) {
        return Err("HID Push/Pop/Report-ID descriptor parsing failed".into());
    }

    if parse_hidraw_index("hidraw0") != Some(0) || parse_hidraw_index("hidraw12") != Some(12) {
        return Err("hidraw index parse failed".into());
    }
    if parse_hidraw_index("hidraw").is_some() || parse_hidraw_index("hidraw1x").is_some() {
        return Err("invalid hidraw name accepted".into());
    }
    let mut names = vec!["hidraw10", "hidraw2", "hidraw1"];
    names.sort_by_key(|n| parse_hidraw_index(n).unwrap_or(u32::MAX));
    if names != vec!["hidraw1", "hidraw2", "hidraw10"] {
        return Err("hidraw numeric sort mismatch".into());
    }

    if verify_peer_vsock_cid(None, None, None, false) { return Err("empty expected CID must fail closed".into()); }
    if verify_peer_vsock_cid(None, Some(205), None, true) { return Err("AF_VSOCK peer with empty expected CID must fail closed".into()); }
    if !verify_peer_vsock_cid(None, None, None, true) { return Err("explicit Unix peer allowance failed".into()); }
    if !verify_peer_vsock_cid(Some("205"), Some(205), None, false) { return Err("matching kernel CID rejected".into()); }
    if verify_peer_vsock_cid(Some("205"), Some(4), None, false) { return Err("mismatched kernel CID accepted".into()); }
    if verify_peer_vsock_cid(Some("205"), Some(4), Some("205"), false) { return Err("kernel CID overridden by env".into()); }
    if !verify_peer_vsock_cid(Some("205"), None, Some("205"), false) { return Err("verified env fallback failed".into()); }
    if verify_peer_vsock_cid(Some("205"), None, None, false) { return Err("missing peer CID accepted".into()); }

    let init_pkt = pad_pkt64(b"\xff\xff\xff\xff\x86\x00\x08\xaa\xbb\xcc\xdd\x11\x22\x33\x44");
    let info_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x04");
    let lock_pkt = pad_pkt64(b"\x12\x34\x56\x78\x84\x00\x01\x0a");
    let assert_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x02");
    // GetAssertion single-packet CBOR: {1: "github.com"} => A1 01 6A "github.com"
    let assert_rp_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x0e\x02\xa1\x01\x6agithub.com");
    // MakeCredential CBOR: {2: {"id": "example.org"}} => A1 02 A1 62 "id" 6B "example.org"
    let mc_cbor = b"\xa1\x02\xa1\x62id\x6bexample.org";
    let mc_multi_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x60\x01\xa1\x01");
    let pin_ok_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x06\x06\xa2\x01\x01\x02\x05");
    let pin_set_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x06\x06\xa2\x01\x01\x02\x03");
    let pin_chg_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x06\x06\xa2\x01\x01\x02\x04");
    let pin_dup_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x08\x06\xa3\x01\x01\x02\x05\x02\x03");
    let pin_multi_init = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x40\x06\xa2\x01\x01\x02\x05");
    let reset_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x07");
    let credmgmt_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x0a");
    let vendor_cbor_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x40");
    let vendor_pkt = pad_pkt64(b"\x12\x34\x56\x78\xc0\x00\x00");
    let cont_pkt = pad_pkt64(b"\x12\x34\x56\x78\x00");

    if classify_ctaphid_packet(&init_pkt) != PacketClass::Allow { return Err("INIT must allow".into()); }
    if classify_ctaphid_packet(&info_pkt) != PacketClass::Allow { return Err("GetInfo must allow".into()); }
    if classify_ctaphid_packet(&lock_pkt) != PacketClass::DenyCmd { return Err("CTAPHID_LOCK must deny".into()); }
    // Missing/empty CBOR payload for GetAssertion must fail closed (CTAP2_ERR_INVALID_CBOR)
    if classify_ctaphid_packet(&assert_pkt) != PacketClass::DenyInvalidCbor {
        return Err("empty GetAssertion CBOR must fail closed".into());
    }
    match classify_ctaphid_packet(&assert_rp_pkt) {
        PacketClass::Ceremony(s) if s.contains("github.com") => {}
        _ => return Err("GetAssertion rpId extraction failed".into()),
    }
    if extract_ctap2_rp_id(0x01, mc_cbor).as_deref() != Some("example.org") {
        return Err("MakeCredential rpId extraction failed".into());
    }
    // Duplicate top-level key 1 CBOR smuggling: {1: "github.com", 1: "bank.example"}
    let ga_dup_cbor = b"\xa2\x01\x6agithub.com\x01\x6cbank.example";
    if extract_ctap2_rp_id(0x02, ga_dup_cbor).is_some() {
        return Err("duplicate top-level GetAssertion rpId key must fail closed".into());
    }
    // Duplicate nested "id" key CBOR smuggling in MakeCredential rp map: {2: {"id": "github.com", "id": "bank.example"}}
    let mc_dup_id_cbor = b"\xa1\x02\xa2\x62id\x6agithub.com\x62id\x6cbank.example";
    if extract_ctap2_rp_id(0x01, mc_dup_id_cbor).is_some() {
        return Err("duplicate nested MakeCredential rp.id key must fail closed".into());
    }
    // Trailing garbage byte after valid top-level map
    let ga_trailing_cbor = b"\xa1\x01\x6agithub.com\x00";
    if extract_ctap2_rp_id(0x02, ga_trailing_cbor).is_some() {
        return Err("trailing bytes in GetAssertion CBOR must fail closed".into());
    }
    // Indefinite-length map (0xBF ... 0xFF)
    let ga_indef_cbor = b"\xbf\x01\x6agithub.com\xff";
    if extract_ctap2_rp_id(0x02, ga_indef_cbor).is_some() {
        return Err("indefinite-length CBOR map must fail closed".into());
    }
    // Non-canonical uint encoding (0x18 0x01 instead of 0x01)
    let ga_noncanon_cbor = b"\xa1\x18\x01\x6agithub.com";
    if extract_ctap2_rp_id(0x02, ga_noncanon_cbor).is_some() {
        return Err("non-canonical CBOR uint must fail closed".into());
    }
    // Control-char / newline injection in rpId must fail closed (rejected, not silently mutated),
    // and valid >128-byte RFC 1035 rpIds (up to 255 bytes) must not truncate the trailing domain.
    if sanitize_rp_id("evil.com\nAllow FIDO2 Touch").is_some() {
        return Err("control/newline rpId must fail closed".into());
    }
    if sanitize_rp_id("<b>evil.com</b>").is_some() || sanitize_rp_id("a&b.example").is_some() {
        return Err("Pango markup characters in rpId must fail closed".into());
    }
    let long_rp = format!("github.com.{}.evil.test", "a".repeat(130));
    if sanitize_rp_id(&long_rp).as_deref() != Some(long_rp.as_str()) {
        return Err("valid 150-byte rpId must not be truncated".into());
    }
    let long_desc = format_ceremony_desc("GetAssertion", Some(&long_rp));
    if !long_desc.ends_with(".evil.test)") || !long_desc.contains("...") {
        return Err("long rpId ceremony display must preserve trailing domain suffix".into());
    }
    // Silent GetAssertion probe ({1: "github.com", 5: {"up": false}}) must fail closed
    let ga_up_false = b"\xa2\x01\x6agithub.com\x05\xa1\x62up\xf4";
    if extract_ctap2_rp_id(0x02, ga_up_false).is_some() {
        return Err("silent GetAssertion (up: false) probe must fail closed".into());
    }
    let ga_up_true = b"\xa2\x01\x6agithub.com\x05\xa1\x62up\xf5";
    if extract_ctap2_rp_id(0x02, ga_up_true).as_deref() != Some("github.com") {
        return Err("GetAssertion (up: true) must pass".into());
    }
    // Legacy U2F CTAPHID_MSG denied by default, allowed only when opt-in allow_u2f = true and bounded bcnt
    let u2f_pkt = pad_pkt64(b"\x12\x34\x56\x78\x83\x00\x04\x00\x02\x03\x00");
    let u2f_zero_pkt = pad_pkt64(b"\x12\x34\x56\x78\x83\x00\x00");
    let u2f_over_pkt = pad_pkt64(b"\x12\x34\x56\x78\x83\x20\x00");
    if classify_ctaphid_packet_with_policy(&u2f_pkt, false, false) != PacketClass::DenyCmd {
        return Err("legacy U2F CTAPHID_MSG must deny by default".into());
    }
    if !matches!(classify_ctaphid_packet_with_policy(&u2f_pkt, true, false), PacketClass::Ceremony(_)) {
        return Err("legacy U2F CTAPHID_MSG must prompt when allow_u2f = true".into());
    }
    if classify_ctaphid_packet_with_policy(&u2f_zero_pkt, true, false) != PacketClass::DenyLen
        || classify_ctaphid_packet_with_policy(&u2f_over_pkt, true, false) != PacketClass::DenyLen
    {
        return Err("invalid U2F CTAPHID_MSG bcnt must deny with DenyLen".into());
    }
    // Exact bcnt caps for CTAPHID_INIT (==8), CTAPHID_CANCEL (==0), CTAPHID_WINK (==0)
    let init_bad_hi = pad_pkt64(b"\xff\xff\xff\xff\x86\x00\x09\xaa\xbb\xcc\xdd\x11\x22\x33\x44\x55");
    let init_bad_lo = pad_pkt64(b"\xff\xff\xff\xff\x86\x00\x07\xaa\xbb\xcc\xdd\x11\x22\x33");
    let cancel_ok = pad_pkt64(b"\x12\x34\x56\x78\x91\x00\x00");
    let cancel_bad = pad_pkt64(b"\x12\x34\x56\x78\x91\x00\x01\x00");
    let wink_bad = pad_pkt64(b"\x12\x34\x56\x78\x88\x00\x01\x00");
    if classify_ctaphid_packet(&init_bad_hi) != PacketClass::DenyLen
        || classify_ctaphid_packet(&init_bad_lo) != PacketClass::DenyLen
        || classify_ctaphid_packet(&cancel_ok) != PacketClass::Allow
        || classify_ctaphid_packet(&cancel_bad) != PacketClass::DenyLen
        || classify_ctaphid_packet(&wink_bad) != PacketClass::DenyLen
    {
        return Err("exact bcnt checks for INIT/CANCEL/WINK failed".into());
    }
    // ActiveTxCont continuation bounding & sequence enforcement
    if ActiveTxCont::from_init_bcnt(57).is_some() {
        return Err("single-packet init must not allocate ActiveTxCont".into());
    }
    let mut tc = ActiveTxCont::from_init_bcnt(120).ok_or("multi-packet init must allocate ActiveTxCont")?;
    if tc.consume(1).is_some() {
        return Err("ActiveTxCont accepted out-of-order seq=1".into());
    }
    if tc.consume(0) != Some(true) || tc.consume(1) != Some(false) || tc.consume(2).is_some() {
        return Err("ActiveTxCont sequence/overflow accounting mismatch".into());
    }
    if classify_ctaphid_packet(&mc_multi_pkt) != PacketClass::ReassembleCbor(PendingKind::MakeCredential, 0x60) {
        return Err("multi-packet MakeCredential must reassemble".into());
    }
    // CTAP 2.0 unscoped getPinToken (0x05) MUST deny by default, and allow only when opt-in allow_ctap20_pin = true
    if classify_ctaphid_packet(&pin_ok_pkt) != PacketClass::DenyCbor {
        return Err("CTAP 2.0 unscoped getPinToken (0x05) must deny by default".into());
    }
    match classify_ctaphid_packet_with_policy(&pin_ok_pkt, false, true) {
        PacketClass::Ceremony(s) if s.contains("getPinToken") => {}
        _ => return Err("ClientPIN getPinToken opt-in ceremony mismatch".into()),
    }
    if inspect_client_pin_cbor(b"\xa2\x01\x01\x02\x05").is_some() {
        return Err("default inspect_client_pin_cbor must deny CTAP 2.0 0x05".into());
    }
    if inspect_client_pin_cbor_with_policy(b"\xa2\x01\x01\x02\x05", true) != Some(5) {
        return Err("opt-in getPinToken (0x05) must pass when allow_ctap20_pin=true".into());
    }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x02\x03").is_some() { return Err("duplicate key ClientPIN must deny".into()); }
    if inspect_client_pin_cbor(b"\xa2\x01\x01\x02\x09\x00").is_some() { return Err("trailing byte ClientPIN must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x05\x41\x00").is_some() { return Err("newPinEnc (0x05) must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x04\x41\x00").is_some() { return Err("pinUvAuthParam (0x04) must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x09\x04").is_some() { return Err("ClientPIN permissions cm (0x04) must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x09\x08").is_some() { return Err("ClientPIN permissions be (0x08) must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x09\x00").is_some() { return Err("ClientPIN zero permissions must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x09\x09\x03") != Some(9) { return Err("ClientPIN mc|ga permissions (0x03) must pass".into()); }
    if classify_ctaphid_packet(&pin_dup_pkt) != PacketClass::DenyCbor { return Err("duplicate-key ClientPIN must deny".into()); }
    if classify_ctaphid_packet(&pin_multi_init) != PacketClass::ReassembleCbor(PendingKind::ClientPin, 0x40) { return Err("multi-packet ClientPIN must reassemble".into()); }
    if classify_ctaphid_packet(&pin_set_pkt) != PacketClass::DenyCbor { return Err("setPIN must deny".into()); }
    if classify_ctaphid_packet(&pin_chg_pkt) != PacketClass::DenyCbor { return Err("changePIN must deny".into()); }
    if classify_ctaphid_packet(&reset_pkt) != PacketClass::DenyCbor { return Err("authenticatorReset must deny".into()); }
    if classify_ctaphid_packet(&credmgmt_pkt) != PacketClass::DenyCbor { return Err("CredentialManagement must deny".into()); }
    if classify_ctaphid_packet(&vendor_cbor_pkt) != PacketClass::DenyCbor { return Err("vendor CBOR must deny".into()); }
    if classify_ctaphid_packet(&vendor_pkt) != PacketClass::DenyCmd { return Err("vendor cmd must deny".into()); }
    let sel_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x0b");
    if !matches!(classify_ctaphid_packet(&sel_pkt), PacketClass::Ceremony(_)) {
        return Err("CTAP2 0x0B authenticatorSelection must require ceremony approval".into());
    }
    let wink_pkt = pad_pkt64(b"\x12\x34\x56\x78\x88\x00\x00");
    if !matches!(classify_ctaphid_packet(&wink_pkt), PacketClass::Ceremony(_)) {
        return Err("CTAPHID_WINK must require ceremony approval".into());
    }
    let ping_ok = pad_pkt64(b"\x12\x34\x56\x78\x81\x00\x08ABCDEFGH");
    let ping_oversize = pad_pkt64(b"\x12\x34\x56\x78\x81\x01\x00ABCDEFGH");
    if classify_ctaphid_packet(&ping_ok) != PacketClass::Allow
        || classify_ctaphid_packet(&ping_oversize) != PacketClass::DenyCmd
    {
        return Err("CTAPHID_PING size cap check failed".into());
    }
    // ClientPIN with permissions (0x09=0x02 ga) + permissionsRPID (0x0A="github.com") exposes scope in prompt
    let pin_scoped = b"\xa4\x01\x01\x02\x09\x09\x02\x0a\x6agithub.com";
    let Some(pin_desc) = format_client_pin_desc(pin_scoped) else {
        return Err("format_client_pin_desc rejected scoped ClientPIN".into());
    };
    if !pin_desc.contains("github.com") || !pin_desc.contains("[ga]") {
        return Err(format!("ClientPIN prompt hid scope: {}", pin_desc));
    }
    let info_oversize = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x80\x04");
    let next_oversize = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x80\x08");
    let sel_oversize = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x80\x0b");
    if classify_ctaphid_packet(&info_oversize) != PacketClass::DenyCbor
        || classify_ctaphid_packet(&next_oversize) != PacketClass::DenyCbor
        || classify_ctaphid_packet(&sel_oversize) != PacketClass::DenyCbor
    {
        return Err("oversized bcnt != 1 on 0x04/0x08/0x0B must deny".into());
    }
    if !verify_peer_unix_uid(Some("10201"), Some(10201))
        || verify_peer_unix_uid(Some("10201"), Some(10200))
        || verify_peer_unix_uid(Some("10201"), None)
        || verify_peer_unix_uid(Some("bad"), Some(10201))
    {
        return Err("verify_peer_unix_uid matrix mismatch".into());
    }
    let cd_path = std::env::temp_dir().join(format!("kikko-fido2-cd-test-{}.deny", unsafe { sys::getpid() }));
    let cd_sym = std::env::temp_dir().join(format!("kikko-fido2-cd-sym-{}.deny", unsafe { sys::getpid() }));
    let cd_s = cd_path.to_string_lossy().to_string();
    let cd_sym_s = cd_sym.to_string_lossy().to_string();
    let _ = fs::remove_file(&cd_sym);
    let _ = fs::write(&cd_path, "1000\n");
    let _ = std::os::unix::fs::symlink(&cd_path, &cd_sym);
    let cd_hit = denial_cooldown_active(&cd_s, 1004);
    let cd_exp = denial_cooldown_active(&cd_s, 1005);
    let cd_sym_hit = denial_cooldown_active(&cd_sym_s, 1004);
    let _ = fs::remove_file(&cd_sym);
    let _ = fs::remove_file(&cd_path);
    if !cd_hit || cd_exp || cd_sym_hit {
        return Err("denial_cooldown_active timing window / O_NOFOLLOW mismatch".into());
    }

    // Per-VM RP-ID allowlist & Host SAK arming tests (headless sys-gui defense; strict fail-closed parsing)
    let rplist = parse_allowed_rpids_strict("GitHub.com, gitlab.com")
        .map_err(|e| format!("parse_allowed_rpids_strict valid failed: {}", e))?;
    if rplist != vec!["github.com".to_string(), "gitlab.com".to_string()] {
        return Err(format!("parse_allowed_rpids_strict mismatch: {:?}", rplist));
    }
    if parse_allowed_rpids_strict("https://github.com").is_ok()
        || parse_allowed_rpids_strict("github.com, bad\nname").is_ok()
        || parse_allowed_rpids_strict("github.com,").is_ok()
    {
        return Err("parse_allowed_rpids_strict failed to reject malformed allowlist entry (fail-open bug)".into());
    }
    if !matches!(classify_ctaphid_packet_full(&assert_rp_pkt, false, false, &rplist), PacketClass::Ceremony(_)) {
        return Err("allowed rpId github.com was denied".into());
    }
    let deny_rplist = parse_allowed_rpids_strict("bank.example")
        .map_err(|e| format!("parse_allowed_rpids_strict single failed: {}", e))?;
    if classify_ctaphid_packet_full(&assert_rp_pkt, false, false, &deny_rplist) != PacketClass::DenyCbor {
        return Err("out-of-allowlist rpId github.com must deny with DenyCbor".into());
    }
    if classify_ctaphid_packet_full(&u2f_pkt, true, false, &rplist) != PacketClass::DenyCmd {
        return Err("legacy U2F must deny when allowed_rpids is active".into());
    }
    let pin_unscoped = b"\xa3\x01\x01\x02\x09\x09\x02";
    if format_client_pin_desc_with_policy_and_rpids(pin_unscoped, false, &rplist).is_some() {
        return Err("unscoped ClientPIN 0x09 must deny when allowed_rpids is active".into());
    }
    if format_client_pin_desc_with_policy_and_rpids(pin_scoped, false, &rplist).is_none() {
        return Err("scoped ClientPIN 0x09 matching allowed_rpids must pass".into());
    }
    if format_client_pin_desc_with_policy_and_rpids(pin_scoped, false, &deny_rplist).is_some() {
        return Err("scoped ClientPIN 0x09 outside allowed_rpids must deny".into());
    }
    let sak_path = std::env::temp_dir().join(format!("kikko-fido2-sak-test-{}", unsafe { sys::getpid() }));
    let sak_sym = std::env::temp_dir().join(format!("kikko-fido2-sak-sym-{}", unsafe { sys::getpid() }));
    let sak_s = sak_path.to_string_lossy().to_string();
    let sak_sym_s = sak_sym.to_string_lossy().to_string();
    let _ = fs::remove_file(&sak_sym);
    let _ = fs::write(&sak_path, "2000\n");
    let _ = std::os::unix::fs::symlink(&sak_path, &sak_sym);
    let sak_ok = sak_armed_active(&sak_s, 2008);
    let sak_old = sak_armed_active(&sak_s, 2011);
    let sak_sym_hit = sak_armed_active(&sak_sym_s, 2008);
    let _ = fs::remove_file(&sak_sym);
    let _ = fs::remove_file(&sak_path);
    if !sak_ok || sak_old || sak_sym_hit {
        return Err("sak_armed_active window / O_NOFOLLOW mismatch".into());
    }
    if classify_ctaphid_packet(&cont_pkt) != PacketClass::Cont { return Err("continuation mismatch".into()); }

    let mut st = CidState::new();
    if !st.guest_tx_allowed(None, &init_pkt) { return Err("broadcast INIT must be allowed".into()); }
    if st.guest_tx_allowed(None, &info_pkt) { return Err("unallocated CID must be blocked".into()); }
    if st.guest_tx_allowed(None, &cont_pkt) { return Err("unowned continuation must be blocked".into()); }
    if !st.record_guest_init_nonce(&init_pkt) { return Err("record INIT nonce failed".into()); }

    let foreign_resp = pad_pkt64(b"\xff\xff\xff\xff\x86\x00\x11\x99\x99\x99\x99\x99\x99\x99\x99\xca\xfe\xba\xbe\x02");
    if st.filter_hid_rx(&foreign_resp) || st.owns_cid(&[0xCA, 0xFE, 0xBA, 0xBE]) {
        return Err("leaked foreign INIT response".into());
    }
    let our_resp = pad_pkt64(b"\xff\xff\xff\xff\x86\x00\x11\xaa\xbb\xcc\xdd\x11\x22\x33\x44\x12\x34\x56\x78\x02");
    if !st.filter_hid_rx(&our_resp) { return Err("dropped matching INIT response".into()); }
    if !st.guest_tx_allowed(Some([0x12, 0x34, 0x56, 0x78]), &info_pkt) { return Err("allocated CID rejected".into()); }
    if !st.guest_tx_allowed(Some([0x12, 0x34, 0x56, 0x78]), &cont_pkt) { return Err("owned active continuation rejected".into()); }
    if st.filter_hid_rx(&pad_pkt64(b"\xca\xfe\xba\xbe\x90\x00\x01\x00")) { return Err("leaked foreign CID frame".into()); }
    if !st.filter_hid_rx(&pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x00")) { return Err("dropped owned CID frame".into()); }
    st.reset();
    if st.owns_cid(&[0x12, 0x34, 0x56, 0x78]) || st.filter_hid_rx(&pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x00")) {
        return Err("CidState::reset failed to clear stale owned CID across USB replug".into());
    }

    let err_frame = build_ctaphid_error([0xDE, 0xAD, 0xBE, 0xEF], CTAPHID_ERR_INVALID_CMD);
    if err_frame[4] != 0xBF || err_frame[7] != CTAPHID_ERR_INVALID_CMD {
        return Err("error frame encoding mismatch".into());
    }
    let ka_frame = build_ctaphid_keepalive([0xDE, 0xAD, 0xBE, 0xEF], CTAPHID_KEEPALIVE_UPNEEDED);
    if ka_frame[4] != (0x80 | CTAPHID_KEEPALIVE) || ka_frame[7] != CTAPHID_KEEPALIVE_UPNEEDED {
        return Err("keepalive frame encoding mismatch".into());
    }

    // HID framing I/O round-trip (report_id = 0 and non-zero report_id = 2)
    let (s0, s1) = sys::socketpair_unix(SOCK_NONBLOCK | SOCK_CLOEXEC).map_err(|e| format!("socketpair {}", e))?;
    let mut tx = [0u8; CTAPHID_PACKET_LEN];
    for (i, b) in tx.iter_mut().enumerate() {
        *b = 0xA0 + (i as u8 & 0x0F);
    }
    if !write_hid_pkt(s0.as_raw_fd(), &tx, 0) {
        return Err("write_hid_pkt(rid=0) failed".into());
    }
    match read_hid_pkt(s1.as_raw_fd(), 0) {
        HidRead::Packet(rx) if rx == tx => {}
        _ => return Err("HID packet round-trip(rid=0) mismatch".into()),
    }
    if !write_hid_pkt(s0.as_raw_fd(), &tx, 2) {
        return Err("write_hid_pkt(rid=2) failed".into());
    }
    match read_hid_pkt(s1.as_raw_fd(), 2) {
        HidRead::Packet(rx) if rx == tx => {}
        _ => return Err("HID packet round-trip(rid=2) mismatch".into()),
    }
    if !write_hid_pkt(s0.as_raw_fd(), &tx, 3) {
        return Err("write_hid_pkt(rid=3) failed".into());
    }
    match read_hid_pkt(s1.as_raw_fd(), 2) {
        HidRead::Ignore => {}
        _ => return Err("mismatched report_id must be ignored".into()),
    }

    if Path::new("/bin/sh").exists() {
        let echo = run_ui_cmd(
            &["/bin/sh".into(), "-c".into(), "cat".into()],
            Some(b"ALLOW_FIDO_OK\n"),
        );
        if echo.as_deref() != Some("ALLOW_FIDO_OK\n") {
            return Err("run_ui_cmd pipe isolation round-trip failed".into());
        }
    }

    // Privilege-separated prompt server protocol, SO_PEERCRED & /etc/passwd UID resolution tests
    if parse_prompt_request(b"CONFIRM\tdev-vm\tMakeCredential (github.com)\n")
        != Some(("dev-vm".into(), "MakeCredential (github.com)".into()))
    {
        return Err("parse_prompt_request rejected valid CONFIRM frame".into());
    }
    if parse_prompt_request(b"ALLOW\tdev-vm\tMakeCredential\n").is_some()
        || parse_prompt_request(b"CONFIRM\tdev-vm\textra\ttab\n").is_some()
        || parse_prompt_request(b"CONFIRM\t\tdesc\n").is_some()
        || parse_prompt_request(b"CONFIRM\tdev-vm\tMakeCredential").is_some()
    {
        return Err("parse_prompt_request accepted malformed frame".into());
    }
    let passwd_sample = "root:x:0:0:root:/root:/bin/sh\nadmin:x:1000:100:Admin:/home/admin:/bin/bash\nkikko-fido2:x:20990:20990::/var/empty:/sbin/nologin\ndev:x:1001:100:Dev:/home/dev:/bin/bash\n";
    let resolved = resolve_passwd_uids_from_str(passwd_sample, "root,admin,kikko-fido2,dev", 20990);
    if resolved != vec![1000, 1001] {
        return Err(format!("resolve_passwd_uids_from_str mismatch: {:?}", resolved));
    }

    // Real AF_UNIX prompt-server roundtrip (ALLOW, DENY, wrong client allowed_uids, wrong server peer_uid)
    let my_uid = unsafe { sys::getuid() };
    let prompt_sock = std::env::temp_dir()
        .join(format!("kikko-fido2-prompt-test-{}.sock", unsafe { sys::getpid() }))
        .to_string_lossy()
        .to_string();
    let listener = sys::bind_unix_listener(&prompt_sock, 0o600, 8)
        .map_err(|e| format!("bind test prompt sock failed: {}", e))?;
    let srv_fd = listener.as_raw_fd();
    let srv = thread::spawn(move || {
        // 1: matching UID -> ALLOW; 2: matching UID -> DENY; 3: mismatched peer_uid -> reject
        let modes = [(my_uid, true), (my_uid, false), (my_uid.wrapping_add(1), true)];
        for (expect_uid, allow) in modes {
            let mut pfd = PollFd { fd: srv_fd, events: POLLIN, revents: 0 };
            if unsafe { sys::poll(&mut pfd, 1, 5000) } <= 0 {
                break;
            }
            let cfd = unsafe { sys::accept4(srv_fd, ptr::null_mut(), ptr::null_mut(), SOCK_CLOEXEC) };
            if cfd < 0 {
                break;
            }
            let conn = unsafe { OwnedFd::from_raw_fd(cfd) };
            handle_prompt_conn(conn, expect_uid, &mut |_vm, _desc| allow);
        }
        drop(listener);
    });
    let r_allow = prompt_ceremony_via_socket(&prompt_sock, &[my_uid], "dev", "MakeCredential", None);
    let r_deny = prompt_ceremony_via_socket(&prompt_sock, &[my_uid], "dev", "MakeCredential", None);
    let r_bad_srv_uid = prompt_ceremony_via_socket(&prompt_sock, &[my_uid], "dev", "MakeCredential", None);
    let r_bad_cli_uid = prompt_ceremony_via_socket(&prompt_sock, &[my_uid.wrapping_add(1)], "dev", "MakeCredential", None);
    let _ = srv.join();
    let _ = fs::remove_file(&prompt_sock);
    if !r_allow || r_deny || r_bad_srv_uid || r_bad_cli_uid {
        return Err(format!(
            "prompt-server UDS matrix failed: allow={} deny={} bad_srv={} bad_cli={}",
            r_allow, r_deny, r_bad_srv_uid, r_bad_cli_uid
        ));
    }

    if require_sys {
        if sys::boottime_ms() == 0 {
            return Err("--require-sys: CLOCK_BOOTTIME returned 0".into());
        }
        // Fork a child to verify harden_process() enforces NoNewPrivs=1 and RLIMIT_CORE=0 live.
        let pid = unsafe { sys::fork() };
        if pid < 0 {
            return Err("--require-sys: fork() failed".into());
        }
        if pid == 0 {
            let ok_h = sys::harden_process();
            let status_txt = fs::read_to_string("/proc/self/status").unwrap_or_default();
            let has_nnp = status_txt.lines().any(|l| l.trim() == "NoNewPrivs:\t1");
            let core_zero = sys::get_rlimit(RLIMIT_CORE)
                .map(|r| r.rlim_cur == 0 && r.rlim_max == 0)
                .unwrap_or(false);
            unsafe { sys::_exit(if ok_h && has_nnp && core_zero { 0 } else { 1 }) };
        }
        let mut st: c_int = 0;
        let wr = unsafe { sys::waitpid(pid, &mut st, 0) };
        if wr != pid || !sys::w_if_exited(st) || sys::w_exit_status(st) != 0 {
            return Err("--require-sys: live harden_process() child verification failed".into());
        }
    }

    println!("kikko-fido2-broker self-test ok");
    Ok(())
}

fn main() {
    sys::ignore_sigpipe();
    let args: Vec<String> = std::env::args().collect();

    if args.len() == 3 && args[1] == "--match-hidraw-rd" {
        process::exit(match_hidraw_rd_file(&args[2]));
    }
    if args.len() == 5 && args[1] == "--prompt-server" && args[3] == "--peer-uid" {
        let Ok(peer_uid) = args[4].parse::<u32>() else {
            eprintln!("kikko-fido2-broker: invalid --peer-uid '{}'", args[4]);
            process::exit(2);
        };
        process::exit(run_prompt_server(&args[2], peer_uid));
    }
    if args.len() >= 2 && args[1] == "--self-test" {
        let require_sys = args[2..].iter().any(|a| a == "--require-sys");
        if args[2..].iter().any(|a| a != "--require-sys") {
            eprintln!("kikko-fido2-broker: unknown --self-test flag");
            process::exit(2);
        }
        if let Err(e) = run_self_test(require_sys) {
            eprintln!("kikko-fido2-broker self-test FAILED: {}", e);
            process::exit(1);
        }
        return;
    }

    process::exit(run_broker());
}

/// Coverage-guided libFuzzer entry point invoked by `rust/fuzz/fuzz_targets/fido2_cbor.rs`.
#[allow(dead_code)]
pub fn fuzz_target_entry(data: &[u8]) {
    let mut pkt = [0u8; CTAPHID_PACKET_LEN];
    let n = data.len().min(CTAPHID_PACKET_LEN);
    pkt[..n].copy_from_slice(&data[..n]);
    let cls = classify_ctaphid_packet_with_policy(&pkt, false, false);
    let _ = classify_ctaphid_packet_with_policy(&pkt, true, true);
    if (pkt[4] & 0x80) != 0 && ((pkt[4] & 0x7F) == CTAPHID_MSG || (pkt[4] & 0x7F) >= 0x40) {
        assert_eq!(cls, PacketClass::DenyCmd);
    }
    if let Some(sub) = inspect_client_pin_cbor(data) {
        assert!(matches!(sub, 0x01 | 0x02 | 0x06 | 0x07 | 0x09));
    }
    let _ = format_client_pin_desc(data);
    let _ = extract_ctap2_rp_id(0x01, data);
    let _ = extract_ctap2_rp_id(0x02, data);
    let _ = inspect_fido_hid_descriptor(data);
    let _ = parse_prompt_request(data);
}

#[cfg(test)]
mod tests {
    use super::*;

    struct XorShift64(u64);
    impl XorShift64 {
        fn next(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.0 = x;
            x.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        fn fill(&mut self, buf: &mut [u8]) {
            for b in buf.iter_mut() {
                *b = (self.next() >> 56) as u8;
            }
        }
    }

    #[test]
    fn self_test_passes() {
        run_self_test(true).expect("fido2-broker self-test");
    }

    #[test]
    fn fuzz_fido2_cbor_ctaphid_and_hid_rd_10k() {
        let mut rng = XorShift64(0xD1B5_4A32_D192_ED03);
        let mut pkt = [0u8; CTAPHID_PACKET_LEN];
        let mut buf = Vec::with_capacity(256);

        for iter in 0..10_000usize {
            // 1. Mutated CTAPHID 64-byte frames
            rng.fill(&mut pkt);
            let cls_no_u2f = classify_ctaphid_packet_with_policy(&pkt, false, false);
            let _ = classify_ctaphid_packet_with_policy(&pkt, true, true);
            if (pkt[4] & 0x80) != 0 {
                let cmd = pkt[4] & 0x7F;
                if cmd == CTAPHID_MSG {
                    assert_eq!(cls_no_u2f, PacketClass::DenyCmd, "U2F CTAPHID_MSG escaped default deny");
                }
                if cmd >= 0x40 {
                    assert_eq!(cls_no_u2f, PacketClass::DenyCmd, "vendor CTAPHID cmd 0x{:02x} escaped deny", cmd);
                }
            }

            // 2. Mutated CBOR payloads -> inspect_client_pin_cbor, format_client_pin_desc, extract_ctap2_rp_id
            let len = (rng.next() as usize) % 220;
            buf.resize(len, 0);
            rng.fill(&mut buf);
            if let Some(sub) = inspect_client_pin_cbor(&buf) {
                assert!(
                    matches!(sub, 0x01 | 0x02 | 0x06 | 0x07 | 0x09),
                    "disallowed ClientPIN subcommand 0x{:02x} bypassed validator",
                    sub
                );
            }
            let _ = format_client_pin_desc(&buf);
            let _ = extract_ctap2_rp_id(0x01, &buf);
            let _ = extract_ctap2_rp_id(0x02, &buf);

            // 3. Explicit negative security invariants with random trailing fuzz
            if iter % 4 == 0 {
                let mut bad_pin = vec![0xA2, 0x01, 0x01, 0x02, if (iter & 4) == 0 { 0x03 } else { 0x04 }];
                bad_pin.extend_from_slice(&buf[..buf.len().min(16)]);
                assert!(inspect_client_pin_cbor(&bad_pin).is_none(), "setPIN/changePIN bypassed validator");

                let mut silent_ga = b"\xa2\x01\x6agithub.com\x05\xa1\x62up\xf4".to_vec();
                silent_ga.extend_from_slice(&buf[..buf.len().min(16)]);
                assert!(extract_ctap2_rp_id(0x02, &silent_ga).is_none(), "up:false GetAssertion bypassed validator");
            }

            // 4. Mutated USB HID 1.11 report descriptors
            let _ = inspect_fido_hid_descriptor(&buf);

            // 5. Mutated prompt-server wire lines
            if let Some((vm, desc)) = parse_prompt_request(&buf) {
                assert!(!vm.is_empty() && vm.len() <= 64);
                assert!(!desc.is_empty() && desc.len() <= 160);
                assert!(desc.bytes().all(|b| (0x20..=0x7E).contains(&b)));
            }
        }
    }
}
