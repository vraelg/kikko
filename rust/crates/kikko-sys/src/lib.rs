//! Lean Linux syscall and socket FFI substrate for Kikko, backed by a single
//! pinned content-addressed `libc` crate (zero transitive crates) for full
//! cross-architecture (`x86_64`, `aarch64`, `riscv64`, ...) and `musl`/`glibc` portability.

#![allow(non_camel_case_types)]

pub mod ops;
pub use ops::*;

use std::ffi::{CStr, CString, c_int, c_ulong, c_void};
use std::io;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::ptr;

#[cfg(not(target_os = "linux"))]
compile_error!("kikko-sys only supports Linux");

// =============================================================================
// Re-exported Standard Linux/POSIX Constants, Structs & Syscalls from `libc`
// =============================================================================

pub use libc::{
    AF_INET, AF_UNIX, AF_VSOCK, EACCES, EADDRINUSE, EAGAIN, EINPROGRESS, EINTR, EINVAL, EIO,
    ELOOP, ENOBUFS, ENOSYS, ENOTSOCK, EOVERFLOW, EPROTOTYPE, ESRCH, ETIMEDOUT, EWOULDBLOCK,
    FD_CLOEXEC, F_DUPFD_CLOEXEC, F_GETFD, F_GETFL, F_SETFD, F_SETFL, IFF_LOOPBACK, IFF_MULTICAST,
    IFF_UP, INADDR_ANY, INADDR_LOOPBACK, IPPROTO_IP, IPPROTO_UDP, IP_ADD_MEMBERSHIP,
    IP_DROP_MEMBERSHIP, IP_MULTICAST_IF, IP_MULTICAST_LOOP, LOCK_EX, LOCK_NB, LOCK_UN,
    MADV_DONTFORK, MADV_DONTDUMP, MADV_WIPEONFORK, MAP_ANONYMOUS, MAP_FAILED, MAP_PRIVATE,
    MSG_CMSG_CLOEXEC, MSG_CTRUNC, MSG_DONTWAIT, MSG_NOSIGNAL, O_CLOEXEC, O_CREAT, O_EXCL,
    O_NOCTTY, O_NOFOLLOW, O_NONBLOCK, O_RDONLY, O_RDWR, O_TRUNC, O_WRONLY, POLLERR, POLLHUP,
    POLLIN, POLLNVAL, POLLOUT, PROT_NONE, PROT_READ, PROT_WRITE, PR_SET_DUMPABLE,
    PR_SET_NO_NEW_PRIVS, RLIMIT_CORE, RLIMIT_MEMLOCK, SA_NOCLDSTOP, SCM_RIGHTS, SHUT_WR,
    SIGCHLD, SIGHUP, SIGINT, SIGKILL, SIGPIPE, SIGTERM, SIGWINCH, SIG_DFL, SIG_IGN, SIOCGIFFLAGS,
    SOCK_CLOEXEC, SOCK_DGRAM, SOCK_NONBLOCK, SOCK_SEQPACKET, SOCK_STREAM, SOL_SOCKET, SO_ERROR,
    SO_PEERCRED, SO_RCVBUF, SO_REUSEADDR, STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO,
    VMADDR_CID_ANY, VMADDR_CID_HOST, WNOHANG, _SC_PAGESIZE,
    // C ABI structs (automatically arch- and musl/glibc-correct via `libc`)
    cmsghdr as CmsgHdr, if_nameindex as IfNameIndex, ifreq as IfReq, in_addr as InAddr,
    iovec as IoVec, ip_mreq as IpMreq, ip_mreqn as IpMreqn, msghdr as MsgHdr, pollfd as PollFd,
    rlimit as RLimit, sigaction as SigAction, sockaddr_in as SockaddrIn,
    sockaddr_storage as SockaddrStorage, sockaddr_un as SockaddrUn, sockaddr_vm as SockaddrVm,
    ucred as Ucred,
    // Raw libc functions
    __errno_location, _exit, chdir, close, dup2, execve, execvp, fchmod, fcntl, flock, fork,
    getpid, getrlimit, getsockopt, getuid, if_freenameindex, if_nameindex, ioctl, kill, listen,
    madvise, mlock, mmap, mprotect, munlock, munmap, open, pipe2, poll, prctl, read, recv,
    recvmsg, send, sendmsg, setenv, setrlimit, setsid, setsockopt, shutdown, sigaction, signal,
    socket, socketpair, sync, sysconf, umask, unlink, unsetenv, waitpid, write,
};

