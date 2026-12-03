//! Extended Linux/musl syscall wrappers shared by `kikko-sys-cli` and `kikko-vm-cli`:
//! `statfs`/`statvfs`, `mount`, `statx`, `getdents64`, `inotify`, `termios`/`TIOCGWINSZ`,
//! `sysinfo`, `clock_gettime`, `sigprocmask`, `AF_NETLINK`, and root-verified file I/O.

use std::ffi::{CStr, CString, c_char, c_int, c_long, c_uint, c_ulong, c_void};
use std::fs::{self, File};
use std::io::Read;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::Path;
use std::ptr;
use std::time::{Duration, Instant};

use crate::{
    self as sys, EAGAIN, EINPROGRESS, EINTR, EINVAL, ETIMEDOUT, EWOULDBLOCK, F_GETFL, F_SETFL,
    O_CLOEXEC, O_NONBLOCK, O_RDONLY, POLLIN, POLLOUT, PollFd, SO_ERROR, SOL_SOCKET, SOCK_CLOEXEC,
    SOCK_NONBLOCK, SOCK_STREAM, STDIN_FILENO, SockaddrUn, SockaddrVm,
};

// =============================================================================
// Extended Linux Constants
// =============================================================================

#[cfg(target_arch = "aarch64")]
pub const O_DIRECTORY: c_int = 0x4000;
#[cfg(target_arch = "x86_64")]
pub const O_DIRECTORY: c_int = 0x10000;

pub const O_PATH: c_int = 0x200000;

pub const AT_SYMLINK_NOFOLLOW: c_int = 0x100;
pub const AT_REMOVEDIR: c_int = 0x200;

pub const W_OK: c_int = 2;
pub const X_OK: c_int = 1;

pub const EPERM: c_int = 1;
pub const ENOENT: c_int = 2;
pub const EIO: c_int = 5;
pub const ECHILD: c_int = 10;
pub const EEXIST: c_int = 17;
pub const EXDEV: c_int = 18;
pub const ENOTDIR: c_int = 20;
pub const ENOTTY: c_int = 25;
pub const ENAMETOOLONG: c_int = 36;
pub const ELOOP: c_int = 40;
pub const EPROTO: c_int = 71;
pub const EOPNOTSUPP: c_int = 95;

pub const SIGQUIT: c_int = 3;
pub const SIG_BLOCK: c_int = 0;
pub const SIG_SETMASK: c_int = 2;

pub const _SC_NPROCESSORS_ONLN: c_int = 84;
pub const CLOCK_MONOTONIC: c_int = 1;
pub const CLOCK_BOOTTIME: c_int = 7;

pub const AF_NETLINK: c_int = 16;
pub const SOCK_RAW: c_int = 3;
pub const NETLINK_NETFILTER: c_int = 12;
pub const MSG_TRUNC: c_int = 0x20;

pub const SEEK_DATA: c_int = 3;
pub const SEEK_HOLE: c_int = 4;

pub const MS_RDONLY: c_ulong = 1;
pub const MS_NOSUID: c_ulong = 2;
pub const MS_NODEV: c_ulong = 4;
pub const MS_NOEXEC: c_ulong = 8;
pub const MS_REMOUNT: c_ulong = 32;
pub const MS_NOATIME: c_ulong = 1024;
pub const MS_NODIRATIME: c_ulong = 2048;
pub const MS_BIND: c_ulong = 4096;
pub const MS_RELATIME: c_ulong = 1 << 21;

pub const ST_RDONLY: c_ulong = 1;
pub const ST_NOSUID: c_ulong = 2;
pub const ST_NODEV: c_ulong = 4;
pub const ST_NOEXEC: c_ulong = 8;
pub const ST_NOATIME: c_ulong = 1024;
pub const ST_NODIRATIME: c_ulong = 2048;
pub const ST_RELATIME: c_ulong = 4096;

#[cfg(target_env = "musl")]
pub type IoctlReq = c_int;
#[cfg(not(target_env = "musl"))]
pub type IoctlReq = c_ulong;

pub const BLKSSZGET: IoctlReq = 0x1268 as IoctlReq;
pub const BLKPBSZGET: IoctlReq = 0x127b as IoctlReq;
pub const BLKALIGNOFF: IoctlReq = 0x127a as IoctlReq;
pub const BLKIOOPT: IoctlReq = 0x1279 as IoctlReq;
pub const FICLONE: IoctlReq = 0x4004_9409u32 as IoctlReq;
pub const TIOCGWINSZ: IoctlReq = 0x5413 as IoctlReq;
pub const TIOCSWINSZ: IoctlReq = 0x5414 as IoctlReq;

pub const IN_ATTRIB: u32 = 0x0000_0004;
pub const IN_MOVED_TO: u32 = 0x0000_0080;
pub const IN_CREATE: u32 = 0x0000_0100;
pub const IN_DELETE_SELF: u32 = 0x0000_0400;
pub const IN_MOVE_SELF: u32 = 0x0000_0800;
pub const IN_IGNORED: u32 = 0x0000_8000;
pub const IN_NONBLOCK: c_int = 0x800;
pub const IN_CLOEXEC: c_int = 0x80000;

pub const TCSANOW: c_int = 0;
pub const ECHO: u32 = 0x8;

pub const STATX_BASIC_STATS: u32 = 0x07ff;

#[cfg(target_arch = "x86_64")]
const SYS_GETDENTS64: c_long = 217;
#[cfg(target_arch = "aarch64")]
const SYS_GETDENTS64: c_long = 61;

#[cfg(target_arch = "x86_64")]
const SYS_STATX: c_long = 332;
#[cfg(target_arch = "aarch64")]
const SYS_STATX: c_long = 291;

