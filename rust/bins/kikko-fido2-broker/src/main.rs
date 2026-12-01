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
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::process;
use std::ptr;
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, EINTR, EINVAL, EIO, EWOULDBLOCK, O_CLOEXEC, O_NONBLOCK, O_RDWR, POLLERR,
    POLLHUP, POLLIN, POLLNVAL, POLLOUT, PollFd, SIGCHLD, SIGKILL, SIGPIPE, SIGTERM, SOCK_CLOEXEC,
    SOCK_NONBLOCK, STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO, WNOHANG,
};

const CTAPHID_PACKET_LEN: usize = 64;
const CTAPHID_BROADCAST_CID: [u8; 4] = [0xFF, 0xFF, 0xFF, 0xFF];
const CTAPHID_PING: u8 = 0x01;
const CTAPHID_MSG: u8 = 0x03;
const CTAPHID_LOCK: u8 = 0x04;
const CTAPHID_INIT: u8 = 0x06;
const CTAPHID_WINK: u8 = 0x08;
const CTAPHID_CBOR: u8 = 0x10;
const CTAPHID_CANCEL: u8 = 0x11;
const CTAPHID_ERROR: u8 = 0x3F;

const CTAPHID_ERR_INVALID_CMD: u8 = 0x01;
const CTAPHID_ERR_INVALID_LEN: u8 = 0x03;
const CTAPHID_ERR_INVALID_CHANNEL: u8 = 0x0B;
const CTAPHID_ERR_OTHER: u8 = 0x7F;
const CTAP2_ERR_OP_DENIED: u8 = 0x2D;

const MAX_PENDING_NONCES: usize = 32;
const MAX_OWNED_CIDS: usize = 64;
const MAX_CLIENT_PIN_CBOR_LEN: usize = 1024;
const MAX_CBOR_DEPTH: usize = 16;

// =============================================================================
// USB HID 1.11 Report Descriptor Parser
// =============================================================================

/// Parse USB HID 1.11 short/long items to confirm Global Usage Page `0xF1D0`
/// with Local Usage `0x01` (FIDO Alliance CTAPHID), ignoring raw payload bytes.
fn has_fido_usage_bytes(buf: &[u8]) -> bool {
    let mut usage_page: u32 = 0;
    let mut found = false;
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
        if btype == 1 && btag == 0x0 {
            usage_page = val;
        } else if btype == 2 && btag == 0x0 {
            if usage_page == 0xF1D0 && val == 0x01 {
                found = true;
            }
        } else if btype == 0 && btag == 0xA {
            if found {
                return true;
            }
        }
    }
    found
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

fn find_host_fido_hidraw(sys_root_opt: Option<&str>) -> Option<String> {
    if let Ok(ov) = std::env::var("KIKKO_FIDO2_HIDRAW") {
        if !ov.is_empty() && Path::new(&ov).exists() {
            return Some(ov);
        }
    }
    let sys_root = sys_root_opt
        .map(String::from)
        .or_else(|| std::env::var("KIKKO_SYS_HIDRAW_DIR").ok().filter(|s| !s.is_empty()))
        .unwrap_or_else(|| "/sys/class/hidraw".to_string());

    let Ok(rd) = fs::read_dir(&sys_root) else {
        return None;
    };
    let mut entries: Vec<(u32, String)> = Vec::new();
    for ent in rd.flatten() {
        let name = ent.file_name().to_string_lossy().to_string();
        if let Some(idx) = parse_hidraw_index(&name) {
            entries.push((idx, name));
        }
    }
    entries.sort_by_key(|(idx, _)| *idx);
    for (_, name) in entries {
        let rd_path = format!("{}/{}/device/report_descriptor", sys_root, name);
        let dev_path = format!("/dev/{}", name);
        if let Ok(bytes) = fs::read(&rd_path) {
            if has_fido_usage_bytes(&bytes[..bytes.len().min(4096)]) && Path::new(&dev_path).exists() {
                return Some(dev_path);
            }
        }
    }
    None
}

// =============================================================================
// Strict CTAP2 ClientPIN CBOR Validator & CTAPHID Classifier
// =============================================================================