// Thin pointer-cast shims preserving `*const c_void` / `*mut c_void` ergonomics for callers.
#[inline]
pub unsafe fn bind(sockfd: c_int, addr: *const c_void, addrlen: u32) -> c_int {
    unsafe { libc::bind(sockfd, addr as *const libc::sockaddr, addrlen) }
}

#[inline]
pub unsafe fn accept4(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32, flags: c_int) -> c_int {
    unsafe { libc::accept4(sockfd, addr as *mut libc::sockaddr, addrlen, flags) }
}

#[inline]
pub unsafe fn connect(sockfd: c_int, addr: *const c_void, addrlen: u32) -> c_int {
    unsafe { libc::connect(sockfd, addr as *const libc::sockaddr, addrlen) }
}

#[inline]
pub unsafe fn sendto(
    sockfd: c_int,
    buf: *const c_void,
    len: usize,
    flags: c_int,
    dest_addr: *const c_void,
    addrlen: u32,
) -> isize {
    unsafe { libc::sendto(sockfd, buf, len, flags, dest_addr as *const libc::sockaddr, addrlen) }
}

#[inline]
pub unsafe fn getpeername(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32) -> c_int {
    unsafe { libc::getpeername(sockfd, addr as *mut libc::sockaddr, addrlen) }
}

#[inline]
pub unsafe fn getsockname(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32) -> c_int {
    unsafe { libc::getsockname(sockfd, addr as *mut libc::sockaddr, addrlen) }
}

// =============================================================================
// Safe Utility Helpers
// =============================================================================

#[inline]
pub fn last_errno() -> c_int {
    io::Error::last_os_error().raw_os_error().unwrap_or(0)
}

/// Async-signal-safe `errno` save/restore for signal handlers that invoke syscalls.
#[inline]
pub unsafe fn save_errno() -> c_int {
    unsafe { *__errno_location() }
}

#[inline]
pub unsafe fn restore_errno(saved: c_int) {
    unsafe { *__errno_location() = saved; }
}

#[inline]
pub fn w_if_exited(status: c_int) -> bool {
    libc::WIFEXITED(status)
}

#[inline]
pub fn w_exit_status(status: c_int) -> c_int {
    libc::WEXITSTATUS(status)
}

#[inline]
pub fn w_if_signaled(status: c_int) -> bool {
    libc::WIFSIGNALED(status)
}

#[inline]
pub fn w_term_sig(status: c_int) -> c_int {
    libc::WTERMSIG(status)
}

pub fn page_size() -> usize {
    let ps = unsafe { sysconf(_SC_PAGESIZE) };
    if ps > 0 { ps as usize } else { 4096 }
}

#[cfg(target_env = "musl")]
pub type RlimitResource = c_int;
#[cfg(not(target_env = "musl"))]
pub type RlimitResource = libc::__rlimit_resource_t;

pub fn get_rlimit(resource: RlimitResource) -> Result<RLimit, c_int> {
    let mut rl = RLimit { rlim_cur: 0, rlim_max: 0 };
    if unsafe { getrlimit(resource, &mut rl) } == 0 {
        Ok(rl)
    } else {
        Err(last_errno())
    }
}

pub fn ignore_sigpipe() {
    unsafe {
        signal(SIGPIPE, SIG_IGN);
    }
}

pub fn reset_signal_default(sig: c_int) {
    unsafe {
        signal(sig, SIG_DFL);
    }
}

