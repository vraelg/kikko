//! Kikko Static-PIE musl Dual AF_UNIX Stream Hub (`crosvm` virtio-console).
//!
//! Binds BOTH `<crosvm_serial_sock>` and `<console_sock>` immediately (`0660`)
//! before accepting connections so `crosvm` connects without accept-before-bind
//! races while multiple `kikko-app` launchers / `kikko-app shell` clients attach
//! and detach freely without closing `crosvm`'s serial stream.

use std::ffi::{c_int, c_void};
use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::process;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use kikko_sys::{
    self as sys, EAGAIN, EINTR, EWOULDBLOCK, MSG_NOSIGNAL, Osc52Filter, POLLERR, POLLHUP, POLLIN,
    POLLNVAL, POLLOUT, PollFd, SIGINT, SIGTERM, SOCK_CLOEXEC, SOCK_NONBLOCK,
};

const MAX_CONSOLE_CLIENTS: usize = 16;
const OUT_BUF_CAP: usize = 65536;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop_sig(_sig: c_int) {
    STOP.store(true, Ordering::Relaxed);
}

struct OutBuf {
    data: Vec<u8>,
    off: usize,
}

impl OutBuf {
    fn new() -> Self {
        Self { data: Vec::with_capacity(4096), off: 0 }
    }

    fn has_pending(&self) -> bool {
        self.off < self.data.len()
    }

    fn clear(&mut self) {
        self.data.clear();
        self.off = 0;
    }

    fn compact(&mut self) {
        if self.off == 0 {
            return;
        }
        if self.off >= self.data.len() {
            self.clear();
            return;
        }
        let rem = self.data.len() - self.off;
        self.data.copy_within(self.off.., 0);
        self.data.truncate(rem);
        self.off = 0;
    }

    /// Flush queued bytes to a non-blocking stream socket.
    /// Returns `true` if flushed or queued on EAGAIN, `false` on fatal error.
    fn flush(&mut self, fd: RawFd) -> bool {
        while self.off < self.data.len() {
            let w = unsafe {
                sys::send(
                    fd,
                    self.data[self.off..].as_ptr() as *const c_void,
                    self.data.len() - self.off,
                    MSG_NOSIGNAL,
                )
            };
            if w < 0 {
                let err = sys::last_errno();
                if err == EINTR {
                    continue;
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    self.compact();
                    return true;
                }
                return false;
            }
            if w == 0 {
                return false;
            }
            self.off += w as usize;
        }
        self.clear();
        true
    }

    /// Append bytes into buffer, flushing directly when `fd` is connected and queue is empty.
    fn enqueue(&mut self, fd: Option<RawFd>, src: &[u8], drop_on_full: bool) -> bool {
        let mut pos = 0usize;
        if let Some(raw_fd) = fd {
            if !self.has_pending() {
                while pos < src.len() {
                    let w = unsafe {
                        sys::send(
                            raw_fd,
                            src[pos..].as_ptr() as *const c_void,
                            src.len() - pos,
                            MSG_NOSIGNAL,
                        )
                    };
                    if w < 0 {
                        let err = sys::last_errno();
                        if err == EINTR {
                            continue;
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            break;
                        }
                        return false;
                    }
                    if w == 0 {
                        return false;
                    }
                    pos += w as usize;
                }
            }
        }
        if pos == src.len() {
            return true;
        }
        self.compact();
        let mut rem = src.len() - pos;
        let room = OUT_BUF_CAP.saturating_sub(self.data.len());
        if rem > room {
            if drop_on_full {
                rem = room;
            } else {
                return false;
            }
        }
        if rem > 0 {
            self.data.extend_from_slice(&src[pos..pos + rem]);
        }
        true
    }
}

struct ClientSlot {
    fd: Option<OwnedFd>,
    out: OutBuf,
}

impl ClientSlot {
    fn new() -> Self {
        Self { fd: None, out: OutBuf::new() }
    }

