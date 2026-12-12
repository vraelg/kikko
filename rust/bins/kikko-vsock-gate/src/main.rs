//! Kikko Static-PIE musl Kernel-Authenticated AF_VSOCK & Per-VM UDS Gatekeeper.
//!
//! Modes:
//!   1. `kikko-vsock-gate --listen <vsock_port> <expected_cid|any> [--max-children N] [--rate-limit-ms MS] [--upstream-uid UID] {--unix <sock> | --exec <prog> [args...]}`
//!   2. `kikko-vsock-gate --listen-unix <uds_path> <expected_uid|any> [--mode 0600|0660] [--max-children N] [--rate-limit-ms MS] [--upstream-uid UID] {--unix <sock> | --exec <prog> [args...]}`
//!   3. `kikko-vsock-gate --connect <cid> <port> [--timeout-ms MS] [--max-bytes N]`
//!   4. `kikko-vsock-gate --ch-connect <ch_vsock_uds> <port> [--upstream-uid UID] [--timeout-ms MS] [--max-bytes N]`
//!   5. `kikko-vsock-gate --peer-cid`
//!   6. `kikko-vsock-gate --scrub-clip` (linear O(N) UTF-8/C0/C1/CR/bidi/Unicode-Tag clipboard scrubber)
//!   7. `kikko-vsock-gate --validate-url` (strict RFC 3986 + SSRF validator printing URL & full preview)
//!   8. `kikko-vsock-gate <expected_cid> <unix_sock>`

use std::ffi::{CString, c_char, c_int, c_void};
use std::fs;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::process;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, AF_VSOCK, EAGAIN, EINTR, ENOTSOCK, EWOULDBLOCK, F_GETFL, F_SETFL, O_NONBLOCK,
    POLLERR, POLLHUP, POLLIN, POLLNVAL, POLLOUT, PollFd, SA_NOCLDSTOP, SHUT_WR, SIGCHLD, SIGINT,
    SIGPIPE, SIGTERM, SOCK_CLOEXEC, SOCK_NONBLOCK, STDIN_FILENO, STDOUT_FILENO, SockaddrStorage,
    SockaddrVm, WNOHANG,
};

const MAX_CONCURRENT_CHILDREN: usize = 64;
const HALF_CLOSE_DRAIN_TIMEOUT_MS: u64 = 30_000;

static STOP_REQUESTED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop_signal(_sig: c_int) {
    STOP_REQUESTED.store(true, Ordering::Release);
}

fn resolve_exec_path(prog: &str) -> Option<CString> {
    if prog.contains('/') {
        return CString::new(prog).ok();
    }
    let path_var = std::env::var("PATH").unwrap_or_else(|_| "/run/current-system/sw/bin:/usr/bin:/bin".into());
    for dir in path_var.split(':') {
        if dir.is_empty() {
            continue;
        }
        let cand = format!("{}/{}", dir.trim_end_matches('/'), prog);
        if let Ok(meta) = fs::metadata(&cand) {
            if meta.is_file() && (meta.mode() & 0o111) != 0 {
                return CString::new(cand).ok();
            }
        }
    }
    None
}

fn build_envp_with_peer(key: &str, val: u32) -> Option<Vec<CString>> {
    let mut entries = Vec::new();
    for (k, v) in std::env::vars() {
        if k == key {
            continue;
        }
        if let Ok(cs) = CString::new(format!("{}={}", k, v)) {
            entries.push(cs);
        }
    }
    entries.push(CString::new(format!("{}={}", key, val)).ok()?);
    Some(entries)
}

fn parse_u32_strict(s: &str) -> Option<u32> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u32>().ok()
}

fn parse_u64_strict(s: &str) -> Option<u64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u64>().ok()
}

fn check_vsock_peer(want_cid: &str, ss: &SockaddrStorage, len: u32) -> Option<u32> {
    let peer_cid = sys::extract_vsock_cid(ss, len)?;
    if want_cid == "any" {
        return Some(peer_cid);
    }
    let want = parse_u32_strict(want_cid)?;
    if peer_cid == want { Some(peer_cid) } else { None }
}

fn check_unix_peer_uid(want_uid: &str, fd: RawFd) -> Option<u32> {
    let cred = sys::get_peer_cred(fd).ok()?;
    if want_uid == "any" {
        return Some(cred.uid);
    }
    let want = parse_u32_strict(want_uid)?;
    if cred.uid == want { Some(cred.uid) } else { None }
}

fn half_close_output(out_fd: RawFd, in_fd: RawFd, out_closed: &mut bool) {
    if *out_closed {
        return;
    }
    if unsafe { sys::shutdown(out_fd, SHUT_WR) } < 0 && sys::last_errno() == ENOTSOCK && out_fd != in_fd {
        unsafe { sys::close(out_fd) };
    }
    *out_closed = true;
}

