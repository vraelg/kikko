//! Kikko Static-PIE musl Kernel-Authenticated AF_VSOCK Gatekeeper & Stream Mux.
//!
//! Modes:
//!   1. `kikko-vsock-gate --listen <vsock_port> <expected_cid|any> --unix <unix_sock>`
//!   2. `kikko-vsock-gate --listen <vsock_port> <expected_cid|any> --exec <prog> [args...]`
//!   3. `kikko-vsock-gate --peer-cid`
//!   4. `kikko-vsock-gate --ch-connect <ch_vsock_uds> <port>`
//!   5. `kikko-vsock-gate <expected_cid> <unix_sock>`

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
    POLLERR, POLLHUP, POLLIN, POLLNVAL, POLLOUT, PollFd, SA_NOCLDSTOP, SHUT_WR, SIGCHLD, SIGPIPE,
    SOCK_CLOEXEC, SOCK_NONBLOCK, STDIN_FILENO, STDOUT_FILENO, SockaddrStorage, SockaddrVm, WNOHANG,
};

const MAX_CONCURRENT_CHILDREN: usize = 64;
const HALF_CLOSE_DRAIN_TIMEOUT_MS: u64 = 30_000;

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

fn build_envp_with_cid(peer_cid: u32) -> Option<Vec<CString>> {
    let mut entries = Vec::new();
    for (k, v) in std::env::vars() {
        if k == "KIKKO_VERIFIED_PEER_CID" {
            continue;
        }
        if let Ok(cs) = CString::new(format!("{}={}", k, v)) {
            entries.push(cs);
        }
    }
    entries.push(CString::new(format!("KIKKO_VERIFIED_PEER_CID={}", peer_cid)).ok()?);
    Some(entries)
}

fn parse_u32_strict(s: &str) -> Option<u32> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u32>().ok()
}