pub fn install_signal_handler(sig: c_int, handler: extern "C" fn(c_int), flags: c_int) -> Result<(), c_int> {
    let mut sa: SigAction = unsafe { zeroed() };
    sa.sa_sigaction = handler as usize;
    sa.sa_flags = flags;
    if unsafe { sigaction(sig, &sa, ptr::null_mut()) } == 0 {
        Ok(())
    } else {
        Err(last_errno())
    }
}

/// Enforce `PR_SET_NO_NEW_PRIVS = 1`, `PR_SET_DUMPABLE = 0`, `RLIMIT_CORE = 0`,
/// and ignore `SIGPIPE`. Prevents ptrace attachment, core dumps, and setuid/setgid
/// privilege escalation (e.g. `sudo`/`doas`) in-process even if a wrapper omits
/// systemd `NoNewPrivileges=true`.
pub fn harden_process() -> bool {
    ignore_sigpipe();
    let mut ok = true;
    if unsafe { prctl(PR_SET_NO_NEW_PRIVS, 1 as c_ulong, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong) } != 0 {
        ok = false;
    }
    if unsafe { prctl(PR_SET_DUMPABLE, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong) } != 0 {
        ok = false;
    }
    let rl = RLimit { rlim_cur: 0, rlim_max: 0 };
    if unsafe { setrlimit(RLIMIT_CORE, &rl) } != 0 {
        ok = false;
    }
    ok
}

pub fn set_nonblock(fd: RawFd) -> Result<(), c_int> {
    let fl = unsafe { fcntl(fd, F_GETFL, 0 as c_ulong) };
    if fl < 0 {
        return Err(last_errno());
    }
    if (fl & O_NONBLOCK) == 0 && unsafe { fcntl(fd, F_SETFL, (fl | O_NONBLOCK) as c_ulong) } < 0 {
        return Err(last_errno());
    }
    Ok(())
}

pub fn set_nonblock_cloexec(fd: RawFd) -> Result<(), c_int> {
    set_nonblock(fd)?;
    let fdfl = unsafe { fcntl(fd, F_GETFD, 0 as c_ulong) };
    if fdfl >= 0 {
        let _ = unsafe { fcntl(fd, F_SETFD, (fdfl | FD_CLOEXEC) as c_ulong) };
    }
    Ok(())
}

pub fn clear_cloexec(fd: RawFd) -> Result<(), c_int> {
    let fl = unsafe { fcntl(fd, F_GETFD, 0 as c_ulong) };
    if fl < 0 {
        return Err(last_errno());
    }
    if unsafe { fcntl(fd, F_SETFD, (fl & !FD_CLOEXEC) as c_ulong) } < 0 {
        return Err(last_errno());
    }
    Ok(())
}

pub fn dup_fd_cloexec(fd: RawFd, min_fd: RawFd) -> Result<RawFd, c_int> {
    let n = unsafe { fcntl(fd, F_DUPFD_CLOEXEC, min_fd as c_ulong) };
    if n < 0 { Err(last_errno()) } else { Ok(n) }
}

pub fn pipe2_cloexec() -> Result<(OwnedFd, OwnedFd), c_int> {
    let mut fds = [-1 as c_int; 2];
    if unsafe { pipe2(fds.as_mut_ptr(), O_CLOEXEC) } < 0 {
        return Err(last_errno());
    }
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

pub fn socketpair_unix(flags: c_int) -> Result<(OwnedFd, OwnedFd), c_int> {
    let mut sv = [-1 as c_int; 2];
    if unsafe { socketpair(AF_UNIX, SOCK_STREAM | flags, 0, sv.as_mut_ptr()) } < 0 {
        return Err(last_errno());
    }
    Ok(unsafe { (OwnedFd::from_raw_fd(sv[0]), OwnedFd::from_raw_fd(sv[1])) })
}

pub fn open_fd(path: &Path, flags: c_int, mode: u32) -> Result<OwnedFd, c_int> {
    let cpath = path_to_cstring(path).ok_or(EINVAL)?;
    let fd = unsafe { open(cpath.as_ptr(), flags, mode) };
    if fd < 0 {
        Err(last_errno())
    } else {
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }
}

pub fn path_to_cstring(path: &Path) -> Option<CString> {
    use std::os::unix::ffi::OsStrExt;
    CString::new(path.as_os_str().as_bytes()).ok()
}

pub fn make_sockaddr_un(path: &str) -> Result<SockaddrUn, c_int> {
    let bytes = path.as_bytes();
    if bytes.is_empty() || bytes.len() >= 108 || bytes.contains(&0) {
        return Err(EINVAL);
    }
    let mut addr: SockaddrUn = unsafe { zeroed() };
    addr.sun_family = AF_UNIX as libc::sa_family_t;
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), addr.sun_path.as_mut_ptr() as *mut u8, bytes.len());
    }
    Ok(addr)
}