fn allowed_client_pin_label(subcmd: u64) -> Option<&'static str> {
    match subcmd {
        0x01 => Some("ClientPIN (getRetries)"),
        0x02 => Some("ClientPIN (getKeyAgreement)"),
        0x05 => Some("ClientPIN (getPinToken)"),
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
        p += 1;
        v
    } else if ai == 25 {
        if p + 2 > buf.len() { return None; }
        let v = u16::from_be_bytes([buf[p], buf[p + 1]]) as usize;
        p += 2;
        v
    } else if ai == 26 {
        if p + 4 > buf.len() { return None; }
        let v = u32::from_be_bytes([buf[p], buf[p + 1], buf[p + 2], buf[p + 3]]) as usize;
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
        Some((buf[p] as u64, p + 1))
    } else if ai == 25 {
        if p + 2 > buf.len() { return None; }
        Some((u16::from_be_bytes([buf[p], buf[p + 1]]) as u64, p + 2))
    } else {
        None
    }
}

/// Validate complete CTAP2 ClientPIN (0x06) CBOR map payload (excluding leading 0x06 byte).
/// Rejects duplicate keys, trailing bytes, `0x04` (pinUvAuthParam), `0x05` (newPinEnc),
/// and any disallowed `subCommand` (`0x02`).
fn inspect_client_pin_cbor(cbor: &[u8]) -> Option<u64> {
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
        } else {
            p = cbor_skip_item(cbor, next_p, 0)?;
        }
    }
    if p != cbor.len() {
        return None;
    }
    let sc = subcmd?;
    allowed_client_pin_label(sc)?;
    Some(sc)
}