fn write_full_fd_deadline(fd: RawFd, buf: &[u8], deadline: Instant) -> bool {
    let mut off = 0usize;
    while off < buf.len() {
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        let w = unsafe { sys::write(fd, buf[off..].as_ptr() as *const c_void, buf.len() - off) };
        if w < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                let rem = deadline
                    .saturating_duration_since(Instant::now())
                    .as_millis()
                    .min(i32::MAX as u128) as c_int;
                if rem <= 0 {
                    return false;
                }
                let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
                let pr = loop {
                    pfd.revents = 0;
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

fn write_full_fd(fd: RawFd, buf: &[u8]) -> bool {
    write_full_fd_deadline(fd, buf, Instant::now() + Duration::from_secs(5))
}

/// Full-duplex non-blocking stream pump between `(in_a, out_a)` and `sock_b`
/// with symmetric half-close drain, optional un-resettable wall-clock limit,
/// and optional per-direction byte limit (`max_bytes`, capped on Guest -> Host reads).
/// Returns `true` on clean completion, `false` if `max_wall_ms` expired.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PumpOutcome {
    Ok,
    TimedOut,
    Truncated,
}

fn pump_bidirectional_with_limits(
    in_a: RawFd,
    out_a: RawFd,
    sock_b: RawFd,
    max_wall_ms: Option<u64>,
    max_bytes: Option<u64>,
) -> PumpOutcome {
    let mut a_to_b = vec![0u8; 32768];
    let mut a2b_off = 0usize;
    let mut a2b_len = 0usize;
    let mut b_to_a = vec![0u8; 32768];
    let mut b2a_off = 0usize;
    let mut b2a_len = 0usize;
    let mut b_read_total = 0u64;

    let _ = sys::set_nonblock(in_a);
    if out_a != in_a {
        let _ = sys::set_nonblock(out_a);
    }
    let _ = sys::set_nonblock(sock_b);

    let mut a_eof = false;
    let mut b_eof = false;
    let mut b_wr_closed = false;
    let mut a_wr_closed = false;
    let mut drain_deadline: Option<Instant> = None;
    let wall_deadline: Option<Instant> = max_wall_ms.map(|ms| Instant::now() + Duration::from_millis(ms));
    let mut timed_out = false;
    let mut truncated = false;

    while !b_wr_closed || !a_wr_closed {
        if a_eof && a2b_off == a2b_len && !b_wr_closed {
            half_close_output(sock_b, sock_b, &mut b_wr_closed);
        }
        if b_eof && b2a_off == b2a_len && !a_wr_closed {
            half_close_output(out_a, in_a, &mut a_wr_closed);
        }
        if b_wr_closed && a_wr_closed {
            break;
        }

        let now = Instant::now();
        if let Some(wdl) = wall_deadline {
            if now >= wdl {
                timed_out = true;
                break;
            }
        }

        let mut timeout_ms: c_int = if a_eof || b_eof {
            let dl = *drain_deadline.get_or_insert_with(|| now + Duration::from_millis(HALF_CLOSE_DRAIN_TIMEOUT_MS));
            if now >= dl {
                break;
            }
            dl.duration_since(now).as_millis().min(i32::MAX as u128) as c_int
        } else {
            5000
        };
        if let Some(wdl) = wall_deadline {
            let rem = wdl.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
            timeout_ms = timeout_ms.min(rem);
        }

        let mut pfds = [PollFd { fd: -1, events: 0, revents: 0 }; 3];
        let mut n = 0usize;
        let mut idx_in_a: Option<usize> = None;
        let mut idx_out_a: Option<usize> = None;
        let mut idx_b: Option<usize> = None;

        if in_a == out_a {
            let mut ev = 0;
            if !a_eof && a2b_len < a_to_b.len() {
                ev |= POLLIN;
            }
            if !a_wr_closed && b2a_off < b2a_len {
                ev |= POLLOUT;
            }
            if ev != 0 {
                idx_in_a = Some(n);
                idx_out_a = Some(n);
                pfds[n] = PollFd { fd: in_a, events: ev, revents: 0 };
                n += 1;
            }
        } else {
            if !a_eof && a2b_len < a_to_b.len() {
                idx_in_a = Some(n);
                pfds[n] = PollFd { fd: in_a, events: POLLIN, revents: 0 };
                n += 1;
            }
            if !a_wr_closed && b2a_off < b2a_len {
                idx_out_a = Some(n);
                pfds[n] = PollFd { fd: out_a, events: POLLOUT, revents: 0 };
                n += 1;
            }
        }
        {
            let mut ev = 0;
            if !b_eof && b2a_len < b_to_a.len() {
                ev |= POLLIN;
            }
            if !b_wr_closed && a2b_off < a2b_len {
                ev |= POLLOUT;
            }
            if ev != 0 {
                idx_b = Some(n);
                pfds[n] = PollFd { fd: sock_b, events: ev, revents: 0 };
                n += 1;
            }
        }
        if n == 0 {
            break;
        }

        let r = unsafe { sys::poll(pfds.as_mut_ptr(), n as _, timeout_ms) };
        if r < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if r == 0 {
            continue;
        }

        let mut made_progress = false;

        if let Some(i) = idx_in_a {
            let rev = pfds[i].revents;
            if (rev & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                if (rev & POLLNVAL) != 0 {
                    a_eof = true;
                } else if !a_eof && a2b_len < a_to_b.len() {
                    let nr = unsafe {
                        sys::read(in_a, a_to_b[a2b_len..].as_mut_ptr() as *mut c_void, a_to_b.len() - a2b_len)
                    };
                    if nr > 0 {
                        a2b_len += nr as usize;
                        made_progress = true;
                    } else if nr == 0 {
                        a_eof = true;
                    } else {
                        let err = sys::last_errno();
                        if err != EINTR && err != EAGAIN && err != EWOULDBLOCK {
                            a_eof = true;
                        }
                    }
                }
            }
        }
        if let Some(i) = idx_b {
            let rev = pfds[i].revents;
            if (rev & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                if (rev & POLLNVAL) != 0 {
                    b_eof = true;
                } else if !b_eof && b2a_len < b_to_a.len() {
                    let mut cap = b_to_a.len() - b2a_len;
                    if let Some(lim) = max_bytes {
                        // Allow reading 1 probe byte beyond `lim` so exact-size payloads pass
                        // while any oversized peer payload fails closed with `PumpOutcome::Truncated`.
                        let probe_cap = lim.saturating_add(1).saturating_sub(b_read_total);
                        if probe_cap == 0 {
                            b_eof = true;
                            cap = 0;
                        } else {
                            cap = cap.min(probe_cap as usize);
                        }
                    }
                    if cap > 0 {
                        let nr = unsafe {
                            sys::read(sock_b, b_to_a[b2a_len..].as_mut_ptr() as *mut c_void, cap)
                        };
                        if nr > 0 {
                            let got = nr as usize;
                            if let Some(lim) = max_bytes {
                                let rem_allowed = lim.saturating_sub(b_read_total) as usize;
                                let keep = got.min(rem_allowed);
                                b2a_len += keep;
                                b_read_total = b_read_total.saturating_add(got as u64);
                                if b_read_total > lim {
                                    truncated = true;
                                    b_eof = true;
                                }
                            } else {
                                b2a_len += got;
                                b_read_total = b_read_total.saturating_add(got as u64);
                            }
                            made_progress = true;
                        } else if nr == 0 {
                            b_eof = true;
                        } else {
                            let err = sys::last_errno();
                            if err != EINTR && err != EAGAIN && err != EWOULDBLOCK {
                                b_eof = true;
                            }
                        }
                    }
                }
            }
        }
        if let Some(i) = idx_b {
            let rev = pfds[i].revents;
            if !b_wr_closed && a2b_off < a2b_len && (rev & (POLLOUT | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                let nw = unsafe {
                    sys::write(sock_b, a_to_b[a2b_off..a2b_len].as_ptr() as *const c_void, a2b_len - a2b_off)
                };
                if nw > 0 {
                    a2b_off += nw as usize;
                    made_progress = true;
                    if a2b_off == a2b_len {
                        a2b_off = 0;
                        a2b_len = 0;
                    }
                } else {
                    let err = if nw < 0 { sys::last_errno() } else { 0 };
                    if nw == 0 || (err != EINTR && err != EAGAIN && err != EWOULDBLOCK) {
                        a_eof = true;
                        a2b_off = 0;
                        a2b_len = 0;
                        b_wr_closed = true;
                    }
                }
            }
        }
        if let Some(i) = idx_out_a {
            let rev = pfds[i].revents;
            if !a_wr_closed && b2a_off < b2a_len && (rev & (POLLOUT | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                let nw = unsafe {
                    sys::write(out_a, b_to_a[b2a_off..b2a_len].as_ptr() as *const c_void, b2a_len - b2a_off)
                };
                if nw > 0 {
                    b2a_off += nw as usize;
                    made_progress = true;
                    if b2a_off == b2a_len {
                        b2a_off = 0;
                        b2a_len = 0;
                    }
                } else {
                    let err = if nw < 0 { sys::last_errno() } else { 0 };
                    if nw == 0 || (err != EINTR && err != EAGAIN && err != EWOULDBLOCK) {
                        b_eof = true;
                        b2a_off = 0;
                        b2a_len = 0;
                        a_wr_closed = true;
                    }
                }
            }
        }

        if made_progress && drain_deadline.is_some() {
            drain_deadline = Some(Instant::now() + Duration::from_millis(HALF_CLOSE_DRAIN_TIMEOUT_MS));
        }
    }
    if timed_out {
        PumpOutcome::TimedOut
    } else if truncated {
        PumpOutcome::Truncated
    } else {
        PumpOutcome::Ok
    }
}

fn pump_bidirectional(in_a: RawFd, out_a: RawFd, sock_b: RawFd) {
    let _ = pump_bidirectional_with_limits(in_a, out_a, sock_b, None, None);
}

// =============================================================================
// Linear O(N) Clipboard Scrubber & Strict Rust URL/SSRF Validator
// =============================================================================

const MAX_CLIP_SCRUB_BYTES: usize = 4 * 1024 * 1024;
const MAX_URL_LEN: usize = 2048;

fn is_forbidden_clip_char(ch: char) -> bool {
    let cp = ch as u32;
    if ch == '\t' || ch == '\n' {
        return false;
    }
    cp < 0x20
        || cp == 0x7F
        || (0x80..=0x9F).contains(&cp)
        || (0x200B..=0x200F).contains(&cp)
        || (0x2028..=0x202E).contains(&cp)
        || (0x2066..=0x2069).contains(&cp)
        || (0xE0000..=0xE007F).contains(&cp)
        || matches!(cp, 0x034F | 0x061C | 0xFEFF)
}

/// Single-pass strict `O(N)` clipboard sanitizer.
/// Strips ANSI CSI/OSC escape sequences, C0 controls (including `\r` and `ESC`,
/// preserving only `\t` and `\n`), DEL, C1 (`U+0080..U+009F`), bidi/zero-width
/// spoofing controls, BOM, Unicode Tags (`U+E0000..U+E007F`), and raw invalid
/// UTF-8 byte sequences (making interleaved byte-reassembly attacks impossible).
fn scrub_clipboard_bytes(input: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(input.len());
    let mut i = 0usize;
    let n = input.len();
    while i < n {
        let b = input[i];
        // Strip ANSI escape sequences in O(N) before decoding characters
        if b == 0x1B {
            if i + 1 < n && input[i + 1] == b'[' {
                // CSI: ESC [ params intermediates final(0x40..=0x7E)
                i += 2;
                while i < n && !(0x40..=0x7E).contains(&input[i]) {
                    i += 1;
                }
                if i < n {
                    i += 1;
                }
                continue;
            } else if i + 1 < n && input[i + 1] == b']' {
                // OSC: ESC ] ... (BEL | ESC \)
                i += 2;
                while i < n {
                    if input[i] == 0x07 {
                        i += 1;
                        break;
                    }
                    if input[i] == 0x1B && i + 1 < n && input[i + 1] == b'\\' {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
            i += 1;
            continue;
        }
        if b < 0x80 {
            let ch = b as char;
            if !is_forbidden_clip_char(ch) {
                out.push(b);
            }
            i += 1;
            continue;
        }
        // Decode one valid UTF-8 codepoint directly from `&input[i..]`; drop invalid bytes immediately.
        let max_w = (n - i).min(4);
        let mut matched: Option<(char, usize)> = None;
        for w in 2..=max_w {
            if let Ok(s) = std::str::from_utf8(&input[i..i + w]) {
                if let Some(ch) = s.chars().next() {
                    if ch.len_utf8() == w {
                        matched = Some((ch, w));
                    }
                }
                break;
            }
        }
        if let Some((ch, w)) = matched {
            if !is_forbidden_clip_char(ch) {
                out.extend_from_slice(&input[i..i + w]);
            }
            i += w;
        } else {
            // Invalid UTF-8 lead or stray continuation byte: drop immediately so it can
            // never recombine with subsequent bytes into a C1/bidi sequence.
            i += 1;
        }
    }
    out
}

fn cmd_scrub_clip() -> i32 {
    let mut raw = Vec::new();
    let mut buf = [0u8; 32768];
    loop {
        let nr = unsafe { sys::read(STDIN_FILENO, buf.as_mut_ptr() as *mut c_void, buf.len()) };
        if nr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return 1;
        }
        if nr == 0 {
            break;
        }
        let got = nr as usize;
        if raw.len().saturating_add(got) > MAX_CLIP_SCRUB_BYTES {
            eprintln!("kikko-vsock-gate: clipboard payload exceeds 4 MiB limit");
            return 3;
        }
        raw.extend_from_slice(&buf[..got]);
    }
    let clean = scrub_clipboard_bytes(&raw);
    if !write_full_fd(STDOUT_FILENO, &clean) {
        return 1;
    }
    0
}

// =============================================================================
// Strict Linear Unified-Diff / Patch Airlock Gate (`--validate-patch`)
// =============================================================================

const MAX_PATCH_BYTES: usize = 4 * 1024 * 1024;
const MAX_HUNK_LINES: usize = 100_000;

#[derive(Debug, PartialEq, Eq)]
struct PatchSummary {
    files: usize,
    hunks: usize,
    added: usize,
    removed: usize,
}

fn validate_patch_path(raw: &str) -> Result<(), String> {
    if raw.is_empty() || raw.len() > 512 {
        return Err("patch path empty or > 512 bytes".into());
    }
    if raw.starts_with('/') || raw.ends_with('/') || raw.contains("//") || raw.contains('\\') || raw.contains('"') {
        return Err(format!("forbidden path syntax or C-quoting in '{}'", raw));
    }
    if !raw
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'/' | b'@' | b'+' | b'-'))
    {
        return Err(format!("disallowed character in patch path '{}'", raw));
    }
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(format!("path traversal segment in '{}'", raw));
        }
        let lower = seg.to_ascii_lowercase();
        let trimmed = lower.trim_end_matches('.');
        if matches!(
            trimmed,
            ".git"
                | ".github"
                | ".gitconfig"
                | ".git-credentials"
                | ".githooks"
                | ".gitmodules"
                | ".gitattributes"
                | ".husky"
                | ".cargo"
                | ".npmrc"
                | ".config"
                | ".helix"
                | ".agents"
                | ".local"
                | ".envrc"
                | ".direnv"
                | ".vscode"
                | ".nvim.lua"
                | ".exrc"
                | ".vimrc"
                | ".bashrc"
                | ".bash_profile"
                | ".profile"
                | ".zshrc"
                | ".zshenv"
                | ".ssh"
                | ".gnupg"
        ) {
            return Err(format!("forbidden execution/hook path segment '{}' in '{}'", seg, raw));
        }
    }
    Ok(())
}

fn parse_diff_git_line(line: &str) -> Result<String, String> {
    let rest = line
        .strip_prefix("diff --git a/")
        .ok_or_else(|| format!("expected 'diff --git a/<p> b/<p>', got: {}", line))?;
    let (pa, pb) = rest
        .split_once(" b/")
        .ok_or_else(|| format!("malformed diff --git header: {}", line))?;
    validate_patch_path(pa)?;
    validate_patch_path(pb)?;
    if pa != pb {
        return Err(format!("path mismatch / rename forbidden in diff --git: '{}' vs '{}'", pa, pb));
    }
    Ok(pa.to_string())
}

fn parse_hunk_range(spec: &str, prefix: char) -> Result<usize, String> {
    let rest = spec
        .strip_prefix(prefix)
        .ok_or_else(|| format!("malformed hunk range '{}'", spec))?;
    let (start_s, cnt_s) = match rest.split_once(',') {
        Some((a, b)) => (a, Some(b)),
        None => (rest, None),
    };
    let _start = parse_u64_strict(start_s).ok_or_else(|| format!("invalid hunk start '{}'", start_s))?;
    let cnt = match cnt_s {
        Some(c) => parse_u64_strict(c).ok_or_else(|| format!("invalid hunk count '{}'", c))? as usize,
        None => 1usize,
    };
    if cnt > MAX_HUNK_LINES {
        return Err(format!("hunk line count {} exceeds cap {}", cnt, MAX_HUNK_LINES));
    }
    Ok(cnt)
}

fn parse_hunk_header(line: &str) -> Result<(usize, usize), String> {
    let rest = line
        .strip_prefix("@@ ")
        .ok_or_else(|| format!("malformed hunk header: {}", line))?;
    let end_idx = rest
        .find(" @@")
        .ok_or_else(|| format!("unterminated hunk header: {}", line))?;
    let body = &rest[..end_idx];
    let mut parts = body.split(' ');
    let old_s = parts.next().ok_or("missing old hunk range")?;
    let new_s = parts.next().ok_or("missing new hunk range")?;
    if parts.next().is_some() {
        return Err(format!("extra tokens in hunk header: {}", line));
    }
    Ok((parse_hunk_range(old_s, '-')?, parse_hunk_range(new_s, '+')?))
}

fn is_valid_git_hex(s: &str) -> bool {
    (7..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn validate_mode_str(mode: &str, allow_exec: bool, is_old_or_del: bool) -> Result<(), String> {
    match mode {
        "100644" => Ok(()),
        "100755" if allow_exec || is_old_or_del => Ok(()),
        "100755" => Err("executable file mode 100755 rejected (pass --allow-exec-mode to permit)".into()),
        "120000" => Err("symlink mode 120000 forbidden in patch airlock".into()),
        "160000" => Err("gitlink/submodule mode 160000 forbidden in patch airlock".into()),
        other => Err(format!("disallowed git file mode '{}'", other)),
    }
}

/// Fail-closed linear finite-state unified-diff validator for the Guest -> Host patch airlock.
/// Rejects binary patches, symlinks (`120000`), submodules (`160000`), renames/copies,
/// C-quoted paths, `.git*`/hook/dotfile segments, unparsed preambles, hunk line-count
/// mismatches, CR/NUL/ANSI/C0/C1/BiDi/Unicode-Tag/invalid-UTF-8 bytes, and >4 MiB payloads.
fn validate_patch_strict(input: &[u8], allow_exec_mode: bool) -> Result<PatchSummary, String> {
    if input.is_empty() {
        return Err("empty patch payload".into());
    }
    if input.len() > MAX_PATCH_BYTES {
        return Err(format!("patch exceeds {} byte cap", MAX_PATCH_BYTES));
    }
    let text = std::str::from_utf8(input).map_err(|_| "patch is not valid UTF-8".to_string())?;
    for ch in text.chars() {
        if ch == '\r' || ch == '\x1b' || is_forbidden_clip_char(ch) {
            return Err(format!("forbidden control/bidi/escape character U+{:04X} in patch", ch as u32));
        }
    }

    enum State {
        ExpectDiff,
        Headers {
            path: String,
            is_new: bool,
            is_del: bool,
            saw_minus: bool,
        },
        ExpectHunk {
            had_hunk: bool,
        },
        InHunk {
            old_rem: usize,
            new_rem: usize,
        },
    }

    let mut state = State::ExpectDiff;
    let mut files = 0usize;
    let mut hunks = 0usize;
    let mut added = 0usize;
    let mut removed = 0usize;

    let body = text.strip_suffix('\n').unwrap_or(text);
    for (idx, line) in body.split('\n').enumerate() {
        let lno = idx + 1;
        match state {
            State::ExpectDiff => {
                let p = parse_diff_git_line(line).map_err(|e| format!("line {}: {}", lno, e))?;
                files += 1;
                state = State::Headers { path: p, is_new: false, is_del: false, saw_minus: false };
            }
            State::Headers { ref path, ref mut is_new, ref mut is_del, ref mut saw_minus } => {
                if !*saw_minus {
                    if let Some(m) = line.strip_prefix("old mode ") {
                        validate_mode_str(m, allow_exec_mode, true)
                            .map_err(|e| format!("line {}: {}", lno, e))?;
                    } else if let Some(m) = line.strip_prefix("new mode ") {
                        validate_mode_str(m, allow_exec_mode, false)
                            .map_err(|e| format!("line {}: {}", lno, e))?;
                    } else if let Some(m) = line.strip_prefix("new file mode ") {
                        validate_mode_str(m, allow_exec_mode, false)
                            .map_err(|e| format!("line {}: {}", lno, e))?;
                        *is_new = true;
                    } else if let Some(m) = line.strip_prefix("deleted file mode ") {
                        validate_mode_str(m, allow_exec_mode, true)
                            .map_err(|e| format!("line {}: {}", lno, e))?;
                        *is_del = true;
                    } else if let Some(rest) = line.strip_prefix("index ") {
                        let mut parts = rest.split(' ');
                        let hashes = parts.next().ok_or_else(|| format!("line {}: empty index header", lno))?;
                        let (h1, h2) = hashes
                            .split_once("..")
                            .ok_or_else(|| format!("line {}: malformed index range", lno))?;
                        if !is_valid_git_hex(h1) || !is_valid_git_hex(h2) {
                            return Err(format!("line {}: invalid index hex", lno));
                        }
                        if let Some(m) = parts.next() {
                            validate_mode_str(m, allow_exec_mode, true)
                                .map_err(|e| format!("line {}: {}", lno, e))?;
                        }
                        if parts.next().is_some() {
                            return Err(format!("line {}: extra tokens in index header", lno));
                        }
                    } else if line == "--- /dev/null" {
                        if !*is_new {
                            return Err(format!("line {}: '--- /dev/null' without new file mode", lno));
                        }
                        *saw_minus = true;
                    } else if let Some(p) = line.strip_prefix("--- a/") {
                        if p != path {
                            return Err(format!("line {}: '--- a/{}' desynced from diff header '{}'", lno, p, path));
                        }
                        *saw_minus = true;
                    } else if line.starts_with("diff --git ") && (*is_new || *is_del) {
                        // Clean 0-byte created/deleted file without text hunks
                        let np = parse_diff_git_line(line).map_err(|e| format!("line {}: {}", lno, e))?;
                        files += 1;
                        state = State::Headers { path: np, is_new: false, is_del: false, saw_minus: false };
                    } else {
                        return Err(format!("line {}: disallowed or unexpected patch header: {}", lno, line));
                    }
                } else {
                    if line == "+++ /dev/null" {
                        if !*is_del {
                            return Err(format!("line {}: '+++ /dev/null' without deleted file mode", lno));
                        }
                    } else if let Some(p) = line.strip_prefix("+++ b/") {
                        if p != path {
                            return Err(format!("line {}: '+++ b/{}' desynced from diff header '{}'", lno, p, path));
                        }
                    } else {
                        return Err(format!("line {}: expected '+++ b/{}' after '---', got: {}", lno, path, line));
                    }
                    state = State::ExpectHunk { had_hunk: false };
                }
            }
            State::ExpectHunk { had_hunk } => {
                if line.starts_with("@@ ") {
                    let (old_cnt, new_cnt) = parse_hunk_header(line).map_err(|e| format!("line {}: {}", lno, e))?;
                    hunks += 1;
                    state = if old_cnt == 0 && new_cnt == 0 {
                        State::ExpectHunk { had_hunk: true }
                    } else {
                        State::InHunk { old_rem: old_cnt, new_rem: new_cnt }
                    };
                } else if had_hunk && line.starts_with("diff --git ") {
                    let np = parse_diff_git_line(line).map_err(|e| format!("line {}: {}", lno, e))?;
                    files += 1;
                    state = State::Headers { path: np, is_new: false, is_del: false, saw_minus: false };
                } else {
                    return Err(format!("line {}: unexpected content outside hunk: {}", lno, line));
                }
            }
            State::InHunk { mut old_rem, mut new_rem } => {
                if line == "\\ No newline at end of file" {
                    // Valid git unified-diff trailer; does not change hunk counts
                } else if let Some(b) = line.as_bytes().first() {
                    match b {
                        b' ' => {
                            if old_rem == 0 || new_rem == 0 {
                                return Err(format!("line {}: context line exceeds hunk count", lno));
                            }
                            old_rem -= 1;
                            new_rem -= 1;
                        }
                        b'-' => {
                            if old_rem == 0 {
                                return Err(format!("line {}: deletion line exceeds hunk count", lno));
                            }
                            old_rem -= 1;
                            removed += 1;
                        }
                        b'+' => {
                            if new_rem == 0 {
                                return Err(format!("line {}: addition line exceeds hunk count", lno));
                            }
                            new_rem -= 1;
                            added += 1;
                        }
                        _ => return Err(format!("line {}: invalid hunk line prefix", lno)),
                    }
                } else {
                    return Err(format!("line {}: empty unprefixed line inside hunk", lno));
                }
                state = if old_rem == 0 && new_rem == 0 {
                    State::ExpectHunk { had_hunk: true }
                } else {
                    State::InHunk { old_rem, new_rem }
                };
            }
        }
    }

    match state {
        State::ExpectHunk { had_hunk: true } => Ok(PatchSummary { files, hunks, added, removed }),
        State::Headers { is_new, is_del, saw_minus: false, .. } if is_new || is_del => {
            Ok(PatchSummary { files, hunks, added, removed })
        }
        _ => Err("truncated or incomplete patch at EOF".into()),
    }
}

fn cmd_validate_patch(allow_exec_mode: bool) -> i32 {
    let mut raw = Vec::new();
    let mut buf = [0u8; 32768];
    loop {
        let nr = unsafe { sys::read(STDIN_FILENO, buf.as_mut_ptr() as *mut c_void, buf.len()) };
        if nr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return 1;
        }
        if nr == 0 {
            break;
        }
        let got = nr as usize;
        if raw.len().saturating_add(got) > MAX_PATCH_BYTES {
            eprintln!("kikko-vsock-gate: patch payload exceeds 4 MiB limit");
            return 3;
        }
        raw.extend_from_slice(&buf[..got]);
    }
    match validate_patch_strict(&raw, allow_exec_mode) {
        Ok(_) => {
            if !write_full_fd(STDOUT_FILENO, &raw) {
                return 1;
            }
            0
        }
        Err(e) => {
            eprintln!("kikko-vsock-gate --validate-patch REJECTED: {}", e);
            1
        }
    }
}

fn is_valid_rfc3986_tail_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'.' | b'_' | b'~' | b'-' | b':' | b'/' | b'?' | b'#' | b'[' | b']'
                | b'@' | b'!' | b'$' | b'&' | b'\'' | b'(' | b')' | b'*' | b'+'
                | b',' | b';' | b'=' | b'%'
        )
}

fn parse_strict_ipv4(host: &str) -> Option<[u8; 4]> {
    let mut parts = host.split('.');
    let mut octs = [0u8; 4];
    for slot in &mut octs {
        let s = parts.next()?;
        if s.is_empty() || s.len() > 3 || !s.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        if s.len() > 1 && s.starts_with('0') {
            return None;
        }
        *slot = s.parse::<u8>().ok()?;
    }
    if parts.next().is_some() {
        return None;
    }
    Some(octs)
}

fn is_blocked_ipv4(o: [u8; 4]) -> bool {
    o[0] == 0
        || o[0] == 10
        || o[0] == 127
        || o[0] >= 224
        || (o[0] == 100 && (64..=127).contains(&o[1]))
        || (o[0] == 169 && o[1] == 254)
        || (o[0] == 172 && (16..=31).contains(&o[1]))
        || (o[0] == 192 && o[1] == 168)
        || (o[0] == 198 && (o[1] == 18 || o[1] == 19))
}

fn is_valid_public_fqdn(host: &str) -> bool {
    if host.is_empty() || host.len() > 253 {
        return false;
    }
    let labels: Vec<&str> = host.split('.').collect();
    if labels.len() < 2 {
        return false;
    }
    let tld = labels[labels.len() - 1];
    if tld.len() < 2 || tld.len() > 63 || !tld.bytes().all(|b| b.is_ascii_lowercase()) {
        return false;
    }
    for lab in &labels {
        if lab.is_empty() || lab.len() > 63 {
            return false;
        }
        let bs = lab.as_bytes();
        if !bs[0].is_ascii_alphanumeric() || !bs[bs.len() - 1].is_ascii_alphanumeric() {
            return false;
        }
        if !bs.iter().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-') {
            return false;
        }
    }
    !matches!(tld, "localhost" | "local" | "localdomain" | "internal" | "lan" | "arpa")
}