// =============================================================================
// C ABI Structs (verified across x86_64/aarch64 and glibc/musl)
// =============================================================================

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct SockaddrNl {
    pub nl_family: u16,
    pub nl_pad: u16,
    pub nl_pid: u32,
    pub nl_groups: u32,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct StatFs {
    pub f_type: c_long,
    pub f_bsize: c_long,
    pub f_blocks: u64,
    pub f_bfree: u64,
    pub f_bavail: u64,
    pub f_files: u64,
    pub f_ffree: u64,
    pub f_fsid: [c_int; 2],
    pub f_namelen: c_long,
    pub f_frsize: c_long,
    pub f_flags: c_long,
    pub f_spare: [c_long; 4],
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct StatVfs {
    pub f_bsize: c_ulong,
    pub f_frsize: c_ulong,
    pub f_blocks: u64,
    pub f_bfree: u64,
    pub f_bavail: u64,
    pub f_files: u64,
    pub f_ffree: u64,
    pub f_favail: u64,
    pub f_fsid: c_ulong,
    pub f_flag: c_ulong,
    pub f_namemax: c_ulong,
    pub __f_spare: [c_int; 6],
}

/// Padded `struct sysinfo` safely accommodating both glibc (112 B) and musl (368 B).
#[repr(C)]
#[derive(Copy, Clone)]
pub struct SysInfoRaw {
    pub uptime: c_long,
    pub loads: [c_ulong; 3],
    pub totalram: c_ulong,
    pub freeram: c_ulong,
    pub sharedram: c_ulong,
    pub bufferram: c_ulong,
    pub totalswap: c_ulong,
    pub freeswap: c_ulong,
    pub procs: u16,
    pub pad: u16,
    pub _pad2: u32,
    pub totalhigh: c_ulong,
    pub freehigh: c_ulong,
    pub mem_unit: c_uint,
    pub _reserved: [u8; 300],
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct TimeSpec {
    pub tv_sec: i64,
    pub tv_nsec: i64,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct SigSet {
    pub bits: [u64; 16],
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct WinSize {
    pub ws_row: u16,
    pub ws_col: u16,
    pub ws_xpixel: u16,
    pub ws_ypixel: u16,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct Termios {
    pub c_iflag: u32,
    pub c_oflag: u32,
    pub c_cflag: u32,
    pub c_lflag: u32,
    pub c_line: u8,
    pub c_cc: [u8; 32],
    pub _pad: [u8; 3],
    pub c_ispeed: u32,
    pub c_ospeed: u32,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct StatxTimestamp {
    pub tv_sec: i64,
    pub tv_nsec: u32,
    pub __reserved: i32,
}

/// Architecture-independent kernel `struct statx` (256 bytes on all 64-bit Linux).
#[repr(C)]
#[derive(Copy, Clone)]
pub struct Statx {
    pub stx_mask: u32,
    pub stx_blksize: u32,
    pub stx_attributes: u64,
    pub stx_nlink: u32,
    pub stx_uid: u32,
    pub stx_gid: u32,
    pub stx_mode: u16,
    pub __spare0: [u16; 1],
    pub stx_ino: u64,
    pub stx_size: u64,
    pub stx_blocks: u64,
    pub stx_attributes_mask: u64,
    pub stx_atime: StatxTimestamp,
    pub stx_btime: StatxTimestamp,
    pub stx_ctime: StatxTimestamp,
    pub stx_mtime: StatxTimestamp,
    pub stx_rdev_major: u32,
    pub stx_rdev_minor: u32,
    pub stx_dev_major: u32,
    pub stx_dev_minor: u32,
    pub stx_mnt_id: u64,
    pub stx_dio_mem_align: u32,
    pub stx_dio_offset_align: u32,
    pub __spare3: [u64; 12],
}

impl Statx {
    #[inline]
    pub fn dev_id(&self) -> (u32, u32) {
        (self.stx_dev_major, self.stx_dev_minor)
    }

    #[inline]
    pub fn file_type_bits(&self) -> u16 {
        self.stx_mode & 0o170000
    }

    #[inline]
    pub fn is_dir(&self) -> bool {
        self.file_type_bits() == 0o040000
    }

    #[inline]
    pub fn is_reg(&self) -> bool {
        self.file_type_bits() == 0o100000
    }

    #[inline]
    pub fn is_symlink(&self) -> bool {
        self.file_type_bits() == 0o120000
    }

    #[inline]
    pub fn is_socket(&self) -> bool {
        self.file_type_bits() == 0o140000
    }
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct InotifyEventHdr {
    pub wd: c_int,
    pub mask: u32,
    pub cookie: u32,
    pub len: u32,
}

// =============================================================================
// Raw libc FFI
// =============================================================================

extern "C" {
    pub fn geteuid() -> u32;
    pub fn getegid() -> u32;
    pub fn access(pathname: *const c_char, mode: c_int) -> c_int;
    pub fn statfs(path: *const c_char, buf: *mut StatFs) -> c_int;
    pub fn statvfs(path: *const c_char, buf: *mut StatVfs) -> c_int;
    pub fn mount(
        source: *const c_char,
        target: *const c_char,
        filesystemtype: *const c_char,
        mountflags: c_ulong,
        data: *const c_void,
    ) -> c_int;
    pub fn sysinfo(info: *mut SysInfoRaw) -> c_int;
    pub fn clock_gettime(clk_id: c_int, tp: *mut TimeSpec) -> c_int;
    pub fn sigprocmask(how: c_int, set: *const SigSet, oldset: *mut SigSet) -> c_int;
    pub fn pread(fd: c_int, buf: *mut c_void, count: usize, offset: i64) -> isize;
    pub fn pwrite(fd: c_int, buf: *const c_void, count: usize, offset: i64) -> isize;
    pub fn lseek(fd: c_int, offset: i64, whence: c_int) -> i64;
    pub fn ftruncate(fd: c_int, length: i64) -> c_int;
    pub fn fdatasync(fd: c_int) -> c_int;
    pub fn fsync(fd: c_int) -> c_int;
    pub fn openat(dirfd: c_int, pathname: *const c_char, flags: c_int, ...) -> c_int;
    pub fn mkdirat(dirfd: c_int, pathname: *const c_char, mode: u32) -> c_int;
    pub fn unlinkat(dirfd: c_int, pathname: *const c_char, flags: c_int) -> c_int;
    pub fn renameat(
        olddirfd: c_int,
        oldpath: *const c_char,
        newdirfd: c_int,
        newpath: *const c_char,
    ) -> c_int;
    pub fn readlinkat(dirfd: c_int, pathname: *const c_char, buf: *mut c_char, bufsiz: usize) -> isize;
    pub fn symlinkat(target: *const c_char, newdirfd: c_int, linkpath: *const c_char) -> c_int;
    pub fn fchown(fd: c_int, owner: u32, group: u32) -> c_int;
    pub fn fchownat(
        dirfd: c_int,
        pathname: *const c_char,
        owner: u32,
        group: u32,
        flags: c_int,
    ) -> c_int;
    pub fn mkfifo(pathname: *const c_char, mode: u32) -> c_int;
    pub fn inotify_init1(flags: c_int) -> c_int;
    pub fn inotify_add_watch(fd: c_int, pathname: *const c_char, mask: u32) -> c_int;
    pub fn isatty(fd: c_int) -> c_int;
    pub fn tcgetattr(fd: c_int, termios_p: *mut Termios) -> c_int;
    pub fn tcsetattr(fd: c_int, optional_actions: c_int, termios_p: *const Termios) -> c_int;
    pub fn cfmakeraw(termios_p: *mut Termios);
    pub fn execv(path: *const c_char, argv: *const *const c_char) -> c_int;
    pub fn syscall(num: c_long, ...) -> c_long;
    pub fn time(tloc: *mut i64) -> i64;
    pub fn localtime_r(timep: *const i64, result: *mut c_void) -> *mut c_void;
    pub fn gmtime_r(timep: *const i64, result: *mut c_void) -> *mut c_void;
    pub fn strftime(s: *mut c_char, max: usize, format: *const c_char, tm: *const c_void) -> usize;
}

// =============================================================================
// High-Level Safe Helpers
// =============================================================================

pub fn current_euid() -> u32 {
    unsafe { geteuid() }
}

pub fn current_egid() -> u32 {
    unsafe { getegid() }
}

/// Resolve current effective username by parsing `/etc/passwd`, falling back to decimal UID.
pub fn current_username() -> String {
    let uid = current_euid();
    let uid_str = uid.to_string();
    if let Ok(content) = fs::read_to_string("/etc/passwd") {
        for line in content.lines() {
            let mut parts = line.split(':');
            let Some(name) = parts.next() else { continue };
            let _pw = parts.next();
            let Some(u) = parts.next() else { continue };
            if u == uid_str && !name.is_empty() {
                return name.to_string();
            }
        }
    }
    uid_str
}

pub fn nproc() -> u64 {
    let n = unsafe { sys::sysconf(_SC_NPROCESSORS_ONLN) };
    if n > 0 { n as u64 } else { 1 }
}

pub fn sysinfo_mem_kib() -> Option<u64> {
    let mut si: SysInfoRaw = unsafe { zeroed() };
    if unsafe { sysinfo(&mut si) } == 0 {
        let unit = if si.mem_unit > 0 { si.mem_unit as u64 } else { 1 };
        let total = si.totalram as u64;
        let kib = (total / 1024).saturating_mul(unit)
            .saturating_add(((total % 1024).saturating_mul(unit)) / 1024);
        if kib > 0 {
            return Some(kib);
        }
    }
    // Fallback to /proc/meminfo
    if let Ok(raw) = fs::read_to_string("/proc/meminfo") {
        for line in raw.lines() {
            if let Some(rest) = line.strip_prefix("MemTotal:") {
                if let Some(tok) = rest.split_whitespace().next() {
                    if let Ok(v) = tok.parse::<u64>() {
                        if v > 0 {
                            return Some(v);
                        }
                    }
                }
            }
        }
    }
    None
}

pub fn monotonic_ms() -> u64 {
    let mut ts: TimeSpec = unsafe { zeroed() };
    if unsafe { clock_gettime(CLOCK_MONOTONIC, &mut ts) } == 0 && ts.tv_sec >= 0 {
        (ts.tv_sec as u64)
            .saturating_mul(1000)
            .saturating_add((ts.tv_nsec.max(0) as u64) / 1_000_000)
    } else {
        0
    }
}

/// Suspend-aware monotonic clock (`CLOCK_BOOTTIME`): keeps advancing across S3/s2idle
/// sleep so timed security airlocks never remain open after a long laptop suspend.
pub fn boottime_ms() -> u64 {
    let mut ts: TimeSpec = unsafe { zeroed() };
    if unsafe { clock_gettime(CLOCK_BOOTTIME, &mut ts) } == 0 && ts.tv_sec >= 0 {
        (ts.tv_sec as u64)
            .saturating_mul(1000)
            .saturating_add((ts.tv_nsec.max(0) as u64) / 1_000_000)
    } else {
        monotonic_ms()
    }
}

pub fn format_timestamp_compact(utc: bool) -> String {
    let now = unsafe { time(ptr::null_mut()) };
    // 8-byte aligned 128-byte buffer satisfying `struct tm` alignment on 64-bit musl & glibc.
    let mut tm_buf = [0u64; 16];
    let p = if utc {
        unsafe { gmtime_r(&now, tm_buf.as_mut_ptr() as *mut c_void) }
    } else {
        unsafe { localtime_r(&now, tm_buf.as_mut_ptr() as *mut c_void) }
    };
    if p.is_null() {
        return "19700101-000000".to_string();
    }
    let mut out = [0u8; 32];
    let n = unsafe {
        strftime(
            out.as_mut_ptr() as *mut c_char,
            out.len(),
            b"%Y%m%d-%H%M%S\0".as_ptr() as *const c_char,
            p,
        )
    };
    if n == 0 || n >= out.len() {
        return "19700101-000000".to_string();
    }
    String::from_utf8_lossy(&out[..n]).to_string()
}

pub fn is_tty(fd: RawFd) -> bool {
    unsafe { isatty(fd) == 1 }
}

pub fn tty_size() -> Option<(u16, u16)> {
    let mut ws: WinSize = unsafe { zeroed() };
    if unsafe { sys::ioctl(STDIN_FILENO, TIOCGWINSZ, &mut ws as *mut WinSize) } == 0
        && ws.ws_row > 0
        && ws.ws_col > 0
    {
        Some((ws.ws_row, ws.ws_col))
    } else {
        None
    }
}

pub fn statfs_bsize(path: &Path) -> Option<u64> {
    let cpath = sys::path_to_cstring(path)?;
    let mut sfs: StatFs = unsafe { zeroed() };
    loop {
        if unsafe { statfs(cpath.as_ptr(), &mut sfs) } == 0 {
            return if sfs.f_bsize > 0 { Some(sfs.f_bsize as u64) } else { None };
        }
        if sys::last_errno() != EINTR {
            return None;
        }
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct MountFlags {
    pub readonly: bool,
    pub nosuid: bool,
    pub nodev: bool,
    pub noexec: bool,
    pub noatime: bool,
    pub nodiratime: bool,
    pub relatime: bool,
}

pub fn mount_flags(path: &Path) -> Option<MountFlags> {
    let cpath = sys::path_to_cstring(path)?;
    let mut svfs: StatVfs = unsafe { zeroed() };
    loop {
        if unsafe { statvfs(cpath.as_ptr(), &mut svfs) } == 0 {
            let f = svfs.f_flag;
            return Some(MountFlags {
                readonly: (f & ST_RDONLY) != 0,
                nosuid: (f & ST_NOSUID) != 0,
                nodev: (f & ST_NODEV) != 0,
                noexec: (f & ST_NOEXEC) != 0,
                noatime: (f & ST_NOATIME) != 0,
                nodiratime: (f & ST_NODIRATIME) != 0,
                relatime: (f & ST_RELATIME) != 0,
            });
        }
        if sys::last_errno() != EINTR {
            return None;
        }
    }
}

pub fn statx_at(dirfd: RawFd, name: &CStr, flags: c_int) -> Result<Statx, c_int> {
    let mut stx: Statx = unsafe { zeroed() };
    let rc = unsafe {
        syscall(
            SYS_STATX,
            dirfd as c_long,
            name.as_ptr() as c_long,
            flags as c_long,
            STATX_BASIC_STATS as c_long,
            &mut stx as *mut Statx as c_long,
        )
    };
    if rc < 0 {
        Err(sys::last_errno())
    } else {
        Ok(stx)
    }
}

pub fn statx_fd(fd: RawFd) -> Result<Statx, c_int> {
    const AT_EMPTY_PATH: c_int = 0x1000;
    let empty = unsafe { CStr::from_bytes_with_nul_unchecked(b"\0") };
    statx_at(fd, empty, AT_EMPTY_PATH)
}

/// Enumerate raw NUL-free directory entry names (excluding `.` and `..`) directly from an open
/// directory FD using kernel `SYS_getdents64` (preserving arbitrary non-UTF-8 Linux filenames).
pub fn read_dir_fd_names(dirfd: RawFd) -> Result<Vec<CString>, c_int> {
    let _ = unsafe { lseek(dirfd, 0, 0) };
    let mut buf = [0u8; 8192];
    let mut names = Vec::new();
    loop {
        let n = unsafe {
            syscall(
                SYS_GETDENTS64,
                dirfd as c_long,
                buf.as_mut_ptr() as c_long,
                buf.len() as c_long,
            )
        };
        if n < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            return Err(err);
        }
        if n == 0 {
            break;
        }
        let n = n as usize;
        let mut off = 0usize;
        while off + 19 <= n {
            let reclen = u16::from_ne_bytes([buf[off + 16], buf[off + 17]]) as usize;
            if reclen < 19 || off + reclen > n {
                break;
            }
            let name_start = off + 19;
            let name_slice = &buf[name_start..off + reclen];
            let nul_pos = name_slice.iter().position(|&b| b == 0).unwrap_or(name_slice.len());
            let name_bytes = &name_slice[..nul_pos];
            if !name_bytes.is_empty() && name_bytes != b"." && name_bytes != b".." {
                if let Ok(cs) = CString::new(name_bytes) {
                    names.push(cs);
                }
            }
            off += reclen;
        }
    }
    Ok(names)
}

/// Verify `/etc` and `/etc/kikko` are root-owned and not group/world writable.
pub fn verify_etc_kikko_dir(dir: &Path) -> bool {
    let check_dir = |p: &Path| -> bool {
        match fs::metadata(p) {
            Ok(m) => m.is_dir() && m.uid() == 0 && (m.mode() & 0o022) == 0,
            Err(_) => false,
        }
    };
    check_dir(Path::new("/etc")) && check_dir(dir)
}

/// TOCTOU-free root-owned regular file reader (follows NixOS `/etc` symlinks, then checks `fstat`).
pub fn read_root_file_bytes(path: &Path, max_bytes: u64, require_gid0: bool) -> Option<Vec<u8>> {
    let fd = sys::open_fd(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK, 0).ok()?;
    let mut file = File::from(fd);
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file()
        || meta.uid() != 0
        || (require_gid0 && meta.gid() != 0)
        || (meta.mode() & 0o022) != 0
        || meta.len() == 0
        || meta.len() > max_bytes
    {
        return None;
    }
    let mut out = Vec::with_capacity((meta.len() as usize).min(65536));
    let mut chunk = [0u8; 8192];
    loop {
        match file.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if (out.len() + n) as u64 > max_bytes {
                    return None;
                }
                out.extend_from_slice(&chunk[..n]);
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    Some(out)
}

pub fn read_root_file_string(path: &Path, max_bytes: u64, require_gid0: bool) -> Option<String> {
    let bytes = read_root_file_bytes(path, max_bytes, require_gid0)?;
    String::from_utf8(bytes).ok()
}

/// Open a single path component relative to `dirfd` (rejects empty, `.`, `..`, `/`, or NUL).
pub fn openat_component(dirfd: RawFd, comp: &str, flags: c_int) -> Result<OwnedFd, c_int> {
    if comp.is_empty() || comp == "." || comp == ".." || comp.contains('/') || comp.contains('\0') {
        return Err(EINVAL);
    }
    let c = CString::new(comp).map_err(|_| EINVAL)?;
    loop {
        let fd = unsafe { openat(dirfd, c.as_ptr(), flags, 0 as c_uint) };
        if fd >= 0 {
            return Ok(unsafe { OwnedFd::from_raw_fd(fd) });
        }
        let err = sys::last_errno();
        if err == EINTR {
            continue;
        }
        return Err(err);
    }
}

fn read_bounded_from_owned_fd(fd: OwnedFd, max_bytes: usize) -> Option<Vec<u8>> {
    let cap = max_bytes.min(4 * 1024 * 1024);
    let mut file = File::from(fd);
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file() || meta.len() > cap as u64 {
        return None;
    }
    let mut out = Vec::with_capacity((meta.len() as usize).min(65536));
    let mut chunk = [0u8; 8192];
    loop {
        match file.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if out.len() + n > cap {
                    return None;
                }
                out.extend_from_slice(&chunk[..n]);
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    Some(out)
}

/// Read a bounded regular file strictly beneath `dirfd`, opening every intermediate
/// directory component with `O_DIRECTORY | O_NOFOLLOW` so symlinks can never escape.
pub fn read_bounded_file_at(
    dirfd: RawFd,
    rel_dirs: &[&str],
    file_name: &str,
    max_bytes: usize,
) -> Option<Vec<u8>> {
    let mut held: Option<OwnedFd> = None;
    for comp in rel_dirs {
        let cur = held.as_ref().map(|f| f.as_raw_fd()).unwrap_or(dirfd);
        let next = openat_component(cur, comp, O_RDONLY | O_DIRECTORY | sys::O_NOFOLLOW | O_CLOEXEC).ok()?;
        held = Some(next);
    }
    let parent = held.as_ref().map(|f| f.as_raw_fd()).unwrap_or(dirfd);
    let fd = openat_component(parent, file_name, O_RDONLY | sys::O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC).ok()?;
    read_bounded_from_owned_fd(fd, max_bytes)
}

/// Symlink-safe bounded regular file reader (used for VM-owned `booted.json`).
pub fn read_bounded_file(path: &Path, max_bytes: usize, nofollow: bool) -> Option<Vec<u8>> {
    let mut flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK;
    if nofollow {
        flags |= sys::O_NOFOLLOW;
    }
    let fd = sys::open_fd(path, flags, 0).ok()?;
    read_bounded_from_owned_fd(fd, max_bytes)
}

pub fn set_blocking(fd: RawFd) -> Result<(), c_int> {
    let fl = unsafe { sys::fcntl(fd, F_GETFL, 0 as c_ulong) };
    if fl < 0 {
        return Err(sys::last_errno());
    }
    if (fl & O_NONBLOCK) != 0 && unsafe { sys::fcntl(fd, F_SETFL, (fl & !O_NONBLOCK) as c_ulong) } < 0 {
        return Err(sys::last_errno());
    }
    Ok(())
}

/// Connect to an `AF_UNIX` socket of `sock_type` (`SOCK_STREAM` or `SOCK_SEQPACKET`)
/// with monotonic timeout and `EAGAIN` backlog retry, restoring blocking mode on success.
pub fn connect_unix_type_timeout(path: &str, sock_type: c_int, timeout_ms: i32) -> Result<OwnedFd, c_int> {
    let addr = sys::make_sockaddr_un(path)?;
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    loop {
        let raw = unsafe { sys::socket(sys::AF_UNIX, sock_type | SOCK_NONBLOCK | SOCK_CLOEXEC, 0) };
        if raw < 0 {
            return Err(sys::last_errno());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        let rc = loop {
            let r = unsafe {
                sys::connect(
                    fd.as_raw_fd(),
                    &addr as *const SockaddrUn as *const c_void,
                    size_of::<SockaddrUn>() as u32,
                )
            };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if rc == 0 {
            set_blocking(fd.as_raw_fd())?;
            return Ok(fd);
        }
        let err = sys::last_errno();
        if err == EAGAIN {
            if Instant::now() >= deadline {
                return Err(ETIMEDOUT);
            }
            std::thread::sleep(Duration::from_millis(10));
            continue;
        }
        if err == EINPROGRESS {
            let now = Instant::now();
            if now >= deadline {
                return Err(ETIMEDOUT);
            }
            let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
            let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 };
            let pr = loop {
                pfd.revents = 0;
                let r = unsafe { sys::poll(&mut pfd, 1, rem) };
                if r < 0 && sys::last_errno() == EINTR {
                    continue;
                }
                break r;
            };
            if pr <= 0 {
                return Err(if pr == 0 { ETIMEDOUT } else { sys::last_errno() });
            }
            let mut so_err: c_int = 0;
            let mut so_len = size_of::<c_int>() as u32;
            if unsafe {
                sys::getsockopt(
                    fd.as_raw_fd(),
                    SOL_SOCKET,
                    SO_ERROR,
                    &mut so_err as *mut c_int as *mut c_void,
                    &mut so_len,
                )
            } < 0
            {
                return Err(sys::last_errno());
            }
            if so_err != 0 {
                return Err(so_err);
            }
            set_blocking(fd.as_raw_fd())?;
            return Ok(fd);
        }
        return Err(err);
    }
}

/// Connect to an `AF_UNIX` stream socket with monotonic timeout and `EAGAIN` backlog retry.
pub fn connect_unix_timeout(path: &str, timeout_ms: i32) -> Result<OwnedFd, c_int> {
    connect_unix_type_timeout(path, SOCK_STREAM, timeout_ms)
}

/// Connect to `AF_VSOCK` with timeout and restore blocking mode on success.
pub fn vsock_connect_blocking(cid: u32, port: u32, timeout_ms: i32) -> Result<OwnedFd, c_int> {
    let fd = sys::vsock_connect(cid, port, timeout_ms)?;
    set_blocking(fd.as_raw_fd())?;
    Ok(fd)
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum WaitPathKind {
    Socket,
    Directory,
    WritableDir,
    File,
}

fn check_wait_path(path: &Path, kind: WaitPathKind, old_dev_ino: Option<(u64, u64)>) -> bool {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if let Some((od, oi)) = old_dev_ino {
        if meta.dev() == od && meta.ino() == oi {
            return false;
        }
    }
    match kind {
        WaitPathKind::Socket => meta.file_type().is_socket(),
        WaitPathKind::Directory => meta.file_type().is_dir(),
        WaitPathKind::WritableDir => {
            if !meta.file_type().is_dir() {
                return false;
            }
            let Some(cpath) = sys::path_to_cstring(path) else {
                return false;
            };
            unsafe { access(cpath.as_ptr(), W_OK | X_OK) == 0 }
        }
        WaitPathKind::File => meta.file_type().is_file(),
    }
}

/// Race-free `inotify(7)` + `poll(2)` path waiter (eliminating sleep polling).
pub fn wait_path_inotify(
    path: &Path,
    kind: WaitPathKind,
    timeout_ms: i32,
    old_dev_ino: Option<(u64, u64)>,
) -> bool {
    if check_wait_path(path, kind, old_dev_ino) {
        return true;
    }
    if timeout_ms <= 0 {
        return false;
    }

    let deadline = Instant::now() + Duration::from_millis(timeout_ms as u64);
    let raw_ifd = unsafe { inotify_init1(IN_NONBLOCK | IN_CLOEXEC) };
    let _ifd = if raw_ifd >= 0 {
        Some(unsafe { OwnedFd::from_raw_fd(raw_ifd) })
    } else {
        None
    };

    let parent = path.parent().unwrap_or_else(|| Path::new("/"));
    let c_parent = sys::path_to_cstring(parent);
    let c_path = sys::path_to_cstring(path);
    let parent_mask = IN_CREATE | IN_MOVED_TO | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF;
    let self_mask = IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF;

    let mut wd: c_int = -1;
    let mut self_wd: c_int = -1;
    if raw_ifd >= 0 {
        if let Some(ref cp) = c_parent {
            wd = unsafe { inotify_add_watch(raw_ifd, cp.as_ptr(), parent_mask) };
        }
        if kind == WaitPathKind::WritableDir {
            if let Some(ref cp) = c_path {
                self_wd = unsafe { inotify_add_watch(raw_ifd, cp.as_ptr(), self_mask) };
            }
        }
    }

    // Immediate re-check after arming watches to close the setup race window.
    if check_wait_path(path, kind, old_dev_ino) {
        return true;
    }

    let mut evbuf = [0u8; 4096];
    loop {
        let now = Instant::now();
        if now >= deadline {
            return check_wait_path(path, kind, old_dev_ino);
        }
        let rem_ms = deadline.duration_since(now).as_millis().min(250).max(1) as c_int;

        if raw_ifd >= 0 && (wd >= 0 || self_wd >= 0) {
            let mut pfd = PollFd { fd: raw_ifd, events: POLLIN, revents: 0 };
            let pr = unsafe { sys::poll(&mut pfd, 1, rem_ms) };
            if pr > 0 {
                loop {
                    let n = unsafe { sys::read(raw_ifd, evbuf.as_mut_ptr() as *mut c_void, evbuf.len()) };
                    if n <= 0 {
                        let e = sys::last_errno();
                        if n < 0 && e == EINTR {
                            continue;
                        }
                        if n < 0 && (e == EAGAIN || e == EWOULDBLOCK) {
                            break;
                        }
                        break;
                    }
                    let n = n as usize;
                    let mut off = 0usize;
                    while off + size_of::<InotifyEventHdr>() <= n {
                        let hdr = unsafe {
                            ptr::read_unaligned(evbuf.as_ptr().add(off) as *const InotifyEventHdr)
                        };
                        if (hdr.mask & (IN_DELETE_SELF | IN_MOVE_SELF | IN_IGNORED)) != 0 {
                            if hdr.wd == wd {
                                wd = -1;
                            }
                            if hdr.wd == self_wd {
                                self_wd = -1;
                            }
                        }
                        off += size_of::<InotifyEventHdr>() + hdr.len as usize;
                    }
                }
            }
            if wd < 0 {
                if let Some(ref cp) = c_parent {
                    wd = unsafe { inotify_add_watch(raw_ifd, cp.as_ptr(), parent_mask) };
                }
            }
            if kind == WaitPathKind::WritableDir && self_wd < 0 {
                if let Some(ref cp) = c_path {
                    self_wd = unsafe { inotify_add_watch(raw_ifd, cp.as_ptr(), self_mask) };
                }
            }
        } else {
            let nap = rem_ms.min(50).max(1) as u64;
            std::thread::sleep(Duration::from_millis(nap));
            if raw_ifd >= 0 {
                if let Some(ref cp) = c_parent {
                    wd = unsafe { inotify_add_watch(raw_ifd, cp.as_ptr(), parent_mask) };
                }
                if kind == WaitPathKind::WritableDir {
                    if let Some(ref cp) = c_path {
                        self_wd = unsafe { inotify_add_watch(raw_ifd, cp.as_ptr(), self_mask) };
                    }
                }
            }
        }

        if check_wait_path(path, kind, old_dev_ino) {
            return true;
        }
    }
}

/// Mask a set of signals and return the previous signal mask for restoration.
pub fn block_signals(sigs: &[c_int]) -> Result<SigSet, c_int> {
    let mut set: SigSet = unsafe { zeroed() };
    for &sig in sigs {
        if sig >= 1 && sig <= 64 {
            let bit = (sig - 1) as usize;
            set.bits[bit / 64] |= 1u64 << (bit % 64);
        }
    }
    let mut old: SigSet = unsafe { zeroed() };
    if unsafe { sigprocmask(SIG_BLOCK, &set, &mut old) } == 0 {
        Ok(old)
    } else {
        Err(sys::last_errno())
    }
}

pub fn restore_signals(old: &SigSet) {
    let _ = unsafe { sigprocmask(SIG_SETMASK, old, ptr::null_mut()) };
}

pub fn install_signal_handler_save(
    sig: c_int,
    handler: extern "C" fn(c_int),
    flags: c_int,
) -> Result<sys::SigAction, c_int> {
    let mut sa: sys::SigAction = unsafe { zeroed() };
    sa.sa_handler = handler as usize;
    sa.sa_flags = flags;
    let mut old: sys::SigAction = unsafe { zeroed() };
    if unsafe { sys::sigaction(sig, &sa, &mut old) } == 0 {
        Ok(old)
    } else {
        Err(sys::last_errno())
    }
}

pub fn restore_signal_handler(sig: c_int, old: &sys::SigAction) {
    let _ = unsafe { sys::sigaction(sig, old, ptr::null_mut()) };
}

/// Ensure a vsock peer sockaddr has valid AF_VSOCK family & length and extract `(cid, port)`.
pub fn extract_vsock_peer(ss: &sys::SockaddrStorage, len: u32) -> Option<(u32, u32)> {
    if (len as usize) < 12 || ss.ss_family as c_int != sys::AF_VSOCK {
        return None;
    }
    let mut svm: SockaddrVm = unsafe { zeroed() };
    let copy_len = (len as usize).min(size_of::<SockaddrVm>());
    unsafe {
        ptr::copy_nonoverlapping(
            ss as *const sys::SockaddrStorage as *const u8,
            &mut svm as *mut SockaddrVm as *mut u8,
            copy_len,
        );
    }
    Some((svm.svm_cid, svm.svm_port))
}

/// Apply env mutations (`Some(v)` = setenv, `None` = unsetenv) and optional umask, then `execv`.
pub fn execv_with_env(
    prog: &str,
    argv: &[String],
    env_changes: Option<&[(String, Option<String>)]>,
    new_umask: Option<u32>,
) -> c_int {
    let Ok(c_prog) = CString::new(prog) else { return EINVAL; };
    let Ok(c_argv): Result<Vec<CString>, _> = argv.iter().map(|s| CString::new(s.as_str())).collect() else {
        return EINVAL;
    };
    if let Some(m) = new_umask {
        unsafe { sys::umask(m & 0o777) };
    }
    if let Some(changes) = env_changes {
        for (k, v) in changes {
            if let Ok(ck) = CString::new(k.as_str()) {
                match v {
                    Some(val) => {
                        if let Ok(cv) = CString::new(val.as_str()) {
                            unsafe { sys::setenv(ck.as_ptr(), cv.as_ptr(), 1) };
                        }
                    }
                    None => {
                        unsafe { sys::unsetenv(ck.as_ptr()) };
                    }
                }
            }
        }
    }
    let mut ptrs: Vec<*const c_char> = Vec::with_capacity(c_argv.len() + 1);
    for a in &c_argv {
        ptrs.push(a.as_ptr());
    }
    ptrs.push(ptr::null());
    unsafe { execv(c_prog.as_ptr(), ptrs.as_ptr()) };
    sys::last_errno()
}

/// Stateful, streaming ANSI OSC 52 (`ESC ] 52 ; ... BEL/ST` and 8-bit C1 `0x9d 52 ; ...`)
/// stripper for untrusted Guest -> Host terminal/console output streams.
/// Prevents Guest VMs from silently injecting clipboard payloads into Host terminal emulators
/// while passing all other CSI/OSC terminal sequences (colors, titles, cursor) intact.
#[derive(Clone, Debug)]
pub struct Osc52Filter {
    state: u8,
    pending: [u8; 12],
    pending_len: usize,
    dropped_len: usize,
}

impl Default for Osc52Filter {
    fn default() -> Self {
        Self::new()
    }
}

impl Osc52Filter {
    const ST_NORMAL: u8 = 0;
    const ST_ESC: u8 = 1;
    const ST_OSC: u8 = 2;
    const ST_OSC5: u8 = 3;
    const ST_OSC52: u8 = 4;
    const ST_DROP: u8 = 5;
    const ST_DROP_ESC: u8 = 6;
    const MAX_DROP_BYTES: usize = 16 * 1024 * 1024;

    pub fn new() -> Self {
        Self { state: Self::ST_NORMAL, pending: [0u8; 12], pending_len: 0, dropped_len: 0 }
    }

    #[inline]
    fn flush_pending(&mut self, out: &mut Vec<u8>) {
        if self.pending_len > 0 {
            out.extend_from_slice(&self.pending[..self.pending_len]);
            self.pending_len = 0;
        }
    }

    #[inline]
    fn push_pending(&mut self, b: u8) {
        if self.pending_len < self.pending.len() {
            self.pending[self.pending_len] = b;
            self.pending_len += 1;
        }
    }

    #[inline]
    fn mismatch_byte(&mut self, b: u8, out: &mut Vec<u8>) {
        self.flush_pending(out);
        if b == 0x1b {
            self.pending[0] = b;
            self.pending_len = 1;
            self.state = Self::ST_ESC;
        } else if b == 0x9d {
            self.pending[0] = b;
            self.pending_len = 1;
            self.state = Self::ST_OSC;
        } else {
            out.push(b);
            self.state = Self::ST_NORMAL;
        }
    }

    pub fn filter(&mut self, input: &[u8], out: &mut Vec<u8>) {
        out.clear();
        for &b in input {
            match self.state {
                Self::ST_NORMAL => {
                    if b == 0x1b {
                        self.pending[0] = b;
                        self.pending_len = 1;
                        self.state = Self::ST_ESC;
                    } else if b == 0x9d {
                        self.pending[0] = b;
                        self.pending_len = 1;
                        self.state = Self::ST_OSC;
                    } else {
                        out.push(b);
                    }
                }
                Self::ST_ESC => {
                    if b == b']' {
                        self.push_pending(b);
                        self.state = Self::ST_OSC;
                    } else {
                        self.mismatch_byte(b, out);
                    }
                }
                Self::ST_OSC => {
                    if b == b'0' {
                        // Absorb arbitrary leading zeros (`ESC ] 000052 ; ...`) while
                        // preserving `ESC ] 0 ; title` in `pending`.
                        if self.pending_len < self.pending.len() - 3 {
                            self.push_pending(b);
                        }
                    } else if b == b'5' {
                        self.push_pending(b);
                        self.state = Self::ST_OSC5;
                    } else {
                        self.mismatch_byte(b, out);
                    }
                }
                Self::ST_OSC5 => {
                    if b == b'2' {
                        self.push_pending(b);
                        self.state = Self::ST_OSC52;
                    } else {
                        self.mismatch_byte(b, out);
                    }
                }
                Self::ST_OSC52 => {
                    if b == b';' {
                        self.pending_len = 0;
                        self.dropped_len = 0;
                        self.state = Self::ST_DROP;
                    } else {
                        self.mismatch_byte(b, out);
                    }
                }
                Self::ST_DROP => {
                    self.dropped_len = self.dropped_len.saturating_add(1);
                    if b == 0x07 || b == 0x9c || self.dropped_len >= Self::MAX_DROP_BYTES {
                        self.state = Self::ST_NORMAL;
                        self.dropped_len = 0;
                    } else if b == 0x1b {
                        self.state = Self::ST_DROP_ESC;
                    }
                }
                Self::ST_DROP_ESC => {
                    if b == b'\\' {
                        self.state = Self::ST_NORMAL;
                        self.dropped_len = 0;
                    } else if b == 0x07 || b == 0x9c {
                        self.state = Self::ST_NORMAL;
                        self.dropped_len = 0;
                    } else if b != 0x1b {
                        self.state = Self::ST_DROP;
                    }
                }
                _ => {
                    self.state = Self::ST_NORMAL;
                    self.pending_len = 0;
                }
            }
        }
    }
}

/// Send a systemd `sd_notify(3)` datagram (`READY=1`, `STOPPING=1`, etc.) to `NOTIFY_SOCKET`
/// (supports both filesystem paths like `/run/systemd/notify` and `@abstract` Linux Unix sockets).
/// Returns `Ok(false)` when `NOTIFY_SOCKET` is unset, `Ok(true)` when delivered.
pub fn sd_notify_to(sock_spec: &str, msg: &str) -> Result<bool, c_int> {
    if sock_spec.is_empty() || msg.is_empty() {
        return Ok(false);
    }
    let bytes = sock_spec.as_bytes();
    let is_abstract = bytes[0] == b'@';
    if (!is_abstract && bytes[0] != b'/') || bytes.len() >= 108 || bytes.contains(&0) {
        return Err(EINVAL);
    }
    let mut addr: sys::SockaddrUn = unsafe { zeroed() };
    addr.sun_family = sys::AF_UNIX as u16;
    addr.sun_path[..bytes.len()].copy_from_slice(bytes);
    if is_abstract {
        addr.sun_path[0] = 0;
    }
    let addrlen = (size_of::<u16>() + bytes.len() + if is_abstract { 0 } else { 1 }) as u32;
    let raw = unsafe { sys::socket(sys::AF_UNIX, sys::SOCK_DGRAM | sys::SOCK_CLOEXEC, 0) };
    if raw < 0 {
        return Err(sys::last_errno());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let sent = loop {
        let r = unsafe {
            sys::sendto(
                fd.as_raw_fd(),
                msg.as_ptr() as *const c_void,
                msg.len(),
                sys::MSG_NOSIGNAL,
                &addr as *const sys::SockaddrUn as *const c_void,
                addrlen,
            )
        };
        if r < 0 && sys::last_errno() == EINTR {
            continue;
        }
        break r;
    };
    if sent < 0 {
        Err(sys::last_errno())
    } else {
        Ok(true)
    }
}

pub fn sd_notify_ready() -> Result<bool, c_int> {
    let Ok(sock_spec) = std::env::var("NOTIFY_SOCKET") else {
        return Ok(false);
    };
    sd_notify_to(&sock_spec, "READY=1\n")
}

/// Set TTY dimensions (`TIOCSWINSZ`) on an open console/PTY descriptor.
pub fn set_tty_size(fd: RawFd, rows: u16, cols: u16) -> bool {
    let ws = WinSize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    unsafe { sys::ioctl(fd, TIOCSWINSZ, &ws as *const WinSize) == 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sd_notify_unix_dgram_roundtrip() {
        let sock_path = std::env::temp_dir().join(format!("kikko-sdn-{}.sock", unsafe { sys::getpid() }));
        let _ = fs::remove_file(&sock_path);
        let raw = unsafe { sys::socket(sys::AF_UNIX, sys::SOCK_DGRAM | sys::SOCK_CLOEXEC, 0) };
        assert!(raw >= 0);
        let srv = unsafe { OwnedFd::from_raw_fd(raw) };
        let path_str = sock_path.to_string_lossy().to_string();
        let addr = sys::make_sockaddr_un(&path_str).expect("sockaddr");
        let rc = unsafe {
            sys::bind(
                srv.as_raw_fd(),
                &addr as *const sys::SockaddrUn as *const c_void,
                size_of::<sys::SockaddrUn>() as u32,
            )
        };
        assert_eq!(rc, 0);
        assert_eq!(sd_notify_to(&path_str, "READY=1\n"), Ok(true));
        let mut buf = [0u8; 32];
        let n = unsafe { sys::recv(srv.as_raw_fd(), buf.as_mut_ptr() as *mut c_void, buf.len(), 0) };
        let _ = fs::remove_file(&sock_path);
        assert_eq!(n, 8);
        assert_eq!(&buf[..8], b"READY=1\n");
    }

    #[test]
    fn osc52_filter_strips_bel_st_and_split_chunks() {
        let mut f = Osc52Filter::new();
        let mut out = Vec::new();
        f.filter(b"hello \x1b]52;c;cHduZWQ=\x07world", &mut out);
        assert_eq!(out, b"hello world");

        // Split across chunk boundary with ST terminator
        let mut combined = Vec::new();
        f.filter(b"A\x1b]5", &mut out);
        combined.extend_from_slice(&out);
        f.filter(b"2;c;YWJj\x1b\\", &mut out);
        combined.extend_from_slice(&out);
        f.filter(b"B", &mut out);
        combined.extend_from_slice(&out);
        assert_eq!(combined, b"AB");

        // C1 8-bit OSC 52
        f.filter(b"X\x9d52;p;ZGF0YQ==\x9cY", &mut out);
        assert_eq!(out, b"XY");

        // Nested escape bypass attempts & leading-zero OSC 52 obfuscation
        f.filter(b"P\x1b]\x1b]52;c;cHduZWQ=\x07Q", &mut out);
        assert_eq!(out, b"P\x1b]Q");
        f.filter(b"R\x1b]5\x1b]52;c;cHduZWQ=\x07S", &mut out);
        assert_eq!(out, b"R\x1b]5S");
        f.filter(b"T\x1b]52\x1b]52;c;cHduZWQ=\x07U", &mut out);
        assert_eq!(out, b"T\x1b]52U");
        f.filter(b"V\x1b]00000000000052;c;cHduZWQ=\x07W", &mut out);
        assert_eq!(out, b"VW");

        // Normal CSI colors and OSC 0 window titles pass through intact
        let benign = b"\x1b[32mgreen\x1b[0m\x1b]0;my title\x07\x1b]53;other\x07";
        f.filter(benign, &mut out);
        assert_eq!(out, benign);
    }

    #[test]
    fn extended_abi_sizes() {
        assert_eq!(size_of::<SockaddrNl>(), 12);
        assert_eq!(size_of::<StatFs>(), 120);
        assert_eq!(size_of::<StatVfs>(), 112);
        assert_eq!(size_of::<Termios>(), 60);
        assert_eq!(size_of::<WinSize>(), 8);
        assert_eq!(size_of::<Statx>(), 256);
        assert_eq!(size_of::<SigSet>(), 128);
        assert!(size_of::<SysInfoRaw>() >= 368);
    }

    #[test]
    fn live_syscalls_work() {
        assert!(statfs_bsize(Path::new("/")).unwrap_or(0) > 0);
        assert!(mount_flags(Path::new("/")).is_some());
        assert!(nproc() >= 1);
        assert!(sysinfo_mem_kib().unwrap_or(0) > 0);
        assert!(!current_username().is_empty());
        assert_eq!(format_timestamp_compact(true).len(), 15);

        let dirfd = sys::open_fd(Path::new("/"), O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0).expect("open /");
        let stx = statx_fd(dirfd.as_raw_fd()).expect("statx /");
        assert!(stx.is_dir());
        let names = read_dir_fd_names(dirfd.as_raw_fd()).expect("getdents64 /");
        assert!(!names.is_empty());
    }
}
