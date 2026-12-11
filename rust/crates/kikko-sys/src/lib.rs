//! Lean zero-dependency Linux/musl syscall and socket FFI substrate for Kikko.
//!
//! Designed strictly for 64-bit Linux (`x86_64` and `aarch64`, both `musl` and `gnu`),
//! avoiding external crates so Kikko builds 100% offline with zero crates.io vendoring.

#![allow(non_camel_case_types)]

pub mod ops;
pub use ops::*;

use std::ffi::{CStr, CString, c_char, c_int, c_long, c_short, c_uint, c_ulong, c_void};
use std::io;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::ptr;

#[cfg(not(all(
    target_os = "linux",
    any(target_arch = "x86_64", target_arch = "aarch64")
)))]
compile_error!("kikko-sys only supports 64-bit Linux (x86_64 or aarch64)");

// =============================================================================
// Constants (verified against Linux 6.18 + musl 1.2.5 / glibc 2.42)
// =============================================================================

pub const STDIN_FILENO: RawFd = 0;
pub const STDOUT_FILENO: RawFd = 1;
pub const STDERR_FILENO: RawFd = 2;

pub const O_RDONLY: c_int = 0;
pub const O_WRONLY: c_int = 1;
pub const O_RDWR: c_int = 2;
pub const O_CREAT: c_int = 0x40;
pub const O_EXCL: c_int = 0x80;
pub const O_NOCTTY: c_int = 0x100;
pub const O_TRUNC: c_int = 0x200;
pub const O_NONBLOCK: c_int = 0x800;
pub const O_CLOEXEC: c_int = 0x80000;

#[cfg(target_arch = "aarch64")]
pub const O_NOFOLLOW: c_int = 0x8000;
#[cfg(target_arch = "x86_64")]
pub const O_NOFOLLOW: c_int = 0x20000;

pub const AF_UNIX: c_int = 1;
pub const AF_INET: c_int = 2;
pub const AF_VSOCK: c_int = 40;

pub const SOCK_STREAM: c_int = 1;
pub const SOCK_DGRAM: c_int = 2;
pub const SOCK_SEQPACKET: c_int = 5;
pub const SOCK_NONBLOCK: c_int = 0x800;
pub const SOCK_CLOEXEC: c_int = 0x80000;

pub const SOL_SOCKET: c_int = 1;
pub const SO_REUSEADDR: c_int = 2;
pub const SO_ERROR: c_int = 4;
pub const SO_RCVBUF: c_int = 8;
pub const SO_PEERCRED: c_int = 17;
pub const SCM_RIGHTS: c_int = 1;

pub const MSG_CTRUNC: c_int = 0x8;
pub const MSG_DONTWAIT: c_int = 0x40;
pub const MSG_NOSIGNAL: c_int = 0x4000;
pub const MSG_CMSG_CLOEXEC: c_int = 0x4000_0000;

pub const SHUT_WR: c_int = 1;

pub const IPPROTO_IP: c_int = 0;
pub const IPPROTO_UDP: c_int = 17;
pub const IP_MULTICAST_IF: c_int = 32;
pub const IP_MULTICAST_LOOP: c_int = 34;
pub const IP_ADD_MEMBERSHIP: c_int = 35;
pub const IP_DROP_MEMBERSHIP: c_int = 36;
pub const INADDR_ANY: u32 = 0;
pub const INADDR_LOOPBACK: u32 = 0x7f00_0001;

#[cfg(target_env = "musl")]
pub const SIOCGIFFLAGS: c_int = 0x8913;
#[cfg(not(target_env = "musl"))]
pub const SIOCGIFFLAGS: c_ulong = 0x8913;
pub const IFF_UP: i16 = 0x1;
pub const IFF_LOOPBACK: i16 = 0x8;
pub const IFF_MULTICAST: i16 = 0x1000;

pub const VMADDR_CID_ANY: u32 = u32::MAX;
pub const VMADDR_CID_HOST: u32 = 2;

pub const POLLIN: c_short = 0x001;
pub const POLLOUT: c_short = 0x004;
pub const POLLERR: c_short = 0x008;
pub const POLLHUP: c_short = 0x010;
pub const POLLNVAL: c_short = 0x020;

pub const PROT_NONE: c_int = 0x0;
pub const PROT_READ: c_int = 0x1;
pub const PROT_WRITE: c_int = 0x2;
pub const MAP_PRIVATE: c_int = 0x02;
pub const MAP_ANONYMOUS: c_int = 0x20;
pub const MAP_FAILED: *mut c_void = !0usize as *mut c_void;