/// Strictly validate an untrusted Guest URL and produce `(canonical_url, preview)`.
/// Note: syntactic SSRF checks block literal private/local/reserved targets;
/// DNS-rebinding protection requires Guest/Host resolver/egress filtering.
fn validate_url_strict(raw_line: &str) -> Option<(String, String)> {
    let trimmed = raw_line.trim_end_matches(&['\r', '\n'][..]);
    let url = trimmed.strip_prefix("OPEN ").unwrap_or(trimmed);
    if url.is_empty() || url.len() > MAX_URL_LEN {
        return None;
    }
    if url.bytes().any(|b| b <= 0x20 || b >= 0x7F || b == b'\\') {
        return None;
    }
    let rest = if let Some(r) = url.strip_prefix("https://") {
        r
    } else if let Some(r) = url.strip_prefix("http://") {
        r
    } else {
        return None;
    };
    let split_idx = rest.find(&['/', '?', '#'][..]).unwrap_or(rest.len());
    let authority = &rest[..split_idx];
    let tail = &rest[split_idx..];
    if authority.is_empty() || authority.contains('@') || authority.contains('[') || authority.contains(']') {
        return None;
    }
    if !tail.bytes().all(is_valid_rfc3986_tail_byte) {
        return None;
    }

    let (host_raw, port_opt) = match authority.find(':') {
        Some(ci) => {
            let pstr = &authority[ci + 1..];
            if pstr.is_empty() || pstr.len() > 5 || pstr.starts_with('0') || !pstr.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let port_num: u32 = pstr.parse().ok()?;
            if port_num == 0 || port_num > 65535 {
                return None;
            }
            (&authority[..ci], Some(port_num))
        }
        None => (authority, None),
    };
    if host_raw.is_empty() || !host_raw.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-')) {
        return None;
    }
    let host_lower = host_raw.to_ascii_lowercase();
    let host_only = host_lower.strip_suffix('.').unwrap_or(&host_lower);

    if let Some(octs) = parse_strict_ipv4(host_only) {
        if is_blocked_ipv4(octs) {
            return None;
        }
    } else if host_only.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
        // Reject malformed/octal/shortened numeric IPv4 forms (e.g. 0177.0.0.1, 2130706433)
        return None;
    } else if !is_valid_public_fqdn(host_only) {
        return None;
    }

    // Build human-auditable preview showing scheme+authority AND path/query head (never hiding 2 KB tail)
    let scheme_end = url.find("://")? + 3;
    let host_part = &url[..scheme_end + authority.len()];
    let _ = port_opt;
    let preview = if url.len() <= 96 {
        url.to_string()
    } else if host_part.len() >= 64 {
        format!("...{}{}", &host_part[host_part.len() - 56..], if tail.is_empty() { "" } else { "/..." })
    } else {
        let tail_room = 93usize.saturating_sub(host_part.len());
        let tail_head = &tail[..tail.len().min(tail_room)];
        format!("{}{}...", host_part, tail_head)
    };
    Some((url.to_string(), preview))
}