fn check_vsock_peer(want_cid: &str, ss: &SockaddrStorage, len: u32) -> Option<u32> {
    let peer_cid = sys::extract_vsock_cid(ss, len)?;
    if want_cid == "any" {
        return Some(peer_cid);
    }
    let want = parse_u32_strict(want_cid)?;
    if peer_cid == want { Some(peer_cid) } else { None }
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

fn write_full_fd(fd: RawFd, buf: &[u8]) -> bool {
    let mut off = 0usize;
    while off < buf.len() {
        let w = unsafe { sys::write(fd, buf[off..].as_ptr() as *const c_void, buf.len() - off) };
        if w < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
                let pr = loop {
                    pfd.revents = 0;
                    let r = unsafe { sys::poll(&mut pfd, 1, 5000) };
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

/// Full-duplex non-blocking stream pump between `(in_a, out_a)` and `sock_b`
/// with symmetric half-close drain and optional un-resettable wall-clock limit.
/// Returns `true` on clean completion, `false` if `max_wall_ms` expired.
fn pump_bidirectional_with_timeout(
    in_a: RawFd,
    out_a: RawFd,
    sock_b: RawFd,
    max_wall_ms: Option<u64>,
) -> bool {
    let mut a_to_b = vec![0u8; 32768];
    let mut a2b_off = 0usize;
    let mut a2b_len = 0usize;
    let mut b_to_a = vec![0u8; 32768];
    let mut b2a_off = 0usize;
    let mut b2a_len = 0usize;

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
                    let nr = unsafe {
                        sys::read(sock_b, b_to_a[b2a_len..].as_mut_ptr() as *mut c_void, b_to_a.len() - b2a_len)
                    };
                    if nr > 0 {
                        b2a_len += nr as usize;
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
    let _ = pump_bidirectional_with_timeout(in_a, out_a, sock_b, None);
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

fn cmd_connect(cid_str: &str, port_str: &str, max_wall_ms: Option<u64>) -> i32 {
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
    if pump_bidirectional_with_timeout(STDIN_FILENO, STDOUT_FILENO, sock.as_raw_fd(), max_wall_ms) {
        0
    } else {
        124
    }
}

fn cmd_ch_connect(uds_path: &str, port_str: &str) -> i32 {
    let Some(port) = parse_u32_strict(port_str).filter(|&p| p > 0) else {
        return 1;
    };
    let Ok(sock) = sys::connect_unix_stream(uds_path, false) else {
        return 1;
    };
    let s = sock.as_raw_fd();
    let req = format!("CONNECT {}\n", port);
    if !write_full_fd(s, req.as_bytes()) {
        return 1;
    }

    // Read Cloud-Hypervisor handshake line (`OK <host_port>\n`) byte-by-byte
    let mut ack = [0u8; 64];
    let mut pos = 0usize;
    while pos + 1 < ack.len() {
        let mut pfd = PollFd { fd: s, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, 2000) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 {
            return 1;
        }
        let mut ch = 0u8;
        let nr = loop {
            let r = unsafe { sys::read(s, &mut ch as *mut u8 as *mut c_void, 1) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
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

    pump_bidirectional(STDIN_FILENO, STDOUT_FILENO, s);
    0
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

fn run_listen_loop(port_str: &str, want_cid: &str, mode: &str, target: &[String]) -> i32 {
    let Some(port) = parse_u32_strict(port_str).filter(|&p| p > 0) else {
        eprintln!("kikko-vsock-gate: invalid AF_VSOCK port '{}'", port_str);
        return 2;
    };
    if want_cid != "any" && parse_u32_strict(want_cid).is_none() {
        eprintln!("kikko-vsock-gate: invalid expected CID '{}'", want_cid);
        return 2;
    }
    let c_target: Vec<CString> = match target
        .iter()
        .map(|s| CString::new(s.as_str()))
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(v) if !v.is_empty() && v.len() <= 64 => v,
        _ => return 2,
    };

    let srv = match sys::vsock_listen(port, 64) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-vsock-gate: listen(AF_VSOCK port {}): errno {}", port, e);
            return 1;
        }
    };
    let srv_fl = unsafe { sys::fcntl(srv.as_raw_fd(), F_GETFL) };
    if srv_fl >= 0 {
        let _ = unsafe { sys::fcntl(srv.as_raw_fd(), F_SETFL, srv_fl | O_NONBLOCK) };
    }

    sys::ignore_sigpipe();
    CHLD_PENDING.store(false, Ordering::Release);
    let _ = sys::install_signal_handler(SIGCHLD, on_sigchld, SA_NOCLDSTOP);

    let mut active_children = 0usize;
    loop {
        if CHLD_PENDING.swap(false, Ordering::AcqRel) {
            reap_children(&mut active_children);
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

        let Some(peer_cid) = check_vsock_peer(want_cid, &peer_ss, peer_len) else {
            continue;
        };
        if active_children >= MAX_CONCURRENT_CHILDREN {
            continue;
        }

        // Pre-resolve executable path & merged envp BEFORE fork() so child only calls
        // async-signal-safe syscalls (no post-fork setenv/PATH allocation).
        let exec_pre = if mode == "--exec" {
            let Some(prog_c) = resolve_exec_path(&target[0]) else {
                continue;
            };
            let Some(envp_c) = build_envp_with_cid(peer_cid) else {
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
            if mode == "--unix" {
                // Retry briefly on ENOENT/ECONNREFUSED so concurrent peer startup (e.g. waypipe
                // binding its UDS during App VM boot) never drops an early guest connection.
                let mut up_opt = None;
                for _ in 0..40 {
                    if let Ok(fd) = sys::connect_unix_stream(&target[0], false) {
                        up_opt = Some(fd);
                        break;
                    }
                    thread::sleep(Duration::from_millis(50));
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
            sys::_exit(cmd_ch_connect(&uds, "8200"));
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
    let _ = fs::remove_file(&uds);
    let _ = fs::remove_dir(&tdir);

    if rn != 5 || &reply[..5] != b"PONG\n" || !sys::w_if_exited(st1) || sys::w_exit_status(st1) != 0 {
        return Err("ch-connect self-test failed".into());
    }

    if cmd_connect("2", "8200", None) != 2 || cmd_connect("200", "0", None) != 2 {
        return Err("cmd_connect validation failed".into());
    }

    // Wall-clock timeout bounds stalled peers (closes infinite hang & Slowloris)
    let (sa0, sa1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp stall a {}", e))?;
    let (sb0, sb1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp stall b {}", e))?;
    let t0 = Instant::now();
    let completed = pump_bidirectional_with_timeout(sa1.as_raw_fd(), sa1.as_raw_fd(), sb1.as_raw_fd(), Some(60));
    drop((sa0, sa1, sb0, sb1));
    if completed || t0.elapsed() > Duration::from_millis(1500) {
        return Err("pump_bidirectional_with_timeout failed to enforce wall-clock deadline".into());
    }

    println!("kikko-vsock-gate self-test ok");
    Ok(())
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
    if args.len() == 2 && args[1] == "--peer-cid" {
        process::exit(cmd_peer_cid());
    }
    if args.len() == 4 && args[1] == "--connect" {
        process::exit(cmd_connect(&args[2], &args[3], None));
    }
    if args.len() == 6 && args[1] == "--connect" && args[4] == "--timeout-ms" {
        let Some(ms) = parse_u32_strict(&args[5]).filter(|&m| m > 0) else {
            eprintln!("kikko-vsock-gate: invalid --timeout-ms '{}'", args[5]);
            process::exit(2);
        };
        process::exit(cmd_connect(&args[2], &args[3], Some(ms as u64)));
    }
    if args.len() == 4 && args[1] == "--ch-connect" {
        process::exit(cmd_ch_connect(&args[2], &args[3]));
    }
    if args.len() >= 6 && args[1] == "--listen" {
        let mode = args[4].as_str();
        if mode == "--unix" || mode == "--exec" {
            process::exit(run_listen_loop(&args[2], &args[3], mode, &args[5..]));
        }
        eprintln!("Usage: kikko-vsock-gate --listen <port> <cid|any> {{--unix <sock> | --exec <cmd> [args...]}}");
        process::exit(2);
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
        "Usage:\n  kikko-vsock-gate --listen <port> <cid|any> {{--unix <sock> | --exec <cmd> [args...]}}\n  kikko-vsock-gate --connect <cid> <port>\n  kikko-vsock-gate --peer-cid\n  kikko-vsock-gate --ch-connect <ch_vsock_uds> <port>\n  kikko-vsock-gate <expected_cid> <target_unix_sock>"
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
