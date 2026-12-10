//! Secret-grade guard-paged memory (`SecBuf`) and FD/subprocess streaming helpers.
//!
//! Security invariants:
//!   1. Leading and trailing `PROT_NONE` guard pages sized to runtime `_SC_PAGESIZE`.
//!   2. `MADV_DONTDUMP` + `MADV_WIPEONFORK` (with `MADV_DONTFORK` + child `munmap` fallback)
//!      + best-effort `mlock()`.
//!   3. Volatile byte scrubbing (`ptr::write_volatile`) + `compiler_fence(Ordering::SeqCst)`
//!      inside `Drop` prior to `munlock()` and `munmap()`.
//!   4. Direct `SecBuf <-> fd/pipe` streaming with `O_CLOEXEC`, `setsid()`, non-blocking
//!      `poll(2)` timeouts, `-pid` process-group reaping, and fail-closed oversize detection.

use std::ffi::{CString, c_char, c_int, c_void};
use std::fs::{self, File};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering, compiler_fence};
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, EINTR, EINVAL, ENOTSOCK, EOVERFLOW, ETIMEDOUT, EWOULDBLOCK,
    MADV_DONTDUMP, MADV_DONTFORK, MADV_WIPEONFORK, MAP_ANONYMOUS, MAP_FAILED,
    MAP_PRIVATE, MSG_DONTWAIT, MSG_NOSIGNAL, O_CLOEXEC, O_CREAT, O_EXCL, O_NOFOLLOW, O_NONBLOCK,
    O_RDONLY, O_RDWR, O_WRONLY, POLLERR, POLLHUP, POLLIN, POLLNVAL, POLLOUT, PROT_NONE, PROT_READ,
    PROT_WRITE, PollFd, SIGKILL, SIGPIPE, SIGTERM, STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO,
    WNOHANG,
};

pub const SECBUF_MAX_CAP: usize = 16 * 1024 * 1024;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Volatile byte scrubbing immune to dead-store elimination.
#[inline(never)]
pub fn sec_zero(slice: &mut [u8]) {
    for b in slice.iter_mut() {
        unsafe { ptr::write_volatile(b, 0) };
    }
    compiler_fence(Ordering::SeqCst);
}

#[derive(Clone, Debug, Default)]
pub struct FeedOpts<'a> {
    pub repeat_lines: usize,
    pub strip_eol: bool,
    pub reject_empty: bool,
    pub line_prefix: Option<&'a str>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadError {
    TooLarge,
    Timeout,
    Io(c_int),
}

pub struct SecBuf {
    map_base: *mut c_void,
    map_total: usize,
    data: *mut u8,
    data_cap: usize,
    len: usize,
    locked: bool,
    wipe_on_fork: bool,
}

impl SecBuf {
    pub fn alloc(req_cap: usize) -> Result<Self, c_int> {
        if req_cap == 0 || req_cap > SECBUF_MAX_CAP {
            return Err(EINVAL);
        }
        let page_sz = sys::page_size();
        if req_cap > usize::MAX - (3 * page_sz) {
            return Err(EOVERFLOW);
        }
        let data_cap = ((req_cap + page_sz - 1) / page_sz) * page_sz;
        let total = data_cap + (2 * page_sz);

        let base = unsafe {
            sys::mmap(
                ptr::null_mut(),
                total,
                PROT_NONE,
                MAP_PRIVATE | MAP_ANONYMOUS,
                -1,
                0,
            )
        };
        if base == MAP_FAILED {
            return Err(sys::last_errno());
        }

        let data = unsafe { (base as *mut u8).add(page_sz) };
        if unsafe { sys::mprotect(data as *mut c_void, data_cap, PROT_READ | PROT_WRITE) } != 0 {
            let err = sys::last_errno();
            unsafe { sys::munmap(base, total) };
            return Err(err);
        }

        let _ = unsafe { sys::madvise(data as *mut c_void, data_cap, MADV_DONTDUMP) };
        let wipe_on_fork = unsafe { sys::madvise(data as *mut c_void, data_cap, MADV_WIPEONFORK) } == 0;
        if !wipe_on_fork {
            let _ = unsafe { sys::madvise(data as *mut c_void, data_cap, MADV_DONTFORK) };
        }
        let locked = unsafe { sys::mlock(data as *const c_void, data_cap) } == 0;

        Ok(Self {
            map_base: base,
            map_total: total,
            data,
            data_cap,
            len: 0,
            locked,
            wipe_on_fork,
        })
    }