pub const MADV_DONTFORK: c_int = 10;
pub const MADV_DONTDUMP: c_int = 16;
pub const MADV_WIPEONFORK: c_int = 18;

pub const PR_SET_DUMPABLE: c_int = 4;
pub const PR_SET_NO_NEW_PRIVS: c_int = 38;
pub const RLIMIT_CORE: c_int = 4;
pub const RLIMIT_MEMLOCK: c_int = 8;

pub const F_GETFD: c_int = 1;
pub const F_SETFD: c_int = 2;
pub const F_GETFL: c_int = 3;
pub const F_SETFL: c_int = 4;
pub const F_DUPFD_CLOEXEC: c_int = 1030;
pub const FD_CLOEXEC: c_int = 1;

pub const LOCK_EX: c_int = 2;
pub const LOCK_NB: c_int = 4;
pub const LOCK_UN: c_int = 8;

pub const SIGHUP: c_int = 1;
pub const SIGINT: c_int = 2;
pub const SIGKILL: c_int = 9;
pub const SIGPIPE: c_int = 13;
pub const SIGTERM: c_int = 15;
pub const SIGCHLD: c_int = 17;
pub const SIGWINCH: c_int = 28;

pub const SIG_DFL: usize = 0;
pub const SIG_IGN: usize = 1;
pub const SA_NOCLDSTOP: c_int = 1;

pub const WNOHANG: c_int = 1;

pub const _SC_PAGESIZE: c_int = 30;

pub const ESRCH: c_int = 3;
pub const EINTR: c_int = 4;
pub const EIO: c_int = 5;
pub const EAGAIN: c_int = 11;
pub const EWOULDBLOCK: c_int = 11;
pub const EACCES: c_int = 13;
pub const EINVAL: c_int = 22;
pub const ENOSYS: c_int = 38;
pub const ELOOP: c_int = 40;
pub const EOVERFLOW: c_int = 75;
pub const ENOTSOCK: c_int = 88;
pub const EPROTOTYPE: c_int = 91;
pub const EADDRINUSE: c_int = 98;
pub const ENOBUFS: c_int = 105;
pub const ETIMEDOUT: c_int = 110;
pub const EINPROGRESS: c_int = 115;