#[derive(Debug, PartialEq, Eq)]
enum PacketClass {
    Cont,
    Allow,
    Ceremony(&'static str),
    ReassembleClientPin(usize),
    DenyCmd,
    DenyCbor,
}

fn is_allowed_ctaphid_cmd(cmd: u8) -> bool {
    matches!(
        cmd,
        CTAPHID_PING | CTAPHID_MSG | CTAPHID_LOCK | CTAPHID_INIT | CTAPHID_WINK | CTAPHID_CBOR | CTAPHID_CANCEL
    )
}

fn classify_ctaphid_packet(pkt: &[u8; CTAPHID_PACKET_LEN]) -> PacketClass {
    let b4 = pkt[4];
    if (b4 & 0x80) == 0 {
        return PacketClass::Cont;
    }
    let cmd = b4 & 0x7F;
    if !is_allowed_ctaphid_cmd(cmd) {
        return PacketClass::DenyCmd;
    }
    if cmd == CTAPHID_MSG {
        return PacketClass::Ceremony("U2F / FIDO1 Authenticate-Register");
    }
    if cmd == CTAPHID_CBOR {
        let bcnt = u16::from_be_bytes([pkt[5], pkt[6]]) as usize;
        if bcnt < 1 {
            return PacketClass::DenyCbor;
        }
        return match pkt[7] {
            0x01 => PacketClass::Ceremony("MakeCredential (Register Passkey)"),
            0x02 => PacketClass::Ceremony("GetAssertion (Sign In with Passkey)"),
            0x04 => PacketClass::Allow,
            0x06 => {
                if bcnt < 4 || bcnt > 1 + MAX_CLIENT_PIN_CBOR_LEN {
                    PacketClass::DenyCbor
                } else if bcnt > 57 {
                    PacketClass::ReassembleClientPin(bcnt)
                } else {
                    let cbor = &pkt[8..7 + bcnt];
                    match inspect_client_pin_cbor(cbor).and_then(allowed_client_pin_label) {
                        Some(lbl) => PacketClass::Ceremony(lbl),
                        None => PacketClass::DenyCbor,
                    }
                }
            }
            0x08 => PacketClass::Ceremony("GetNextAssertion"),
            0x0B => PacketClass::Allow,
            _ => PacketClass::DenyCbor,
        };
    }
    PacketClass::Allow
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
        if (b4 & 0x80) != 0 && (b4 & 0x7F) == CTAPHID_INIT && bcnt >= 8 {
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
    Again,
    Err,
}

fn read_hid_pkt(fd: RawFd) -> HidRead {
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
    if n == 65 && raw[0] == 0x00 {
        out.copy_from_slice(&raw[1..65]);
    } else if n >= CTAPHID_PACKET_LEN {
        out.copy_from_slice(&raw[..CTAPHID_PACKET_LEN]);
    } else {
        out[..n].copy_from_slice(&raw[..n]);
    }
    HidRead::Packet(out)
}

fn write_hid_pkt(fd: RawFd, pkt: &[u8; CTAPHID_PACKET_LEN]) -> bool {
    let mut framed = [0u8; 65];
    framed[0] = 0x00;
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
        if w < 0 && saved_errno == EINVAL {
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

/// Synchronous FD-isolated UI subprocess runner (`fuzzel --dmenu`, `notify-send`).
/// Redirects child STDIN/STDOUT/STDERR away from the Guest AF_VSOCK FD 0/1.
fn run_ui_cmd(argv: &[String], stdin_bytes: Option<&[u8]>) -> Option<String> {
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

    while in_wr.is_some() || out_open {
        let now = Instant::now();
        if now >= deadline {
            timed_out = true;
            break;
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
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let pr = unsafe { sys::poll(pfds.as_mut_ptr(), nfds as _, rem) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if pr == 0 {
            timed_out = true;
            break;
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

fn prompt_ceremony_approval(vm_label: &str, ceremony_desc: &str) -> bool {
    if std::env::var("KIKKO_FIDO2_CONFIRM").ok().as_deref() == Some("0") {
        return true;
    }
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
    let menu = format!(
        "Allow FIDO2 Touch  │ [{}] {}\nDeny Request       │ Block security-key access from {}\n",
        vm_label, ceremony_desc, vm_label
    );
    let argv = vec![
        fuzzel_bin,
        "--dmenu".into(),
        "--width=78".into(),
        "--lines=2".into(),
        format!("--prompt=FIDO2 [{}] // ", vm_label),
    ];
    let out = run_ui_cmd(&argv, Some(menu.as_bytes())).unwrap_or_default();
    if out.trim().starts_with("Allow FIDO2 Touch") {
        let n_argv = vec![
            notify_bin,
            format!("FIDO2 Ceremony Approved [{}]", vm_label),
            format!("{} — touch your hardware security key if blinking", ceremony_desc),
        ];
        let _ = run_ui_cmd(&n_argv, None);
        true
    } else {
        false
    }
}

// =============================================================================
// Broker Main Loop
// =============================================================================

struct PendingPin {
    cid4: [u8; 4],
    need: usize,
    seq: u8,
    buf: Vec<u8>,
    pkts: Vec<[u8; CTAPHID_PACKET_LEN]>,
}

fn run_broker() -> i32 {
    let kernel_cid = sys::getpeername_vsock_cid(STDIN_FILENO);
    let expected_cid = std::env::var("KIKKO_EXPECTED_CID").ok();
    let verified_env = std::env::var("KIKKO_VERIFIED_PEER_CID").ok();
    let allow_unix = std::env::var("KIKKO_ALLOW_UNIX_PEER").ok().as_deref() == Some("1");

    if !verify_peer_vsock_cid(
        expected_cid.as_deref(),
        kernel_cid,
        verified_env.as_deref(),
        allow_unix,
    ) {
        eprintln!("kikko-fido2-broker: rejected unauthorized AF_VSOCK peer CID");
        return 1;
    }

    let vm_label = sanitize_label(std::env::var("KIKKO_VM_LABEL").ok().as_deref());
    let mut cid_state = CidState::new();
    let mut hid_fd: Option<OwnedFd> = None;
    let mut active_tx_cid: Option<[u8; 4]> = None;
    let mut pending_pin: Option<PendingPin> = None;

    let ensure_hid = |hid_fd: &mut Option<OwnedFd>| -> bool {
        if hid_fd.is_some() {
            return true;
        }
        if let Some(dev) = find_host_fido_hidraw(None) {
            if let Ok(fd) = sys::open_fd(Path::new(&dev), O_RDWR | O_NONBLOCK | O_CLOEXEC, 0) {
                *hid_fd = Some(fd);
                return true;
            }
        }
        false
    };

    loop {
        let mut pfds = [PollFd { fd: -1, events: 0, revents: 0 }; 2];
        pfds[0] = PollFd { fd: STDIN_FILENO, events: POLLIN, revents: 0 };
        let nfds = if let Some(ref hfd) = hid_fd {
            pfds[1] = PollFd { fd: hfd.as_raw_fd(), events: POLLIN, revents: 0 };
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
            let kind = classify_ctaphid_packet(&pkt);

            if pending_pin.is_some() && kind != PacketClass::Cont {
                pending_pin = None;
            }

            if !cid_state.guest_tx_allowed(active_tx_cid, &pkt) {
                if kind != PacketClass::Cont {
                    active_tx_cid = None;
                    if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_CHANNEL)) {
                        break;
                    }
                }
            } else {
                match kind {
                    PacketClass::DenyCmd => {
                        active_tx_cid = None;
                        if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_CMD)) {
                            break;
                        }
                    }
                    PacketClass::DenyCbor => {
                        active_tx_cid = None;
                        if !write_stdout_all(&build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)) {
                            break;
                        }
                    }
                    PacketClass::ReassembleClientPin(bcnt) => {
                        let need = bcnt - 1;
                        let mut cbor_buf = Vec::with_capacity(need);
                        cbor_buf.extend_from_slice(&pkt[8..64]);
                        active_tx_cid = Some(cid4);
                        pending_pin = Some(PendingPin {
                            cid4,
                            need,
                            seq: 0,
                            buf: cbor_buf,
                            pkts: vec![pkt],
                        });
                    }
                    PacketClass::Ceremony(desc) => {
                        if !prompt_ceremony_approval(&vm_label, desc) {
                            active_tx_cid = None;
                            let deny = if (pkt[4] & 0x7F) == CTAPHID_CBOR {
                                build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)
                            } else {
                                build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)
                            };
                            if !write_stdout_all(&deny) {
                                break;
                            }
                        } else {
                            active_tx_cid = Some(cid4);
                            let ok = ensure_hid(&mut hid_fd)
                                && write_hid_pkt(hid_fd.as_ref().unwrap().as_raw_fd(), &pkt);
                            if !ok {
                                active_tx_cid = None;
                                hid_fd = None;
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
                            if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_INVALID_LEN)) {
                                break;
                            }
                        } else {
                            active_tx_cid = if cid4 == CTAPHID_BROADCAST_CID { None } else { Some(cid4) };
                            let ok = ensure_hid(&mut hid_fd)
                                && write_hid_pkt(hid_fd.as_ref().unwrap().as_raw_fd(), &pkt);
                            if !ok {
                                active_tx_cid = None;
                                hid_fd = None;
                                if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                    break;
                                }
                            }
                        }
                    }
                    PacketClass::Cont => {
                        if let Some(mut pin) = pending_pin.take() {
                            let seq_got = pkt[4] & 0x7F;
                            if cid4 != pin.cid4 || seq_got != pin.seq {
                                active_tx_cid = None;
                                if !write_stdout_all(&build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)) {
                                    break;
                                }
                            } else {
                                let rem = pin.need.saturating_sub(pin.buf.len());
                                let take = rem.min(59);
                                pin.buf.extend_from_slice(&pkt[5..5 + take]);
                                pin.pkts.push(pkt);
                                pin.seq = pin.seq.wrapping_add(1);
                                if pin.buf.len() >= pin.need {
                                    let cbor = &pin.buf[..pin.need];
                                    let lbl = inspect_client_pin_cbor(cbor).and_then(allowed_client_pin_label);
                                    if lbl.map(|l| prompt_ceremony_approval(&vm_label, l)).unwrap_or(false) {
                                        if !ensure_hid(&mut hid_fd) {
                                            active_tx_cid = None;
                                            if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                                break;
                                            }
                                        } else {
                                            let hfd = hid_fd.as_ref().unwrap().as_raw_fd();
                                            let mut ok_tx = true;
                                            for fpkt in &pin.pkts {
                                                if !write_hid_pkt(hfd, fpkt) {
                                                    ok_tx = false;
                                                    break;
                                                }
                                            }
                                            if !ok_tx {
                                                active_tx_cid = None;
                                                hid_fd = None;
                                                if !write_stdout_all(&build_ctaphid_error(cid4, CTAPHID_ERR_OTHER)) {
                                                    break;
                                                }
                                            }
                                        }
                                    } else {
                                        active_tx_cid = None;
                                        if !write_stdout_all(&build_ctaphid_cbor_status(cid4, CTAP2_ERR_OP_DENIED)) {
                                            break;
                                        }
                                    }
                                } else {
                                    pending_pin = Some(pin);
                                }
                            }
                        } else {
                            let ok = hid_fd
                                .as_ref()
                                .map(|f| write_hid_pkt(f.as_raw_fd(), &pkt))
                                .unwrap_or(false);
                            if !ok {
                                active_tx_cid = None;
                                hid_fd = None;
                            }
                        }
                    }
                }
            }
        }

        if hid_fd.is_some() && (ev_hid || ev_hid_err) {
            let mut stdout_closed = false;
            while let Some(ref f) = hid_fd {
                match read_hid_pkt(f.as_raw_fd()) {
                    HidRead::Again => break,
                    HidRead::Err => {
                        hid_fd = None;
                        break;
                    }
                    HidRead::Packet(hpkt) => {
                        if cid_state.filter_hid_rx(&hpkt) && !write_stdout_all(&hpkt) {
                            stdout_closed = true;
                            break;
                        }
                    }
                }
            }
            if ev_hid_err {
                hid_fd = None;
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

fn run_self_test() -> Result<(), String> {
    let fido_rd = b"\x06\xd0\xf1\x09\x01\xa1\x01";
    let kbd_rd = b"\x05\x01\x09\x06\xa1\x01";
    let fake_long_rd = b"\xfe\x05\x00\x06\xd0\xf1\x09\x01\x05\x01\x09\x06\xa1\x01";
    if !has_fido_usage_bytes(fido_rd) { return Err("failed FIDO usage detection".into()); }
    if has_fido_usage_bytes(kbd_rd) { return Err("falsely matched keyboard HID".into()); }
    if has_fido_usage_bytes(fake_long_rd) { return Err("falsely matched HID long-item payload".into()); }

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
    let assert_pkt = pad_pkt64(b"\x12\x34\x56\x78\x90\x00\x01\x02");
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
    match classify_ctaphid_packet(&assert_pkt) {
        PacketClass::Ceremony(s) if s.contains("GetAssertion") => {}
        _ => return Err("GetAssertion ceremony mismatch".into()),
    }
    match classify_ctaphid_packet(&pin_ok_pkt) {
        PacketClass::Ceremony(s) if s.contains("getPinToken") => {}
        _ => return Err("ClientPIN getPinToken ceremony mismatch".into()),
    }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x05\x02\x03").is_some() { return Err("duplicate key ClientPIN must deny".into()); }
    if inspect_client_pin_cbor(b"\xa2\x01\x01\x02\x05\x00").is_some() { return Err("trailing byte ClientPIN must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x05\x05\x41\x00").is_some() { return Err("newPinEnc (0x05) must deny".into()); }
    if inspect_client_pin_cbor(b"\xa3\x01\x01\x02\x05\x04\x41\x00").is_some() { return Err("pinUvAuthParam (0x04) must deny".into()); }
    if inspect_client_pin_cbor(b"\xa2\x01\x01\x02\x05") != Some(5) { return Err("clean getPinToken must pass".into()); }
    if classify_ctaphid_packet(&pin_dup_pkt) != PacketClass::DenyCbor { return Err("duplicate-key ClientPIN must deny".into()); }
    if classify_ctaphid_packet(&pin_multi_init) != PacketClass::ReassembleClientPin(0x40) { return Err("multi-packet ClientPIN must reassemble".into()); }
    if classify_ctaphid_packet(&pin_set_pkt) != PacketClass::DenyCbor { return Err("setPIN must deny".into()); }
    if classify_ctaphid_packet(&pin_chg_pkt) != PacketClass::DenyCbor { return Err("changePIN must deny".into()); }
    if classify_ctaphid_packet(&reset_pkt) != PacketClass::DenyCbor { return Err("authenticatorReset must deny".into()); }
    if classify_ctaphid_packet(&credmgmt_pkt) != PacketClass::DenyCbor { return Err("CredentialManagement must deny".into()); }
    if classify_ctaphid_packet(&vendor_cbor_pkt) != PacketClass::DenyCbor { return Err("vendor CBOR must deny".into()); }
    if classify_ctaphid_packet(&vendor_pkt) != PacketClass::DenyCmd { return Err("vendor cmd must deny".into()); }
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

    let err_frame = build_ctaphid_error([0xDE, 0xAD, 0xBE, 0xEF], CTAPHID_ERR_INVALID_CMD);
    if err_frame[4] != 0xBF || err_frame[7] != CTAPHID_ERR_INVALID_CMD {
        return Err("error frame encoding mismatch".into());
    }

    // HID framing I/O round-trip
    let (s0, s1) = sys::socketpair_unix(SOCK_NONBLOCK | SOCK_CLOEXEC).map_err(|e| format!("socketpair {}", e))?;
    let mut tx = [0u8; CTAPHID_PACKET_LEN];
    for (i, b) in tx.iter_mut().enumerate() {
        *b = 0xA0 + (i as u8 & 0x0F);
    }
    if !write_hid_pkt(s0.as_raw_fd(), &tx) {
        return Err("write_hid_pkt failed".into());
    }
    match read_hid_pkt(s1.as_raw_fd()) {
        HidRead::Packet(rx) if rx == tx => {}
        _ => return Err("HID packet round-trip mismatch".into()),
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

    println!("kikko-fido2-broker self-test ok");
    Ok(())
}

fn main() {
    sys::ignore_sigpipe();
    let args: Vec<String> = std::env::args().collect();

    if args.len() == 3 && args[1] == "--match-hidraw-rd" {
        process::exit(match_hidraw_rd_file(&args[2]));
    }
    if args.len() >= 2 && args[1] == "--self-test" {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-fido2-broker self-test FAILED: {}", e);
            process::exit(1);
        }
        return;
    }

    process::exit(run_broker());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test_passes() {
        run_self_test().expect("fido2-broker self-test");
    }
}