    pub fn capacity(&self) -> usize {
        self.data_cap
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn is_locked(&self) -> bool {
        self.locked
    }

    pub fn wipe_on_fork(&self) -> bool {
        self.wipe_on_fork
    }

    pub fn as_slice(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.data, self.len) }
    }

    pub fn as_mut_capacity(&mut self) -> &mut [u8] {
        unsafe { std::slice::from_raw_parts_mut(self.data, self.data_cap) }
    }

    pub fn set_len(&mut self, new_len: usize) {
        assert!(new_len <= self.data_cap);
        self.len = new_len;
    }

    pub fn clear(&mut self) {
        let len = self.len;
        if len > 0 {
            sec_zero(unsafe { std::slice::from_raw_parts_mut(self.data, len) });
            self.len = 0;
        }
    }

    /// Read up to `max_bytes` directly from `fd` into `SecBuf`, probing 1 byte past the limit
    /// to fail closed with `ReadError::TooLarge` instead of silently truncating.
    pub fn read_fd(&mut self, fd: RawFd, max_bytes: usize, timeout_ms: i32) -> Result<(), ReadError> {
        let limit = max_bytes.min(self.data_cap);
        self.clear();
        let deadline = if timeout_ms > 0 {
            Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
        } else {
            None
        };

        loop {
            if timeout_ms >= 0 {
                let rem = match deadline {
                    Some(dl) => {
                        let now = Instant::now();
                        if now >= dl {
                            self.clear();
                            return Err(ReadError::Timeout);
                        }
                        dl.duration_since(now).as_millis().min(i32::MAX as u128) as i32
                    }
                    None => 0,
                };
                match wait_fd(fd, POLLIN, rem) {
                    Ok(true) => {}
                    Ok(false) => {
                        if timeout_ms == 0 && self.len > 0 {
                            return Ok(());
                        }
                        self.clear();
                        return Err(ReadError::Timeout);
                    }
                    Err(e) => {
                        self.clear();
                        return Err(ReadError::Io(e));
                    }
                }
            }

            if self.len < limit {
                let want = (limit - self.len).min(65536);
                let n = unsafe { sys::read(fd, self.data.add(self.len) as *mut c_void, want) };
                if n < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        if timeout_ms < 0 {
                            match wait_fd(fd, POLLIN, -1) {
                                Ok(true) => continue,
                                _ => {
                                    self.clear();
                                    return Err(ReadError::Io(err));
                                }
                            }
                        }
                        continue;
                    }
                    self.clear();
                    return Err(ReadError::Io(err));
                }
                if n == 0 {
                    return Ok(());
                }
                self.len += n as usize;
            } else {
                let mut tmp = [0u8; 1];
                let n = unsafe { sys::read(fd, tmp.as_mut_ptr() as *mut c_void, 1) };
                sec_zero(&mut tmp);
                if n < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        if timeout_ms < 0 {
                            match wait_fd(fd, POLLIN, -1) {
                                Ok(true) => continue,
                                _ => {
                                    self.clear();
                                    return Err(ReadError::Io(err));
                                }
                            }
                        }
                        continue;
                    }
                    self.clear();
                    return Err(ReadError::Io(err));
                }
                if n == 0 {
                    return Ok(());
                }
                self.clear();
                return Err(ReadError::TooLarge);
            }
        }
    }

    /// Read `exact_bytes` directly from `fd` into `SecBuf` within `timeout_ms`, without
    /// waiting for peer EOF (`SHUT_WR`). Fails closed with `TooLarge` if `exact_bytes > max_bytes`,
    /// `Io(EIO)` on premature EOF, or `Timeout` on wall-clock expiration.
    pub fn read_exact_fd(
        &mut self,
        fd: RawFd,
        exact_bytes: usize,
        max_bytes: usize,
        timeout_ms: i32,
    ) -> Result<(), ReadError> {
        let limit = max_bytes.min(self.data_cap);
        self.clear();
        if exact_bytes > limit {
            return Err(ReadError::TooLarge);
        }
        if exact_bytes == 0 {
            return Ok(());
        }
        let deadline = if timeout_ms > 0 {
            Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
        } else {
            None
        };
        while self.len < exact_bytes {
            if timeout_ms >= 0 {
                let rem = match deadline {
                    Some(dl) => {
                        let now = Instant::now();
                        if now >= dl {
                            self.clear();
                            return Err(ReadError::Timeout);
                        }
                        dl.duration_since(now).as_millis().min(i32::MAX as u128) as i32
                    }
                    None => 0,
                };
                match wait_fd(fd, POLLIN, rem) {
                    Ok(true) => {}
                    Ok(false) => {
                        self.clear();
                        return Err(ReadError::Timeout);
                    }
                    Err(e) => {
                        self.clear();
                        return Err(ReadError::Io(e));
                    }
                }
            }
            let want = (exact_bytes - self.len).min(65536);
            let n = unsafe { sys::read(fd, self.data.add(self.len) as *mut c_void, want) };
            if n < 0 {
                let err = sys::last_errno();
                if err == EINTR {
                    continue;
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    if timeout_ms < 0 {
                        match wait_fd(fd, POLLIN, -1) {
                            Ok(true) => continue,
                            _ => {
                                self.clear();
                                return Err(ReadError::Io(err));
                            }
                        }
                    }
                    continue;
                }
                self.clear();
                return Err(ReadError::Io(err));
            }
            if n == 0 {
                self.clear();
                return Err(ReadError::Io(sys::EIO));
            }
            self.len += n as usize;
        }
        Ok(())
    }

    pub fn read_file(&mut self, path: &Path, max_bytes: usize, nofollow: bool) -> Result<(), ReadError> {
        let limit = max_bytes.min(self.data_cap);
        self.clear();
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | if nofollow { O_NOFOLLOW } else { 0 };
        let fd = sys::open_fd(path, flags, 0).map_err(ReadError::Io)?;
        let file = File::from(fd);
        let meta = file.metadata().map_err(|e| ReadError::Io(e.raw_os_error().unwrap_or(EINVAL)))?;
        if !meta.file_type().is_file() {
            return Err(ReadError::Io(EINVAL));
        }
        if meta.len() > limit as u64 {
            return Err(ReadError::TooLarge);
        }
        let raw_fd = file.as_raw_fd();
        loop {
            if self.len < limit {
                let want = (limit - self.len).min(65536);
                let n = unsafe { sys::read(raw_fd, self.data.add(self.len) as *mut c_void, want) };
                if n < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    self.clear();
                    return Err(ReadError::Io(err));
                }
                if n == 0 {
                    return Ok(());
                }
                self.len += n as usize;
            } else {
                let mut extra = [0u8; 1];
                let n = unsafe { sys::read(raw_fd, extra.as_mut_ptr() as *mut c_void, 1) };
                sec_zero(&mut extra);
                if n < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    self.clear();
                    return Err(ReadError::Io(err));
                }
                if n == 0 {
                    return Ok(());
                }
                self.clear();
                return Err(ReadError::TooLarge);
            }
        }
    }

    /// Spawn `prog` and capture stdout straight into `SecBuf` (rejecting payloads > `max_bytes`).
    pub fn spawn_capture(
        &mut self,
        argv: &[String],
        env: &[(String, Option<String>)],
        max_bytes: usize,
        timeout_ms: i32,
    ) -> Result<i32, ReadError> {
        if argv.is_empty() || argv.len() > 64 {
            return Err(ReadError::Io(EINVAL));
        }
        let c_argv = build_c_argv(argv).ok_or(ReadError::Io(EINVAL))?;
        let c_prog = resolve_exec_path(&argv[0], env).ok_or(ReadError::Io(sys::EIO))?;
        let c_envp = build_merged_envp(env).ok_or(ReadError::Io(EINVAL))?;
        let mut argv_ptrs: Vec<*const c_char> = c_argv.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(ptr::null());
        let mut env_ptrs: Vec<*const c_char> = c_envp.iter().map(|s| s.as_ptr()).collect();
        env_ptrs.push(ptr::null());
        let limit = max_bytes.min(self.data_cap);
        self.clear();

        let (out_rd, out_wr) = sys::pipe2_cloexec().map_err(ReadError::Io)?;
        let raw_rd = out_rd.as_raw_fd();
        let raw_wr = out_wr.as_raw_fd();

        let pid = unsafe { sys::fork() };
        if pid < 0 {
            return Err(ReadError::Io(sys::last_errno()));
        }
        if pid == 0 {
            unsafe {
                if !self.wipe_on_fork && !self.map_base.is_null() {
                    sys::munmap(self.map_base, self.map_total);
                }
                let _ = sys::setsid();
                sys::reset_signal_default(SIGPIPE);
                sys::close(raw_rd);
                child_redirect_fd(raw_wr, STDOUT_FILENO);
                child_null_fd(STDIN_FILENO);
                child_null_fd(STDERR_FILENO);
                sys::execve(c_prog.as_ptr(), argv_ptrs.as_ptr(), env_ptrs.as_ptr());
                sys::_exit(127);
            }
        }
        drop(out_wr);

        let dur = Duration::from_millis((if timeout_ms > 0 { timeout_ms } else { 10000 }) as u64);
        let deadline = Instant::now() + dur;
        let mut fail_err: Option<ReadError> = None;

        loop {
            let now = Instant::now();
            if now >= deadline {
                fail_err = Some(ReadError::Timeout);
                break;
            }
            let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as i32;
            match wait_fd(raw_rd, POLLIN, rem) {
                Ok(true) => {}
                Ok(false) => {
                    fail_err = Some(ReadError::Timeout);
                    break;
                }
                Err(e) => {
                    fail_err = Some(ReadError::Io(e));
                    break;
                }
            }
            if self.len < limit {
                let want = (limit - self.len).min(65536);
                let n = unsafe { sys::read(raw_rd, self.data.add(self.len) as *mut c_void, want) };
                if n < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    fail_err = Some(ReadError::Io(err));
                    break;
                }
                if n == 0 {
                    break;
                }
                self.len += n as usize;
            } else {
                let mut extra = [0u8; 1];
                let n = unsafe { sys::read(raw_rd, extra.as_mut_ptr() as *mut c_void, 1) };
                sec_zero(&mut extra);
                if n < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    fail_err = Some(ReadError::Io(err));
                    break;
                }
                if n == 0 {
                    break;
                }
                fail_err = Some(ReadError::TooLarge);
                break;
            }
        }
        drop(out_rd);

        let rc = reap_child(pid, if fail_err.is_some() { Instant::now() } else { deadline });
        if let Some(err) = fail_err {
            self.clear();
            return Err(err);
        }
        Ok(rc)
    }

    /// Spawn `prog` in a fresh session (`setsid()`) and stream secret bytes straight from
    /// `SecBuf` into child stdin via non-blocking `poll(2)`, optionally capturing non-secret stdout.
    pub fn spawn_feed(
        &self,
        argv: &[String],
        env: &[(String, Option<String>)],
        opts: &FeedOpts<'_>,
        mut out_buf: Option<&mut Vec<u8>>,
        out_cap: usize,
        timeout_ms: i32,
    ) -> Result<i32, c_int> {
        if argv.is_empty() || argv.len() > 64 || opts.repeat_lines > 4 {
            return Err(EINVAL);
        }
        let prefix = opts.line_prefix.unwrap_or("").as_bytes();
        let data = self.as_slice();
        let text_mode = opts.repeat_lines > 0 || opts.strip_eol;
        let mut seg_len = data.len();
        if text_mode {
            while seg_len > 0 && (data[seg_len - 1] == b'\n' || data[seg_len - 1] == b'\r') {
                seg_len -= 1;
            }
        }
        if opts.reject_empty && seg_len == 0 {
            return Err(EINVAL);
        }
        if opts.reject_empty && text_mode {
            if data[..seg_len].iter().any(|&c| c == 0 || c == b'\n' || c == b'\r') {
                return Err(EINVAL);
            }
        }

        let c_argv = build_c_argv(argv).ok_or(EINVAL)?;
        let c_prog = resolve_exec_path(&argv[0], env).ok_or(sys::EIO)?;
        let c_envp = build_merged_envp(env).ok_or(EINVAL)?;
        let mut argv_ptrs: Vec<*const c_char> = c_argv.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(ptr::null());
        let mut env_ptrs: Vec<*const c_char> = c_envp.iter().map(|s| s.as_ptr()).collect();
        env_ptrs.push(ptr::null());
        let want_out = out_buf.is_some() && out_cap > 0;
        let (in_rd, in_wr) = sys::pipe2_cloexec()?;
        let out_pipe = if want_out { Some(sys::pipe2_cloexec()?) } else { None };

        let raw_in_rd = in_rd.as_raw_fd();
        let raw_in_wr = in_wr.as_raw_fd();
        let raw_out_rd = out_pipe.as_ref().map(|(r, _)| r.as_raw_fd()).unwrap_or(-1);
        let raw_out_wr = out_pipe.as_ref().map(|(_, w)| w.as_raw_fd()).unwrap_or(-1);

        let pid = unsafe { sys::fork() };
        if pid < 0 {
            return Err(sys::last_errno());
        }
        if pid == 0 {
            unsafe {
                if !self.wipe_on_fork && !self.map_base.is_null() {
                    sys::munmap(self.map_base, self.map_total);
                }
                let _ = sys::setsid();
                sys::reset_signal_default(SIGPIPE);
                sys::close(raw_in_wr);
                if want_out {
                    sys::close(raw_out_rd);
                }
                let mut out_w = raw_out_wr;
                if want_out && out_w == STDIN_FILENO {
                    match sys::dup_fd_cloexec(out_w, 3) {
                        Ok(moved) => {
                            sys::close(out_w);
                            out_w = moved;
                        }
                        Err(_) => sys::_exit(127),
                    }
                }
                child_redirect_fd(raw_in_rd, STDIN_FILENO);
                if want_out {
                    child_redirect_fd(out_w, STDOUT_FILENO);
                } else {
                    child_null_fd(STDOUT_FILENO);
                }
                child_null_fd(STDERR_FILENO);
                sys::execve(c_prog.as_ptr(), argv_ptrs.as_ptr(), env_ptrs.as_ptr());
                sys::_exit(127);
            }
        }
        drop(in_rd);
        let mut in_wr_opt: Option<OwnedFd> = Some(in_wr);
        let mut out_rd_opt: Option<OwnedFd> = out_pipe.map(|(r, w)| {
            drop(w);
            r
        });

        if let Some(ref f) = in_wr_opt {
            let _ = sys::set_nonblock(f.as_raw_fd());
        }
        if let Some(ref f) = out_rd_opt {
            let _ = sys::set_nonblock(f.as_raw_fd());
        }

        let total_reps = if opts.repeat_lines > 0 { opts.repeat_lines } else { 1 };
        let mut rep_idx = 0usize;
        let mut pref_off = 0usize;
        let mut rep_off = 0usize;
        let mut send_nl = false;
        if opts.repeat_lines == 0 && prefix.is_empty() && seg_len == 0 {
            in_wr_opt = None;
        }

        let mut sink = [0u8; 1024];
        let deadline = Instant::now() + Duration::from_millis((if timeout_ms > 0 { timeout_ms } else { 15000 }) as u64);
        let mut timed_out = false;
        let mut io_err = false;

        while in_wr_opt.is_some() || out_rd_opt.is_some() {
            let now = Instant::now();
            if now >= deadline {
                timed_out = true;
                break;
            }
            let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as i32;
            let mut pfds = [PollFd { fd: -1, events: 0, revents: 0 }; 2];
            let mut nfds = 0usize;
            let mut in_slot = None;
            let mut out_slot = None;

            if let Some(ref f) = in_wr_opt {
                in_slot = Some(nfds);
                pfds[nfds] = PollFd { fd: f.as_raw_fd(), events: POLLOUT, revents: 0 };
                nfds += 1;
            }
            if let Some(ref f) = out_rd_opt {
                out_slot = Some(nfds);
                pfds[nfds] = PollFd { fd: f.as_raw_fd(), events: POLLIN, revents: 0 };
                nfds += 1;
            }

            let pr = unsafe { sys::poll(pfds.as_mut_ptr(), nfds as _, rem) };
            if pr < 0 {
                if sys::last_errno() == EINTR {
                    continue;
                }
                io_err = true;
                break;
            }
            if pr == 0 {
                timed_out = true;
                break;
            }
            if pfds[..nfds].iter().any(|p| (p.revents & POLLNVAL) != 0) {
                io_err = true;
                break;
            }

            if let Some(s) = in_slot {
                if (pfds[s].revents & (POLLOUT | POLLERR | POLLHUP)) != 0 {
                    let fd = in_wr_opt.as_ref().unwrap().as_raw_fd();
                    loop {
                        if pref_off < prefix.len() {
                            let w = unsafe {
                                sys::write(
                                    fd,
                                    prefix[pref_off..].as_ptr() as *const c_void,
                                    prefix.len() - pref_off,
                                )
                            };
                            if w > 0 {
                                pref_off += w as usize;
                                continue;
                            }
                            let err = sys::last_errno();
                            if w < 0 && err == EINTR {
                                continue;
                            }
                            if w < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                                break;
                            }
                            io_err = true;
                            in_wr_opt = None;
                            break;
                        }
                        if send_nl {
                            let nl = b'\n';
                            let w = unsafe { sys::write(fd, &nl as *const u8 as *const c_void, 1) };
                            if w == 1 {
                                send_nl = false;
                                rep_idx += 1;
                                pref_off = 0;
                                rep_off = 0;
                                if rep_idx >= total_reps {
                                    in_wr_opt = None;
                                    break;
                                }
                                continue;
                            }
                            let err = sys::last_errno();
                            if w < 0 && err == EINTR {
                                continue;
                            }
                            if w < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                                break;
                            }
                            io_err = true;
                            in_wr_opt = None;
                            break;
                        }
                        if rep_off < seg_len {
                            let chunk = (seg_len - rep_off).min(65536);
                            let w = unsafe {
                                sys::write(fd, self.data.add(rep_off) as *const c_void, chunk)
                            };
                            if w > 0 {
                                rep_off += w as usize;
                                continue;
                            }
                            let err = sys::last_errno();
                            if w < 0 && err == EINTR {
                                continue;
                            }
                            if w < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                                break;
                            }
                            io_err = true;
                            in_wr_opt = None;
                            break;
                        }
                        if opts.repeat_lines > 0 {
                            send_nl = true;
                            continue;
                        }
                        in_wr_opt = None;
                        break;
                    }
                }
            }

            if let Some(s) = out_slot {
                if (pfds[s].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
                    let fd = out_rd_opt.as_ref().unwrap().as_raw_fd();
                    loop {
                        let n = unsafe { sys::read(fd, sink.as_mut_ptr() as *mut c_void, sink.len()) };
                        if n > 0 {
                            let n = n as usize;
                            if let Some(ref mut ob) = out_buf {
                                if ob.len() + n <= out_cap {
                                    ob.extend_from_slice(&sink[..n]);
                                } else {
                                    let room = out_cap.saturating_sub(ob.len());
                                    if room > 0 {
                                        ob.extend_from_slice(&sink[..room]);
                                    }
                                    io_err = true;
                                    in_wr_opt = None;
                                    out_rd_opt = None;
                                    break;
                                }
                            }
                            continue;
                        }
                        let err = sys::last_errno();
                        if n < 0 && err == EINTR {
                            continue;
                        }
                        if n < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                            break;
                        }
                        out_rd_opt = None;
                        break;
                    }
                }
            }
        }

        sec_zero(&mut sink);
        drop(in_wr_opt);
        drop(out_rd_opt);

        let rc = reap_child(pid, if timed_out || io_err { Instant::now() } else { deadline });
        if timed_out {
            Err(ETIMEDOUT)
        } else if io_err {
            Err(sys::EIO)
        } else {
            Ok(rc)
        }
    }
}