// =============================================================================
// C ABI Structs
// =============================================================================

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct PollFd {
    pub fd: c_int,
    pub events: c_short,
    pub revents: c_short,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct IoVec {
    pub iov_base: *mut c_void,
    pub iov_len: usize,
}

#[cfg(target_env = "musl")]
#[repr(C)]
pub struct MsgHdr {
    pub msg_name: *mut c_void,
    pub msg_namelen: u32,
    pub _pad0: u32,
    pub msg_iov: *mut IoVec,
    pub msg_iovlen: c_int,
    pub _pad1: c_int,
    pub msg_control: *mut c_void,
    pub msg_controllen: u32,
    pub _pad2: u32,
    pub msg_flags: c_int,
    pub _pad3: c_int,
}

#[cfg(not(target_env = "musl"))]
#[repr(C)]
pub struct MsgHdr {
    pub msg_name: *mut c_void,
    pub msg_namelen: u32,
    pub _pad0: u32,
    pub msg_iov: *mut IoVec,
    pub msg_iovlen: usize,
    pub msg_control: *mut c_void,
    pub msg_controllen: usize,
    pub msg_flags: c_int,
    pub _pad1: c_int,
}

#[cfg(target_env = "musl")]
#[repr(C)]
#[derive(Copy, Clone)]
pub struct CmsgHdr {
    pub cmsg_len: u32,
    pub _pad1: c_int,
    pub cmsg_level: c_int,
    pub cmsg_type: c_int,
}

#[cfg(not(target_env = "musl"))]
#[repr(C)]
#[derive(Copy, Clone)]
pub struct CmsgHdr {
    pub cmsg_len: usize,
    pub cmsg_level: c_int,
    pub cmsg_type: c_int,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct SockaddrUn {
    pub sun_family: u16,
    pub sun_path: [u8; 108],
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct InAddr {
    pub s_addr: u32,
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct SockaddrIn {
    pub sin_family: u16,
    pub sin_port: u16,
    pub sin_addr: InAddr,
    pub sin_zero: [u8; 8],
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct SockaddrVm {
    pub svm_family: u16,
    pub svm_reserved1: u16,
    pub svm_port: u32,
    pub svm_cid: u32,
    pub svm_flags: u8,
    pub svm_zero: [u8; 3],
}

#[repr(C, align(8))]
#[derive(Copy, Clone)]
pub struct SockaddrStorage {
    pub ss_family: u16,
    pub _padding: [u8; 118],
    pub _align: usize,
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct Ucred {
    pub pid: i32,
    pub uid: u32,
    pub gid: u32,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct IpMreq {
    pub imr_multiaddr: InAddr,
    pub imr_interface: InAddr,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct IpMreqn {
    pub imr_multiaddr: InAddr,
    pub imr_address: InAddr,
    pub imr_ifindex: c_int,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct IfNameIndex {
    pub if_index: c_uint,
    pub if_name: *mut c_char,
}

#[repr(C, align(8))]
#[derive(Copy, Clone)]
pub struct IfReq {
    pub ifr_name: [u8; 16],
    pub ifr_flags: i16,
    pub _pad: [u8; 22],
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct RLimit {
    pub rlim_cur: u64,
    pub rlim_max: u64,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct SigAction {
    pub sa_handler: usize,
    pub sa_mask: [u64; 16],
    pub sa_flags: c_int,
    pub _pad: c_int,
    pub sa_restorer: usize,
}

// =============================================================================
// Raw libc FFI
// =============================================================================

extern "C" {
    pub fn open(pathname: *const c_char, flags: c_int, ...) -> c_int;
    pub fn close(fd: c_int) -> c_int;
    pub fn read(fd: c_int, buf: *mut c_void, count: usize) -> isize;
    pub fn write(fd: c_int, buf: *const c_void, count: usize) -> isize;
    pub fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    pub fn fchmod(fd: c_int, mode: u32) -> c_int;
    pub fn flock(fd: c_int, operation: c_int) -> c_int;
    pub fn unlink(pathname: *const c_char) -> c_int;
    pub fn umask(mask: u32) -> u32;
    pub fn pipe2(fds: *mut c_int, flags: c_int) -> c_int;
    pub fn dup2(oldfd: c_int, newfd: c_int) -> c_int;
    pub fn poll(fds: *mut PollFd, nfds: c_ulong, timeout: c_int) -> c_int;

    pub fn socket(domain: c_int, ty: c_int, protocol: c_int) -> c_int;
    pub fn socketpair(domain: c_int, ty: c_int, protocol: c_int, sv: *mut c_int) -> c_int;
    pub fn bind(sockfd: c_int, addr: *const c_void, addrlen: u32) -> c_int;
    pub fn listen(sockfd: c_int, backlog: c_int) -> c_int;
    pub fn accept4(
        sockfd: c_int,
        addr: *mut c_void,
        addrlen: *mut u32,
        flags: c_int,
    ) -> c_int;
    pub fn connect(sockfd: c_int, addr: *const c_void, addrlen: u32) -> c_int;
    pub fn shutdown(sockfd: c_int, how: c_int) -> c_int;
    pub fn send(sockfd: c_int, buf: *const c_void, len: usize, flags: c_int) -> isize;
    pub fn recv(sockfd: c_int, buf: *mut c_void, len: usize, flags: c_int) -> isize;
    pub fn sendto(
        sockfd: c_int,
        buf: *const c_void,
        len: usize,
        flags: c_int,
        dest_addr: *const c_void,
        addrlen: u32,
    ) -> isize;
    pub fn sendmsg(sockfd: c_int, msg: *const MsgHdr, flags: c_int) -> isize;
    pub fn recvmsg(sockfd: c_int, msg: *mut MsgHdr, flags: c_int) -> isize;
    pub fn setsockopt(
        sockfd: c_int,
        level: c_int,
        optname: c_int,
        optval: *const c_void,
        optlen: u32,
    ) -> c_int;
    pub fn getsockopt(
        sockfd: c_int,
        level: c_int,
        optname: c_int,
        optval: *mut c_void,
        optlen: *mut u32,
    ) -> c_int;
    pub fn getpeername(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32) -> c_int;
    pub fn getsockname(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32) -> c_int;

    #[cfg(target_env = "musl")]
    pub fn ioctl(fd: c_int, request: c_int, ...) -> c_int;
    #[cfg(not(target_env = "musl"))]
    pub fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
    pub fn if_nameindex() -> *mut IfNameIndex;
    pub fn if_freenameindex(ptr: *mut IfNameIndex);

    pub fn mmap(
        addr: *mut c_void,
        length: usize,
        prot: c_int,
        flags: c_int,
        fd: c_int,
        offset: i64,
    ) -> *mut c_void;
    pub fn mprotect(addr: *mut c_void, len: usize, prot: c_int) -> c_int;
    pub fn madvise(addr: *mut c_void, length: usize, advice: c_int) -> c_int;
    pub fn mlock(addr: *const c_void, len: usize) -> c_int;
    pub fn munlock(addr: *const c_void, len: usize) -> c_int;
    pub fn munmap(addr: *mut c_void, length: usize) -> c_int;

    pub fn sysconf(name: c_int) -> c_long;
    pub fn prctl(option: c_int, ...) -> c_int;
    pub fn getrlimit(resource: c_int, rlim: *mut RLimit) -> c_int;
    pub fn setrlimit(resource: c_int, rlim: *const RLimit) -> c_int;
    pub fn sync();
    pub fn signal(signum: c_int, handler: usize) -> usize;
    pub fn sigaction(signum: c_int, act: *const SigAction, oldact: *mut SigAction) -> c_int;

    pub fn fork() -> i32;
    pub fn setsid() -> i32;
    pub fn getpid() -> i32;
    pub fn getuid() -> u32;
    pub fn chdir(path: *const c_char) -> c_int;
    pub fn setenv(name: *const c_char, value: *const c_char, overwrite: c_int) -> c_int;
    pub fn unsetenv(name: *const c_char) -> c_int;
    pub fn execvp(file: *const c_char, argv: *const *const c_char) -> c_int;
    pub fn execve(path: *const c_char, argv: *const *const c_char, envp: *const *const c_char) -> c_int;
    pub fn _exit(status: c_int) -> !;
    pub fn waitpid(pid: i32, status: *mut c_int, options: c_int) -> i32;
    pub fn kill(pid: i32, sig: c_int) -> c_int;
    pub fn __errno_location() -> *mut c_int;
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
    (status & 0x7f) == 0
}

#[inline]
pub fn w_exit_status(status: c_int) -> c_int {
    (status >> 8) & 0xff
}

#[inline]
pub fn w_if_signaled(status: c_int) -> bool {
    let sig = status & 0x7f;
    sig != 0 && sig != 0x7f
}

#[inline]
pub fn w_term_sig(status: c_int) -> c_int {
    status & 0x7f
}

pub fn page_size() -> usize {
    let ps = unsafe { sysconf(_SC_PAGESIZE) };
    if ps > 0 { ps as usize } else { 4096 }
}

pub fn get_rlimit(resource: c_int) -> Result<RLimit, c_int> {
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
    sa.sa_handler = handler as usize;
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
    addr.sun_family = AF_UNIX as u16;
    addr.sun_path[..bytes.len()].copy_from_slice(bytes);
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
// SCM_RIGHTS Control Message Framing
// =============================================================================

pub const MAX_SCM_FDS: usize = 253;

#[inline]
pub const fn cmsg_align(len: usize) -> usize {
    let a = size_of::<usize>();
    (len + a - 1) & !(a - 1)
}

#[inline]
pub const fn cmsg_len(data_len: usize) -> usize {
    cmsg_align(size_of::<CmsgHdr>()) + data_len
}

#[inline]
pub const fn cmsg_space(data_len: usize) -> usize {
    cmsg_align(size_of::<CmsgHdr>()) + cmsg_align(data_len)
}

/// Send bytes plus optional `SCM_RIGHTS` file descriptors in a single `sendmsg(2)` call.
pub fn sendmsg_with_fds(fd: RawFd, data: &[u8], fds: &[RawFd]) -> Result<usize, c_int> {
    if fds.len() > MAX_SCM_FDS {
        return Err(EINVAL);
    }
    let mut iov = IoVec {
        iov_base: if data.is_empty() { ptr::null_mut() } else { data.as_ptr() as *mut c_void },
        iov_len: data.len(),
    };
    const CBUF_WORDS: usize = (cmsg_space(size_of::<c_int>() * MAX_SCM_FDS) + size_of::<usize>() - 1) / size_of::<usize>();
    let mut cbuf = [0usize; CBUF_WORDS];

    let mut msg: MsgHdr = unsafe { zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;

    if !fds.is_empty() {
        let fd_bytes = size_of::<c_int>() * fds.len();
        let space = cmsg_space(fd_bytes);
        let clen = cmsg_len(fd_bytes);
        msg.msg_control = cbuf.as_mut_ptr() as *mut c_void;
        #[cfg(target_env = "musl")]
        {
            msg.msg_controllen = space as u32;
        }
        #[cfg(not(target_env = "musl"))]
        {
            msg.msg_controllen = space;
        }
        unsafe {
            let cm = cbuf.as_mut_ptr() as *mut CmsgHdr;
            (*cm).cmsg_level = SOL_SOCKET;
            (*cm).cmsg_type = SCM_RIGHTS;
            #[cfg(target_env = "musl")]
            {
                (*cm).cmsg_len = clen as u32;
                (*cm)._pad1 = 0;
            }
            #[cfg(not(target_env = "musl"))]
            {
                (*cm).cmsg_len = clen;
            }
            let data_ptr = (cbuf.as_mut_ptr() as *mut u8).add(cmsg_align(size_of::<CmsgHdr>()));
            ptr::copy_nonoverlapping(fds.as_ptr() as *const u8, data_ptr, fd_bytes);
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
    const CBUF_WORDS: usize = (cmsg_space(size_of::<c_int>() * MAX_SCM_FDS) + size_of::<usize>() - 1) / size_of::<usize>();
    let mut cbuf = [0usize; CBUF_WORDS];
    let cbuf_bytes = CBUF_WORDS * size_of::<usize>();

    let mut msg: MsgHdr = unsafe { zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf.as_mut_ptr() as *mut c_void;
    #[cfg(target_env = "musl")]
    {
        msg.msg_controllen = cbuf_bytes as u32;
    }
    #[cfg(not(target_env = "musl"))]
    {
        msg.msg_controllen = cbuf_bytes;
    }

    let n = unsafe { recvmsg(fd, &mut msg, MSG_CMSG_CLOEXEC) };
    if n < 0 {
        return Err(last_errno());
    }

    let mut fds = Vec::new();
    let total_ctrl = (msg.msg_controllen as usize).min(cbuf_bytes);
    let base = cbuf.as_ptr() as *const u8;
    let hdr_aligned = cmsg_align(size_of::<CmsgHdr>());
    let mut off = 0usize;

    while off + size_of::<CmsgHdr>() <= total_ctrl {
        let cm = unsafe { ptr::read_unaligned(base.add(off) as *const CmsgHdr) };
        let clen = cm.cmsg_len as usize;
        if clen < hdr_aligned || clen > total_ctrl - off {
            break;
        }
        if cm.cmsg_level == SOL_SOCKET && cm.cmsg_type == SCM_RIGHTS {
            let payload_len = clen - hdr_aligned;
            let nfds = payload_len / size_of::<c_int>();
            let dptr = unsafe { base.add(off + hdr_aligned) };
            for i in 0..nfds {
                let rfd = unsafe { ptr::read_unaligned(dptr.add(i * size_of::<c_int>()) as *const c_int) };
                if rfd >= 0 {
                    let owned = unsafe { OwnedFd::from_raw_fd(rfd) };
                    if fds.len() < MAX_SCM_FDS {
                        fds.push(owned);
                    }
                    // else dropped -> closed automatically
                }
            }
        }
        let step = cmsg_align(clen);
        if step == 0 {
            break;
        }
        off += step;
    }

    let ctrunc = (msg.msg_flags & MSG_CTRUNC) != 0;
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

pub fn get_if_flags(sock_fd: RawFd, name: &str) -> Result<i16, c_int> {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() >= 16 || bytes.contains(&0) {
        return Err(EINVAL);
    }
    let mut ifr: IfReq = unsafe { zeroed() };
    ifr.ifr_name[..bytes.len()].copy_from_slice(bytes);
    if unsafe { ioctl(sock_fd, SIOCGIFFLAGS, &mut ifr as *mut IfReq) } < 0 {
        Err(last_errno())
    } else {
        Ok(ifr.ifr_flags)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abi_struct_sizes() {
        assert_eq!(size_of::<MsgHdr>(), 56);
        assert_eq!(size_of::<CmsgHdr>(), 16);
        assert_eq!(size_of::<SockaddrVm>(), 16);
        assert_eq!(size_of::<SockaddrIn>(), 16);
        assert_eq!(size_of::<SockaddrUn>(), 110);
        assert_eq!(size_of::<SockaddrStorage>(), 128);
        assert_eq!(size_of::<Ucred>(), 12);
        assert_eq!(size_of::<IpMreq>(), 8);
        assert_eq!(size_of::<IpMreqn>(), 12);
        assert_eq!(size_of::<IfReq>(), 40);
        assert_eq!(size_of::<SigAction>(), 152);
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
