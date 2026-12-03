//! Process supervision, detached spawning, socket/stream framing, raw-TTY console attach,
//! and forking `AF_UNIX` bridge server primitives for `kikko-vm-cli`.

use std::ffi::{CString, c_char, c_int, c_void};
use std::fs;
use std::io::Write;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::path::Path;
use std::process::{Command, Stdio};
use std::ptr;
use std::sync::atomic::{AtomicI32, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, ECHILD, EINTR, ENOTSOCK, EWOULDBLOCK, LOCK_EX, LOCK_UN, MSG_NOSIGNAL,
    O_CLOEXEC, O_CREAT, O_NOFOLLOW, O_NONBLOCK, O_RDWR, POLLERR, POLLHUP, POLLIN, POLLNVAL,
    POLLOUT, PollFd, SA_NOCLDSTOP, SHUT_WR, SIGCHLD, SIGHUP, SIGINT, SIGKILL, SIGPIPE, SIGTERM,
    SOCK_CLOEXEC, STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO, TCSANOW, Termios, WaitPathKind,
};

// =============================================================================
// Subprocess Helpers
// =============================================================================

pub struct ProcOutput {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}

pub fn run_capture(argv: &[String], stdin_bytes: Option<&[u8]>) -> Option<ProcOutput> {
    if argv.is_empty() {
        return None;
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    let mut child = cmd.spawn().ok()?;
    if let Some(input) = stdin_bytes {
        if let Some(mut sin) = child.stdin.take() {
            let _ = sin.write_all(input);
        }
    }
    let out = child.wait_with_output().ok()?;
    Some(ProcOutput {
        exit_code: out.status.code().unwrap_or(1),
        stdout: String::from_utf8_lossy(&out.stdout).to_string(),
        stderr: String::from_utf8_lossy(&out.stderr).to_string(),
    })
}

/// Spawn `argv`, capturing stdout while keeping stdin & stderr inherited on the caller's TTY
/// (required so `fzf` and `fuzzel` pickers work seamlessly inside `kikko-ctl resolve-vm`).
pub fn run_capture_stdout_tty(argv: &[String], stdin_bytes: Option<&[u8]>) -> Option<(i32, String)> {
    if argv.is_empty() {
        return None;
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::inherit());
    }
    let mut child = cmd.spawn().ok()?;
    if let Some(input) = stdin_bytes {
        if let Some(mut sin) = child.stdin.take() {
            let _ = sin.write_all(input);
        }
    }
    let out = child.wait_with_output().ok()?;
    Some((
        out.status.code().unwrap_or(1),
        String::from_utf8_lossy(&out.stdout).to_string(),
    ))
}