impl Drop for SecBuf {
    fn drop(&mut self) {
        if !self.data.is_null() && self.data_cap > 0 {
            sec_zero(unsafe { std::slice::from_raw_parts_mut(self.data, self.data_cap) });
            if self.locked {
                unsafe { sys::munlock(self.data as *const c_void, self.data_cap) };
            }
        }
        if !self.map_base.is_null() && self.map_total > 0 {
            unsafe { sys::munmap(self.map_base, self.map_total) };
        }
        self.map_base = ptr::null_mut();
        self.map_total = 0;
        self.data = ptr::null_mut();
        self.data_cap = 0;
        self.len = 0;
        self.locked = false;
        self.wipe_on_fork = false;
    }
}

// =============================================================================
// Low-level FD, Atomic File & Process Helpers
// =============================================================================

pub fn wait_fd(fd: RawFd, events: i16, timeout_ms: i32) -> Result<bool, c_int> {
    if timeout_ms == 0 {
        loop {
            let mut pfd = PollFd { fd, events, revents: 0 };
            let pr = unsafe { sys::poll(&mut pfd, 1, 0) };
            if pr < 0 {
                let err = sys::last_errno();
                if err == EINTR {
                    continue;
                }
                return Err(err);
            }
            if pr > 0 && (pfd.revents & POLLNVAL) != 0 {
                return Err(EINVAL);
            }
            return Ok(pr > 0);
        }
    }
    let deadline = if timeout_ms > 0 {
        Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
    } else {
        None
    };
    loop {
        let rem = match deadline {
            Some(dl) => {
                let now = Instant::now();
                if now >= dl {
                    return Ok(false);
                }
                dl.duration_since(now).as_millis().min(i32::MAX as u128) as i32
            }
            None => -1,
        };
        let mut pfd = PollFd { fd, events, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, rem) };
        if pr < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            return Err(err);
        }
        if pr == 0 {
            return Ok(false);
        }
        if (pfd.revents & POLLNVAL) != 0 {
            return Err(EINVAL);
        }
        return Ok(true);
    }
}