fn cmd_validate_url() -> i32 {
    let mut raw = Vec::with_capacity(256);
    let mut b = [0u8; 1];
    while raw.len() < MAX_URL_LEN + 16 {
        let nr = unsafe { sys::read(STDIN_FILENO, b.as_mut_ptr() as *mut c_void, 1) };
        if nr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return 1;
        }
        if nr == 0 || b[0] == b'\n' {
            break;
        }
        raw.push(b[0]);
    }
    let Ok(line) = std::str::from_utf8(&raw) else {
        return 1;
    };
    let Some((url, preview)) = validate_url_strict(line) else {
        return 1;
    };
    let out = format!("{}\n{}\n", url, preview);
    if !write_full_fd(STDOUT_FILENO, out.as_bytes()) {
        return 1;
    }
    0
}

fn cmd_peer_cid() -> i32 {
    match sys::getpeername_vsock_cid(STDIN_FILENO) {
        Some(cid) => {
            println!("{}", cid);
            0
        }
        None => 1,
    }
}

fn cmd_connect_cid(cid: u32, port_str: &str, max_wall_ms: Option<u64>, max_bytes: Option<u64>) -> i32 {
    let Some(port) = parse_u32_strict(port_str).filter(|&p| p > 0) else {
        eprintln!("kikko-vsock-gate: invalid AF_VSOCK port '{}'", port_str);
        return 2;
    };
    let connect_ms = max_wall_ms.map(|m| m.min(5000) as i32).unwrap_or(5000);
    let Ok(sock) = sys::vsock_connect(cid, port, connect_ms) else {
        return 1;
    };
    let fl = unsafe { sys::fcntl(sock.as_raw_fd(), F_GETFL) };
    if fl >= 0 {
        let _ = unsafe { sys::fcntl(sock.as_raw_fd(), F_SETFL, fl & !O_NONBLOCK) };
    }
    match pump_bidirectional_with_limits(STDIN_FILENO, STDOUT_FILENO, sock.as_raw_fd(), max_wall_ms, max_bytes) {
        PumpOutcome::Ok => 0,
        PumpOutcome::Truncated => 3,
        PumpOutcome::TimedOut => 124,
    }
}

fn cmd_connect(cid_str: &str, port_str: &str, max_wall_ms: Option<u64>, max_bytes: Option<u64>) -> i32 {
    let Some(cid) = parse_u32_strict(cid_str).filter(|&c| c >= 3) else {
        eprintln!("kikko-vsock-gate: invalid Guest CID '{}'", cid_str);
        return 2;
    };
    cmd_connect_cid(cid, port_str, max_wall_ms, max_bytes)
}

fn cmd_connect_host(port_str: &str, max_wall_ms: Option<u64>, max_bytes: Option<u64>) -> i32 {
    cmd_connect_cid(2, port_str, max_wall_ms, max_bytes)
}