pub fn run_capture_timeout(
    argv: &[String],
    stdin_bytes: Option<&[u8]>,
    timeout_ms: u64,
) -> Option<ProcOutput> {
    if argv.is_empty() {
        return None;
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    let mut child = cmd.spawn().ok()?;
    if let Some(input) = stdin_bytes {
        if let Some(mut sin) = child.stdin.take() {
            let _ = sin.write_all(input);
        }
    }
    let dl = Instant::now() + Duration::from_millis(timeout_ms.max(100));
    loop {
        match child.try_wait() {
            Ok(Some(_)) => {
                let out = child.wait_with_output().ok()?;
                return Some(ProcOutput {
                    exit_code: out.status.code().unwrap_or(1),
                    stdout: String::from_utf8_lossy(&out.stdout).to_string(),
                    stderr: String::from_utf8_lossy(&out.stderr).to_string(),
                });
            }
            Ok(None) => {
                if Instant::now() >= dl {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                thread::sleep(Duration::from_millis(25));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

pub fn run_interactive(argv: &[String]) -> i32 {
    if argv.is_empty() {
        return 1;
    }
    match Command::new(&argv[0]).args(&argv[1..]).status() {
        Ok(st) => st.code().unwrap_or(1),
        Err(_) => 127,
    }
}

pub fn ensure_dir(path: &Path, mode: Option<u32>) -> bool {
    if fs::create_dir_all(path).is_err() {
        return false;
    }
    if let Some(m) = mode {
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(m));
    }
    true
}

pub fn socket_exists(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|m| m.file_type().is_socket())
        .unwrap_or(false)
}

pub fn flock_lock_file(path: &Path) -> Option<OwnedFd> {
    let fd = sys::open_fd(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600).ok()?;
    loop {
        if unsafe { sys::flock(fd.as_raw_fd(), LOCK_EX) } == 0 {
            return Some(fd);
        }
        if sys::last_errno() != EINTR {
            return None;
        }
    }
}

pub fn flock_unlock_file(fd: OwnedFd) {
    let _ = unsafe { sys::flock(fd.as_raw_fd(), LOCK_UN) };
    drop(fd);
}

pub fn kill_pid(pid: i32, sig: c_int) -> bool {
    if pid <= 0 || !(0..=64).contains(&sig) {
        return false;
    }
    unsafe { sys::kill(pid, sig) == 0 }
}

pub fn proc_cmdline(pid: i32) -> Option<Vec<String>> {
    if pid <= 0 {
        return None;
    }
    let bytes = sys::read_bounded_file(Path::new(&format!("/proc/{}/cmdline", pid)), 65536, false)?;
    if bytes.is_empty() {
        return None;
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b == 0 {
            if i > start {
                out.push(String::from_utf8_lossy(&bytes[start..i]).to_string());
            }
            start = i + 1;
        }
    }
    if start < bytes.len() {
        out.push(String::from_utf8_lossy(&bytes[start..]).to_string());
    }
    if out.is_empty() { None } else { Some(out) }
}

// =============================================================================
// Detached Spawner & Signal-Forwarding Supervisor
// =============================================================================

#[derive(Clone, Default)]
pub struct SpawnOpts {
    pub setsid: bool,
    pub null_stdio: bool,
    pub umask: Option<u32>,
    pub cwd: Option<String>,
    pub env: Vec<(String, Option<String>)>,
    pub wait_dir: Option<String>,
    pub wait_timeout_ms: i32,
    pub wait_old_dev_ino: Option<(u64, u64)>,
}

fn build_merged_envp(env: &[(String, Option<String>)]) -> Option<Vec<CString>> {
    let mut merged: Vec<(String, String)> = std::env::vars().collect();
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

fn child_apply_and_exec(
    c_prog: &CString,
    argv_ptrs: &[*const c_char],
    env_ptrs: &[*const c_char],
    c_cwd: Option<&CString>,
    opts: &SpawnOpts,
) -> ! {
    unsafe {
        sys::reset_signal_default(SIGPIPE);
        if let Some(m) = opts.umask {
            sys::umask(m & 0o777);
        }
        if let Some(d) = c_cwd {
            let _ = sys::chdir(d.as_ptr());
        }
        if opts.null_stdio {
            let dn = sys::open(b"/dev/null\0".as_ptr() as *const c_char, O_RDWR, 0);
            if dn >= 0 {
                if dn != STDIN_FILENO { let _ = sys::dup2(dn, STDIN_FILENO); }
                if dn != STDOUT_FILENO { let _ = sys::dup2(dn, STDOUT_FILENO); }
                if dn != STDERR_FILENO { let _ = sys::dup2(dn, STDERR_FILENO); }
                if dn > STDERR_FILENO {
                    sys::close(dn);
                }
            }
        }
    }
    if let Some(ref wd) = opts.wait_dir {
        let tmo = if opts.wait_timeout_ms > 0 { opts.wait_timeout_ms.min(300_000) } else { 60_000 };
        if !sys::wait_path_inotify(Path::new(wd), WaitPathKind::WritableDir, tmo, opts.wait_old_dev_ino) {
            unsafe { sys::_exit(1) };
        }
    }
    unsafe {
        sys::execve(c_prog.as_ptr(), argv_ptrs.as_ptr(), env_ptrs.as_ptr());
        sys::_exit(127);
    }
}

pub fn spawn_detached(prog: &str, argv: &[String], opts: &SpawnOpts) -> Option<i32> {
    if prog.is_empty() || argv.is_empty() {
        return None;
    }
    let c_prog = CString::new(prog).ok()?;
    let c_argv: Vec<CString> = argv.iter().map(|s| CString::new(s.as_str()).ok()).collect::<Option<_>>()?;
    let c_envp = build_merged_envp(&opts.env)?;
    let mut argv_ptrs: Vec<*const c_char> = c_argv.iter().map(|a| a.as_ptr()).collect();
    argv_ptrs.push(ptr::null());
    let mut env_ptrs: Vec<*const c_char> = c_envp.iter().map(|e| e.as_ptr()).collect();
    env_ptrs.push(ptr::null());
    let c_cwd = match opts.cwd {
        Some(ref c) => Some(CString::new(c.as_str()).ok()?),
        None => None,
    };

    if !opts.setsid {
        let pid = unsafe { sys::fork() };
        if pid < 0 {
            return None;
        }
        if pid == 0 {
            child_apply_and_exec(&c_prog, &argv_ptrs, &env_ptrs, c_cwd.as_ref(), opts);
        }
        return Some(pid);
    }

    // Double-fork with PID pipe handoff so grandchild is reparented to PID 1 (no zombies)
    let (pid_rd, pid_wr) = sys::pipe2_cloexec().ok()?;
    let raw_rd = pid_rd.as_raw_fd();
    let raw_wr = pid_wr.as_raw_fd();
    let mid = unsafe { sys::fork() };
    if mid < 0 {
        return None;
    }
    if mid == 0 {
        unsafe {
            sys::close(raw_rd);
            let _ = sys::setsid();
            let gpid = sys::fork();
            if gpid < 0 {
                sys::_exit(1);
            }
            if gpid > 0 {
                let bytes = gpid.to_ne_bytes();
                let _ = sys::write(raw_wr, bytes.as_ptr() as *const c_void, bytes.len());
                sys::close(raw_wr);
                sys::_exit(0);
            }
            sys::close(raw_wr);
        }
        child_apply_and_exec(&c_prog, &argv_ptrs, &env_ptrs, c_cwd.as_ref(), opts);
    }
    drop(pid_wr);
    let mut pid_bytes = [0u8; 4];
    let mut got = 0usize;
    while got < 4 {
        let n = unsafe { sys::read(raw_rd, pid_bytes[got..].as_mut_ptr() as *mut c_void, 4 - got) };
        if n < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if n == 0 {
            break;
        }
        got += n as usize;
    }
    drop(pid_rd);
    let mut st: c_int = 0;
    while unsafe { sys::waitpid(mid, &mut st, 0) } < 0 && sys::last_errno() == EINTR {}
    if got == 4 {
        let gpid = i32::from_ne_bytes(pid_bytes);
        if gpid > 0 { Some(gpid) } else { None }
    } else {
        None
    }
}

static SUPERVISE_CHILD: AtomicI32 = AtomicI32::new(0);
static SUPERVISE_SIG: AtomicI32 = AtomicI32::new(0);
static SUPERVISE_WAKE_FD: AtomicI32 = AtomicI32::new(-1);

extern "C" fn supervise_sig_handler(sig: c_int) {
    let saved = unsafe { sys::save_errno() };
    SUPERVISE_SIG.store(sig, Ordering::SeqCst);
    let c = SUPERVISE_CHILD.load(Ordering::SeqCst);
    if c > 0 {
        unsafe { sys::kill(c, sig) };
    }
    let wfd = SUPERVISE_WAKE_FD.load(Ordering::Acquire);
    if wfd >= 0 {
        let byte: u8 = 1;
        let _ = unsafe { sys::write(wfd, &byte as *const u8 as *const c_void, 1) };
    }
    unsafe { sys::restore_errno(saved) };
}

extern "C" fn supervise_chld_handler(_sig: c_int) {
    let saved = unsafe { sys::save_errno() };
    let wfd = SUPERVISE_WAKE_FD.load(Ordering::Acquire);
    if wfd >= 0 {
        let byte: u8 = 2;
        let _ = unsafe { sys::write(wfd, &byte as *const u8 as *const c_void, 1) };
    }
    unsafe { sys::restore_errno(saved) };
}

pub fn supervise_helpers_teardown(helpers: &[i32]) {
    let mut alive: Vec<i32> = helpers.iter().copied().filter(|&p| p > 0).collect();
    for &h in &alive {
        unsafe { sys::kill(h, SIGTERM) };
    }
    let dl = Instant::now() + Duration::from_millis(1500);
    while !alive.is_empty() && Instant::now() < dl {
        alive.retain(|&h| {
            let mut st: c_int = 0;
            let w = unsafe { sys::waitpid(h, &mut st, sys::WNOHANG) };
            !(w == h || (w < 0 && sys::last_errno() == ECHILD))
        });
        if !alive.is_empty() {
            thread::sleep(Duration::from_millis(25));
        }
    }
    for &h in &alive {
        unsafe { sys::kill(h, SIGKILL) };
        let mut st: c_int = 0;
        while unsafe { sys::waitpid(h, &mut st, 0) } < 0 && sys::last_errno() == EINTR {}
    }
}

/// Supervise `prog` alongside `helper_pids`. If `helper_pids` is empty, `execv` directly
/// with zero wrapper overhead. Otherwise forwards `SIGTERM`/`SIGINT`/`SIGHUP`, waits for
/// main child, and cleanly tears down all helpers before returning child's exit code.
pub fn supervise(
    prog: &str,
    argv: &[String],
    helper_pids: &[i32],
    env_changes: Option<&[(String, Option<String>)]>,
) -> i32 {
    if helper_pids.is_empty() {
        let _ = sys::execv_with_env(prog, argv, env_changes, None);
        return 127;
    }

    let Ok(c_prog) = CString::new(prog) else { return 1; };
    let Ok(c_argv): Result<Vec<CString>, _> = argv.iter().map(|s| CString::new(s.as_str())).collect() else {
        return 1;
    };
    let Some(c_envp) = build_merged_envp(env_changes.unwrap_or(&[])) else {
        return 1;
    };
    let mut argv_ptrs: Vec<*const c_char> = c_argv.iter().map(|a| a.as_ptr()).collect();
    argv_ptrs.push(ptr::null());
    let mut env_ptrs: Vec<*const c_char> = c_envp.iter().map(|e| e.as_ptr()).collect();
    env_ptrs.push(ptr::null());

    SUPERVISE_WAKE_FD.store(-1, Ordering::Release);
    SUPERVISE_CHILD.store(0, Ordering::SeqCst);
    SUPERVISE_SIG.store(0, Ordering::SeqCst);
    let old_term = sys::install_signal_handler_save(SIGTERM, supervise_sig_handler, 0).ok();
    let old_int = sys::install_signal_handler_save(SIGINT, supervise_sig_handler, 0).ok();
    let old_hup = sys::install_signal_handler_save(SIGHUP, supervise_sig_handler, 0).ok();

    let child = unsafe { sys::fork() };
    if child < 0 {
        supervise_helpers_teardown(helper_pids);
        if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
        if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
        if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
        return 1;
    }
    if child == 0 {
        if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
        if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
        if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
        let opts = SpawnOpts::default();
        child_apply_and_exec(&c_prog, &argv_ptrs, &env_ptrs, None, &opts);
    }

    SUPERVISE_CHILD.store(child, Ordering::SeqCst);
    let early_sig = SUPERVISE_SIG.load(Ordering::SeqCst);
    if early_sig != 0 {
        unsafe { sys::kill(child, early_sig) };
    }

    let mut status: c_int = 0;
    while unsafe { sys::waitpid(child, &mut status, 0) } < 0 && sys::last_errno() == EINTR {}

    // Keep signal handlers active during helper teardown so a second signal cannot abort cleanup.
    SUPERVISE_CHILD.store(0, Ordering::SeqCst);
    supervise_helpers_teardown(helper_pids);

    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }

    if sys::w_if_exited(status) {
        sys::w_exit_status(status)
    } else if sys::w_if_signaled(status) {
        128 + sys::w_term_sig(status)
    } else {
        1
    }
}

/// Supervise a homogeneous group of long-lived helper PIDs (e.g., per-share `virtiofsd --sandbox=namespace`
/// processes in `kikko-virtiofs-{vm,app}@.service`) using a nonblocking signal-wakeup pipe (zero busy-wait).
///
/// 1. Waits `settle_ms` on the signal/SIGCHLD wakeup pipe to confirm every child survived namespace
///    setup (`pivot_root`) cleanly; if any child exited early, tears down siblings and returns non-zero
///    *before* calling `on_ready`.
/// 2. Invokes `on_ready()` (e.g. `sd_notify("READY=1\n")`).
/// 3. Blocks on `poll(2)` until `SIGTERM`/`SIGINT`/`SIGHUP` (clean shutdown -> exit `0`) or any child
///    exits (tears down siblings and propagates the child's exit code — `0` on clean vhost-user EOF,
///    non-zero on crash/`SIGSYS` so `BindsTo=` stops the dependent VMM).
pub fn supervise_helpers_group<F: FnOnce()>(helpers: &[i32], settle_ms: i32, on_ready: F) -> i32 {
    if helpers.is_empty() {
        return 1;
    }
    let Ok((wake_rd, wake_wr)) = sys::pipe2_cloexec() else {
        supervise_helpers_teardown(helpers);
        return 1;
    };
    let _ = sys::set_nonblock(wake_rd.as_raw_fd());
    let _ = sys::set_nonblock(wake_wr.as_raw_fd());

    SUPERVISE_WAKE_FD.store(-1, Ordering::Release);
    SUPERVISE_CHILD.store(0, Ordering::SeqCst);
    SUPERVISE_SIG.store(0, Ordering::SeqCst);
    SUPERVISE_WAKE_FD.store(wake_wr.as_raw_fd(), Ordering::Release);
    let old_term = sys::install_signal_handler_save(SIGTERM, supervise_sig_handler, 0).ok();
    let old_int = sys::install_signal_handler_save(SIGINT, supervise_sig_handler, 0).ok();
    let old_hup = sys::install_signal_handler_save(SIGHUP, supervise_sig_handler, 0).ok();
    let old_chld = sys::install_signal_handler_save(SIGCHLD, supervise_chld_handler, SA_NOCLDSTOP).ok();

    let mut remaining: Vec<i32> = helpers.iter().copied().filter(|&p| p > 0).collect();

    let reap_any = |pids: &mut Vec<i32>| -> Option<i32> {
        for idx in 0..pids.len() {
            let h = pids[idx];
            let mut st: c_int = 0;
            let w = unsafe { sys::waitpid(h, &mut st, sys::WNOHANG) };
            if w == h {
                pids.remove(idx);
                let code = if sys::w_if_exited(st) {
                    sys::w_exit_status(st)
                } else if sys::w_if_signaled(st) {
                    128 + sys::w_term_sig(st)
                } else {
                    1
                };
                return Some(code);
            } else if w < 0 && sys::last_errno() == ECHILD {
                pids.remove(idx);
                return Some(1);
            }
        }
        None
    };

    let drain_wake = |rfd: RawFd| {
        let mut buf = [0u8; 64];
        loop {
            let n = unsafe { sys::read(rfd, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n <= 0 {
                break;
            }
        }
    };

    // Short settle wait before declaring READY=1 so namespace/pivot_root errors fail startup cleanly
    let mut exit_rc: Option<i32> = None;
    if settle_ms > 0 {
        let dl = Instant::now() + Duration::from_millis(settle_ms as u64);
        loop {
            if SUPERVISE_SIG.load(Ordering::SeqCst) != 0 {
                exit_rc = Some(0);
                break;
            }
            if let Some(code) = reap_any(&mut remaining) {
                exit_rc = Some(if code == 0 { 1 } else { code });
                break;
            }
            let now = Instant::now();
            if now >= dl {
                break;
            }
            let rem = (dl - now).as_millis().min(settle_ms as u128) as i32;
            let mut pfd = PollFd { fd: wake_rd.as_raw_fd(), events: POLLIN, revents: 0 };
            let r = unsafe { sys::poll(&mut pfd, 1, rem.max(1)) };
            if r > 0 {
                drain_wake(wake_rd.as_raw_fd());
            }
        }
    } else if let Some(code) = reap_any(&mut remaining) {
        exit_rc = Some(if code == 0 { 1 } else { code });
    }

    let rc = if let Some(early) = exit_rc {
        supervise_helpers_teardown(&remaining);
        early
    } else {
        on_ready();
        loop {
            if SUPERVISE_SIG.load(Ordering::SeqCst) != 0 {
                supervise_helpers_teardown(&remaining);
                break 0;
            }
            if let Some(code) = reap_any(&mut remaining) {
                supervise_helpers_teardown(&remaining);
                break code;
            }
            let mut pfd = PollFd { fd: wake_rd.as_raw_fd(), events: POLLIN, revents: 0 };
            let r = unsafe { sys::poll(&mut pfd, 1, -1) };
            if r > 0 {
                drain_wake(wake_rd.as_raw_fd());
            }
        }
    };

    SUPERVISE_WAKE_FD.store(-1, Ordering::Release);
    if let Some(o) = old_chld { sys::restore_signal_handler(SIGCHLD, &o); }
    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
    rc
}

/// Supervise `prog` and all direct `helper_pids` as a coupled group: if EITHER `prog`
/// OR any direct helper child exits unexpectedly (e.g., `waypipe client` exiting while
/// `kikko-vsock-gate` is primary), immediately tear down the remaining peers so systemd
/// can cleanly restart the sidecar rather than leaving a zombie bridge behind.
pub fn supervise_group(
    prog: &str,
    argv: &[String],
    helper_pids: &[i32],
    env_changes: Option<&[(String, Option<String>)]>,
) -> i32 {
    if helper_pids.is_empty() {
        let _ = sys::execv_with_env(prog, argv, env_changes, None);
        return 127;
    }

    let Ok(c_prog) = CString::new(prog) else { return 1; };
    let Ok(c_argv): Result<Vec<CString>, _> = argv.iter().map(|s| CString::new(s.as_str())).collect() else {
        return 1;
    };
    let Some(c_envp) = build_merged_envp(env_changes.unwrap_or(&[])) else {
        return 1;
    };
    let mut argv_ptrs: Vec<*const c_char> = c_argv.iter().map(|a| a.as_ptr()).collect();
    argv_ptrs.push(ptr::null());
    let mut env_ptrs: Vec<*const c_char> = c_envp.iter().map(|e| e.as_ptr()).collect();
    env_ptrs.push(ptr::null());

    SUPERVISE_WAKE_FD.store(-1, Ordering::Release);
    SUPERVISE_CHILD.store(0, Ordering::SeqCst);
    SUPERVISE_SIG.store(0, Ordering::SeqCst);
    let old_term = sys::install_signal_handler_save(SIGTERM, supervise_sig_handler, 0).ok();
    let old_int = sys::install_signal_handler_save(SIGINT, supervise_sig_handler, 0).ok();
    let old_hup = sys::install_signal_handler_save(SIGHUP, supervise_sig_handler, 0).ok();

    let child = unsafe { sys::fork() };
    if child < 0 {
        supervise_helpers_teardown(helper_pids);
        if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
        if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
        if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
        return 1;
    }
    if child == 0 {
        if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
        if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
        if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
        let opts = SpawnOpts::default();
        child_apply_and_exec(&c_prog, &argv_ptrs, &env_ptrs, None, &opts);
    }

    SUPERVISE_CHILD.store(child, Ordering::SeqCst);
    let early_sig = SUPERVISE_SIG.load(Ordering::SeqCst);
    if early_sig != 0 {
        unsafe { sys::kill(child, early_sig) };
    }

    let mut status: c_int = 0;
    let mut exited_pid: i32 = -1;
    loop {
        let w = unsafe { sys::waitpid(-1, &mut status, 0) };
        if w < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if w == child || helper_pids.contains(&w) {
            exited_pid = w;
            break;
        }
    }

    SUPERVISE_CHILD.store(0, Ordering::SeqCst);
    let mut to_kill: Vec<i32> = helper_pids
        .iter()
        .copied()
        .filter(|&p| p > 0 && p != exited_pid)
        .collect();
    if exited_pid != child {
        to_kill.push(child);
    }
    supervise_helpers_teardown(&to_kill);

    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }

    if exited_pid != child {
        1
    } else if sys::w_if_exited(status) {
        sys::w_exit_status(status)
    } else if sys::w_if_signaled(status) {
        128 + sys::w_term_sig(status)
    } else {
        1
    }
}

/// Wait for `SIGTERM`/`SIGINT`/`SIGHUP` while supervising background helpers via a
/// race-free POSIX self-pipe + `poll(2)` + `WNOHANG` `waitpid(-1)` loop (zero timer
/// wakeups, zero polling, and immune to lost signals arriving before syscall entry).
pub fn supervise_until_signal(helper_pids: &[i32]) -> i32 {
    let mut alive: Vec<i32> = helper_pids.iter().copied().filter(|&p| p > 0).collect();
    if alive.is_empty() {
        return 0;
    }
    let mut pfds = [-1i32; 2];
    if unsafe { sys::pipe2(pfds.as_mut_ptr(), O_NONBLOCK | O_CLOEXEC) } != 0 {
        supervise_helpers_teardown(&alive);
        return 1;
    }
    let wake_rd = unsafe { OwnedFd::from_raw_fd(pfds[0]) };
    let wake_wr = unsafe { OwnedFd::from_raw_fd(pfds[1]) };

    SUPERVISE_WAKE_FD.store(-1, Ordering::Release);
    SUPERVISE_CHILD.store(0, Ordering::SeqCst);
    SUPERVISE_SIG.store(0, Ordering::SeqCst);
    SUPERVISE_WAKE_FD.store(wake_wr.as_raw_fd(), Ordering::Release);

    let old_term = sys::install_signal_handler_save(SIGTERM, supervise_sig_handler, 0).ok();
    let old_int = sys::install_signal_handler_save(SIGINT, supervise_sig_handler, 0).ok();
    let old_hup = sys::install_signal_handler_save(SIGHUP, supervise_sig_handler, 0).ok();
    let old_chld = sys::install_signal_handler_save(SIGCHLD, supervise_chld_handler, SA_NOCLDSTOP).ok();

    let mut drain = [0u8; 64];
    loop {
        loop {
            let mut st: c_int = 0;
            let w = unsafe { sys::waitpid(-1, &mut st, sys::WNOHANG) };
            if w > 0 {
                alive.retain(|&h| h != w);
                continue;
            }
            if w < 0 && sys::last_errno() == ECHILD {
                alive.clear();
            }
            break;
        }
        if SUPERVISE_SIG.load(Ordering::SeqCst) != 0 || alive.is_empty() {
            break;
        }
        let mut pfd = PollFd { fd: wake_rd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, -1) };
        if pr > 0 {
            while unsafe { sys::read(wake_rd.as_raw_fd(), drain.as_mut_ptr() as *mut c_void, drain.len()) } > 0 {}
        }
    }

    SUPERVISE_WAKE_FD.store(-1, Ordering::Release);
    if let Some(o) = old_chld { sys::restore_signal_handler(SIGCHLD, &o); }
    supervise_helpers_teardown(&alive);
    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
    drop(wake_wr);
    drop(wake_rd);
    0
}

// =============================================================================
// Exact Stream Framing & Cloud-Hypervisor VSOCK Handshake
// =============================================================================

pub fn fd_write_all(fd: RawFd, data: &[u8], shut_wr: bool) -> bool {
    let mut off = 0usize;
    while off < data.len() {
        let n = unsafe {
            sys::send(
                fd,
                data[off..].as_ptr() as *const c_void,
                data.len() - off,
                MSG_NOSIGNAL,
            )
        };
        if n < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == ENOTSOCK {
                let w = unsafe {
                    sys::write(fd, data[off..].as_ptr() as *const c_void, data.len() - off)
                };
                if w < 0 {
                    if sys::last_errno() == EINTR {
                        continue;
                    }
                    return false;
                }
                if w == 0 {
                    return false;
                }
                off += w as usize;
                continue;
            }
            return false;
        }
        if n == 0 {
            return false;
        }
        off += n as usize;
    }
    if shut_wr {
        let _ = unsafe { sys::shutdown(fd, SHUT_WR) };
    }
    true
}

/// Exact 1-byte-at-a-time line reader so post-`\n` binary payloads remain untouched in the
/// kernel socket buffer. Rejects overlong unterminated lines and strips a single trailing `\r`.
pub fn fd_read_line(fd: RawFd, max_bytes: usize, timeout_ms: i32) -> Option<String> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut out = Vec::with_capacity(max_bytes.min(256));
    let mut got_any = false;
    loop {
        let now = Instant::now();
        if now >= deadline {
            return None;
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 {
            return None;
        }
        let mut ch = 0u8;
        let n = unsafe { sys::read(fd, &mut ch as *mut u8 as *mut c_void, 1) };
        if n < 0 {
            let err = sys::last_errno();
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue;
            }
            return None;
        }
        if n == 0 {
            if !got_any {
                return None;
            }
            break;
        }
        got_any = true;
        if ch == b'\n' {
            break;
        }
        if out.len() >= max_bytes {
            return None;
        }
        out.push(ch);
    }
    if out.last() == Some(&b'\r') {
        out.pop();
    }
    String::from_utf8(out).ok()
}

pub fn fd_read_bounded(fd: RawFd, max_bytes: usize, timeout_ms: i32) -> Option<Vec<u8>> {
    let cap = max_bytes.min(16 * 1024 * 1024);
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut out = Vec::new();
    let mut tmp = [0u8; 4096];
    while out.len() < cap {
        let now = Instant::now();
        if now >= deadline {
            return None;
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 || (pfd.revents & POLLNVAL) != 0 {
            return None;
        }
        let want = (cap - out.len()).min(tmp.len());
        let n = unsafe { sys::read(fd, tmp.as_mut_ptr() as *mut c_void, want) };
        if n < 0 {
            let err = sys::last_errno();
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue;
            }
            return None;
        }
        if n == 0 {
            break;
        }
        out.extend_from_slice(&tmp[..n as usize]);
    }
    Some(out)
}

pub fn ch_vsock_connect(sock_path: &str, port: u32, timeout_ms: i32) -> Result<OwnedFd, c_int> {
    let fd = sys::connect_unix_timeout(sock_path, timeout_ms)?;
    let req = format!("CONNECT {}\n", port);
    if !fd_write_all(fd.as_raw_fd(), req.as_bytes(), false) {
        return Err(sys::EIO);
    }
    let Some(line) = fd_read_line(fd.as_raw_fd(), 256, timeout_ms) else {
        return Err(sys::EPROTO);
    };
    if line == "OK" || line.starts_with("OK ") {
        Ok(fd)
    } else {
        Err(sys::EPROTO)
    }
}

// =============================================================================
// Raw-TTY AF_UNIX Console Attach (`vmshell` & `kikko-app shell`)
// =============================================================================

static TTY_STOP: AtomicI32 = AtomicI32::new(0);
static TTY_WINCH: AtomicI32 = AtomicI32::new(0);

extern "C" fn tty_stop_handler(_sig: c_int) {
    TTY_STOP.store(1, Ordering::SeqCst);
}

extern "C" fn tty_winch_handler(_sig: c_int) {
    TTY_WINCH.store(1, Ordering::SeqCst);
}

pub fn unix_tty_attach(
    sock_path: &str,
    init_bytes: Option<&[u8]>,
    esc_byte: u8,
    mut on_resize: Option<&mut dyn FnMut(u16, u16)>,
) -> i32 {
    let Ok(sfd) = sys::connect_unix_timeout(sock_path, 5000) else {
        return 1;
    };
    if let Some(init) = init_bytes {
        if !init.is_empty() && !fd_write_all(sfd.as_raw_fd(), init, false) {
            return 1;
        }
    }

    TTY_STOP.store(0, Ordering::SeqCst);
    TTY_WINCH.store(0, Ordering::SeqCst);
    let old_term = sys::install_signal_handler_save(SIGTERM, tty_stop_handler, 0).ok();
    let old_hup = sys::install_signal_handler_save(SIGHUP, tty_stop_handler, 0).ok();
    let old_int = sys::install_signal_handler_save(SIGINT, tty_stop_handler, 0).ok();
    let old_winch = if on_resize.is_some() {
        sys::install_signal_handler_save(sys::SIGWINCH, tty_winch_handler, 0).ok()
    } else {
        None
    };

    let mut orig_tio: Termios = unsafe { zeroed() };
    let is_tty = sys::is_tty(STDIN_FILENO) && unsafe { sys::tcgetattr(STDIN_FILENO, &mut orig_tio) } == 0;
    if is_tty {
        let mut raw_tio = orig_tio;
        unsafe {
            sys::cfmakeraw(&mut raw_tio);
            let _ = sys::tcsetattr(STDIN_FILENO, TCSANOW, &raw_tio);
        }
        if let Some(cb) = on_resize.as_deref_mut() {
            if let Some((r, c)) = sys::tty_size() {
                cb(r, c);
            }
        }
    }

    let mut rc = 0i32;
    let mut stdin_eof = false;
    let mut buf = [0u8; 4096];
    let mut osc_filter = sys::Osc52Filter::new();
    let mut filtered_out: Vec<u8> = Vec::with_capacity(4096);

    while TTY_STOP.load(Ordering::SeqCst) == 0 {
        if is_tty && TTY_WINCH.swap(0, Ordering::SeqCst) != 0 {
            if let Some(cb) = on_resize.as_deref_mut() {
                if let Some((r, c)) = sys::tty_size() {
                    cb(r, c);
                }
            }
        }
        let mut pfds = [
            PollFd { fd: sfd.as_raw_fd(), events: POLLIN, revents: 0 },
            PollFd { fd: STDIN_FILENO, events: POLLIN, revents: 0 },
        ];
        let nfds = if stdin_eof { 1 } else { 2 };
        let pr = unsafe { sys::poll(pfds.as_mut_ptr(), nfds, 1000) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            rc = 1;
            break;
        }
        if pr == 0 {
            continue;
        }

        if (pfds[0].revents & POLLNVAL) != 0 {
            rc = 1;
            break;
        }
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
            let n = unsafe { sys::read(sfd.as_raw_fd(), buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n <= 0 {
                if n < 0 && sys::last_errno() == EINTR {
                    continue;
                }
                break;
            }
            // Strip OSC 52 clipboard escape sequences from untrusted Guest output
            osc_filter.filter(&buf[..n as usize], &mut filtered_out);
            if !filtered_out.is_empty() && !fd_write_all(STDOUT_FILENO, &filtered_out, false) {
                rc = 1;
                break;
            }
        }

        if !stdin_eof && (pfds[1].revents & POLLNVAL) != 0 {
            stdin_eof = true;
            let _ = unsafe { sys::shutdown(sfd.as_raw_fd(), SHUT_WR) };
            continue;
        }
        if !stdin_eof && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
            let n = unsafe { sys::read(STDIN_FILENO, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n <= 0 {
                if n < 0 && sys::last_errno() == EINTR {
                    continue;
                }
                stdin_eof = true;
                let _ = unsafe { sys::shutdown(sfd.as_raw_fd(), SHUT_WR) };
                continue;
            }
            let slice = &buf[..n as usize];
            if is_tty {
                if let Some(pos) = slice.iter().position(|&b| b == esc_byte) {
                    if pos > 0 {
                        let _ = fd_write_all(sfd.as_raw_fd(), &slice[..pos], false);
                    }
                    break;
                }
            }
            if !fd_write_all(sfd.as_raw_fd(), slice, false) {
                rc = 1;
                break;
            }
        }
    }

    if is_tty {
        unsafe {
            let _ = sys::tcsetattr(STDIN_FILENO, TCSANOW, &orig_tio);
            let _ = sys::write(STDOUT_FILENO, b"\r\n".as_ptr() as *const c_void, 2);
        }
    }
    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
    if let Some(o) = old_hup { sys::restore_signal_handler(SIGHUP, &o); }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_winch { sys::restore_signal_handler(sys::SIGWINCH, &o); }
    rc
}

// =============================================================================
// Full-Duplex Non-Blocking Bridge & Forking `unix-bridge` Server
// =============================================================================

const MAX_BRIDGE_CHILDREN: usize = 64;
const BRIDGE_BUF_CAP: usize = 32768;

pub fn bridge_two_fds(a: RawFd, b: RawFd) {
    let _ = sys::set_nonblock(a);
    let _ = sys::set_nonblock(b);
    let mut a2b: Vec<u8> = Vec::with_capacity(4096);
    let mut b2a: Vec<u8> = Vec::with_capacity(4096);
    let mut a_eof = false;
    let mut b_eof = false;
    let mut a_shut = false;
    let mut b_shut = false;
    let mut tmp = [0u8; 8192];

    while !(a_eof && b_eof && a2b.is_empty() && b2a.is_empty()) {
        let mut ev_a: i16 = 0;
        let mut ev_b: i16 = 0;
        if !a_eof && a2b.len() < BRIDGE_BUF_CAP {
            ev_a |= POLLIN;
        }
        if !b2a.is_empty() {
            ev_a |= POLLOUT;
        }
        if !b_eof && b2a.len() < BRIDGE_BUF_CAP {
            ev_b |= POLLIN;
        }
        if !a2b.is_empty() {
            ev_b |= POLLOUT;
        }
        if ev_a == 0 && ev_b == 0 {
            break;
        }

        let mut pfds = [
            PollFd { fd: a, events: ev_a, revents: 0 },
            PollFd { fd: b, events: ev_b, revents: 0 },
        ];
        let pr = unsafe { sys::poll(pfds.as_mut_ptr(), 2, 30_000) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if pr == 0 {
            continue;
        }

        if ((pfds[0].revents | pfds[1].revents) & POLLNVAL) != 0 {
            break;
        }

        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) != 0 && !a_eof && a2b.len() < BRIDGE_BUF_CAP {
            let want = (BRIDGE_BUF_CAP - a2b.len()).min(tmp.len());
            let n = unsafe { sys::read(a, tmp.as_mut_ptr() as *mut c_void, want) };
            if n > 0 {
                a2b.extend_from_slice(&tmp[..n as usize]);
            } else if n == 0 || (sys::last_errno() != EINTR && sys::last_errno() != EAGAIN && sys::last_errno() != EWOULDBLOCK) {
                a_eof = true;
            }
        }
        if (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) != 0 && !b_eof && b2a.len() < BRIDGE_BUF_CAP {
            let want = (BRIDGE_BUF_CAP - b2a.len()).min(tmp.len());
            let n = unsafe { sys::read(b, tmp.as_mut_ptr() as *mut c_void, want) };
            if n > 0 {
                b2a.extend_from_slice(&tmp[..n as usize]);
            } else if n == 0 || (sys::last_errno() != EINTR && sys::last_errno() != EAGAIN && sys::last_errno() != EWOULDBLOCK) {
                b_eof = true;
            }
        }

        if (pfds[1].revents & (POLLOUT | POLLERR | POLLHUP)) != 0 && !a2b.is_empty() {
            let w = unsafe { sys::send(b, a2b.as_ptr() as *const c_void, a2b.len(), MSG_NOSIGNAL) };
            if w > 0 {
                a2b.drain(..w as usize);
            } else if w < 0 {
                let e = sys::last_errno();
                if e == ENOTSOCK {
                    let w2 = unsafe { sys::write(b, a2b.as_ptr() as *const c_void, a2b.len()) };
                    if w2 > 0 {
                        a2b.drain(..w2 as usize);
                    } else if w2 < 0 && sys::last_errno() != EAGAIN && sys::last_errno() != EINTR {
                        break;
                    }
                } else if e != EINTR && e != EAGAIN && e != EWOULDBLOCK {
                    break;
                }
            }
        }

        if (pfds[0].revents & (POLLOUT | POLLERR | POLLHUP)) != 0 && !b2a.is_empty() {
            let w = unsafe { sys::send(a, b2a.as_ptr() as *const c_void, b2a.len(), MSG_NOSIGNAL) };
            if w > 0 {
                b2a.drain(..w as usize);
            } else if w < 0 {
                let e = sys::last_errno();
                if e == ENOTSOCK {
                    let w2 = unsafe { sys::write(a, b2a.as_ptr() as *const c_void, b2a.len()) };
                    if w2 > 0 {
                        b2a.drain(..w2 as usize);
                    } else if w2 < 0 && sys::last_errno() != EAGAIN && sys::last_errno() != EINTR {
                        break;
                    }
                } else if e != EINTR && e != EAGAIN && e != EWOULDBLOCK {
                    break;
                }
            }
        }

        if a_eof && a2b.is_empty() && !b_shut {
            let _ = unsafe { sys::shutdown(b, SHUT_WR) };
            b_shut = true;
        }
        if b_eof && b2a.is_empty() && !a_shut {
            let _ = unsafe { sys::shutdown(a, SHUT_WR) };
            a_shut = true;
        }
    }
}

pub enum BridgeTarget {
    Unix(String),
    Exec(Vec<String>),
}

static BRIDGE_STOP: AtomicI32 = AtomicI32::new(0);
static BRIDGE_CHLD: AtomicI32 = AtomicI32::new(0);

extern "C" fn bridge_stop_handler(_sig: c_int) {
    BRIDGE_STOP.store(1, Ordering::SeqCst);
}

extern "C" fn bridge_chld_handler(_sig: c_int) {
    BRIDGE_CHLD.store(1, Ordering::SeqCst);
}

pub fn unix_bridge_serve(
    listen_path: &str,
    mode: u32,
    target: &BridgeTarget,
    peer_uid: Option<u32>,
) -> i32 {
    let Ok(lfd) = sys::bind_unix_listener(listen_path, mode, 32) else {
        return 1;
    };
    let bound_dev_ino = fs::symlink_metadata(listen_path).ok().map(|m| (m.dev(), m.ino()));

    BRIDGE_STOP.store(0, Ordering::SeqCst);
    BRIDGE_CHLD.store(0, Ordering::SeqCst);
    let old_term = sys::install_signal_handler_save(SIGTERM, bridge_stop_handler, 0).ok();
    let old_int = sys::install_signal_handler_save(SIGINT, bridge_stop_handler, 0).ok();
    let old_chld = sys::install_signal_handler_save(SIGCHLD, bridge_chld_handler, sys::SA_NOCLDSTOP).ok();

    let mut active_children: usize = 0;

    while BRIDGE_STOP.load(Ordering::SeqCst) == 0 {
        BRIDGE_CHLD.store(0, Ordering::SeqCst);
        loop {
            let mut st: c_int = 0;
            let w = unsafe { sys::waitpid(-1, &mut st, sys::WNOHANG) };
            if w > 0 {
                active_children = active_children.saturating_sub(1);
            } else {
                break;
            }
        }

        if active_children >= MAX_BRIDGE_CHILDREN {
            thread::sleep(Duration::from_millis(25));
            continue;
        }

        let mut pfd = PollFd { fd: lfd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, 1000) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if pr == 0 {
            if let Some((bd, bi)) = bound_dev_ino {
                match fs::symlink_metadata(listen_path) {
                    Ok(m) if m.dev() == bd && m.ino() == bi => {}
                    _ => break, // Socket unlinked or replaced; exit cleanly
                }
            }
            continue;
        }

        let cfd_raw = unsafe {
            sys::accept4(lfd.as_raw_fd(), ptr::null_mut(), ptr::null_mut(), SOCK_CLOEXEC)
        };
        if cfd_raw < 0 {
            let e = sys::last_errno();
            if e != EINTR && e != EAGAIN && e != EWOULDBLOCK {
                thread::sleep(Duration::from_millis(50));
            }
            continue;
        }
        let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };

        if let Some(want_uid) = peer_uid {
            match sys::get_peer_cred(cfd.as_raw_fd()) {
                Ok(cred) if cred.uid == want_uid => {}
                _ => continue,
            }
        }

        let pid = unsafe { sys::fork() };
        if pid < 0 {
            continue;
        }
        if pid == 0 {
            if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
            if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
            if let Some(o) = old_chld { sys::restore_signal_handler(SIGCHLD, &o); }
            drop(lfd);
            match target {
                BridgeTarget::Unix(target_sock) => {
                    sys::ignore_sigpipe();
                    if let Ok(ufd) = sys::connect_unix_timeout(target_sock, 5000) {
                        bridge_two_fds(cfd.as_raw_fd(), ufd.as_raw_fd());
                    }
                    unsafe { sys::_exit(0) };
                }
                BridgeTarget::Exec(argv) => {
                    sys::reset_signal_default(SIGPIPE);
                    let raw = cfd.as_raw_fd();
                    let _ = sys::clear_cloexec(raw);
                    unsafe {
                        let _ = sys::dup2(raw, STDIN_FILENO);
                        let _ = sys::dup2(raw, STDOUT_FILENO);
                        if raw > STDERR_FILENO {
                            sys::close(raw);
                        }
                    }
                    std::mem::forget(cfd);
                    if !argv.is_empty() {
                        let _ = sys::execv_with_env(&argv[0], argv, None, None);
                    }
                    unsafe { sys::_exit(127) };
                }
            }
        }
        active_children += 1;
        drop(cfd);
    }

    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_chld { sys::restore_signal_handler(SIGCHLD, &o); }
    drop(lfd);
    if let Some((bd, bi)) = bound_dev_ino {
        if let Ok(m) = fs::symlink_metadata(listen_path) {
            if m.dev() == bd && m.ino() == bi {
                let _ = fs::remove_file(listen_path);
            }
        }
    }
    0
}

pub fn accept_unix_with_timeout(
    lfd: RawFd,
    timeout_ms: i32,
    expected_uid: Option<u32>,
) -> Option<OwnedFd> {
    if timeout_ms >= 0 {
        let mut pfd = PollFd { fd: lfd, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, timeout_ms) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 {
            return None;
        }
    }
    let raw = unsafe { sys::accept4(lfd, ptr::null_mut(), ptr::null_mut(), SOCK_CLOEXEC) };
    if raw < 0 {
        return None;
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    if let Some(uid) = expected_uid {
        match sys::get_peer_cred(fd.as_raw_fd()) {
            Ok(cred) if cred.uid == uid => {}
            _ => return None,
        }
    }
    Some(fd)
}

pub fn accept_vsock_with_timeout(lfd: RawFd, timeout_ms: i32) -> Option<(OwnedFd, u32, u32)> {
    if timeout_ms >= 0 {
        let mut pfd = PollFd { fd: lfd, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, timeout_ms) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 {
            return None;
        }
    }
    let mut ss: sys::SockaddrStorage = unsafe { zeroed() };
    let mut len = size_of::<sys::SockaddrStorage>() as u32;
    let raw = unsafe {
        sys::accept4(
            lfd,
            &mut ss as *mut sys::SockaddrStorage as *mut c_void,
            &mut len,
            SOCK_CLOEXEC,
        )
    };
    if raw < 0 {
        return None;
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let (cid, port) = sys::extract_vsock_peer(&ss, len)?;
    Some((fd, cid, port))
}

pub fn poll_fds_ready(fds: &[RawFd], timeout_ms: i32) -> Vec<RawFd> {
    if fds.is_empty() {
        if timeout_ms > 0 {
            thread::sleep(Duration::from_millis(timeout_ms as u64));
        }
        return Vec::new();
    }
    let mut pfds: Vec<PollFd> = fds
        .iter()
        .map(|&fd| PollFd { fd, events: POLLIN, revents: 0 })
        .collect();
    let pr = unsafe { sys::poll(pfds.as_mut_ptr(), pfds.len() as _, timeout_ms) };
    if pr <= 0 {
        return Vec::new();
    }
    pfds.iter()
        .filter(|p| (p.revents & (POLLIN | POLLHUP | POLLERR)) != 0)
        .map(|p| p.fd)
        .collect()
}