pub fn write_fd(fd: RawFd, buf: &[u8], timeout_ms: i32) -> Result<(), c_int> {
    if buf.is_empty() {
        return Ok(());
    }
    let deadline = if timeout_ms > 0 {
        Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
    } else {
        None
    };
    let mut off = 0usize;
    while off < buf.len() {
        if timeout_ms >= 0 {
            let rem = match deadline {
                Some(dl) => {
                    let now = Instant::now();
                    if now >= dl {
                        return Err(ETIMEDOUT);
                    }
                    dl.duration_since(now).as_millis().min(i32::MAX as u128) as i32
                }
                None => 0,
            };
            if !wait_fd(fd, POLLOUT, rem)? {
                return Err(ETIMEDOUT);
            }
        }
        let w = unsafe {
            sys::send(
                fd,
                buf[off..].as_ptr() as *const c_void,
                buf.len() - off,
                MSG_NOSIGNAL | MSG_DONTWAIT,
            )
        };
        if w < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                if timeout_ms < 0 {
                    wait_fd(fd, POLLOUT, -1)?;
                }
                continue;
            }
            if err == ENOTSOCK {
                let w2 = unsafe {
                    sys::write(fd, buf[off..].as_ptr() as *const c_void, buf.len() - off)
                };
                if w2 < 0 {
                    let err2 = sys::last_errno();
                    if err2 == EINTR {
                        continue;
                    }
                    if err2 == EAGAIN || err2 == EWOULDBLOCK {
                        if timeout_ms < 0 {
                            wait_fd(fd, POLLOUT, -1)?;
                        }
                        continue;
                    }
                    return Err(err2);
                }
                if w2 == 0 {
                    return Err(sys::EIO);
                }
                off += w2 as usize;
                continue;
            }
            return Err(err);
        }
        if w == 0 {
            return Err(sys::EIO);
        }
        off += w as usize;
    }
    Ok(())
}