/// Atomically bind an `AF_UNIX` stream listener with `umask(0777 & !sock_mode)` (no post-bind `chmod` TOCTOU).
pub fn bind_unix_listener(path: &str, sock_mode: u32, backlog: c_int) -> Result<OwnedFd, c_int> {
    let addr = make_sockaddr_un(path)?;
    if let Ok(cpath) = CString::new(path) {
        let _ = unsafe { unlink(cpath.as_ptr()) };
    }
    let raw = unsafe { socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0) };
    if raw < 0 {
        return Err(last_errno());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let mask = 0o777 & !sock_mode;
    let old_mask = unsafe { umask(mask) };
    let rc = unsafe { bind(fd.as_raw_fd(), &addr as *const SockaddrUn as *const c_void, size_of::<SockaddrUn>() as u32) };
    let saved = if rc < 0 { last_errno() } else { 0 };
    unsafe { umask(old_mask) };
    if rc < 0 {
        return Err(saved);
    }
    if unsafe { listen(fd.as_raw_fd(), backlog) } < 0 {
        let err = last_errno();
        if let Ok(cpath) = CString::new(path) {
            let _ = unsafe { unlink(cpath.as_ptr()) };
        }
        return Err(err);
    }
    Ok(fd)
}

pub fn connect_unix_stream_timeout(path: &str, nonblock: bool, timeout_ms: i32) -> Result<OwnedFd, c_int> {
    use std::time::{Duration, Instant};
    let addr = make_sockaddr_un(path)?;
    let sock_flags = SOCK_STREAM | SOCK_CLOEXEC | if nonblock { SOCK_NONBLOCK } else { 0 };
    let raw = unsafe { socket(AF_UNIX, sock_flags, 0) };
    if raw < 0 {
        return Err(last_errno());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let deadline = if timeout_ms > 0 {
        Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
    } else {
        None
    };
    loop {
        if unsafe { connect(fd.as_raw_fd(), &addr as *const SockaddrUn as *const c_void, size_of::<SockaddrUn>() as u32) } == 0 {
            break;
        }
        let err = last_errno();
        if err == EINTR {
            continue;
        }
        if nonblock && err == EAGAIN {
            // On Linux AF_UNIX, EAGAIN means the peer listen backlog is full and NO
            // async connect was started; polling POLLOUT would return POLLOUT|POLLHUP
            // immediately on an unconnected socket. Retry connect() until deadline.
            let Some(dl) = deadline else {
                return Err(EAGAIN);
            };
            let now = Instant::now();
            if now >= dl {
                return Err(ETIMEDOUT);
            }
            let wait = dl.duration_since(now).min(Duration::from_millis(10));
            std::thread::sleep(wait);
            continue;
        }
        if nonblock && err == EINPROGRESS {
            let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 };
            let pr = loop {
                let rem_ms = match deadline {
                    Some(dl) => {
                        let now = Instant::now();
                        if now >= dl {
                            return Err(ETIMEDOUT);
                        }
                        dl.duration_since(now).as_millis().min(i32::MAX as u128).max(1) as i32
                    }
                    None => timeout_ms,
                };
                pfd.revents = 0;
                let r = unsafe { poll(&mut pfd, 1, rem_ms) };
                if r < 0 && last_errno() == EINTR {
                    continue;
                }
                break r;
            };
            if pr <= 0 {
                return Err(if pr == 0 { ETIMEDOUT } else { last_errno() });
            }
            let mut so_err: c_int = 0;
            let mut so_len = size_of::<c_int>() as u32;
            if unsafe {
                getsockopt(
                    fd.as_raw_fd(),
                    SOL_SOCKET,
                    SO_ERROR,
                    &mut so_err as *mut c_int as *mut c_void,
                    &mut so_len,
                )
            } < 0
            {
                return Err(last_errno());
            }
            if so_err != 0 {
                return Err(so_err);
            }
            break;
        }
        return Err(err);
    }
    Ok(fd)
}

