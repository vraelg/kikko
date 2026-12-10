//! Kikko Static-PIE musl Kernel-Authenticated AF_VSOCK & Per-VM UDS Gatekeeper.
//!
//! Modes:
//!   1. `kikko-vsock-gate --listen <vsock_port> <expected_cid|any> [--max-children N] [--rate-limit-ms MS] [--upstream-uid UID] {--unix <sock> | --exec <prog> [args...]}`
//!   2. `kikko-vsock-gate --listen-unix <uds_path> <expected_uid|any> [--mode 0600|0660] [--max-children N] [--rate-limit-ms MS] [--upstream-uid UID] {--unix <sock> | --exec <prog> [args...]}`
//!   3. `kikko-vsock-gate --connect <cid> <port> [--timeout-ms MS] [--max-bytes N]`
//!   4. `kikko-vsock-gate --ch-connect <ch_vsock_uds> <port> [--upstream-uid UID] [--timeout-ms MS] [--max-bytes N]`
//!   5. `kikko-vsock-gate --peer-cid`
//!   6. `kikko-vsock-gate <expected_cid> <unix_sock>`

use std::ffi::{CString, c_char, c_int, c_void};
use std::fs;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::path::Path;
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
    if Path::new(prog).exists() {
        return CString::new(prog).ok();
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
fn pump_bidirectional_with_limits(
    in_a: RawFd,
    out_a: RawFd,
    sock_b: RawFd,
    max_wall_ms: Option<u64>,
    max_bytes: Option<u64>,
) -> bool {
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
                        let rem = lim.saturating_sub(b_read_total);
                        if rem == 0 {
                            b_eof = true;
                            cap = 0;
                        } else {
                            cap = cap.min(rem as usize);
                        }
                    }
                    if cap > 0 {
                        let nr = unsafe {
                            sys::read(sock_b, b_to_a[b2a_len..].as_mut_ptr() as *mut c_void, cap)
                        };
                        if nr > 0 {
                            b2a_len += nr as usize;
                            b_read_total += nr as u64;
                            if let Some(lim) = max_bytes {
                                if b_read_total >= lim {
                                    b_eof = true;
                                }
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
    !timed_out
}

fn pump_bidirectional(in_a: RawFd, out_a: RawFd, sock_b: RawFd) {
    let _ = pump_bidirectional_with_limits(in_a, out_a, sock_b, None, None);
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

fn cmd_connect(cid_str: &str, port_str: &str, max_wall_ms: Option<u64>, max_bytes: Option<u64>) -> i32 {
    let Some(cid) = parse_u32_strict(cid_str).filter(|&c| c >= 3) else {
        eprintln!("kikko-vsock-gate: invalid Guest CID '{}'", cid_str);
        return 2;
    };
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
    if pump_bidirectional_with_limits(STDIN_FILENO, STDOUT_FILENO, sock.as_raw_fd(), max_wall_ms, max_bytes) {
        0
    } else {
        124
    }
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
    let conn_timeout_ms = max_wall_ms.map(|m| m.min(5000) as i32).unwrap_or(2000);
    let sock = match sys::connect_unix_stream_verified(uds_path, true, conn_timeout_ms, upstream_uid) {
        Ok(fd) => fd,
        Err(sys::ETIMEDOUT) => return 124,
        Err(_) => return 1,
    };
    let s = sock.as_raw_fd();
    let ack_dl = wall_dl
        .unwrap_or_else(|| Instant::now() + Duration::from_millis(2000))
        .min(Instant::now() + Duration::from_millis(5000));
    let req = format!("CONNECT {}\n", port);
    if !write_full_fd_deadline(s, req.as_bytes(), ack_dl) {
        return if Instant::now() >= ack_dl { 124 } else { 1 };
    }

    // Read hybrid-vsock handshake line (`OK <host_port>\n`) byte-by-byte within bounded wall time
    let mut ack = [0u8; 64];
    let mut pos = 0usize;
    while pos + 1 < ack.len() {
        let now = Instant::now();
        if now >= ack_dl {
            return 124;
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
            return if pr == 0 { 124 } else { 1 };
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
            return 1;
        }
        ack[pos] = ch;
        pos += 1;
        if ch == b'\n' {
            break;
        }
    }
    if pos < 3 || ack[pos - 1] != b'\n' || &ack[..2] != b"OK" || !matches!(ack[2], b' ' | b'\r' | b'\n') {
        return 1;
    }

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
    if pump_bidirectional_with_limits(STDIN_FILENO, STDOUT_FILENO, s, rem_wall_ms, max_bytes) {
        0
    } else {
        124
    }
}

static CHLD_PENDING: AtomicBool = AtomicBool::new(false);

extern "C" fn on_sigchld(_sig: c_int) {
    CHLD_PENDING.store(true, Ordering::Release);
}

fn reap_children(active: &mut usize) {
    let mut status: c_int = 0;
    while unsafe { sys::waitpid(-1, &mut status, WNOHANG) } > 0 {
        *active = active.saturating_sub(1);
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
    let mut active_children = 0usize;
    let mut next_lstat = Instant::now() + Duration::from_secs(1);

    while !STOP_REQUESTED.load(Ordering::Acquire) {
        if CHLD_PENDING.swap(false, Ordering::AcqRel) {
            reap_children(&mut active_children);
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
                reap_children(&mut active_children);
                continue;
            }
            thread::sleep(Duration::from_millis(50));
            continue;
        }
        if pr == 0 {
            reap_children(&mut active_children);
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
                reap_children(&mut active_children);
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
        reap_children(&mut active_children);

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
        if active_children >= max_children {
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
        active_children += 1;
        if let Some(m) = old_mask {
            sys::restore_signals(&m);
        }
        drop(cli);
    }

    drop(srv);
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

    if cmd_connect("2", "8200", None, None) != 2 || cmd_connect("200", "0", None, None) != 2 {
        return Err("cmd_connect validation failed".into());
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
    let completed = pump_bidirectional_with_limits(sa1.as_raw_fd(), sa1.as_raw_fd(), sb1.as_raw_fd(), Some(60), None);
    drop((sa0, sa1, sb0, sb1));
    if completed || t0.elapsed() > Duration::from_millis(1500) {
        return Err("pump_bidirectional_with_limits failed to enforce wall-clock deadline".into());
    }

    // Byte cap truncates oversized Guest -> Host response cleanly
    let (ca0, ca1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp cap a {}", e))?;
    let (cb0, cb1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp cap b {}", e))?;
    unsafe { sys::shutdown(ca0.as_raw_fd(), SHUT_WR) };
    let _ = write_full_fd(cb0.as_raw_fd(), b"0123456789ABCDEF");
    unsafe { sys::shutdown(cb0.as_raw_fd(), SHUT_WR) };
    if !pump_bidirectional_with_limits(ca1.as_raw_fd(), ca1.as_raw_fd(), cb1.as_raw_fd(), Some(2000), Some(6)) {
        return Err("byte-capped pump timed out".into());
    }
    drop((ca1, cb1));
    let mut cap_rx = [0u8; 32];
    let cap_n = unsafe { sys::read(ca0.as_raw_fd(), cap_rx.as_mut_ptr() as *mut c_void, cap_rx.len()) };
    drop((ca0, cb0));
    if cap_n != 6 || &cap_rx[..6] != b"012345" {
        return Err(format!("byte-cap mismatch (n={})", cap_n));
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
            "--unix" | "--exec" => return Ok((opts, sock_mode, i)),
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
    let _ = sys::harden_process();
    if args.len() == 2 && args[1] == "--peer-cid" {
        process::exit(cmd_peer_cid());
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
        let Ok(up) = sys::connect_unix_stream(&args[2], false) else {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test_passes() {
        run_self_test().expect("vsock-gate self-test");
    }
}