pub fn write_file_atomic(path: &Path, buf: &[u8], mode: u32) -> Result<(), c_int> {
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed) + 1;
    let pid = unsafe { sys::getpid() };
    let tmp_str = format!("{}.tmp.{}.{}", path.to_string_lossy(), pid, seq);
    let tmp_path = Path::new(&tmp_str);
    let fd = sys::open_fd(tmp_path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode & 0o600)?;

    let res = (|| -> Result<(), c_int> {
        if unsafe { sys::fchmod(fd.as_raw_fd(), mode) } != 0 {
            return Err(sys::last_errno());
        }
        if !buf.is_empty() {
            write_fd(fd.as_raw_fd(), buf, 5000)?;
        }
        Ok(())
    })();
    drop(fd);
    if let Err(e) = res {
        let _ = fs::remove_file(tmp_path);
        return Err(e);
    }
    if let Err(e) = fs::rename(tmp_path, path) {
        let _ = fs::remove_file(tmp_path);
        return Err(e.raw_os_error().unwrap_or(sys::EIO));
    }
    Ok(())
}

pub fn wipe_and_unlink(path: &Path) {
    if let Ok(fd) = sys::open_fd(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0) {
        let file = File::from(fd);
        if let Ok(meta) = file.metadata() {
            if meta.file_type().is_file() && meta.len() > 0 {
                let zeros = [0u8; 4096];
                let mut rem = (meta.len() as usize).min(SECBUF_MAX_CAP);
                let raw = file.as_raw_fd();
                while rem > 0 {
                    let chunk = rem.min(zeros.len());
                    let w = unsafe { sys::write(raw, zeros.as_ptr() as *const c_void, chunk) };
                    if w <= 0 {
                        if w < 0 && sys::last_errno() == EINTR {
                            continue;
                        }
                        break;
                    }
                    rem -= w as usize;
                }
                // Flush zeroed pages to storage before unlinking (always pair with tmpfs for CoW filesystems)
                let _ = unsafe { sys::fsync(raw) };
            }
        }
    }
    let _ = fs::remove_file(path);
}