pub fn connect_unix_stream(path: &str, nonblock: bool) -> Result<OwnedFd, c_int> {
    connect_unix_stream_timeout(path, nonblock, 2000)
}

/// Connect to an `AF_UNIX` stream socket while rejecting symlinks on EVERY
/// ancestor directory component and the socket leaf (`lstat`), and atomically
/// enforcing kernel `SO_PEERCRED` (`cred.uid == expected_uid`) immediately
/// after `connect()` before any I/O.
pub fn connect_unix_stream_verified(
    path: &str,
    nonblock: bool,
    timeout_ms: i32,
    expected_uid: Option<u32>,
) -> Result<OwnedFd, c_int> {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    use std::path::PathBuf;
    let p = Path::new(path);
    // Reject symlinks on every ancestor directory component from `/` down to the socket parent
    if let Some(parent) = p.parent() {
        let mut cur = PathBuf::new();
        for comp in parent.components() {
            cur.push(comp);
            if cur.as_os_str() == "/" || cur.as_os_str().is_empty() {
                continue;
            }
            let pmeta = std::fs::symlink_metadata(&cur).map_err(|e| e.raw_os_error().unwrap_or(EACCES))?;
            if pmeta.file_type().is_symlink() || !pmeta.is_dir() {
                return Err(ELOOP);
            }
        }
    }
    let meta = std::fs::symlink_metadata(p).map_err(|e| e.raw_os_error().unwrap_or(EACCES))?;
    if meta.file_type().is_symlink() {
        return Err(ELOOP);
    }
    if !meta.file_type().is_socket() {
        return Err(ENOTSOCK);
    }
    if let Some(want_uid) = expected_uid {
        if meta.uid() != want_uid {
            return Err(EACCES);
        }
    }
    let fd = connect_unix_stream_timeout(path, nonblock, timeout_ms)?;
    if let Some(want_uid) = expected_uid {
        let cred = get_peer_cred(fd.as_raw_fd())?;
        if cred.uid != want_uid {
            return Err(EACCES);
        }
    }
    Ok(fd)
}

pub fn get_peer_cred(fd: RawFd) -> Result<Ucred, c_int> {
    let mut cred = Ucred { pid: -1, uid: u32::MAX, gid: u32::MAX };
    let mut len = size_of::<Ucred>() as u32;
    if unsafe { getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &mut cred as *mut Ucred as *mut c_void, &mut len) } != 0 {
        return Err(last_errno());
    }
    if len as usize != size_of::<Ucred>() {
        return Err(EINVAL);
    }
    Ok(cred)
}

pub fn extract_vsock_cid(ss: &SockaddrStorage, len: u32) -> Option<u32> {
    // offsetof(sockaddr_vm, svm_flags) == 12
    if (len as usize) < 12 || ss.ss_family as c_int != AF_VSOCK {
        return None;
    }
    let mut svm: SockaddrVm = unsafe { zeroed() };
    let copy_len = (len as usize).min(size_of::<SockaddrVm>());
    unsafe {
        ptr::copy_nonoverlapping(
            ss as *const SockaddrStorage as *const u8,
            &mut svm as *mut SockaddrVm as *mut u8,
            copy_len,
        );
    }
    Some(svm.svm_cid)
}