    fn close(&mut self) {
        self.fd = None;
        self.out.clear();
    }
}

fn run_hub(serial_path: &str, console_path: &str) -> Result<(), String> {
    let srv_serial = sys::bind_unix_listener(serial_path, 0o660, 16)
        .map_err(|e| format!("bind serial '{}': errno {}", serial_path, e))?;
    let srv_console = match sys::bind_unix_listener(console_path, 0o660, 16) {
        Ok(fd) => fd,
        Err(e) => {
            let _ = fs::remove_file(serial_path);
            return Err(format!("bind console '{}': errno {}", console_path, e));
        }
    };

    let mut crosvm_fd: Option<OwnedFd> = None;
    let mut vmm_out = OutBuf::new();
    let mut osc_filter = Osc52Filter::new();
    let mut filtered_buf: Vec<u8> = Vec::with_capacity(16384);
    let mut clients: Vec<ClientSlot> = (0..MAX_CONSOLE_CLIENTS).map(|_| ClientSlot::new()).collect();
    let mut buf = [0u8; 16384];
    let my_euid = sys::current_euid();

    while !STOP.load(Ordering::Relaxed) {
        let mut pfds = Vec::with_capacity(3 + MAX_CONSOLE_CLIENTS);
        let mut slot_map = Vec::with_capacity(3 + MAX_CONSOLE_CLIENTS);

        // Single-owner backend lock: only accept on `srv_serial` when no VMM is currently attached
        let serial_ev = if crosvm_fd.is_none() { POLLIN } else { 0 };
        pfds.push(PollFd { fd: srv_serial.as_raw_fd(), events: serial_ev, revents: 0 });
        slot_map.push(usize::MAX);
        pfds.push(PollFd { fd: srv_console.as_raw_fd(), events: POLLIN, revents: 0 });
        slot_map.push(usize::MAX);

        let mut crosvm_pidx: Option<usize> = None;
        if let Some(ref cfd) = crosvm_fd {
            crosvm_pidx = Some(pfds.len());
            let mut ev = POLLIN;
            if vmm_out.has_pending() {
                ev |= POLLOUT;
            }
            pfds.push(PollFd { fd: cfd.as_raw_fd(), events: ev, revents: 0 });
            slot_map.push(usize::MAX);
        }

        // Backpressure console clients when `vmm_out` approaches capacity instead of silently dropping bytes
        let vmm_can_accept = vmm_out.data.len().saturating_sub(vmm_out.off) <= OUT_BUF_CAP / 2;
        let client_start = pfds.len();
        for (i, slot) in clients.iter().enumerate() {
            if let Some(ref cfd) = slot.fd {
                let mut ev = if vmm_can_accept { POLLIN } else { 0 };
                if slot.out.has_pending() {
                    ev |= POLLOUT;
                }
                pfds.push(PollFd { fd: cfd.as_raw_fd(), events: ev, revents: 0 });
                slot_map.push(i);
            }
        }

        let r = unsafe { sys::poll(pfds.as_mut_ptr(), pfds.len() as _, 1000) };
        if r < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if r == 0 {
            continue;
        }

        if crosvm_fd.is_none() && (pfds[0].revents & POLLIN) != 0 {
            let nfd = unsafe {
                sys::accept4(
                    srv_serial.as_raw_fd(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    SOCK_NONBLOCK | SOCK_CLOEXEC,
                )
            };
            if nfd >= 0 {
                let candidate = unsafe { OwnedFd::from_raw_fd(nfd) };
                // Authenticate VMM backend peer via kernel SO_PEERCRED (must match hub euid or root)
                let peer_ok = sys::get_peer_cred(candidate.as_raw_fd())
                    .map(|c| c.uid == my_euid || c.uid == 0)
                    .unwrap_or(false);
                if peer_ok {
                    crosvm_fd = Some(candidate);
                    crosvm_pidx = None;
                    if vmm_out.has_pending() {
                        let raw = crosvm_fd.as_ref().unwrap().as_raw_fd();
                        if !vmm_out.flush(raw) {
                            crosvm_fd = None;
                        }
                    }
                }
            }
        }

        if (pfds[1].revents & POLLIN) != 0 {
            loop {
                let cfd = unsafe {
                    sys::accept4(
                        srv_console.as_raw_fd(),
                        ptr::null_mut(),
                        ptr::null_mut(),
                        SOCK_NONBLOCK | SOCK_CLOEXEC,
                    )
                };
                if cfd < 0 {
                    break;
                }
                let owned = unsafe { OwnedFd::from_raw_fd(cfd) };
                if let Some(slot) = clients.iter_mut().find(|s| s.fd.is_none()) {
                    slot.out.clear();
                    slot.fd = Some(owned);
                }
                // else dropped -> closed automatically
            }
        }

        // Drain console clients BEFORE crosvm output so one-shot commands flush before EPIPE
        for k in client_start..pfds.len() {
            let rev = pfds[k].revents;
            if rev == 0 {
                continue;
            }
            let idx = slot_map[k];
            let Some(cfd) = clients[idx].fd.as_ref().map(|f| f.as_raw_fd()) else {
                continue;
            };

            if (rev & POLLOUT) != 0 && clients[idx].out.has_pending() {
                if !clients[idx].out.flush(cfd) {
                    clients[idx].close();
                    continue;
                }
            }
            if (rev & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                loop {
                    let avail = OUT_BUF_CAP.saturating_sub(vmm_out.data.len().saturating_sub(vmm_out.off));
                    if avail == 0 {
                        break;
                    }
                    let want = buf.len().min(avail);
                    let n = unsafe { sys::recv(cfd, buf.as_mut_ptr() as *mut c_void, want, 0) };
                    if n > 0 {
                        let vfd = crosvm_fd.as_ref().map(|f| f.as_raw_fd());
                        if !vmm_out.enqueue(vfd, &buf[..n as usize], false) {
                            crosvm_fd = None;
                            crosvm_pidx = None;
                        }
                    } else if n == 0 {
                        clients[idx].close();
                        break;
                    } else {
                        let err = sys::last_errno();
                        if err == EINTR {
                            continue;
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            break;
                        }
                        clients[idx].close();
                        break;
                    }
                }
            }
        }

        if let (Some(pidx), Some(vfd)) = (crosvm_pidx, crosvm_fd.as_ref().map(|f| f.as_raw_fd())) {
            let mut rev = pfds[pidx].revents;
            if rev != 0 {
                if (rev & POLLOUT) != 0 && vmm_out.has_pending() {
                    if !vmm_out.flush(vfd) {
                        crosvm_fd = None;
                        rev = 0;
                    }
                }
                if crosvm_fd.is_some() && (rev & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    loop {
                        let n = unsafe { sys::recv(vfd, buf.as_mut_ptr() as *mut c_void, buf.len(), 0) };
                        if n > 0 {
                            osc_filter.filter(&buf[..n as usize], &mut filtered_buf);
                            if !filtered_buf.is_empty() {
                                for slot in clients.iter_mut() {
                                    if let Some(cfd) = slot.fd.as_ref().map(|f| f.as_raw_fd()) {
                                        if !slot.out.enqueue(Some(cfd), &filtered_buf, false) {
                                            slot.close();
                                        }
                                    }
                                }
                            }
                        } else if n == 0 {
                            crosvm_fd = None;
                            break;
                        } else {
                            let err = sys::last_errno();
                            if err == EINTR {
                                continue;
                            }
                            if err == EAGAIN || err == EWOULDBLOCK {
                                break;
                            }
                            crosvm_fd = None;
                            break;
                        }
                    }
                }
            }
        }
    }

    drop(clients);
    drop(crosvm_fd);
    drop(srv_serial);
    drop(srv_console);
    let _ = fs::remove_file(serial_path);
    let _ = fs::remove_file(console_path);
    Ok(())
}

fn run_self_test() -> Result<(), String> {
    let pid = unsafe { sys::getpid() };
    let tdir = std::env::temp_dir().join(format!("kikko-shub-rs-{}", pid));
    fs::create_dir_all(&tdir).map_err(|e| e.to_string())?;
    let s_sock = tdir.join("serial.sock").to_string_lossy().to_string();
    let c_sock = tdir.join("console.sock").to_string_lossy().to_string();

    let child = unsafe { sys::fork() };
    if child < 0 {
        let _ = fs::remove_dir_all(&tdir);
        return Err("fork failed".into());
    }
    if child == 0 {
        sys::ignore_sigpipe();
        STOP.store(false, Ordering::Relaxed);
        let _ = sys::install_signal_handler(SIGTERM, on_stop_sig, 0);
        let rc = if run_hub(&s_sock, &c_sock).is_ok() { 0 } else { 1 };
        unsafe { sys::_exit(rc) };
    }

    let res = (|| -> Result<(), String> {
        for _ in 0..100 {
            if Path::new(&s_sock).exists() && Path::new(&c_sock).exists() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let vm_fd = sys::connect_unix_stream(&s_sock, false).map_err(|e| format!("connect serial {}", e))?;
        let cli1 = sys::connect_unix_stream(&c_sock, false).map_err(|e| format!("connect cli1 {}", e))?;
        let cmd = b"firefox &\n";
        if unsafe { sys::write(cli1.as_raw_fd(), cmd.as_ptr() as *const c_void, cmd.len()) } != cmd.len() as isize {
            return Err("write cli1 failed".into());
        }
        drop(cli1);

        let mut rx = [0u8; 32];
        let n = unsafe { sys::read(vm_fd.as_raw_fd(), rx.as_mut_ptr() as *mut c_void, cmd.len()) };
        if n != cmd.len() as isize || &rx[..cmd.len()] != cmd {
            return Err("serial read mismatch".into());
        }

        let cli2 = sys::connect_unix_stream(&c_sock, false).map_err(|e| format!("connect cli2 {}", e))?;
        let ready = b"READY\n";
        if unsafe { sys::write(vm_fd.as_raw_fd(), ready.as_ptr() as *const c_void, ready.len()) } != ready.len() as isize {
            return Err("write vm_fd failed".into());
        }
        rx.fill(0);
        let n2 = unsafe { sys::read(cli2.as_raw_fd(), rx.as_mut_ptr() as *mut c_void, ready.len()) };
        if n2 != ready.len() as isize || &rx[..ready.len()] != ready {
            return Err("cli2 read mismatch".into());
        }
        Ok(())
    })();

    unsafe {
        sys::kill(child, SIGTERM);
        let mut st = 0;
        while sys::waitpid(child, &mut st, 0) < 0 && sys::last_errno() == EINTR {}
    }
    let _ = fs::remove_file(&s_sock);
    let _ = fs::remove_file(&c_sock);
    let _ = fs::remove_dir(&tdir);
    res?;
    println!("kikko-serial-hub self-test ok");
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 2 && args[1] == "--self-test" {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-serial-hub: {}", e);
            process::exit(1);
        }
        return;
    }
    if args.len() != 3 {
        eprintln!("Usage: kikko-serial-hub <crosvm_serial_sock> <console_sock>");
        process::exit(2);
    }

    sys::ignore_sigpipe();
    let _ = sys::install_signal_handler(SIGINT, on_stop_sig, 0);
    let _ = sys::install_signal_handler(SIGTERM, on_stop_sig, 0);

    if let Err(e) = run_hub(&args[1], &args[2]) {
        eprintln!("kikko-serial-hub: {}", e);
        process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test_passes() {
        run_self_test().expect("serial-hub self-test");
    }
}