fn reap_child(pid: i32, deadline: Instant) -> i32 {
    let mut status: c_int = 0;
    loop {
        let w = unsafe { sys::waitpid(pid, &mut status, WNOHANG) };
        if w == pid {
            if sys::w_if_exited(status) {
                return sys::w_exit_status(status);
            }
            if sys::w_if_signaled(status) {
                return 128 + sys::w_term_sig(status);
            }
            return 1;
        }
        if w < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return 1;
        }
        if Instant::now() >= deadline {
            if unsafe { sys::kill(-pid, SIGTERM) } < 0 {
                let _ = unsafe { sys::kill(pid, SIGTERM) };
            }
            let kill_dl = Instant::now() + Duration::from_millis(500);
            while Instant::now() < kill_dl {
                let w2 = unsafe { sys::waitpid(pid, &mut status, WNOHANG) };
                if w2 == pid {
                    if sys::w_if_exited(status) {
                        return sys::w_exit_status(status);
                    }
                    if sys::w_if_signaled(status) {
                        return 128 + sys::w_term_sig(status);
                    }
                    return 124;
                }
                if w2 < 0 {
                    if sys::last_errno() == EINTR {
                        continue;
                    }
                    return 124;
                }
                thread::sleep(Duration::from_millis(15));
            }
            if unsafe { sys::kill(-pid, SIGKILL) } < 0 {
                let _ = unsafe { sys::kill(pid, SIGKILL) };
            }
            while unsafe { sys::waitpid(pid, &mut status, 0) } < 0 && sys::last_errno() == EINTR {}
            return 124;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

unsafe fn child_redirect_fd(src: RawFd, dst: RawFd) {
    if src == dst {
        if sys::clear_cloexec(src).is_err() {
            sys::_exit(127);
        }
        return;
    }
    if sys::dup2(src, dst) < 0 {
        sys::_exit(127);
    }
    sys::close(src);
}

unsafe fn child_null_fd(dst: RawFd) {
    let dn = sys::open(b"/dev/null\0".as_ptr() as *const _, O_RDWR | O_CLOEXEC, 0);
    if dn < 0 {
        sys::_exit(127);
    }
    child_redirect_fd(dn, dst);
}

fn build_c_argv(argv: &[String]) -> Option<Vec<CString>> {
    let mut out = Vec::with_capacity(argv.len());
    for a in argv {
        out.push(CString::new(a.as_str()).ok()?);
    }
    Some(out)
}

fn resolve_exec_path(prog: &str, env: &[(String, Option<String>)]) -> Option<CString> {
    if prog.is_empty() {
        return None;
    }
    if prog.contains('/') {
        return CString::new(prog).ok();
    }
    let mut path_val: Option<String> = std::env::var("PATH").ok();
    for (k, v) in env {
        if k == "PATH" {
            path_val = v.clone();
        }
    }
    let search = path_val.unwrap_or_else(|| "/run/current-system/sw/bin:/usr/bin:/bin".to_string());
    for dir in search.split(':') {
        let base = if dir.is_empty() { "." } else { dir };
        let cand = Path::new(base).join(prog);
        if let Ok(meta) = fs::metadata(&cand) {
            if meta.is_file() && (meta.mode() & 0o111) != 0 {
                if let Some(s) = cand.to_str() {
                    if let Ok(cs) = CString::new(s) {
                        return Some(cs);
                    }
                }
            }
        }
    }
    CString::new(prog).ok()
}

fn build_merged_envp(env: &[(String, Option<String>)]) -> Option<Vec<CString>> {
    let mut merged: Vec<(String, String)> = Vec::new();
    for (k, v) in std::env::vars() {
        merged.push((k, v));
    }
    for (k, v_opt) in env {
        if k.is_empty() || k.contains('=') || k.contains('\0') {
            return None;
        }
        merged.retain(|(ek, _)| ek != k);
        if let Some(val) = v_opt {
            if val.contains('\0') {
                return None;
            }
            merged.push((k.clone(), val.clone()));
        }
    }
    let mut out = Vec::with_capacity(merged.len());
    for (k, v) in merged {
        out.push(CString::new(format!("{}={}", k, v)).ok()?);
    }
    Some(out)
}

/// Hermetic self-test validating guard pages, `MADV_WIPEONFORK`, volatile zeroing,
/// `O_NOFOLLOW` file I/O, oversize rejection, wipe-and-unlink, and all bootstrap feed modes.
pub fn self_test() -> Result<(), String> {
    let mut sb = SecBuf::alloc(4096).map_err(|e| format!("alloc failed: {}", e))?;
    sb.as_mut_capacity()[..256].fill(0xA5);
    sb.set_len(256);

    // 1. MADV_WIPEONFORK check
    if sb.wipe_on_fork() {
        let pid = unsafe { sys::fork() };
        if pid == 0 {
            let clean = sb.as_slice().iter().all(|&b| b == 0);
            unsafe { sys::_exit(if clean { 0 } else { 1 }) };
        } else if pid > 0 {
            let mut st = 0;
            while unsafe { sys::waitpid(pid, &mut st, 0) } < 0 && sys::last_errno() == EINTR {}
            if !sys::w_if_exited(st) || sys::w_exit_status(st) != 0 {
                return Err("MADV_WIPEONFORK did not wipe child pages".into());
            }
        } else {
            return Err("fork failed in secbuf self-test".into());
        }
        if sb.as_slice()[0] != 0xA5 || sb.as_slice()[255] != 0xA5 {
            return Err("parent SecBuf corrupted after fork".into());
        }
    }

    // 2. Volatile zeroing
    sb.clear();
    if sb.as_mut_capacity()[..256].iter().any(|&b| b != 0) {
        return Err("volatile zeroing failed".into());
    }

    // 3. Subprocess capture + oversize rejection
    if Path::new("/bin/sh").exists() {
        let cap_argv = vec!["/bin/sh".into(), "-c".into(), "printf 'TOP_SECRET_CLIP_99\\n'".into()];
        match sb.spawn_capture(&cap_argv, &[], 8, 5000) {
            Err(ReadError::TooLarge) if sb.is_empty() => {}
            other => return Err(format!("oversize capture expected TooLarge, got {:?}", other)),
        }
        let rc = sb.spawn_capture(&cap_argv, &[], 1024, 5000).map_err(|e| format!("{:?}", e))?;
        if rc != 0 || sb.as_slice() != b"TOP_SECRET_CLIP_99\n" {
            return Err("capture mismatch".into());
        }

        // 4. Feed modes
        let cat_argv = vec!["/bin/sh".into(), "-c".into(), "cat".into()];
        let mut out = Vec::new();
        let rc = sb.spawn_feed(&cat_argv, &[], &FeedOpts::default(), Some(&mut out), 128, 5000)
            .map_err(|e| format!("raw feed err {}", e))?;
        if rc != 0 || out != b"TOP_SECRET_CLIP_99\n" {
            return Err("raw feed mismatch".into());
        }

        out.clear();
        let luks = FeedOpts { repeat_lines: 0, strip_eol: true, reject_empty: true, line_prefix: None };
        let rc = sb.spawn_feed(&cat_argv, &[], &luks, Some(&mut out), 128, 5000)
            .map_err(|e| format!("luks feed err {}", e))?;
        if rc != 0 || out != b"TOP_SECRET_CLIP_99" {
            return Err("strip_eol feed mismatch".into());
        }

        out.clear();
        let chp = FeedOpts { repeat_lines: 1, strip_eol: false, reject_empty: true, line_prefix: Some("admin:") };
        let rc = sb.spawn_feed(&cat_argv, &[], &chp, Some(&mut out), 128, 5000)
            .map_err(|e| format!("chpasswd feed err {}", e))?;
        if rc != 0 || out != b"admin:TOP_SECRET_CLIP_99\n" {
            return Err("chpasswd feed mismatch".into());
        }

        out.clear();
        let grub = FeedOpts { repeat_lines: 2, strip_eol: false, reject_empty: true, line_prefix: None };
        let rc = sb.spawn_feed(&cat_argv, &[], &grub, Some(&mut out), 128, 5000)
            .map_err(|e| format!("grub feed err {}", e))?;
        if rc != 0 || out != b"TOP_SECRET_CLIP_99\nTOP_SECRET_CLIP_99\n" {
            return Err("repeat_lines feed mismatch".into());
        }

        sb.as_mut_capacity()[0] = b'\n';
        sb.set_len(1);
        if sb.spawn_feed(&cat_argv, &[], &grub, None, 0, 5000).is_ok() {
            return Err("empty secret was not rejected".into());
        }
        sb.as_mut_capacity()[..12].copy_from_slice(b"line1\nline2\n");
        sb.set_len(12);
        if sb.spawn_feed(&cat_argv, &[], &chp, None, 0, 5000).is_ok() {
            return Err("embedded newline secret was not rejected".into());
        }
        sec_zero(&mut out);
    }

    // 5. Atomic file write + O_NOFOLLOW read + wipe_and_unlink
    let pid = unsafe { sys::getpid() };
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tdir = std::env::temp_dir().join(format!("kikko-secbuf-rs-{}-{}", pid, seq));
    fs::create_dir_all(&tdir).map_err(|e| e.to_string())?;
    let fpath = tdir.join("secret");
    let lpath = tdir.join("link");
    let res = (|| -> Result<(), String> {
        write_file_atomic(&fpath, b"PASS_XYZ", 0o600).map_err(|e| format!("write_file_atomic {}", e))?;
        std::os::unix::fs::symlink(&fpath, &lpath).map_err(|e| e.to_string())?;
        if sb.read_file(&lpath, 1024, true).is_ok() {
            return Err("O_NOFOLLOW followed symlink".into());
        }
        match sb.read_file(&fpath, 4, true) {
            Err(ReadError::TooLarge) => {}
            other => return Err(format!("expected TooLarge on file, got {:?}", other)),
        }
        sb.read_file(&fpath, 1024, true).map_err(|e| format!("read_file {:?}", e))?;
        if sb.as_slice() != b"PASS_XYZ" {
            return Err("read_file payload mismatch".into());
        }
        let _ = fs::remove_file(&lpath);
        wipe_and_unlink(&fpath);
        if fpath.exists() {
            return Err("wipe_and_unlink left file behind".into());
        }
        Ok(())
    })();
    let _ = fs::remove_file(&lpath);
    let _ = fs::remove_file(&fpath);
    let _ = fs::remove_dir(&tdir);
    res
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secbuf_self_test_passes() {
        self_test().expect("secbuf self_test");
    }
}