pub fn getpeername_vsock_cid(fd: RawFd) -> Option<u32> {
    let mut ss: SockaddrStorage = unsafe { zeroed() };
    let mut len = size_of::<SockaddrStorage>() as u32;
    if unsafe { getpeername(fd, &mut ss as *mut SockaddrStorage as *mut c_void, &mut len) } < 0 {
        return None;
    }
    extract_vsock_cid(&ss, len)
}

pub fn vsock_listen(port: u32, backlog: c_int) -> Result<OwnedFd, c_int> {
    let raw = unsafe { socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0) };
    if raw < 0 {
        return Err(last_errno());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let one: c_int = 1;
    let _ = unsafe {
        setsockopt(
            fd.as_raw_fd(),
            SOL_SOCKET,
            SO_REUSEADDR,
            &one as *const c_int as *const c_void,
            size_of::<c_int>() as u32,
        )
    };
    let mut sa: SockaddrVm = unsafe { zeroed() };
    sa.svm_family = AF_VSOCK as u16;
    sa.svm_port = port;
    sa.svm_cid = VMADDR_CID_ANY;
    if unsafe { bind(fd.as_raw_fd(), &sa as *const SockaddrVm as *const c_void, size_of::<SockaddrVm>() as u32) } < 0 {
        return Err(last_errno());
    }
    if unsafe { listen(fd.as_raw_fd(), backlog) } < 0 {
        return Err(last_errno());
    }
    Ok(fd)
}

pub fn vsock_connect(cid: u32, port: u32, timeout_ms: i32) -> Result<OwnedFd, c_int> {
    let raw = unsafe { socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0) };
    if raw < 0 {
        return Err(last_errno());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let mut sa: SockaddrVm = unsafe { zeroed() };
    sa.svm_family = AF_VSOCK as u16;
    sa.svm_port = port;
    sa.svm_cid = cid;
    let rc = loop {
        let r = unsafe { connect(fd.as_raw_fd(), &sa as *const SockaddrVm as *const c_void, size_of::<SockaddrVm>() as u32) };
        if r < 0 && last_errno() == EINTR {
            continue;
        }
        break r;
    };
    if rc < 0 {
        let err = last_errno();
        if err != EINPROGRESS {
            return Err(err);
        }
        let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { poll(&mut pfd, 1, timeout_ms) };
            if r < 0 && last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if pr <= 0 {
            return Err(if pr == 0 { ETIMEDOUT } else { last_errno() });
        }
        let mut so_err: c_int = 0;
        let mut so_len = size_of::<c_int>() as u32;
        if unsafe { getsockopt(fd.as_raw_fd(), SOL_SOCKET, SO_ERROR, &mut so_err as *mut c_int as *mut c_void, &mut so_len) } < 0 {
            return Err(last_errno());
        }
        if so_err != 0 {
            return Err(so_err);
        }
    }
    Ok(fd)
}

// =============================================================================
// SCM_RIGHTS Control Message Framing (Official `libc::CMSG_*` Macros)
// =============================================================================

pub const MAX_SCM_FDS: usize = 253;
const CBUF_WORDS: usize = 512; // 4096 B on 64-bit, well above CMSG_SPACE(253 * sizeof(int))