fn connect_ch_vsock(
    uds_path: &str,
    port: u32,
    wall_dl: Option<Instant>,
    upstream_uid: Option<u32>,
) -> Result<OwnedFd, i32> {
    let conn_timeout_ms = wall_dl
        .map(|dl| dl.saturating_duration_since(Instant::now()).as_millis().min(5000).max(1) as i32)
        .unwrap_or(2000);
    let sock = match sys::connect_unix_stream_verified(uds_path, true, conn_timeout_ms, upstream_uid) {
        Ok(fd) => fd,
        Err(sys::ETIMEDOUT) => return Err(124),
        Err(_) => return Err(1),
    };
    let s = sock.as_raw_fd();
    let ack_dl = wall_dl
        .unwrap_or_else(|| Instant::now() + Duration::from_millis(2000))
        .min(Instant::now() + Duration::from_millis(5000));
    let req = format!("CONNECT {}\n", port);
    if !write_full_fd_deadline(s, req.as_bytes(), ack_dl) {
        return Err(if Instant::now() >= ack_dl { 124 } else { 1 });
    }

    // Read hybrid-vsock handshake line (`OK <host_port>\n`) byte-by-byte within bounded wall time
    let mut ack = [0u8; 64];
    let mut pos = 0usize;
    while pos + 1 < ack.len() {
        let now = Instant::now();
        if now >= ack_dl {
            return Err(124);
        }
        let rem = ack_dl.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd: s, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 {
            return Err(if pr == 0 { 124 } else { 1 });
        }
        let mut ch = 0u8;
        let nr = loop {
            let r = unsafe { sys::read(s, &mut ch as *mut u8 as *mut c_void, 1) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if nr == -1 && sys::last_errno() == EAGAIN {
            continue;
        }
        if nr != 1 {
            return Err(1);
        }
        ack[pos] = ch;
        pos += 1;
        if ch == b'\n' {
            break;
        }
    }
    if pos < 3 || ack[pos - 1] != b'\n' || &ack[..2] != b"OK" || !matches!(ack[2], b' ' | b'\r' | b'\n') {
        return Err(1);
    }
    Ok(sock)
}

fn cmd_ch_connect(
    uds_path: &str,
    port_str: &str,
    max_wall_ms: Option<u64>,
    max_bytes: Option<u64>,
    upstream_uid: Option<u32>,
) -> i32 {
    let Some(port) = parse_u32_strict(port_str).filter(|&p| p > 0) else {
        return 2;
    };
    let wall_dl = max_wall_ms.map(|m| Instant::now() + Duration::from_millis(m));
    let sock = match connect_ch_vsock(uds_path, port, wall_dl, upstream_uid) {
        Ok(fd) => fd,
        Err(rc) => return rc,
    };
    let rem_wall_ms = match wall_dl {
        Some(dl) => {
            let now = Instant::now();
            if now >= dl {
                return 124;
            }
            Some(dl.duration_since(now).as_millis().max(1) as u64)
        }
        None => None,
    };
    match pump_bidirectional_with_limits(STDIN_FILENO, STDOUT_FILENO, sock.as_raw_fd(), rem_wall_ms, max_bytes) {
        PumpOutcome::Ok => 0,
        PumpOutcome::Truncated => 3,
        PumpOutcome::TimedOut => 124,
    }
}

static CHLD_PENDING: AtomicBool = AtomicBool::new(false);

extern "C" fn on_sigchld(_sig: c_int) {
    CHLD_PENDING.store(true, Ordering::Release);
}

fn reap_children(children: &mut Vec<i32>) {
    let mut status: c_int = 0;
    loop {
        let p = unsafe { sys::waitpid(-1, &mut status, WNOHANG) };
        if p <= 0 {
            break;
        }
        if let Some(idx) = children.iter().position(|&c| c == p) {
            children.swap_remove(idx);
        }
    }
}

enum ListenKind<'a> {
    Vsock { port_str: &'a str, want_cid: &'a str },
    Unix { path: &'a str, want_uid: &'a str, mode: u32 },
}

struct ListenOpts {
    max_children: usize,
    rate_limit_ms: u64,
    upstream_uid: Option<u32>,
}

fn run_listen_loop(kind: ListenKind<'_>, opts: ListenOpts, mode: &str, target: &[String]) -> i32 {
    let c_target: Vec<CString> = match target
        .iter()
        .map(|s| CString::new(s.as_str()))
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(v) if !v.is_empty() && v.len() <= 64 => v,
        _ => return 2,
    };

    let mut bound_unix: Option<(String, u64, u64)> = None;
    let srv = match kind {
        ListenKind::Vsock { port_str, want_cid } => {
            let Some(port) = parse_u32_strict(port_str).filter(|&p| p > 0) else {
                eprintln!("kikko-vsock-gate: invalid AF_VSOCK port '{}'", port_str);
                return 2;
            };
            if want_cid != "any" && parse_u32_strict(want_cid).is_none() {
                eprintln!("kikko-vsock-gate: invalid expected CID '{}'", want_cid);
                return 2;
            }
            match sys::vsock_listen(port, 64) {
                Ok(fd) => fd,
                Err(e) => {
                    eprintln!("kikko-vsock-gate: listen(AF_VSOCK port {}): errno {}", port, e);
                    return 1;
                }
            }
        }
        ListenKind::Unix { path, want_uid, mode: sock_mode } => {
            if want_uid != "any" && parse_u32_strict(want_uid).is_none() {
                eprintln!("kikko-vsock-gate: invalid expected UID '{}'", want_uid);
                return 2;
            }
            match sys::bind_unix_listener(path, sock_mode, 64) {
                Ok(fd) => {
                    if let Ok(meta) = fs::symlink_metadata(path) {
                        bound_unix = Some((path.to_string(), meta.dev(), meta.ino()));
                    }
                    fd
                }
                Err(e) => {
                    eprintln!("kikko-vsock-gate: bind(AF_UNIX '{}'): errno {}", path, e);
                    return 1;
                }
            }
        }
    };
    let srv_fl = unsafe { sys::fcntl(srv.as_raw_fd(), F_GETFL) };
    if srv_fl >= 0 {
        let _ = unsafe { sys::fcntl(srv.as_raw_fd(), F_SETFL, srv_fl | O_NONBLOCK) };
    }

    sys::ignore_sigpipe();
    CHLD_PENDING.store(false, Ordering::Release);
    STOP_REQUESTED.store(false, Ordering::Release);
    let _ = sys::install_signal_handler(SIGCHLD, on_sigchld, SA_NOCLDSTOP);
    let _ = sys::install_signal_handler(SIGINT, on_stop_signal, 0);
    let _ = sys::install_signal_handler(SIGTERM, on_stop_signal, 0);

    let max_children = opts.max_children.clamp(1, MAX_CONCURRENT_CHILDREN);
    let rate_limit = if opts.rate_limit_ms > 0 {
        Some(Duration::from_millis(opts.rate_limit_ms))
    } else {
        None
    };
    let mut last_accepted: Option<Instant> = None;
    let mut child_pids: Vec<i32> = Vec::with_capacity(max_children);
    let mut next_lstat = Instant::now() + Duration::from_secs(1);

    while !STOP_REQUESTED.load(Ordering::Acquire) {
        if CHLD_PENDING.swap(false, Ordering::AcqRel) {
            reap_children(&mut child_pids);
        }
        if let Some((ref path, dev, ino)) = bound_unix {
            let now = Instant::now();
            if now >= next_lstat {
                match fs::symlink_metadata(path) {
                    Ok(cur) if cur.dev() == dev && cur.ino() == ino => {}
                    _ => break,
                }
                next_lstat = now + Duration::from_secs(1);
            }
        }
        // Bounded poll(1000ms) + non-blocking accept4 closes the classic SIGCHLD -> blocking
        // accept4 zombie race while waking immediately on EINTR or incoming connections.
        let mut pfd = PollFd { fd: srv.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, 1000) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                reap_children(&mut child_pids);
                continue;
            }
            thread::sleep(Duration::from_millis(50));
            continue;
        }
        if pr == 0 {
            reap_children(&mut child_pids);
            continue;
        }

        let mut peer_ss: SockaddrStorage = unsafe { zeroed() };
        let mut peer_len = size_of::<SockaddrStorage>() as u32;
        let cli_raw = unsafe {
            sys::accept4(
                srv.as_raw_fd(),
                &mut peer_ss as *mut SockaddrStorage as *mut c_void,
                &mut peer_len,
                SOCK_CLOEXEC | SOCK_NONBLOCK,
            )
        };
        if cli_raw < 0 {
            let e = sys::last_errno();
            if e == EINTR || e == EAGAIN || e == EWOULDBLOCK {
                reap_children(&mut child_pids);
                continue;
            }
            thread::sleep(Duration::from_millis(50));
            continue;
        }
        let cli = unsafe { OwnedFd::from_raw_fd(cli_raw) };
        // Restore blocking mode on accepted client fd before handing it to children
        let cli_fl = unsafe { sys::fcntl(cli.as_raw_fd(), F_GETFL) };
        if cli_fl >= 0 {
            let _ = unsafe { sys::fcntl(cli.as_raw_fd(), F_SETFL, cli_fl & !O_NONBLOCK) };
        }
        reap_children(&mut child_pids);

        let (peer_env_key, peer_id) = match kind {
            ListenKind::Vsock { want_cid, .. } => match check_vsock_peer(want_cid, &peer_ss, peer_len) {
                Some(cid) => ("KIKKO_VERIFIED_PEER_CID", cid),
                None => continue,
            },
            ListenKind::Unix { want_uid, .. } => match check_unix_peer_uid(want_uid, cli.as_raw_fd()) {
                Some(uid) => ("KIKKO_VERIFIED_PEER_UID", uid),
                None => continue,
            },
        };
        if child_pids.len() >= max_children {
            drop(cli);
            thread::sleep(Duration::from_millis(20));
            continue;
        }
        if let Some(min_iv) = rate_limit {
            let now = Instant::now();
            if let Some(prev) = last_accepted {
                let elapsed = now.duration_since(prev);
                if elapsed < min_iv {
                    drop(cli);
                    let wait = (min_iv - elapsed).min(Duration::from_millis(50));
                    thread::sleep(wait);
                    continue;
                }
            }
            last_accepted = Some(now);
        }

        // Pre-resolve executable path & merged envp BEFORE fork() so child only calls
        // async-signal-safe syscalls (no post-fork setenv/PATH allocation).
        let exec_pre = if mode == "--exec" {
            let Some(prog_c) = resolve_exec_path(&target[0]) else {
                continue;
            };
            let Some(envp_c) = build_envp_with_peer(peer_env_key, peer_id) else {
                continue;
            };
            let mut argv_ptrs: Vec<*const c_char> = c_target.iter().map(|s| s.as_ptr()).collect();
            argv_ptrs.push(ptr::null());
            let mut envp_ptrs: Vec<*const c_char> = envp_c.iter().map(|s| s.as_ptr()).collect();
            envp_ptrs.push(ptr::null());
            Some((prog_c, envp_c, argv_ptrs, envp_ptrs))
        } else {
            None
        };

        // Mask SIGCHLD across fork() + active_children accounting to prevent child-exit race.
        let old_mask = sys::block_signals(&[SIGCHLD]).ok();
        let pid = unsafe { sys::fork() };
        if pid < 0 {
            if let Some(m) = old_mask {
                sys::restore_signals(&m);
            }
            continue;
        }
        if pid == 0 {
            if let Some(m) = old_mask {
                sys::restore_signals(&m);
            }
            let cli_fd = cli.as_raw_fd();
            drop(srv);
            sys::reset_signal_default(SIGCHLD);
            sys::reset_signal_default(SIGINT);
            sys::reset_signal_default(SIGTERM);
            if mode == "--unix" {
                // Retry briefly on ENOENT/ECONNREFUSED so concurrent peer startup (e.g. waypipe
                // binding its UDS during App VM boot) never drops an early guest connection.
                // Reject symlinks (`ELOOP`) and kernel `SO_PEERCRED` UID mismatch (`EACCES`) immediately.
                let mut up_opt = None;
                for _ in 0..40 {
                    match sys::connect_unix_stream_verified(&target[0], true, 2000, opts.upstream_uid) {
                        Ok(fd) => {
                            up_opt = Some(fd);
                            break;
                        }
                        Err(sys::ELOOP) | Err(sys::EACCES) | Err(sys::ENOTSOCK) => {
                            unsafe { sys::_exit(1) };
                        }
                        Err(_) => thread::sleep(Duration::from_millis(50)),
                    }
                }
                let Some(up) = up_opt else {
                    unsafe { sys::_exit(1) };
                };
                pump_bidirectional(cli_fd, cli_fd, up.as_raw_fd());
                unsafe { sys::_exit(0) };
            } else if mode == "--ch-target" {
                if target.len() != 2 {
                    unsafe { sys::_exit(2) };
                }
                let Some(ch_port) = parse_u32_strict(&target[1]).filter(|&p| p > 0) else {
                    unsafe { sys::_exit(2) };
                };
                let dl = Some(Instant::now() + Duration::from_millis(5000));
                let Ok(up) = connect_ch_vsock(&target[0], ch_port, dl, opts.upstream_uid) else {
                    unsafe { sys::_exit(1) };
                };
                pump_bidirectional(cli_fd, cli_fd, up.as_raw_fd());
                unsafe { sys::_exit(0) };
            } else if mode == "--exec" {
                sys::reset_signal_default(SIGPIPE);
                let Some((prog_c, _envp_c, argv_ptrs, envp_ptrs)) = exec_pre else {
                    unsafe { sys::_exit(127) };
                };
                unsafe {
                    if cli_fd != STDIN_FILENO {
                        if sys::dup2(cli_fd, STDIN_FILENO) < 0 {
                            sys::_exit(1);
                        }
                    } else {
                        let _ = sys::clear_cloexec(STDIN_FILENO);
                    }
                    if cli_fd != STDOUT_FILENO {
                        if sys::dup2(cli_fd, STDOUT_FILENO) < 0 {
                            sys::_exit(1);
                        }
                    } else {
                        let _ = sys::clear_cloexec(STDOUT_FILENO);
                    }
                    if cli_fd > STDOUT_FILENO {
                        sys::close(cli_fd);
                    }
                    sys::execve(prog_c.as_ptr(), argv_ptrs.as_ptr(), envp_ptrs.as_ptr());
                    sys::_exit(127);
                }
            }
            unsafe { sys::_exit(2) };
        }
        child_pids.push(pid);
        if let Some(m) = old_mask {
            sys::restore_signals(&m);
        }
        drop(cli);
    }

    drop(srv);
    for &cpid in &child_pids {
        let _ = unsafe { sys::kill(cpid, SIGTERM) };
    }
    reap_children(&mut child_pids);
    if let Some((ref path, dev, ino)) = bound_unix {
        if let Ok(cur) = fs::symlink_metadata(path) {
            if cur.dev() == dev && cur.ino() == ino {
                let _ = fs::remove_file(path);
            }
        }
    }
    0
}