/// Send bytes plus optional `SCM_RIGHTS` file descriptors in a single `sendmsg(2)` call.
pub fn sendmsg_with_fds(fd: RawFd, data: &[u8], fds: &[RawFd]) -> Result<usize, c_int> {
    if fds.len() > MAX_SCM_FDS {
        return Err(EINVAL);
    }
    let mut iov = IoVec {
        iov_base: if data.is_empty() { ptr::null_mut() } else { data.as_ptr() as *mut c_void },
        iov_len: data.len(),
    };
    let mut cbuf = [0usize; CBUF_WORDS];
    let cbuf_bytes = CBUF_WORDS * size_of::<usize>();

    let mut msg: MsgHdr = unsafe { zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;

    if !fds.is_empty() {
        let fd_bytes = (size_of::<c_int>() * fds.len()) as u32;
        let space = unsafe { libc::CMSG_SPACE(fd_bytes) } as usize;
        let clen = unsafe { libc::CMSG_LEN(fd_bytes) } as usize;
        if space > cbuf_bytes {
            return Err(EINVAL);
        }
        msg.msg_control = cbuf.as_mut_ptr() as *mut c_void;
        msg.msg_controllen = space as _;
        unsafe {
            let cm = libc::CMSG_FIRSTHDR(&msg);
            if cm.is_null() {
                return Err(EINVAL);
            }
            (*cm).cmsg_level = SOL_SOCKET;
            (*cm).cmsg_type = SCM_RIGHTS;
            (*cm).cmsg_len = clen as _;
            ptr::copy_nonoverlapping(fds.as_ptr() as *const u8, libc::CMSG_DATA(cm), fd_bytes as usize);
        }
    }

    let w = unsafe { sendmsg(fd, &msg, MSG_NOSIGNAL) };
    if w < 0 {
        Err(last_errno())
    } else {
        Ok(w as usize)
    }
}

pub struct RecvMsgResult {
    pub nbytes: usize,
    pub fds: Vec<OwnedFd>,
    pub ctrunc: bool,
}

/// Receive bytes plus any `SCM_RIGHTS` file descriptors (atomically `MSG_CMSG_CLOEXEC`).
pub fn recvmsg_with_fds(fd: RawFd, buf: &mut [u8]) -> Result<RecvMsgResult, c_int> {
    let mut iov = IoVec {
        iov_base: buf.as_mut_ptr() as *mut c_void,
        iov_len: buf.len(),
    };
    let mut cbuf = [0usize; CBUF_WORDS];
    let cbuf_bytes = CBUF_WORDS * size_of::<usize>();

    let mut msg: MsgHdr = unsafe { zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf.as_mut_ptr() as *mut c_void;
    msg.msg_controllen = cbuf_bytes as _;

    let n = unsafe { recvmsg(fd, &mut msg, MSG_CMSG_CLOEXEC) };
    if n < 0 {
        return Err(last_errno());
    }

    let mut fds = Vec::new();
    let mut dropped_fds = false;
    let hdr_len = unsafe { libc::CMSG_LEN(0) } as usize;
    unsafe {
        let mut cm = libc::CMSG_FIRSTHDR(&msg);
        while !cm.is_null() {
            let clen = (*cm).cmsg_len as usize;
            if (*cm).cmsg_level == SOL_SOCKET && (*cm).cmsg_type == SCM_RIGHTS && clen >= hdr_len {
                let payload_len = clen - hdr_len;
                let nfds = payload_len / size_of::<c_int>();
                let dptr = libc::CMSG_DATA(cm);
                for i in 0..nfds {
                    let rfd = ptr::read_unaligned(dptr.add(i * size_of::<c_int>()) as *const c_int);
                    if rfd >= 0 {
                        let owned = OwnedFd::from_raw_fd(rfd);
                        if fds.len() < MAX_SCM_FDS {
                            fds.push(owned);
                        } else {
                            dropped_fds = true;
                        }
                    }
                }
            }
            cm = libc::CMSG_NXTHDR(&msg, cm);
        }
    }

    let ctrunc = (msg.msg_flags & MSG_CTRUNC) != 0 || dropped_fds;
    Ok(RecvMsgResult {
        nbytes: n as usize,
        fds,
        ctrunc,
    })
}

/// Enumerate active network interface `(index, name)` pairs via `if_nameindex(3)`.
pub fn list_net_interfaces() -> Vec<(u32, String)> {
    let mut out = Vec::new();
    let list = unsafe { if_nameindex() };
    if list.is_null() {
        return out;
    }
    let mut i = 0usize;
    loop {
        let entry = unsafe { *list.add(i) };
        if entry.if_index == 0 || entry.if_name.is_null() {
            break;
        }
        if let Ok(name) = unsafe { CStr::from_ptr(entry.if_name) }.to_str() {
            out.push((entry.if_index, name.to_string()));
        }
        i += 1;
    }
    unsafe { if_freenameindex(list) };
    out
}

pub fn get_if_flags(sock_fd: RawFd, name: &str) -> Result<c_int, c_int> {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() >= 16 || bytes.contains(&0) {
        return Err(EINVAL);
    }
    let mut ifr: IfReq = unsafe { zeroed() };
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), ifr.ifr_name.as_mut_ptr() as *mut u8, bytes.len());
    }
    if unsafe { ioctl(sock_fd, SIOCGIFFLAGS as libc::Ioctl, &mut ifr as *mut IfReq) } < 0 {
        Err(last_errno())
    } else {
        Ok(c_int::from(unsafe { ifr.ifr_ifru.ifru_flags as u16 }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abi_struct_sizes() {
        assert!(size_of::<MsgHdr>() >= 28);
        assert!(size_of::<CmsgHdr>() >= 12);
        assert_eq!(size_of::<SockaddrVm>(), 16);
        assert_eq!(size_of::<SockaddrIn>(), 16);
        assert_eq!(size_of::<SockaddrUn>(), 110);
        assert_eq!(size_of::<SockaddrStorage>(), 128);
        assert_eq!(size_of::<Ucred>(), 12);
        assert_eq!(size_of::<IpMreq>(), 8);
        assert_eq!(size_of::<IpMreqn>(), 12);
    }

    #[test]
    fn scm_rights_roundtrip_and_peercred() {
        let (a, b) = socketpair_unix(SOCK_CLOEXEC).expect("socketpair");
        let cred = get_peer_cred(a.as_raw_fd()).expect("SO_PEERCRED");
        assert_eq!(cred.uid, unsafe { getuid() });

        let (pr, pw) = pipe2_cloexec().expect("pipe2");
        let msg = b"HELLO_SCM";
        let nw = unsafe { write(pw.as_raw_fd(), b"TOKEN_99".as_ptr() as *const c_void, 8) };
        assert_eq!(nw, 8);
        drop(pw);

        let sent = sendmsg_with_fds(a.as_raw_fd(), msg, &[pr.as_raw_fd()]).expect("sendmsg");
        assert_eq!(sent, msg.len());
        drop(pr);

        let mut buf = [0u8; 64];
        let res = recvmsg_with_fds(b.as_raw_fd(), &mut buf).expect("recvmsg");
        assert!(!res.ctrunc);
        assert_eq!(&buf[..res.nbytes], msg);
        assert_eq!(res.fds.len(), 1);

        let mut tok = [0u8; 16];
        let nr = unsafe { read(res.fds[0].as_raw_fd(), tok.as_mut_ptr() as *mut c_void, tok.len()) };
        assert_eq!(nr, 8);
        assert_eq!(&tok[..8], b"TOKEN_99");
    }

    #[test]
    fn harden_process_sets_no_new_privs_and_rlimit_core_zero() {
        // Fork so PR_SET_NO_NEW_PRIVS / PR_SET_DUMPABLE do not alter the parent cargo test runner.
        let pid = unsafe { fork() };
        assert!(pid >= 0, "fork failed");
        if pid == 0 {
            let ok = harden_process();
            let status = std::fs::read_to_string("/proc/self/status").unwrap_or_default();
            let has_nnp = status.lines().any(|l| l.trim() == "NoNewPrivs:\t1");
            let core_zero = get_rlimit(RLIMIT_CORE)
                .map(|rl| rl.rlim_cur == 0 && rl.rlim_max == 0)
                .unwrap_or(false);
            unsafe { _exit(if ok && has_nnp && core_zero { 0 } else { 1 }) };
        }
        let mut st = 0;
        while unsafe { waitpid(pid, &mut st, 0) } < 0 && last_errno() == EINTR {}
        assert!(w_if_exited(st) && w_exit_status(st) == 0, "harden_process child check failed");
    }
}