fn run_self_test() -> Result<(), String> {
    let mut ok_ss: SockaddrStorage = unsafe { zeroed() };
    let mut bad_ss: SockaddrStorage = unsafe { zeroed() };
    unsafe {
        let ok_vm = &mut *(&mut ok_ss as *mut SockaddrStorage as *mut SockaddrVm);
        ok_vm.svm_family = AF_VSOCK as u16;
        ok_vm.svm_port = 6205;
        ok_vm.svm_cid = 205;

        let bad_vm = &mut *(&mut bad_ss as *mut SockaddrStorage as *mut SockaddrVm);
        bad_vm.svm_family = AF_VSOCK as u16;
        bad_vm.svm_port = 6205;
        bad_vm.svm_cid = 4;
    }
    let vm_len = size_of::<SockaddrVm>() as u32;
    if check_vsock_peer("205", &ok_ss, vm_len) != Some(205) {
        return Err("matching CID rejected".into());
    }
    if check_vsock_peer("any", &bad_ss, vm_len) != Some(4) {
        return Err("any CID rejected".into());
    }
    if check_vsock_peer("205", &bad_ss, vm_len).is_some() {
        return Err("mismatched CID accepted".into());
    }

    // Bidirectional pump with half-close drain
    let (a0, a1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp a {}", e))?;
    let (b0, b1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp b {}", e))?;
    if !write_full_fd(a0.as_raw_fd(), b"ping-vsock") {
        return Err("write a0 failed".into());
    }
    unsafe { sys::shutdown(a0.as_raw_fd(), SHUT_WR) };
    if !write_full_fd(b0.as_raw_fd(), b"pong-unix") {
        return Err("write b0 failed".into());
    }
    unsafe { sys::shutdown(b0.as_raw_fd(), SHUT_WR) };

    pump_bidirectional(a1.as_raw_fd(), a1.as_raw_fd(), b1.as_raw_fd());
    drop(a1);
    drop(b1);

    let mut rx_b = [0u8; 32];
    let mut rx_a = [0u8; 32];
    let nb = unsafe { sys::read(b0.as_raw_fd(), rx_b.as_mut_ptr() as *mut c_void, rx_b.len()) };
    let na = unsafe { sys::read(a0.as_raw_fd(), rx_a.as_mut_ptr() as *mut c_void, rx_a.len()) };
    if nb != 10 || &rx_b[..10] != b"ping-vsock" || na != 9 || &rx_a[..9] != b"pong-unix" {
        return Err("pump_bidirectional payload mismatch".into());
    }

    // Cloud-Hypervisor `--ch-connect` handshake + payload stream
    let pid = unsafe { sys::getpid() };
    let tdir = std::env::temp_dir().join(format!("kikko-vgate-rs-{}", pid));
    fs::create_dir_all(&tdir).map_err(|e| e.to_string())?;
    let uds = tdir.join("vsock.sock").to_string_lossy().to_string();
    let srv = sys::bind_unix_listener(&uds, 0o600, 4).map_err(|e| format!("bind uds {}", e))?;

    let spid = unsafe { sys::fork() };
    if spid == 0 {
        let mut pfd = PollFd { fd: srv.as_raw_fd(), events: POLLIN, revents: 0 };
        let _ = unsafe { sys::poll(&mut pfd, 1, 3000) };
        let c = unsafe { sys::accept4(srv.as_raw_fd(), ptr::null_mut(), ptr::null_mut(), SOCK_CLOEXEC) };
        drop(srv);
        if c < 0 {
            unsafe { sys::_exit(1) };
        }
        let mut line = [0u8; 64];
        let mut p = 0usize;
        while p + 1 < line.len() && unsafe { sys::read(c, &mut line[p] as *mut u8 as *mut c_void, 1) } == 1 {
            let ch = line[p];
            p += 1;
            if ch == b'\n' {
                break;
            }
        }
        if &line[..p] != b"CONNECT 8200\n" {
            unsafe { sys::_exit(2) };
        }
        let _ = write_full_fd(c, b"OK 8200\n");
        let mut req = [0u8; 16];
        let nr = unsafe { sys::read(c, req.as_mut_ptr() as *mut c_void, 5) };
        if nr != 5 || &req[..5] != b"PING\n" {
            unsafe { sys::_exit(3) };
        }
        let _ = write_full_fd(c, b"PONG\n");
        unsafe {
            sys::close(c);
            sys::_exit(0);
        }
    }
    drop(srv);

    let (in_r, in_w) = sys::pipe2_cloexec().map_err(|e| format!("pipe in {}", e))?;
    let (out_r, out_w) = sys::pipe2_cloexec().map_err(|e| format!("pipe out {}", e))?;
    if !write_full_fd(in_w.as_raw_fd(), b"PING\n") {
        return Err("write pipe failed".into());
    }
    drop(in_w);

    let cpid = unsafe { sys::fork() };
    if cpid == 0 {
        unsafe {
            sys::dup2(in_r.as_raw_fd(), STDIN_FILENO);
            sys::dup2(out_w.as_raw_fd(), STDOUT_FILENO);
            sys::_exit(cmd_ch_connect(&uds, "8200", Some(5000), Some(64), Some(sys::getuid())));
        }
    }
    drop(in_r);
    drop(out_w);

    let mut reply = [0u8; 16];
    let rn = unsafe { sys::read(out_r.as_raw_fd(), reply.as_mut_ptr() as *mut c_void, reply.len()) };
    drop(out_r);
    let mut st1 = 0;
    let mut st2 = 0;
    unsafe {
        while sys::waitpid(cpid, &mut st1, 0) < 0 && sys::last_errno() == EINTR {}
        while sys::waitpid(spid, &mut st2, 0) < 0 && sys::last_errno() == EINTR {}
    }

    // Symlink escape + SO_PEERCRED UID verification for connect_unix_stream_verified
    let real_sock = tdir.join("real.sock").to_string_lossy().to_string();
    let sym_sock = tdir.join("sym.sock");
    let srv_v = sys::bind_unix_listener(&real_sock, 0o600, 4).map_err(|e| format!("bind real {}", e))?;
    std::os::unix::fs::symlink(&real_sock, &sym_sock).map_err(|e| format!("symlink {}", e))?;
    let my_u = unsafe { sys::getuid() };
    let sym_res = sys::connect_unix_stream_verified(&sym_sock.to_string_lossy(), true, 1000, Some(my_u));
    let bad_uid_res = sys::connect_unix_stream_verified(&real_sock, true, 1000, Some(my_u.wrapping_add(1)));
    let ok_uid_res = sys::connect_unix_stream_verified(&real_sock, true, 1000, Some(my_u));
    let ok_uid_is_ok = ok_uid_res.is_ok();
    drop(ok_uid_res);
    drop(srv_v);
    let _ = fs::remove_file(&sym_sock);
    let _ = fs::remove_file(&real_sock);
    let _ = fs::remove_file(&uds);
    let _ = fs::remove_dir(&tdir);

    if sym_res.is_ok() {
        return Err("connect_unix_stream_verified accepted symlinked UDS".into());
    }
    if bad_uid_res.is_ok() {
        return Err("connect_unix_stream_verified accepted mismatched peer UID".into());
    }
    if !ok_uid_is_ok {
        return Err("connect_unix_stream_verified rejected valid non-symlink UDS".into());
    }

    if rn != 5 || &reply[..5] != b"PONG\n" || !sys::w_if_exited(st1) || sys::w_exit_status(st1) != 0 {
        return Err("ch-connect self-test failed".into());
    }

    if cmd_connect("2", "8200", None, None) != 2 || cmd_connect("200", "0", None, None) != 2 || cmd_connect_host("0", None, None) != 2 {
        return Err("cmd_connect / cmd_connect_host validation failed".into());
    }
    if validate_patch_path(".github/workflows/ci.yml").is_ok()
        || validate_patch_path(".cargo/config.toml").is_ok()
        || validate_patch_path(".agents/hooks.json").is_ok()
        || validate_patch_path(".gitconfig").is_ok()
        || validate_patch_path(".githooks/pre-commit").is_ok()
    {
        return Err("validate_patch_path failed to block CI/cargo/agent/git-hook path".into());
    }

    // Kernel SO_PEERCRED UID verification for --listen-unix
    let (u0, u1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp uid {}", e))?;
    let my_uid = sys::get_peer_cred(u0.as_raw_fd()).map_err(|e| format!("peercred {}", e))?.uid;
    let my_uid_s = my_uid.to_string();
    let other_uid_s = my_uid.wrapping_add(1).to_string();
    if check_unix_peer_uid(&my_uid_s, u0.as_raw_fd()) != Some(my_uid) {
        return Err("check_unix_peer_uid rejected matching UID".into());
    }
    if check_unix_peer_uid(&other_uid_s, u0.as_raw_fd()).is_some() {
        return Err("check_unix_peer_uid accepted mismatched UID".into());
    }
    drop((u0, u1));

    // Wall-clock timeout bounds stalled peers (closes infinite hang & Slowloris)
    let (sa0, sa1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp stall a {}", e))?;
    let (sb0, sb1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp stall b {}", e))?;
    let t0 = Instant::now();
    let outcome = pump_bidirectional_with_limits(sa1.as_raw_fd(), sa1.as_raw_fd(), sb1.as_raw_fd(), Some(60), None);
    drop((sa0, sa1, sb0, sb1));
    if outcome != PumpOutcome::TimedOut || t0.elapsed() > Duration::from_millis(1500) {
        return Err("pump_bidirectional_with_limits failed to enforce wall-clock deadline".into());
    }

    // Byte cap fails closed with PumpOutcome::Truncated when peer exceeds limit
    let (ca0, ca1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp cap a {}", e))?;
    let (cb0, cb1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp cap b {}", e))?;
    unsafe { sys::shutdown(ca0.as_raw_fd(), SHUT_WR) };
    let _ = write_full_fd(cb0.as_raw_fd(), b"0123456789ABCDEF");
    unsafe { sys::shutdown(cb0.as_raw_fd(), SHUT_WR) };
    if pump_bidirectional_with_limits(ca1.as_raw_fd(), ca1.as_raw_fd(), cb1.as_raw_fd(), Some(2000), Some(6)) != PumpOutcome::Truncated {
        return Err("oversized byte-capped pump did not return PumpOutcome::Truncated".into());
    }
    drop((ca1, cb1));
    let mut cap_rx = [0u8; 32];
    let cap_n = unsafe { sys::read(ca0.as_raw_fd(), cap_rx.as_mut_ptr() as *mut c_void, cap_rx.len()) };
    drop((ca0, cb0));
    if cap_n != 6 || &cap_rx[..6] != b"012345" {
        return Err(format!("byte-cap mismatch (n={})", cap_n));
    }

    // Linear O(N) clipboard scrubber: nested C1/bidi/CR/ANSI/Unicode-Tags + 256 KiB DoS benchmark
    let nasty = b"A\xc2\xd8\x9c\x9bB\xe2\x80\xe2\x81\xa6\xaeC\r\x1b[31mD\x1b]0;title\x07E\xf3\xa0\x80\x81F\t\n";
    let clean = scrub_clipboard_bytes(nasty);
    if clean != b"ABCDEF\t\n" {
        return Err(format!("scrub_clipboard_bytes mismatch: {:?}", String::from_utf8_lossy(&clean)));
    }
    let mut dos = Vec::with_capacity(262_144);
    dos.resize(131_072, 0xC2);
    dos.resize(262_144, 0x9B);
    let t_scrub = Instant::now();
    let dos_clean = scrub_clipboard_bytes(&dos);
    if !dos_clean.is_empty() || t_scrub.elapsed() > Duration::from_millis(250) {
        return Err("scrub_clipboard_bytes failed O(N) quadratic-DoS test".into());
    }

    // Strict Rust URL/SSRF validator
    for good in [
        "OPEN https://example.com/path?x=1#top",
        "https://github.com:443/nixos/nixpkgs?a=[1]&b=2",
        "http://1.1.1.1/dns-query",
        "https://EXAMPLE.COM./a/b",
    ] {
        let Some((_, prev)) = validate_url_strict(good) else {
            return Err(format!("validate_url_strict rejected valid URL: {}", good));
        };
        if !prev.contains("http") {
            return Err("validate_url_strict empty preview".into());
        }
    }
    if let Some((_, prev)) = validate_url_strict("https://example.com/oauth/callback?code=secret123") {
        if !prev.contains("/oauth/callback") {
            return Err("validate_url_strict preview hid URL path/query".into());
        }
    } else {
        return Err("validate_url_strict rejected oauth URL".into());
    }
    for bad in [
        "http://127.0.0.1/",
        "http://0177.0.0.1/",
        "http://2130706433/",
        "http://169.254.169.254/latest",
        "http://198.18.0.1/",
        "http://240.0.0.1/",
        "https://foo.localdomain/x",
        "https://a.internal",
        "https://example.com:0/",
        "https://example.com:00080/",
        "https://example.com:65536/",
        "https://user@example.com/",
        "http://[::1]/",
        "javascript:alert(1)",
    ] {
        if validate_url_strict(bad).is_some() {
            return Err(format!("validate_url_strict allowed forbidden URL: {}", bad));
        }
    }

    // Strict patch airlock validator (`--validate-patch`)
    let ok_patch = concat!(
        "diff --git a/src/lib.rs b/src/lib.rs\n",
        "index 1111111..2222222 100644\n",
        "--- a/src/lib.rs\n",
        "+++ b/src/lib.rs\n",
        "@@ -1,2 +1,3 @@\n",
        " fn a() {}\n",
        "+fn b() {}\n",
        " fn c() {}\n",
    );
    let ps = validate_patch_strict(ok_patch.as_bytes(), false)
        .map_err(|e| format!("valid patch rejected: {}", e))?;
    if ps != (PatchSummary { files: 1, hunks: 1, added: 1, removed: 0 }) {
        return Err(format!("patch summary mismatch: {:?}", ps));
    }
    let exec_patch = concat!(
        "diff --git a/run.sh b/run.sh\n",
        "new file mode 100755\n",
        "--- /dev/null\n",
        "+++ b/run.sh\n",
        "@@ -0,0 +1 @@\n",
        "+echo hi\n",
    );
    if validate_patch_strict(exec_patch.as_bytes(), false).is_ok() {
        return Err("100755 new file mode must deny by default".into());
    }
    if validate_patch_strict(exec_patch.as_bytes(), true).is_err() {
        return Err("100755 new file mode should pass when allow_exec_mode=true".into());
    }
    let bad_patches: &[&[u8]] = &[
        // 1. Symlink escape (mode 120000)
        b"diff --git a/esc b/esc\nnew file mode 120000\n--- /dev/null\n+++ b/esc\n@@ -0,0 +1 @@\n+/home/admin/.ssh\n",
        // 2. Submodule / gitlink (mode 160000)
        b"diff --git a/sub b/sub\nnew file mode 160000\n--- /dev/null\n+++ b/sub\n@@ -0,0 +1 @@\n+Subproject commit deadbeef\n",
        // 3. C-quoted octal .git smuggling
        b"diff --git \"a/\\056git/hooks/post-merge\" \"b/\\056git/hooks/post-merge\"\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n",
        // 4. Direct .git / .gitmodules / .gitattributes / .envrc / .vscode / .nvim.lua
        b"diff --git a/.git/config b/.git/config\n--- a/.git/config\n+++ b/.git/config\n@@ -1 +1 @@\n-a\n+b\n",
        b"diff --git a/sub/.GITMODULES b/sub/.GITMODULES\n--- a/sub/.GITMODULES\n+++ b/sub/.GITMODULES\n@@ -1 +1 @@\n-a\n+b\n",
        b"diff --git a/.envrc b/.envrc\n--- a/.envrc\n+++ b/.envrc\n@@ -1 +1 @@\n-a\n+b\n",
        b"diff --git a/.vscode/tasks.json b/.vscode/tasks.json\n--- a/.vscode/tasks.json\n+++ b/.vscode/tasks.json\n@@ -1 +1 @@\n-a\n+b\n",
        // 5. Header vs +++ desync
        b"diff --git a/ok.rs b/ok.rs\n--- a/ok.rs\n+++ b/.git/config\n@@ -1 +1 @@\n-a\n+b\n",
        // 6. GIT binary patch
        b"diff --git a/a.bin b/a.bin\nindex 1111111..2222222 100644\nGIT binary patch\nliteral 1\nIcmZQz0000100000\n",
        // 7. Rename header
        b"diff --git a/a.rs b/b.rs\nrename from a.rs\nrename to b.rs\n",
        // 8. Preamble smuggling before diff --git
        b"From: evil\nSubject: spoof\n\ndiff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-a\n+b\n",
        // 9. Hunk count mismatch
        b"diff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1,2 +1,2 @@\n-a\n+b\n",
        // 10. CR / ANSI ESC / Unicode Bidi Trojan Source
        b"diff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-a\n+b\r+evil\n",
        b"diff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-a\n+\x1b[31mred\n",
        "diff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-a\n+\u{202E}bidi\n".as_bytes(),
    ];
    for (idx, bad) in bad_patches.iter().enumerate() {
        if validate_patch_strict(bad, true).is_ok() {
            return Err(format!("validate_patch_strict accepted hostile payload #{}", idx + 1));
        }
    }

    println!("kikko-vsock-gate self-test ok");
    Ok(())
}

fn parse_connect_limits(tail: &[String]) -> Result<(Option<u64>, Option<u64>, Option<u32>), String> {
    let mut timeout_ms: Option<u64> = None;
    let mut max_bytes: Option<u64> = None;
    let mut upstream_uid: Option<u32> = None;
    let mut i = 0usize;
    while i < tail.len() {
        match tail[i].as_str() {
            "--timeout-ms" if i + 1 < tail.len() => {
                let Some(ms) = parse_u64_strict(&tail[i + 1]).filter(|&m| m > 0) else {
                    return Err(format!("invalid --timeout-ms '{}'", tail[i + 1]));
                };
                timeout_ms = Some(ms);
                i += 2;
            }
            "--max-bytes" if i + 1 < tail.len() => {
                let Some(nb) = parse_u64_strict(&tail[i + 1]).filter(|&n| n > 0) else {
                    return Err(format!("invalid --max-bytes '{}'", tail[i + 1]));
                };
                max_bytes = Some(nb);
                i += 2;
            }
            "--upstream-uid" if i + 1 < tail.len() => {
                let Some(uid) = parse_u32_strict(&tail[i + 1]) else {
                    return Err(format!("invalid --upstream-uid '{}'", tail[i + 1]));
                };
                upstream_uid = Some(uid);
                i += 2;
            }
            other => return Err(format!("unknown connect flag '{}'", other)),
        }
    }
    Ok((timeout_ms, max_bytes, upstream_uid))
}

fn parse_listen_flags(tail: &[String]) -> Result<(ListenOpts, u32, usize), String> {
    let mut opts = ListenOpts {
        max_children: MAX_CONCURRENT_CHILDREN,
        rate_limit_ms: 0,
        upstream_uid: None,
    };
    let mut sock_mode: u32 = 0o660;
    let mut i = 0usize;
    while i < tail.len() {
        match tail[i].as_str() {
            "--unix" | "--exec" | "--ch-target" => return Ok((opts, sock_mode, i)),
            "--mode" if i + 1 < tail.len() => {
                sock_mode = match tail[i + 1].as_str() {
                    "0600" => 0o600,
                    "0660" => 0o660,
                    bad => return Err(format!("invalid --mode '{}'", bad)),
                };
                i += 2;
            }
            "--max-children" if i + 1 < tail.len() => {
                let Some(mc) = parse_u32_strict(&tail[i + 1]).filter(|&v| v > 0) else {
                    return Err(format!("invalid --max-children '{}'", tail[i + 1]));
                };
                opts.max_children = mc as usize;
                i += 2;
            }
            "--rate-limit-ms" if i + 1 < tail.len() => {
                let Some(rl) = parse_u64_strict(&tail[i + 1]) else {
                    return Err(format!("invalid --rate-limit-ms '{}'", tail[i + 1]));
                };
                opts.rate_limit_ms = rl;
                i += 2;
            }
            "--upstream-uid" if i + 1 < tail.len() => {
                let Some(uid) = parse_u32_strict(&tail[i + 1]) else {
                    return Err(format!("invalid --upstream-uid '{}'", tail[i + 1]));
                };
                opts.upstream_uid = Some(uid);
                i += 2;
            }
            other => return Err(format!("unknown listen flag '{}'", other)),
        }
    }
    Err("missing --unix or --exec".into())
}

fn main() {
    sys::ignore_sigpipe();
    let args: Vec<String> = std::env::args().collect();

    if args.len() == 2 && args[1] == "--self-test" {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-vsock-gate: {}", e);
            process::exit(1);
        }
        return;
    }
    if !sys::harden_process() {
        eprintln!("kikko-vsock-gate: harden_process() failed; refusing to run");
        process::exit(1);
    }
    if args.len() == 2 && args[1] == "--peer-cid" {
        process::exit(cmd_peer_cid());
    }
    if args.len() == 2 && args[1] == "--scrub-clip" {
        process::exit(cmd_scrub_clip());
    }
    if args.len() == 2 && args[1] == "--validate-url" {
        process::exit(cmd_validate_url());
    }
    if (args.len() == 2 || (args.len() == 3 && args[2] == "--allow-exec-mode"))
        && args[1] == "--validate-patch"
    {
        process::exit(cmd_validate_patch(args.len() == 3));
    }
    if args.len() >= 4 && (args[1] == "--connect" || args[1] == "--ch-connect") {
        let (timeout_ms, max_bytes, upstream_uid) = match parse_connect_limits(&args[4..]) {
            Ok(v) => v,
            Err(e) => {
                eprintln!("kikko-vsock-gate: {}", e);
                process::exit(2);
            }
        };
        if args[1] == "--connect" {
            if upstream_uid.is_some() {
                eprintln!("kikko-vsock-gate: --upstream-uid is only valid with --ch-connect");
                process::exit(2);
            }
            process::exit(cmd_connect(&args[2], &args[3], timeout_ms, max_bytes));
        } else {
            process::exit(cmd_ch_connect(&args[2], &args[3], timeout_ms, max_bytes, upstream_uid));
        }
    }
    if args.len() >= 3 && args[1] == "--connect-host" {
        let (timeout_ms, max_bytes, upstream_uid) = match parse_connect_limits(&args[3..]) {
            Ok(v) => v,
            Err(e) => {
                eprintln!("kikko-vsock-gate: {}", e);
                process::exit(2);
            }
        };
        if upstream_uid.is_some() {
            eprintln!("kikko-vsock-gate: --upstream-uid is only valid with --ch-connect");
            process::exit(2);
        }
        process::exit(cmd_connect_host(&args[2], timeout_ms, max_bytes));
    }
    if args.len() >= 6 && (args[1] == "--listen" || args[1] == "--listen-unix") {
        let (opts, sock_mode, mode_rel) = match parse_listen_flags(&args[4..]) {
            Ok(v) => v,
            Err(e) => {
                eprintln!("kikko-vsock-gate: {}", e);
                process::exit(2);
            }
        };
        let mode_idx = 4 + mode_rel;
        if mode_idx + 1 >= args.len() {
            eprintln!("kikko-vsock-gate: missing target after {}", args[mode_idx]);
            process::exit(2);
        }
        let kind = if args[1] == "--listen" {
            ListenKind::Vsock { port_str: &args[2], want_cid: &args[3] }
        } else {
            ListenKind::Unix { path: &args[2], want_uid: &args[3], mode: sock_mode }
        };
        process::exit(run_listen_loop(kind, opts, &args[mode_idx], &args[mode_idx + 1..]));
    }
    if args.len() == 3 {
        let mut ss: SockaddrStorage = unsafe { zeroed() };
        let mut slen = size_of::<SockaddrStorage>() as u32;
        if unsafe { sys::getpeername(STDIN_FILENO, &mut ss as *mut SockaddrStorage as *mut c_void, &mut slen) } < 0
            || check_vsock_peer(&args[1], &ss, slen).is_none()
        {
            eprintln!("kikko-vsock-gate: denied unauthorized AF_VSOCK peer (expected CID {})", args[1]);
            process::exit(1);
        }
        let Ok(up) = sys::connect_unix_stream_verified(&args[2], false, 2000, None) else {
            process::exit(1);
        };
        pump_bidirectional(STDIN_FILENO, STDOUT_FILENO, up.as_raw_fd());
        return;
    }

    eprintln!(
        "Usage:\n  kikko-vsock-gate --listen <port> <cid|any> [--max-children N] [--rate-limit-ms MS] [--upstream-uid UID] {{--unix <sock> | --exec <cmd> [args...]}}\n  kikko-vsock-gate --listen-unix <uds> <uid|any> [--mode 0600|0660] [--max-children N] [--rate-limit-ms MS] [--upstream-uid UID] {{--unix <sock> | --exec <cmd> [args...]}}\n  kikko-vsock-gate --connect <cid> <port> [--timeout-ms MS] [--max-bytes N]\n  kikko-vsock-gate --ch-connect <ch_vsock_uds> <port> [--upstream-uid UID] [--timeout-ms MS] [--max-bytes N]\n  kikko-vsock-gate --peer-cid\n  kikko-vsock-gate <expected_cid> <target_unix_sock>"
    );
    process::exit(2);
}

/// Coverage-guided libFuzzer entry point invoked by `rust/fuzz/fuzz_targets/vsock_gate_filters.rs`.
#[allow(dead_code)]
pub fn fuzz_target_entry(data: &[u8]) {
    let scrubbed = scrub_clipboard_bytes(data);
    let s = std::str::from_utf8(&scrubbed).expect("scrub_clipboard_bytes emitted invalid UTF-8");
    for ch in s.chars() {
        assert_ne!(ch, '\x1b');
        assert!(!is_forbidden_clip_char(ch));
    }
    if let Ok(line) = std::str::from_utf8(data) {
        if let Some((url, preview)) = validate_url_strict(line) {
            assert!(url.starts_with("http://") || url.starts_with("https://"));
            assert!(!preview.is_empty());
            assert!(!url.bytes().any(|b| b <= 0x20 || b >= 0x7F));
        }
    }
    let _ = validate_patch_strict(data, false);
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
    }

    #[test]
    fn self_test_passes() {
        run_self_test().expect("vsock-gate self-test");
    }

    #[test]
    fn fuzz_vsock_gate_scrub_and_url_10k() {
        let mut rng = XorShift64(0xA076_1D64_78BD_642F);

        let clip_frags: &[&[u8]] = &[
            b"hello world",
            b"\x1b[31mRED\x1b[0m",
            b"\x1b]52;c;cHduZWQ=\x07",
            b"\x1b]0;title\x1b\\",
            b"\x1bP1+q\x1b\\",
            b"\x1b_apc\x1b\\",
            b"\xc2\x9b31m",
            b"\xe2\x80\xaeRTLO",
            b"\xe2\x81\xa6LRI",
            b"\x00\x01\x07\x08\x7f\t\n",
            b"\xff\xfe\xfd",
        ];

        let url_hosts = [
            "127.0.0.1", "localhost", "foo.local", "10.0.0.1", "172.16.0.1",
            "192.168.1.1", "169.254.169.254", "100.64.0.1", "[::1]",
            "[::ffff:127.0.0.1]", "0x7f000001", "2130706433", "0177.0.0.1",
            "example.com", "user@example.com", "github.com:443", "1.1.1.1",
        ];
        let url_schemes = ["http://", "https://", "file://", "javascript:", "ftp://", "HTTP://", ""];

        let mut clip_in = Vec::with_capacity(256);
        for iter in 0..10_000usize {
            // 1. Mutated clipboard payloads: must be valid UTF-8 and zero ESC/C0/C1/bidi survivors
            clip_in.clear();
            let pieces = ((rng.next() as usize) % 8) + 1;
            for _ in 0..pieces {
                if (rng.next() & 1) == 0 {
                    clip_in.extend_from_slice(clip_frags[(rng.next() as usize) % clip_frags.len()]);
                } else {
                    let n = (rng.next() as usize) % 24;
                    for _ in 0..n {
                        clip_in.push((rng.next() >> 56) as u8);
                    }
                }
            }
            let scrubbed = scrub_clipboard_bytes(&clip_in);
            let s = std::str::from_utf8(&scrubbed).expect("scrub_clipboard_bytes emitted non-UTF-8");
            for ch in s.chars() {
                assert_ne!(ch, '\x1b', "ESC survived scrub_clipboard_bytes");
                assert!(!is_forbidden_clip_char(ch), "forbidden control/bidi char U+{:04X} survived scrub", ch as u32);
            }

            // 2. Mutated URL payloads: SSRF/userinfo/non-http(s)/control escapes forbidden
            let cand = if (iter & 1) == 0 {
                let sch = url_schemes[(rng.next() as usize) % url_schemes.len()];
                let host = url_hosts[(rng.next() as usize) % url_hosts.len()];
                let tail_n = (rng.next() as usize) % 32;
                let mut tail = String::with_capacity(tail_n);
                for _ in 0..tail_n {
                    tail.push(((rng.next() as u8) % 95 + 32) as char);
                }
                format!("{}{}/{}", sch, host, tail)
            } else {
                let n = (rng.next() as usize) % 128;
                let mut raw = vec![0u8; n];
                for b in raw.iter_mut() {
                    *b = (rng.next() >> 56) as u8;
                }
                String::from_utf8_lossy(&raw).into_owned()
            };
            if let Some((url, preview)) = validate_url_strict(&cand) {
                assert!(url.starts_with("http://") || url.starts_with("https://"), "non-http(s) URL escaped: {}", url);
                assert!(!preview.is_empty());
                assert!(!url.bytes().any(|b| b <= 0x20 || b >= 0x7F), "control/space byte escaped: {:?}", url);
                let after_scheme = url.split_once("://").unwrap().1;
                let auth = after_scheme.split(['/', '?', '#']).next().unwrap_or("");
                assert!(!auth.contains('@'), "userinfo '@' escaped URL validator: {}", url);
                let host_only = auth.split(':').next().unwrap_or("").to_ascii_lowercase();
                assert_ne!(host_only, "localhost");
                assert!(!host_only.ends_with(".local"));
                assert!(!host_only.starts_with("127."));
                assert!(!host_only.starts_with("10."));
                assert!(!host_only.starts_with("192.168."));
                assert!(!host_only.starts_with("169.254."));
                assert!(!auth.starts_with('['), "IPv6 literal escaped URL validator: {}", url);
            }

            // 3. Mutated patch payloads: symlinks, submodules, .git*, binary patches, and controls never pass
            let patch_frags: &[&[u8]] = &[
                b"diff --git a/src/a.rs b/src/a.rs\n--- a/src/a.rs\n+++ b/src/a.rs\n@@ -1 +1 @@\n-x\n+y\n",
                b"new file mode 120000\n",
                b"new file mode 160000\n",
                b"GIT binary patch\n",
                b"diff --git a/.git/hooks/pre-commit b/.git/hooks/pre-commit\n",
                b"diff --git \"a/\\056git/config\" \"b/\\056git/config\"\n",
                b"\r+evil\n",
                b"\x1b]52;c;YQ==\x07\n",
                "\u{202E}rtl\n".as_bytes(),
            ];
            let mut pbuf = Vec::with_capacity(256);
            let np = ((rng.next() as usize) % 4) + 1;
            for _ in 0..np {
                pbuf.extend_from_slice(patch_frags[(rng.next() as usize) % patch_frags.len()]);
            }
            if validate_patch_strict(&pbuf, false).is_ok() {
                let ps = std::str::from_utf8(&pbuf).expect("accepted patch must be UTF-8");
                assert!(!ps.contains("120000") && !ps.contains("160000"));
                assert!(!ps.contains("GIT binary patch"));
                assert!(!ps.contains(".git/"));
                assert!(!ps.contains('\r') && !ps.contains('\x1b') && !ps.contains('\u{202E}'));
            }
        }
    }
}
