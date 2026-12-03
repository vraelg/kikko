//! Kernel storage, subvolume/snapshot/rollback, QMP/Cloud-Hypervisor live checkpoint,
//! `/tmp` remount, block geometry, and signal-safe no-echo secret reader primitives.

use std::ffi::{CStr, CString, c_char, c_int, c_uint, c_ulong, c_void};
use std::fs;
use std::io;
use std::mem::zeroed;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::ptr;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicI32, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, AT_REMOVEDIR, AT_SYMLINK_NOFOLLOW, BLKALIGNOFF, BLKIOOPT, BLKPBSZGET, BLKSSZGET,
    EAGAIN, ECHO, EEXIST, EINTR, EINVAL, EIO, ELOOP, ENAMETOOLONG, ENOENT, ENOTDIR, ENOTTY, EOPNOTSUPP,
    EPROTO, EXDEV, EWOULDBLOCK, F_GETFL, F_SETFL, FICLONE, LOCK_EX, LOCK_UN, MS_BIND, MS_NOATIME,
    MS_NODEV, MS_NODIRATIME, MS_NOEXEC, MS_NOSUID, MS_RDONLY, MS_RELATIME, MS_REMOUNT,
    MSG_DONTWAIT, MSG_NOSIGNAL, O_CLOEXEC, O_CREAT, O_DIRECTORY, O_EXCL, O_NOFOLLOW, O_NONBLOCK,
    O_PATH, O_RDONLY, O_RDWR, O_WRONLY, POLLIN, POLLOUT, PollFd, SEEK_DATA, SEEK_HOLE, SIGHUP,
    SIGINT, SIGQUIT, SIGTERM, STDERR_FILENO, STDIN_FILENO, TCSANOW, Termios,
};

static BTRFS_BIN: OnceLock<String> = OnceLock::new();
static BCACHEFS_BIN: OnceLock<String> = OnceLock::new();

pub fn set_btrfs_bin(path: &str) {
    if !path.is_empty() {
        let _ = BTRFS_BIN.set(path.to_string());
    }
}

pub fn set_bcachefs_bin(path: &str) {
    if !path.is_empty() {
        let _ = BCACHEFS_BIN.set(path.to_string());
    }
}

fn btrfs_bin() -> String {
    if let Some(p) = BTRFS_BIN.get() {
        return p.clone();
    }
    if let Ok(p) = std::env::var("KIKKO_BTRFS_BIN") {
        if !p.is_empty() {
            return p;
        }
    }
    "btrfs".to_string()
}

fn bcachefs_bin() -> String {
    if let Some(p) = BCACHEFS_BIN.get() {
        return p.clone();
    }
    if let Ok(p) = std::env::var("KIKKO_BCACHEFS_BIN") {
        if !p.is_empty() {
            return p;
        }
    }
    "bcachefs".to_string()
}

fn build_subvol_create_args(
    src_path: Option<&str>,
    dst_path: &str,
    read_only: bool,
) -> Vec<String> {
    match src_path {
        Some(sp) => {
            let mut argv = vec!["subvolume".to_string(), "snapshot".to_string()];
            if read_only {
                argv.push("-r".to_string());
            }
            argv.push(sp.to_string());
            argv.push(dst_path.to_string());
            argv
        }
        None => vec![
            "subvolume".to_string(),
            "create".to_string(),
            dst_path.to_string(),
        ],
    }
}

fn build_subvol_delete_args(dst_path: &str) -> Vec<String> {
    vec![
        "subvolume".to_string(),
        "delete".to_string(),
        dst_path.to_string(),
    ]
}

pub fn build_lvm_thin_snap_create_args(vg: &str, lv: &str, snap_name: &str) -> Vec<String> {
    // Keep thin snapshots read-only (`-p r`) and activation-skipped (`-ky`) so duplicate
    // Ext4/XFS UUIDs never auto-activate at boot or race `/dev/disk/by-uuid/*`.
    // Recovery mount: `lvchange -ay -K <vg>/<snap>` + `mount -o ro,nouuid` (XFS).
    vec![
        "-s".to_string(),
        "-ky".to_string(),
        "-p".to_string(),
        "r".to_string(),
        "-n".to_string(),
        snap_name.to_string(),
        format!("{}/{}", vg, lv),
    ]
}

pub fn build_lvm_thin_snap_remove_args(vg: &str, snap_name: &str) -> Vec<String> {
    vec!["-f".to_string(), format!("{}/{}", vg, snap_name)]
}

pub fn classify_subvol_cli_errno(stderr: &str) -> c_int {
    let lower = stderr.to_ascii_lowercase();
    if lower.contains("not a btrfs")
        || lower.contains("not on a btrfs")
        || lower.contains("not on a bcachefs")
        || lower.contains("inappropriate ioctl")
        || lower.contains("operation not supported")
        || lower.contains("not supported")
        || lower.contains("invalid argument")
    {
        ENOTTY
    } else if lower.contains("file exists") || lower.contains("already exists") {
        EEXIST
    } else {
        EIO
    }
}

fn run_subvol_cli(label: &str, bin: &str, args: &[String]) -> Result<(), OpErr> {
    let out = Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| OpErr::new(e.raw_os_error().unwrap_or(EIO), format!("exec {}: {}", bin, e)))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let errno = classify_subvol_cli_errno(&stderr);
        let detail = if stderr.is_empty() {
            format!("exit status {}", out.status.code().unwrap_or(1))
        } else {
            stderr
        };
        return Err(OpErr::new(errno, format!("{} {}: {}", label, args.join(" "), detail)));
    }
    Ok(())
}

/// Best-effort Guest-side dirty page-cache flush over `AF_VSOCK` (`SYNC` RPC to
/// `kikko-guest-clip-daemon`, CID == 2 authenticated) right before pausing vCPUs
/// for a live CoW checkpoint. Flushes Guest ext4 dirty buffers into `virtio-blk`
/// without the root-deadlock hazard of `FIFREEZE`.
pub fn guest_vsock_sync(
    guest_cid: u32,
    clip_port: u32,
    ch_vsock_sock: Option<&Path>,
    timeout_ms: i32,
) -> bool {
    if clip_port == 0 {
        return false;
    }
    let fd = if let Some(sock) = ch_vsock_sock {
        // TOCTOU-free root control-socket verification (`O_PATH|O_NOFOLLOW` + `/proc/self/fd`
        // + `SO_PEERCRED`), preventing a compromised VM UID from symlink-swapping `vsock.sock`.
        let Ok((sdir_fd, sdir_uid, sleaf)) = open_verified_ctrl_sock_dir(&sock.to_string_lossy()) else {
            return false;
        };
        let Ok(f) = connect_verified_ctrl_sock(sdir_fd.as_raw_fd(), sdir_uid, &sleaf) else {
            return false;
        };
        let connect_cmd = format!("CONNECT {}\n", clip_port);
        if send_all_timeout(f.as_raw_fd(), connect_cmd.as_bytes(), timeout_ms).is_err() {
            return false;
        }
        // Read Cloud-Hypervisor `OK <port>\n` handshake line
        let mut ack = [0u8; 64];
        let mut pos = 0usize;
        let dl = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
        let mut got_ok = false;
        while pos < ack.len() && Instant::now() < dl {
            let rem = dl.saturating_duration_since(Instant::now()).as_millis().min(i32::MAX as u128) as c_int;
            let mut pfd = PollFd { fd: f.as_raw_fd(), events: POLLIN, revents: 0 };
            let pr = unsafe { sys::poll(&mut pfd, 1, rem.max(1)) };
            if pr < 0 {
                if sys::last_errno() == EINTR { continue; }
                break;
            }
            if pr == 0 {
                break;
            }
            let n = unsafe { sys::recv(f.as_raw_fd(), ack[pos..pos + 1].as_mut_ptr() as *mut c_void, 1, MSG_DONTWAIT) };
            if n == 1 {
                let ch = ack[pos];
                pos += 1;
                if ch == b'\n' {
                    got_ok = pos >= 3 && &ack[..2] == b"OK";
                    break;
                }
            } else if n == 0 {
                break;
            } else {
                let e = sys::last_errno();
                if e != EINTR && e != EAGAIN && e != EWOULDBLOCK {
                    break;
                }
            }
        }
        if !got_ok {
            return false;
        }
        f
    } else {
        if guest_cid < 3 {
            return false;
        }
        let Ok(f) = sys::vsock_connect(guest_cid, clip_port, timeout_ms) else {
            return false;
        };
        f
    };

    if send_all_timeout(fd.as_raw_fd(), b"SYNC\n", timeout_ms).is_err() {
        return false;
    }
    unsafe { sys::shutdown(fd.as_raw_fd(), sys::SHUT_WR) };

    let dl = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut reply = [0u8; 16];
    let mut pos = 0usize;
    while pos < reply.len() && Instant::now() < dl {
        let rem = dl.saturating_duration_since(Instant::now()).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, rem.max(1)) };
        if pr < 0 {
            if sys::last_errno() == EINTR { continue; }
            break;
        }
        if pr == 0 {
            break;
        }
        let n = unsafe { sys::recv(fd.as_raw_fd(), reply[pos..].as_mut_ptr() as *mut c_void, reply.len() - pos, MSG_DONTWAIT) };
        if n > 0 {
            pos += n as usize;
            if reply[..pos].contains(&b'\n') {
                return pos >= 2 && &reply[..2] == b"OK";
            }
        } else if n == 0 {
            break;
        } else {
            let e = sys::last_errno();
            if e != EINTR && e != EAGAIN && e != EWOULDBLOCK {
                break;
            }
        }
    }
    false
}

/// Flush dirty Host page-cache pages for all regular files directly inside `src_fd`
/// (e.g. `root.ext4.img` written via QEMU `cache=writeback`) right after VM pause
/// and before taking a CoW snapshot.
fn fsync_dir_regular_files(dirfd: RawFd, root_dev: (u32, u32)) {
    if let Ok(entries) = sys::read_dir_fd_names(dirfd) {
        for cent in entries {
            let Ok(st) = sys::statx_at(dirfd, &cent, AT_SYMLINK_NOFOLLOW) else {
                continue;
            };
            if !st.is_reg() || st.dev_id() != root_dev {
                continue;
            }
            let raw = unsafe {
                sys::openat(dirfd, cent.as_ptr(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0)
            };
            if raw >= 0 {
                let fd = unsafe { OwnedFd::from_raw_fd(raw) };
                if let Ok(fst) = sys::statx_fd(fd.as_raw_fd()) {
                    if fst.is_reg() && fst.dev_id() == root_dev {
                        let _ = unsafe { sys::fsync(fd.as_raw_fd()) };
                    }
                }
            }
        }
    }
    let _ = unsafe { sys::fsync(dirfd) };
}

/// Open `path` without following symlinks and `fsync(2)` every regular file directly
/// inside it (used by `crosvm` live checkpoints after `crosvm suspend`).
pub fn fsync_dir_path(path: &Path) {
    if let Ok(fd) = sys::open_fd(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0) {
        if let Ok(st) = sys::statx_fd(fd.as_raw_fd()) {
            fsync_dir_regular_files(fd.as_raw_fd(), st.dev_id());
        }
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum SnapshotBackend {
    BtrfsSubvol,
    BcachefsSubvol,
    FicloneReflink,
    CopyFallback,
}

impl SnapshotBackend {
    pub fn from_str(s: &str) -> Self {
        match s {
            "bcachefs-subvol" => Self::BcachefsSubvol,
            "ficlone-reflink" => Self::FicloneReflink,
            "copy-fallback" => Self::CopyFallback,
            _ => Self::BtrfsSubvol,
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::BtrfsSubvol => "btrfs-subvol",
            Self::BcachefsSubvol => "bcachefs-subvol",
            Self::FicloneReflink => "ficlone-reflink",
            Self::CopyFallback => "copy-fallback",
        }
    }
}

#[derive(Clone, Debug)]
pub struct OpErr {
    pub errno: c_int,
    pub message: String,
}

impl OpErr {
    fn new(errno: c_int, msg: impl Into<String>) -> Self {
        Self { errno, message: msg.into() }
    }
    fn from_errno(ctx: &str, errno: c_int) -> Self {
        Self {
            errno,
            message: format!("{}: {}", ctx, io::Error::from_raw_os_error(errno)),
        }
    }
}

pub fn valid_subvol_leaf(name: &str) -> bool {
    !name.is_empty()
        && name.len() < 255
        && name != "."
        && name != ".."
        && !name.contains('/')
        && !name.as_bytes().contains(&0)
}

fn open_verified_parent_dir(parent_dir: &str, require_root_parent: bool) -> Result<(OwnedFd, sys::Statx), OpErr> {
    let dirfd = sys::open_fd(
        Path::new(parent_dir),
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,
        0,
    )
    .map_err(|e| OpErr::from_errno("open parent dir", e))?;
    let stx = sys::statx_fd(dirfd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx parent", e))?;
    if !stx.is_dir() {
        return Err(OpErr::new(ENOTDIR, "parent path is not a directory"));
    }
    if require_root_parent {
        if stx.stx_uid != 0 || (stx.stx_mode & 0o022) != 0 {
            return Err(OpErr::new(sys::EPERM, "parent directory is not strictly root-owned (0755/0700)"));
        }
        let dotdot = unsafe { CStr::from_bytes_with_nul_unchecked(b"..\0") };
        let pst = sys::statx_at(dirfd.as_raw_fd(), dotdot, AT_SYMLINK_NOFOLLOW)
            .map_err(|e| OpErr::from_errno("statx ..", e))?;
        if !pst.is_dir() || pst.stx_uid != 0 || (pst.stx_mode & 0o022) != 0 {
            return Err(OpErr::new(sys::EPERM, "parent's parent directory is not strictly root-owned"));
        }
    }
    Ok((dirfd, stx))
}

fn remove_dir_tree_at(dirfd: RawFd, name: &CStr, root_dev: (u32, u32), depth: usize) -> Result<(), OpErr> {
    if depth > 8 {
        return Err(OpErr::new(ELOOP, "directory nesting depth exceeded"));
    }
    let st = sys::statx_at(dirfd, name, AT_SYMLINK_NOFOLLOW)
        .map_err(|e| OpErr::from_errno("statx entry", e))?;
    if st.dev_id() != root_dev {
        return Err(OpErr::new(EXDEV, "refusing cross-mount deletion"));
    }
    if !st.is_dir() {
        if unsafe { sys::unlinkat(dirfd, name.as_ptr(), 0) } != 0 {
            return Err(OpErr::from_errno("unlinkat", sys::last_errno()));
        }
        return Ok(());
    }
    let sub_raw = unsafe { sys::openat(dirfd, name.as_ptr(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0) };
    if sub_raw < 0 {
        return Err(OpErr::from_errno("openat subdir", sys::last_errno()));
    }
    let sub_fd = unsafe { OwnedFd::from_raw_fd(sub_raw) };
    let sub_st = sys::statx_fd(sub_fd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx subdir", e))?;
    if sub_st.dev_id() != root_dev {
        return Err(OpErr::new(EXDEV, "refusing cross-mount subdir"));
    }
    let _ = unsafe { sys::fchmod(sub_fd.as_raw_fd(), (sub_st.stx_mode as u32 & 0o777) | 0o700) };

    let entries = sys::read_dir_fd_names(sub_fd.as_raw_fd())
        .map_err(|e| OpErr::from_errno("getdents64", e))?;
    for cent in entries {
        remove_dir_tree_at(sub_fd.as_raw_fd(), &cent, root_dev, depth + 1)?;
    }
    drop(sub_fd);
    if unsafe { sys::unlinkat(dirfd, name.as_ptr(), AT_REMOVEDIR) } != 0 {
        return Err(OpErr::from_errno("unlinkat(AT_REMOVEDIR)", sys::last_errno()));
    }
    Ok(())
}

fn sparse_copy_file(in_fd: RawFd, out_fd: RawFd, size: i64) -> Result<(), OpErr> {
    if unsafe { sys::ftruncate(out_fd, size) } != 0 {
        return Err(OpErr::from_errno("ftruncate", sys::last_errno()));
    }
    let mut off: i64 = 0;
    let mut buf = vec![0u8; 65536];
    while off < size {
        let data_off = unsafe { sys::lseek(in_fd, off, SEEK_DATA) };
        let (seg_start, seg_end) = if data_off < 0 {
            let e = sys::last_errno();
            if e == 6 /* ENXIO */ {
                break; // Only trailing hole left
            }
            (off, size)
        } else {
            let hole_off = unsafe { sys::lseek(in_fd, data_off, SEEK_HOLE) };
            let end = if hole_off > data_off { hole_off.min(size) } else { size };
            (data_off, end)
        };

        let mut pos = seg_start;
        while pos < seg_end {
            let want = ((seg_end - pos) as usize).min(buf.len());
            let nr = loop {
                let r = unsafe { sys::pread(in_fd, buf.as_mut_ptr() as *mut c_void, want, pos) };
                if r < 0 && sys::last_errno() == EINTR { continue; }
                break r;
            };
            if nr <= 0 {
                if nr < 0 {
                    return Err(OpErr::from_errno("pread", sys::last_errno()));
                }
                break;
            }
            let slice = &buf[..nr as usize];
            if slice.iter().any(|&b| b != 0) {
                let mut woff = 0usize;
                while woff < slice.len() {
                    let nw = loop {
                        let r = unsafe {
                            sys::pwrite(
                                out_fd,
                                slice[woff..].as_ptr() as *const c_void,
                                slice.len() - woff,
                                pos + woff as i64,
                            )
                        };
                        if r < 0 && sys::last_errno() == EINTR { continue; }
                        break r;
                    };
                    if nw <= 0 {
                        let e = if nw == 0 { EIO } else { sys::last_errno() };
                        return Err(OpErr::from_errno("pwrite", e));
                    }
                    woff += nw as usize;
                }
            }
            pos += nr as i64;
        }
        off = seg_end;
    }
    Ok(())
}

fn clone_dir_tree_at(
    src_fd: RawFd,
    dst_parent_fd: RawFd,
    dst_name: &CStr,
    root_dev: (u32, u32),
    read_only: bool,
    backend: SnapshotBackend,
    depth: usize,
) -> Result<(), OpErr> {
    if depth > 8 {
        return Err(OpErr::new(ELOOP, "clone nesting depth exceeded"));
    }
    let src_st = sys::statx_fd(src_fd).map_err(|e| OpErr::from_errno("statx src dir", e))?;
    if !src_st.is_dir() {
        return Err(OpErr::new(ENOTDIR, "source is not a directory"));
    }
    if src_st.dev_id() != root_dev {
        return Err(OpErr::new(EXDEV, "refusing cross-mount snapshot"));
    }

    if unsafe { sys::mkdirat(dst_parent_fd, dst_name.as_ptr(), 0o700) } != 0 {
        return Err(OpErr::from_errno("mkdirat dst", sys::last_errno()));
    }

    let res = (|| -> Result<(), OpErr> {
        let dst_raw = unsafe {
            sys::openat(
                dst_parent_fd,
                dst_name.as_ptr(),
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,
                0,
            )
        };
        if dst_raw < 0 {
            return Err(OpErr::from_errno("openat dst dir", sys::last_errno()));
        }
        let dst_fd = unsafe { OwnedFd::from_raw_fd(dst_raw) };
        if sys::current_euid() == 0 {
            let _ = unsafe { sys::fchown(dst_fd.as_raw_fd(), src_st.stx_uid, src_st.stx_gid) };
        }

        let entries = sys::read_dir_fd_names(src_fd).map_err(|e| OpErr::from_errno("getdents64", e))?;
        for cent in entries {
            let est = match sys::statx_at(src_fd, &cent, AT_SYMLINK_NOFOLLOW) {
                Ok(s) => s,
                Err(ENOENT) => continue,
                Err(e) => return Err(OpErr::from_errno("statx src entry", e)),
            };
            if est.dev_id() != root_dev {
                return Err(OpErr::new(EXDEV, "refusing cross-mount entry"));
            }

            if est.is_dir() {
                let sub_raw = unsafe {
                    sys::openat(src_fd, cent.as_ptr(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
                };
                if sub_raw < 0 {
                    return Err(OpErr::from_errno("openat src subdir", sys::last_errno()));
                }
                let sub_fd = unsafe { OwnedFd::from_raw_fd(sub_raw) };
                clone_dir_tree_at(sub_fd.as_raw_fd(), dst_fd.as_raw_fd(), &cent, root_dev, read_only, backend, depth + 1)?;
            } else if est.is_symlink() {
                let mut lbuf = [0u8; 4096];
                let lr = unsafe {
                    sys::readlinkat(src_fd, cent.as_ptr(), lbuf.as_mut_ptr() as *mut c_char, lbuf.len() - 1)
                };
                if lr < 0 {
                    return Err(OpErr::from_errno("readlinkat", sys::last_errno()));
                }
                if lr as usize >= lbuf.len() - 1 {
                    return Err(OpErr::new(ENAMETOOLONG, "symlink target exceeds 4094 bytes"));
                }
                lbuf[lr as usize] = 0;
                if unsafe { sys::symlinkat(lbuf.as_ptr() as *const c_char, dst_fd.as_raw_fd(), cent.as_ptr()) } != 0 {
                    return Err(OpErr::from_errno("symlinkat", sys::last_errno()));
                }
                if sys::current_euid() == 0 {
                    let _ = unsafe {
                        sys::fchownat(dst_fd.as_raw_fd(), cent.as_ptr(), est.stx_uid, est.stx_gid, AT_SYMLINK_NOFOLLOW)
                    };
                }
            } else if est.is_reg() {
                // Open with O_NONBLOCK to prevent a raced FIFO swap from blocking root under masked signals!
                let in_raw = unsafe {
                    sys::openat(src_fd, cent.as_ptr(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0)
                };
                if in_raw < 0 {
                    return Err(OpErr::from_errno("openat src reg", sys::last_errno()));
                }
                let in_fd = unsafe { OwnedFd::from_raw_fd(in_raw) };
                let in_st = sys::statx_fd(in_fd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx in_fd", e))?;
                if !in_st.is_reg() || in_st.dev_id() != root_dev {
                    continue;
                }
                let fl = unsafe { sys::fcntl(in_fd.as_raw_fd(), F_GETFL, 0 as u64) };
                if fl >= 0 && (fl & O_NONBLOCK) != 0 {
                    let _ = unsafe { sys::fcntl(in_fd.as_raw_fd(), F_SETFL, (fl & !O_NONBLOCK) as u64) };
                }
                // Required for OpenZFS `zfs_clone_range` so dirty blocks hit pool extents before FICLONE
                let _ = unsafe { sys::fdatasync(in_fd.as_raw_fd()) };

                let out_raw = unsafe {
                    sys::openat(
                        dst_fd.as_raw_fd(),
                        cent.as_ptr(),
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                        0o600,
                    )
                };
                if out_raw < 0 {
                    return Err(OpErr::from_errno("openat dst reg", sys::last_errno()));
                }
                let out_fd = unsafe { OwnedFd::from_raw_fd(out_raw) };
                if sys::current_euid() == 0 {
                    let _ = unsafe { sys::fchown(out_fd.as_raw_fd(), in_st.stx_uid, in_st.stx_gid) };
                }

                let mut cloned = false;
                if backend == SnapshotBackend::FicloneReflink {
                    if unsafe { sys::ioctl(out_fd.as_raw_fd(), FICLONE, in_fd.as_raw_fd() as c_ulong) } == 0 {
                        cloned = true;
                    } else {
                        let e = sys::last_errno();
                        let allow_small_fallback = in_st.stx_size <= 64 * 1024 * 1024
                            && matches!(e, EOPNOTSUPP | EINVAL | EXDEV);
                        if !allow_small_fallback {
                            return Err(OpErr::from_errno("FICLONE", e));
                        }
                    }
                }
                if !cloned {
                    sparse_copy_file(in_fd.as_raw_fd(), out_fd.as_raw_fd(), in_st.stx_size as i64)?;
                }
                let final_mode = if read_only {
                    (in_st.stx_mode as u32 & 0o777) & !0o222
                } else {
                    (in_st.stx_mode as u32 & 0o777) | 0o200
                };
                let _ = unsafe { sys::fchmod(out_fd.as_raw_fd(), final_mode) };
            }
            // Non-dir/non-reg/non-symlink entries (FIFOs, sockets, device nodes) are safely skipped!
        }

        let dir_mode = if read_only {
            (src_st.stx_mode as u32 & 0o777) & !0o222
        } else {
            (src_st.stx_mode as u32 & 0o777) | 0o200
        };
        let _ = unsafe { sys::fchmod(dst_fd.as_raw_fd(), dir_mode) };
        Ok(())
    })();

    if res.is_err() && depth == 0 {
        let _ = remove_dir_tree_at(dst_parent_fd, dst_name, root_dev, 0);
    }
    res
}

fn execute_snapshot_backend_at(
    parent_dir: &str,
    dirfd: RawFd,
    dst_name: &CStr,
    src_path: Option<&str>,
    src_fd: Option<RawFd>,
    root_dev: (u32, u32),
    mode: u16,
    read_only: bool,
    backend: SnapshotBackend,
) -> Result<(), OpErr> {
    match backend {
        SnapshotBackend::BtrfsSubvol | SnapshotBackend::BcachefsSubvol => {
            // Delegate to version-matched `btrfs-progs` / `bcachefs-tools` CLI instead of
            // hand-rolled filesystem-private ioctl structs.
            let leaf = dst_name.to_str().map_err(|_| OpErr::new(EINVAL, "non-utf8 subvol leaf"))?;
            let dst_full = format!("{}/{}", parent_dir.trim_end_matches('/'), leaf);
            let argv = build_subvol_create_args(src_path, &dst_full, read_only);
            let (label, bin) = if backend == SnapshotBackend::BtrfsSubvol {
                ("btrfs", btrfs_bin())
            } else {
                ("bcachefs", bcachefs_bin())
            };
            run_subvol_cli(label, &bin, &argv)?;
            if !read_only {
                let raw = unsafe {
                    sys::openat(dirfd, dst_name.as_ptr(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
                };
                if raw >= 0 {
                    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
                    let _ = unsafe { sys::fchmod(fd.as_raw_fd(), mode as u32 & 0o7777) };
                }
            }
            Ok(())
        }
        SnapshotBackend::FicloneReflink | SnapshotBackend::CopyFallback => {
            if let Some(sfd) = src_fd {
                clone_dir_tree_at(sfd, dirfd, dst_name, root_dev, read_only, backend, 0)
            } else {
                if unsafe { sys::mkdirat(dirfd, dst_name.as_ptr(), mode as u32) } != 0 {
                    return Err(OpErr::from_errno("mkdirat", sys::last_errno()));
                }
                Ok(())
            }
        }
    }
}

pub fn bch_subvol_create(
    parent_dir: &str,
    dst_name: &str,
    src_path: Option<&str>,
    mode: u16,
    read_only: bool,
    require_root_parent: bool,
    backend: SnapshotBackend,
) -> Result<(), OpErr> {
    if !valid_subvol_leaf(dst_name) || mode > 0o7777 {
        return Err(OpErr::new(EINVAL, "invalid subvolume leaf name or mode"));
    }
    let cdst = CString::new(dst_name).map_err(|_| OpErr::new(EINVAL, "nul in leaf"))?;
    let (dirfd, dir_st) = open_verified_parent_dir(parent_dir, require_root_parent)?;
    match sys::statx_at(dirfd.as_raw_fd(), &cdst, AT_SYMLINK_NOFOLLOW) {
        Ok(_) => return Err(OpErr::new(EEXIST, "destination already exists")),
        Err(ENOENT) => {}
        Err(e) => return Err(OpErr::from_errno("statx destination", e)),
    }
    let src_fd = if let Some(sp) = src_path {
        let fd = sys::open_fd(Path::new(sp), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
            .map_err(|e| OpErr::from_errno("open src", e))?;
        let sst = sys::statx_fd(fd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx src", e))?;
        if !sst.is_dir() {
            return Err(OpErr::new(ENOTDIR, "snapshot source is not a directory"));
        }
        // On Btrfs each subvolume gets a distinct anonymous `st_dev` (major 0); the kernel
        // BTRFS_IOC_SNAP_CREATE_V2 ioctl enforces same-filesystem identity itself.
        if backend != SnapshotBackend::BtrfsSubvol && sst.dev_id() != dir_st.dev_id() {
            return Err(OpErr::new(EXDEV, "snapshot source and destination are on different filesystems"));
        }
        Some(fd)
    } else {
        None
    };

    execute_snapshot_backend_at(
        parent_dir,
        dirfd.as_raw_fd(),
        &cdst,
        src_path,
        src_fd.as_ref().map(|f| f.as_raw_fd()),
        dir_st.dev_id(),
        mode,
        read_only,
        backend,
    )
}

fn destroy_subvol_at(
    parent_dir: &str,
    dirfd: RawFd,
    cdst: &CStr,
    root_dev: (u32, u32),
    backend: SnapshotBackend,
) -> Result<(), OpErr> {
    let st = sys::statx_at(dirfd, cdst, AT_SYMLINK_NOFOLLOW)
        .map_err(|e| OpErr::from_errno("statx target", e))?;
    if !st.is_dir() {
        return Err(OpErr::new(ENOTDIR, "target is not a directory/subvolume"));
    }
    match backend {
        SnapshotBackend::BtrfsSubvol | SnapshotBackend::BcachefsSubvol => {
            let leaf = cdst.to_str().map_err(|_| OpErr::new(EINVAL, "non-utf8 subvol leaf"))?;
            let dst_full = format!("{}/{}", parent_dir.trim_end_matches('/'), leaf);
            let argv = build_subvol_delete_args(&dst_full);
            let (label, bin) = if backend == SnapshotBackend::BtrfsSubvol {
                ("btrfs", btrfs_bin())
            } else {
                ("bcachefs", bcachefs_bin())
            };
            run_subvol_cli(label, &bin, &argv)
        }
        SnapshotBackend::FicloneReflink | SnapshotBackend::CopyFallback => {
            remove_dir_tree_at(dirfd, cdst, root_dev, 0)
        }
    }
}

pub fn bch_subvol_destroy(
    parent_dir: &str,
    dst_name: &str,
    require_root_parent: bool,
    backend: SnapshotBackend,
) -> Result<(), OpErr> {
    if !valid_subvol_leaf(dst_name) {
        return Err(OpErr::new(EINVAL, "invalid subvolume leaf name"));
    }
    let cdst = CString::new(dst_name).map_err(|_| OpErr::new(EINVAL, "nul in leaf"))?;
    let (dirfd, dir_st) = open_verified_parent_dir(parent_dir, require_root_parent)?;
    destroy_subvol_at(parent_dir, dirfd.as_raw_fd(), &cdst, dir_st.dev_id(), backend)
}

pub fn bch_subvol_rollback(
    base_dir: &str,
    ckpt_dir: &str,
    target_leaf: &str,
    ckpt_leaf: &str,
    fallback_mode: u16,
    require_root_parent: bool,
    backend: SnapshotBackend,
) -> Result<Option<String>, OpErr> {
    if !valid_subvol_leaf(target_leaf) || !valid_subvol_leaf(ckpt_leaf) {
        return Err(OpErr::new(EINVAL, "invalid rollback target or checkpoint leaf"));
    }
    let pid = unsafe { sys::getpid() };
    let stage_new = format!(".rollback-new.{}.{}", target_leaf, pid);
    let stage_old = format!(".rollback-old.{}.{}", target_leaf, pid);
    if stage_new.len() >= 255 || stage_old.len() >= 255 {
        return Err(OpErr::new(ENAMETOOLONG, "rollback staging name too long"));
    }

    let c_target = CString::new(target_leaf).unwrap();
    let c_ckpt = CString::new(ckpt_leaf).unwrap();
    let c_new = CString::new(stage_new.as_str()).unwrap();
    let c_old = CString::new(stage_old.as_str()).unwrap();

    let (base_fd, base_st) = open_verified_parent_dir(base_dir, require_root_parent)?;
    let (ckpt_parent_fd, ckpt_parent_st) = open_verified_parent_dir(ckpt_dir, require_root_parent)?;
    if base_st.dev_id() != ckpt_parent_st.dev_id() {
        return Err(OpErr::new(EXDEV, "base dir and checkpoint dir are on different mounts"));
    }

    let ckpt_raw = unsafe {
        sys::openat(
            ckpt_parent_fd.as_raw_fd(),
            c_ckpt.as_ptr(),
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,
            0,
        )
    };
    if ckpt_raw < 0 {
        return Err(OpErr::from_errno("open checkpoint", sys::last_errno()));
    }
    let ckpt_fd = unsafe { OwnedFd::from_raw_fd(ckpt_raw) };
    let ckpt_st = sys::statx_fd(ckpt_fd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx ckpt", e))?;
    if !ckpt_st.is_dir() || (backend != SnapshotBackend::BtrfsSubvol && ckpt_st.dev_id() != base_st.dev_id()) {
        return Err(OpErr::new(EXDEV, "invalid checkpoint directory"));
    }

    let (had_target, orig_uid, orig_gid, orig_mode) =
        match sys::statx_at(base_fd.as_raw_fd(), &c_target, AT_SYMLINK_NOFOLLOW) {
            Ok(tst) => {
                if !tst.is_dir() {
                    return Err(OpErr::new(ENOTDIR, "existing rollback target is not a directory"));
                }
                if backend != SnapshotBackend::BtrfsSubvol && tst.dev_id() != base_st.dev_id() {
                    return Err(OpErr::new(EXDEV, "existing target on different mount"));
                }
                (true, tst.stx_uid, tst.stx_gid, (tst.stx_mode as u32) & 0o777)
            }
            Err(ENOENT) => (false, ckpt_st.stx_uid, ckpt_st.stx_gid, (fallback_mode as u32) & 0o777),
            Err(e) => return Err(OpErr::from_errno("statx rollback target", e)),
        };

    for c_probe in [&c_new, &c_old] {
        match sys::statx_at(base_fd.as_raw_fd(), c_probe, AT_SYMLINK_NOFOLLOW) {
            Ok(_) => return Err(OpErr::new(EEXIST, "staging rollback directory already exists")),
            Err(ENOENT) => {}
            Err(e) => return Err(OpErr::from_errno("statx rollback staging", e)),
        }
    }

    // Create writable clone from checkpoint
    let ckpt_full = format!("{}/{}", ckpt_dir.trim_end_matches('/'), ckpt_leaf);
    execute_snapshot_backend_at(
        base_dir,
        base_fd.as_raw_fd(),
        &c_new,
        Some(&ckpt_full),
        Some(ckpt_fd.as_raw_fd()),
        base_st.dev_id(),
        orig_mode as u16,
        false,
        backend,
    )?;

    // Reconcile ownership & permissions on staged directory + root.ext4.img (abort on failure!)
    let stage_raw = unsafe {
        sys::openat(
            base_fd.as_raw_fd(),
            c_new.as_ptr(),
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,
            0,
        )
    };
    if stage_raw < 0 {
        let e = sys::last_errno();
        let _ = destroy_subvol_at(base_dir, base_fd.as_raw_fd(), &c_new, base_st.dev_id(), backend);
        return Err(OpErr::from_errno("openat staged rollback dir", e));
    }
    let stage_fd = unsafe { OwnedFd::from_raw_fd(stage_raw) };
    if sys::current_euid() == 0 {
        if unsafe { sys::fchown(stage_fd.as_raw_fd(), orig_uid, orig_gid) } != 0 {
            let e = sys::last_errno();
            drop(stage_fd);
            let _ = destroy_subvol_at(base_dir, base_fd.as_raw_fd(), &c_new, base_st.dev_id(), backend);
            return Err(OpErr::from_errno("fchown staged rollback dir", e));
        }
    }
    if unsafe { sys::fchmod(stage_fd.as_raw_fd(), (orig_mode & 0o777) | 0o700) } != 0 {
        let e = sys::last_errno();
        drop(stage_fd);
        let _ = destroy_subvol_at(base_dir, base_fd.as_raw_fd(), &c_new, base_st.dev_id(), backend);
        return Err(OpErr::from_errno("fchmod staged rollback dir", e));
    }

    let stage_st = match sys::statx_fd(stage_fd.as_raw_fd()) {
        Ok(st) => st,
        Err(e) => {
            drop(stage_fd);
            let _ = destroy_subvol_at(base_dir, base_fd.as_raw_fd(), &c_new, base_st.dev_id(), backend);
            return Err(OpErr::from_errno("statx staged rollback dir", e));
        }
    };
    let img_c = unsafe { CStr::from_bytes_with_nul_unchecked(b"root.ext4.img\0") };
    let img_raw = unsafe {
        sys::openat(stage_fd.as_raw_fd(), img_c.as_ptr(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0)
    };
    if img_raw >= 0 {
        let img_fd = unsafe { OwnedFd::from_raw_fd(img_raw) };
        if let Ok(ist) = sys::statx_fd(img_fd.as_raw_fd()) {
            if ist.is_reg() && ist.dev_id() == stage_st.dev_id() {
                if sys::current_euid() == 0 {
                    let _ = unsafe { sys::fchown(img_fd.as_raw_fd(), orig_uid, orig_gid) };
                }
                let imode = if (orig_mode & 0o077) == 0 {
                    0o600
                } else {
                    ((ist.stx_mode as u32) & 0o777) | 0o600
                };
                let _ = unsafe { sys::fchmod(img_fd.as_raw_fd(), imode) };
            }
        }
    }
    let _ = unsafe { sys::fchmod(stage_fd.as_raw_fd(), orig_mode) };
    drop(stage_fd);

    // Signal-masked atomic swap
    let old_mask = sys::block_signals(&[SIGINT, SIGTERM, SIGHUP]).ok();
    let swap_res: Result<(), OpErr> = (|| {
        if had_target {
            if unsafe { sys::renameat(base_fd.as_raw_fd(), c_target.as_ptr(), base_fd.as_raw_fd(), c_old.as_ptr()) } != 0 {
                return Err(OpErr::from_errno("renameat target->stage_old", sys::last_errno()));
            }
        }
        if unsafe { sys::renameat(base_fd.as_raw_fd(), c_new.as_ptr(), base_fd.as_raw_fd(), c_target.as_ptr()) } != 0 {
            let e = sys::last_errno();
            if had_target {
                let _ = unsafe {
                    sys::renameat(base_fd.as_raw_fd(), c_old.as_ptr(), base_fd.as_raw_fd(), c_target.as_ptr())
                };
            }
            return Err(OpErr::from_errno("renameat stage_new->target", e));
        }
        Ok(())
    })();
    if let Some(m) = old_mask {
        sys::restore_signals(&m);
    }

    if let Err(e) = swap_res {
        let _ = destroy_subvol_at(base_dir, base_fd.as_raw_fd(), &c_new, base_st.dev_id(), backend);
        return Err(e);
    }

    let _ = unsafe { sys::fsync(base_fd.as_raw_fd()) };

    let mut warning = None;
    if had_target {
        if let Err(e) = destroy_subvol_at(base_dir, base_fd.as_raw_fd(), &c_old, base_st.dev_id(), backend) {
            warning = Some(format!(
                "restored checkpoint, but failed to remove previous state {}/{} ({})",
                base_dir, stage_old, e.message
            ));
        }
    }
    Ok(warning)
}

// =============================================================================
// QMP & Cloud Hypervisor Live Quiesce + Snapshot + Guaranteed Resume
// =============================================================================

pub fn open_verified_ctrl_sock_dir(sock_path: &str) -> Result<(OwnedFd, u32, CString), OpErr> {
    if !sock_path.starts_with('/') {
        return Err(OpErr::new(EINVAL, "control socket path must be absolute"));
    }
    let slash = sock_path.rfind('/').ok_or_else(|| OpErr::new(EINVAL, "invalid socket path"))?;
    if slash == 0 {
        return Err(OpErr::new(EINVAL, "control socket cannot live in '/'"));
    }
    let sock_dir = &sock_path[..slash];
    let sock_leaf = &sock_path[slash + 1..];
    if sock_dir.len() >= 512 || !valid_subvol_leaf(sock_leaf) {
        return Err(OpErr::new(EINVAL, "invalid control socket path"));
    }
    let dirfd = sys::open_fd(Path::new(sock_dir), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
        .map_err(|e| OpErr::from_errno("open socket dir", e))?;
    let dir_st = sys::statx_fd(dirfd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx socket dir", e))?;
    if !dir_st.is_dir() {
        return Err(OpErr::new(ENOTDIR, "socket parent is not a directory"));
    }
    let cleaf = CString::new(sock_leaf).map_err(|_| OpErr::new(EINVAL, "nul in socket leaf"))?;
    let sst = sys::statx_at(dirfd.as_raw_fd(), &cleaf, AT_SYMLINK_NOFOLLOW)
        .map_err(|e| OpErr::from_errno("statx control socket", e))?;
    if !sst.is_socket() || sst.stx_uid != dir_st.stx_uid {
        return Err(OpErr::new(sys::EPERM, "control socket ownership mismatch"));
    }
    Ok((dirfd, dir_st.stx_uid, cleaf))
}

fn connect_verified_ctrl_sock(dirfd: RawFd, dir_uid: u32, leaf: &CStr) -> Result<OwnedFd, OpErr> {
    // Open the socket inode via O_PATH | O_NOFOLLOW so connect(2) never follows a raced symlink.
    let path_raw = unsafe { sys::openat(dirfd, leaf.as_ptr(), O_PATH | O_NOFOLLOW | O_CLOEXEC, 0) };
    if path_raw < 0 {
        return Err(OpErr::from_errno("openat(O_PATH) control socket", sys::last_errno()));
    }
    let path_fd = unsafe { OwnedFd::from_raw_fd(path_raw) };
    let sst = sys::statx_fd(path_fd.as_raw_fd())
        .map_err(|e| OpErr::from_errno("statx control socket", e))?;
    if !sst.is_socket() || sst.stx_uid != dir_uid {
        return Err(OpErr::new(sys::EPERM, "control socket inode ownership mismatch"));
    }
    let proc_path = format!("/proc/self/fd/{}", path_fd.as_raw_fd());
    let fd = sys::connect_unix_timeout(&proc_path, 2000)
        .map_err(|e| OpErr::from_errno("connect control socket", e))?;
    let cred = sys::get_peer_cred(fd.as_raw_fd())
        .map_err(|e| OpErr::from_errno("SO_PEERCRED", e))?;
    if cred.uid != dir_uid {
        return Err(OpErr::new(sys::EPERM, "control socket SO_PEERCRED UID mismatch"));
    }
    Ok(fd)
}

fn send_all_timeout(fd: RawFd, data: &[u8], timeout_ms: i32) -> Result<(), OpErr> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut off = 0usize;
    while off < data.len() {
        let now = Instant::now();
        if now >= deadline {
            return Err(OpErr::new(sys::ETIMEDOUT, "socket write timed out"));
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR { continue; }
            break r;
        };
        if pr <= 0 {
            return Err(OpErr::new(sys::ETIMEDOUT, "socket poll write timed out"));
        }
        let n = unsafe {
            sys::send(fd, data[off..].as_ptr() as *const c_void, data.len() - off, MSG_NOSIGNAL | MSG_DONTWAIT)
        };
        if n < 0 {
            let e = sys::last_errno();
            if e == EINTR || e == EAGAIN || e == EWOULDBLOCK { continue; }
            return Err(OpErr::from_errno("send", e));
        }
        if n == 0 {
            return Err(OpErr::new(sys::EIO, "peer closed socket"));
        }
        off += n as usize;
    }
    Ok(())
}

struct LineReader {
    buf: Vec<u8>,
}

impl LineReader {
    fn new() -> Self {
        Self { buf: Vec::with_capacity(4096) }
    }

    fn read_line(&mut self, fd: RawFd, timeout_ms: i32) -> Result<String, OpErr> {
        let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
        let mut tmp = [0u8; 1024];
        loop {
            if let Some(pos) = self.buf.iter().position(|&b| b == b'\n') {
                let mut line = self.buf.drain(..=pos).collect::<Vec<u8>>();
                line.pop(); // '\n'
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
                return String::from_utf8(line).map_err(|_| OpErr::new(EPROTO, "invalid UTF-8 in QMP line"));
            }
            if self.buf.len() >= 8192 {
                return Err(OpErr::new(EPROTO, "QMP line exceeds 8 KiB"));
            }
            let now = Instant::now();
            if now >= deadline {
                return Err(OpErr::new(sys::ETIMEDOUT, "QMP read timed out"));
            }
            let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
            let mut pfd = PollFd { fd, events: POLLIN, revents: 0 };
            let pr = loop {
                pfd.revents = 0;
                let r = unsafe { sys::poll(&mut pfd, 1, rem) };
                if r < 0 && sys::last_errno() == EINTR { continue; }
                break r;
            };
            if pr <= 0 {
                return Err(OpErr::new(sys::ETIMEDOUT, "QMP poll read timed out"));
            }
            let n = unsafe { sys::recv(fd, tmp.as_mut_ptr() as *mut c_void, tmp.len(), MSG_DONTWAIT) };
            if n < 0 {
                let e = sys::last_errno();
                if e == EINTR || e == EAGAIN || e == EWOULDBLOCK { continue; }
                return Err(OpErr::from_errno("recv", e));
            }
            if n == 0 {
                return Err(OpErr::new(EPROTO, "QMP peer closed connection"));
            }
            self.buf.extend_from_slice(&tmp[..n as usize]);
        }
    }
}

fn qmp_exec_cmd(fd: RawFd, lr: &mut LineReader, cmd: &str, timeout_ms: i32) -> Result<kikko_json::JsonValue, OpErr> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    send_all_timeout(fd, cmd.as_bytes(), timeout_ms)?;
    for _ in 0..64 {
        let now = Instant::now();
        if now >= deadline {
            return Err(OpErr::new(sys::ETIMEDOUT, "QMP command timed out"));
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as i32;
        let line = lr.read_line(fd, rem.max(1))?;
        if line.trim().is_empty() {
            continue;
        }
        let val = kikko_json::parse(&line).map_err(|e| OpErr::new(EPROTO, format!("QMP JSON: {}", e)))?;
        if val.get("return").is_some() {
            return Ok(val);
        }
        if let Some(err) = val.get("error") {
            return Err(OpErr::new(EPROTO, format!("QMP error: {}", err.encode())));
        }
        if val.get("event").is_some() {
            continue; // Skip async QMP events (e.g. STOP / RESUME)
        }
    }
    Err(OpErr::new(EPROTO, "too many QMP async frames without reply"))
}

pub fn qmp_status_is_running(val: &kikko_json::JsonValue) -> Option<bool> {
    val.get("return")?.get_bool("running")
}

pub fn ch_info_is_running(val: &kikko_json::JsonValue) -> Option<bool> {
    match val.get_str("state")? {
        "Running" => Some(true),
        "Paused" | "Created" => Some(false),
        _ => None,
    }
}

pub struct LiveSnapResult {
    pub pause_ms: f64,
    pub was_running: bool,
    pub resumed: bool,
}

pub fn qmp_live_bch_snapshot(
    qmp_sock: &str,
    parent_dir: &str,
    dst_name: &str,
    src_path: &str,
    mode: u16,
    read_only: bool,
    require_root_parent: bool,
    backend: SnapshotBackend,
    allow_live_copy: bool,
) -> Result<LiveSnapResult, OpErr> {
    if backend == SnapshotBackend::CopyFallback && !allow_live_copy {
        return Err(OpErr::new(
            EOPNOTSUPP,
            "live zero-copy VM checkpoints require Btrfs, bcachefs, XFS (reflink=1), or unencrypted/LUKS-backed ZFS (stop VM first for cold Ext4 or native-encrypted ZFS checkpoint)",
        ));
    }
    if !valid_subvol_leaf(dst_name) || mode > 0o7777 {
        return Err(OpErr::new(EINVAL, "invalid snapshot leaf name or mode"));
    }
    let cdst = CString::new(dst_name).unwrap();
    let (dirfd, dir_st) = open_verified_parent_dir(parent_dir, require_root_parent)?;
    match sys::statx_at(dirfd.as_raw_fd(), &cdst, AT_SYMLINK_NOFOLLOW) {
        Ok(_) => return Err(OpErr::new(EEXIST, "checkpoint destination already exists")),
        Err(ENOENT) => {}
        Err(e) => return Err(OpErr::from_errno("statx checkpoint destination", e)),
    }
    let src_fd = sys::open_fd(Path::new(src_path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
        .map_err(|e| OpErr::from_errno("open src", e))?;
    let src_st = sys::statx_fd(src_fd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx src", e))?;
    if !src_st.is_dir() || (backend != SnapshotBackend::BtrfsSubvol && src_st.dev_id() != dir_st.dev_id()) {
        return Err(OpErr::new(EXDEV, "invalid or cross-mount snapshot source"));
    }

    let (sdir_fd, sdir_uid, sleaf) = open_verified_ctrl_sock_dir(qmp_sock)?;
    let qfd = connect_verified_ctrl_sock(sdir_fd.as_raw_fd(), sdir_uid, &sleaf)?;
    let mut lr = LineReader::new();

    let greet = lr.read_line(qfd.as_raw_fd(), 3000)?;
    if !greet.contains("\"QMP\"") {
        return Err(OpErr::new(EPROTO, "missing QMP greeting"));
    }
    let _ = qmp_exec_cmd(qfd.as_raw_fd(), &mut lr, "{\"execute\":\"qmp_capabilities\"}\r\n", 3000)?;
    let st_val = qmp_exec_cmd(qfd.as_raw_fd(), &mut lr, "{\"execute\":\"query-status\"}\r\n", 3000)?;
    let was_running = qmp_status_is_running(&st_val)
        .ok_or_else(|| OpErr::new(EPROTO, "QMP query-status missing boolean 'running'"))?;

    let old_mask = sys::block_signals(&[SIGINT, SIGTERM, SIGHUP, SIGQUIT]).ok();
    let t0 = Instant::now();
    if was_running {
        if let Err(e) = qmp_exec_cmd(qfd.as_raw_fd(), &mut lr, "{\"execute\":\"stop\"}\r\n", 10_000) {
            let _ = qmp_exec_cmd(qfd.as_raw_fd(), &mut lr, "{\"execute\":\"cont\"}\r\n", 2000);
            if let Some(m) = old_mask { sys::restore_signals(&m); }
            return Err(e);
        }
    }

    // Flush Host page-cache writes (QEMU `cache=writeback`) while vCPUs are paused
    fsync_dir_regular_files(src_fd.as_raw_fd(), src_st.dev_id());

    let snap_res = execute_snapshot_backend_at(
        parent_dir,
        dirfd.as_raw_fd(),
        &cdst,
        Some(src_path),
        Some(src_fd.as_raw_fd()),
        dir_st.dev_id(),
        mode,
        read_only,
        backend,
    );

    let resumed = if was_running {
        qmp_exec_cmd(qfd.as_raw_fd(), &mut lr, "{\"execute\":\"cont\"}\r\n", 5000).is_ok()
    } else {
        true
    };
    let pause_ms = t0.elapsed().as_secs_f64() * 1000.0;
    if let Some(m) = old_mask {
        sys::restore_signals(&m);
    }

    match (snap_res, resumed) {
        (Ok(()), true) => Ok(LiveSnapResult { pause_ms, was_running, resumed }),
        (Ok(()), false) => Err(OpErr::new(EPROTO, "snapshot created, but QMP cont failed to resume VM (VM remains PAUSED)")),
        (Err(e), true) => Err(e),
        (Err(e), false) => Err(OpErr::new(
            e.errno,
            format!("{} (WARNING: QMP cont ALSO failed — VM remains PAUSED!)", e.message),
        )),
    }
}

fn ch_http_req(
    sdir_fd: RawFd,
    sdir_uid: u32,
    sleaf: &CStr,
    method: &str,
    path: &str,
    timeout_ms: i32,
) -> Result<(u16, String), OpErr> {
    let fd = connect_verified_ctrl_sock(sdir_fd, sdir_uid, sleaf)?;
    let req = if method == "GET" {
        format!("GET {} HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\nConnection: close\r\n\r\n", path)
    } else {
        format!("{} {} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", method, path)
    };
    send_all_timeout(fd.as_raw_fd(), req.as_bytes(), timeout_ms)?;

    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut raw = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let mut header_end: Option<usize> = None;
    let mut content_len: Option<usize> = None;
    let mut status_code: u16 = 0;

    loop {
        if let Some(he) = header_end {
            if status_code == 204 || status_code == 304 {
                break;
            }
            if let Some(cl) = content_len {
                if raw.len() >= he + cl {
                    break;
                }
            }
        }
        if raw.len() >= 65536 {
            return Err(OpErr::new(EPROTO, "Cloud Hypervisor HTTP response exceeds 64 KiB"));
        }
        let now = Instant::now();
        if now >= deadline {
            return Err(OpErr::new(sys::ETIMEDOUT, "Cloud Hypervisor HTTP read timed out"));
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR { continue; }
            break r;
        };
        if pr <= 0 {
            return Err(OpErr::new(sys::ETIMEDOUT, "Cloud Hypervisor poll timed out"));
        }
        let n = unsafe { sys::recv(fd.as_raw_fd(), tmp.as_mut_ptr() as *mut c_void, tmp.len(), MSG_DONTWAIT) };
        if n < 0 {
            let e = sys::last_errno();
            if e == EINTR || e == EAGAIN || e == EWOULDBLOCK { continue; }
            return Err(OpErr::from_errno("recv", e));
        }
        if n == 0 {
            break;
        }
        raw.extend_from_slice(&tmp[..n as usize]);
        while header_end.is_none() {
            let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
                break;
            };
            let hdr_str = std::str::from_utf8(&raw[..pos])
                .map_err(|_| OpErr::new(EPROTO, "invalid HTTP headers"))?;
            let mut lines = hdr_str.split("\r\n");
            let status_line = lines.next().unwrap_or("");
            if !status_line.starts_with("HTTP/1.") {
                return Err(OpErr::new(EPROTO, "malformed HTTP version in status line"));
            }
            let code_tok = status_line.split_whitespace().nth(1).unwrap_or("");
            if code_tok.len() != 3 || !code_tok.bytes().all(|b| b.is_ascii_digit()) {
                return Err(OpErr::new(EPROTO, "malformed HTTP status code"));
            }
            let code = code_tok
                .parse::<u16>()
                .map_err(|_| OpErr::new(EPROTO, "malformed HTTP status code"))?;
            // Skip interim 1xx responses (e.g., 100 Continue) and continue parsing the final header block.
            if (100..200).contains(&code) {
                raw.drain(..pos + 4);
                continue;
            }
            status_code = code;
            for ln in lines {
                if let Some((k, v)) = ln.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("content-length") {
                        let vt = v.trim();
                        if !vt.is_empty() && vt.bytes().all(|b| b.is_ascii_digit()) {
                            content_len = vt.parse::<usize>().ok();
                        } else {
                            return Err(OpErr::new(EPROTO, "malformed Content-Length header"));
                        }
                    }
                }
            }
            header_end = Some(pos + 4);
        }
    }

    let he = header_end.ok_or_else(|| OpErr::new(EPROTO, "incomplete HTTP response"))?;
    if let Some(cl) = content_len {
        if raw.len() < he + cl {
            return Err(OpErr::new(EPROTO, "truncated Cloud Hypervisor HTTP body"));
        }
        Ok((status_code, String::from_utf8_lossy(&raw[he..he + cl]).to_string()))
    } else {
        Ok((status_code, String::from_utf8_lossy(&raw[he..]).to_string()))
    }
}

pub fn ch_live_bch_snapshot(
    ch_sock: &str,
    parent_dir: &str,
    dst_name: &str,
    src_path: &str,
    mode: u16,
    read_only: bool,
    require_root_parent: bool,
    backend: SnapshotBackend,
    allow_live_copy: bool,
) -> Result<LiveSnapResult, OpErr> {
    if backend == SnapshotBackend::CopyFallback && !allow_live_copy {
        return Err(OpErr::new(
            EOPNOTSUPP,
            "live zero-copy VM checkpoints require Btrfs, bcachefs, XFS (reflink=1), or unencrypted/LUKS-backed ZFS (stop VM first for cold Ext4 or native-encrypted ZFS checkpoint)",
        ));
    }
    if !valid_subvol_leaf(dst_name) || mode > 0o7777 {
        return Err(OpErr::new(EINVAL, "invalid snapshot leaf name or mode"));
    }
    let cdst = CString::new(dst_name).unwrap();
    let (dirfd, dir_st) = open_verified_parent_dir(parent_dir, require_root_parent)?;
    match sys::statx_at(dirfd.as_raw_fd(), &cdst, AT_SYMLINK_NOFOLLOW) {
        Ok(_) => return Err(OpErr::new(EEXIST, "checkpoint destination already exists")),
        Err(ENOENT) => {}
        Err(e) => return Err(OpErr::from_errno("statx checkpoint destination", e)),
    }
    let src_fd = sys::open_fd(Path::new(src_path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
        .map_err(|e| OpErr::from_errno("open src", e))?;
    let src_st = sys::statx_fd(src_fd.as_raw_fd()).map_err(|e| OpErr::from_errno("statx src", e))?;
    if !src_st.is_dir() || (backend != SnapshotBackend::BtrfsSubvol && src_st.dev_id() != dir_st.dev_id()) {
        return Err(OpErr::new(EXDEV, "invalid or cross-mount snapshot source"));
    }

    let (sdir_fd, sdir_uid, sleaf) = open_verified_ctrl_sock_dir(ch_sock)?;
    let (code, body) = ch_http_req(sdir_fd.as_raw_fd(), sdir_uid, &sleaf, "GET", "/api/v1/vm.info", 3000)?;
    if code != 200 {
        return Err(OpErr::new(EPROTO, format!("CH vm.info returned HTTP {}", code)));
    }
    let info_val = kikko_json::parse(&body).map_err(|e| OpErr::new(EPROTO, e.to_string()))?;
    let was_running = ch_info_is_running(&info_val)
        .ok_or_else(|| OpErr::new(EPROTO, "CH vm.info missing recognized state"))?;

    let old_mask = sys::block_signals(&[SIGINT, SIGTERM, SIGHUP, SIGQUIT]).ok();
    let t0 = Instant::now();
    if was_running {
        let pr = ch_http_req(sdir_fd.as_raw_fd(), sdir_uid, &sleaf, "PUT", "/api/v1/vm.pause", 10_000);
        if !matches!(pr, Ok((200 | 204, _))) {
            let _ = ch_http_req(sdir_fd.as_raw_fd(), sdir_uid, &sleaf, "PUT", "/api/v1/vm.resume", 2000);
            if let Some(m) = old_mask { sys::restore_signals(&m); }
            return Err(OpErr::new(EPROTO, "CH vm.pause failed"));
        }
    }

    // Flush Host page-cache writes (QEMU `cache=writeback`) while vCPUs are paused
    fsync_dir_regular_files(src_fd.as_raw_fd(), src_st.dev_id());

    let snap_res = execute_snapshot_backend_at(
        parent_dir,
        dirfd.as_raw_fd(),
        &cdst,
        Some(src_path),
        Some(src_fd.as_raw_fd()),
        dir_st.dev_id(),
        mode,
        read_only,
        backend,
    );

    let resumed = if was_running {
        matches!(
            ch_http_req(sdir_fd.as_raw_fd(), sdir_uid, &sleaf, "PUT", "/api/v1/vm.resume", 5000),
            Ok((200 | 204, _))
        )
    } else {
        true
    };
    let pause_ms = t0.elapsed().as_secs_f64() * 1000.0;
    if let Some(m) = old_mask {
        sys::restore_signals(&m);
    }

    match (snap_res, resumed) {
        (Ok(()), true) => Ok(LiveSnapResult { pause_ms, was_running, resumed }),
        (Ok(()), false) => Err(OpErr::new(EPROTO, "snapshot created, but CH vm.resume failed (VM remains PAUSED)")),
        (Err(e), true) => Err(e),
        (Err(e), false) => Err(OpErr::new(
            e.errno,
            format!("{} (WARNING: CH vm.resume ALSO failed — VM remains PAUSED!)", e.message),
        )),
    }
}

// =============================================================================
// `/tmp` Remount, Block Geometry, `pread`, Lock & Signal-Safe Secret Line
// =============================================================================

pub fn remount_tmp_exec(allow_exec: bool) -> Result<(), OpErr> {
    let st_tmp = fs::symlink_metadata("/tmp").map_err(|_| OpErr::new(EINVAL, "lstat /tmp failed"))?;
    let st_root = fs::symlink_metadata("/").map_err(|_| OpErr::new(EINVAL, "lstat / failed"))?;
    if !st_tmp.file_type().is_dir() || st_tmp.uid() != 0 || st_tmp.dev() == st_root.dev() {
        return Err(OpErr::new(EINVAL, "/tmp is not a dedicated root-owned mountpoint"));
    }
    let mut flags = MS_REMOUNT | MS_BIND | MS_NODEV | MS_NOSUID;
    if !allow_exec {
        flags |= MS_NOEXEC;
    }
    if let Some(mf) = sys::mount_flags(Path::new("/tmp")) {
        if mf.readonly { flags |= MS_RDONLY; }
        if mf.nodiratime { flags |= MS_NODIRATIME; }
        if mf.noatime { flags |= MS_NOATIME; } else { flags |= MS_RELATIME; }
    } else {
        flags |= MS_RELATIME;
    }
    let target = unsafe { CStr::from_bytes_with_nul_unchecked(b"/tmp\0") };
    if unsafe { sys::mount(ptr::null(), target.as_ptr(), ptr::null(), flags, ptr::null()) } != 0 {
        return Err(OpErr::from_errno("mount(MS_REMOUNT /tmp)", sys::last_errno()));
    }
    Ok(())
}

#[derive(Copy, Clone, Debug)]
pub struct BlkGeometry {
    pub logical_sector: u32,
    pub physical_sector: u32,
    pub alignment_offset: i32,
    pub optimal_io: u32,
}

pub fn blk_geometry(path: &str) -> Result<BlkGeometry, String> {
    let fd = sys::open_fd(Path::new(path), O_RDONLY | O_CLOEXEC | O_NONBLOCK, 0)
        .map_err(|e| format!("open {}: {}", path, io::Error::from_raw_os_error(e)))?;
    let mut log_sec: c_int = 0;
    let mut phys_sec: c_uint = 0;
    if unsafe { sys::ioctl(fd.as_raw_fd(), BLKSSZGET, &mut log_sec) } != 0 {
        return Err("ioctl BLKSSZGET failed".into());
    }
    if unsafe { sys::ioctl(fd.as_raw_fd(), BLKPBSZGET, &mut phys_sec) } != 0 {
        return Err("ioctl BLKPBSZGET failed".into());
    }
    let mut align_off: c_int = 0;
    if unsafe { sys::ioctl(fd.as_raw_fd(), BLKALIGNOFF, &mut align_off) } != 0 {
        align_off = 0;
    }
    let mut opt_io: c_uint = 0;
    if unsafe { sys::ioctl(fd.as_raw_fd(), BLKIOOPT, &mut opt_io) } != 0 {
        opt_io = 0;
    }
    Ok(BlkGeometry {
        logical_sector: log_sec.max(0) as u32,
        physical_sector: phys_sec,
        alignment_offset: align_off,
        optimal_io: opt_io,
    })
}

pub fn pread_bytes(path: &str, offset: u64, len: usize) -> Result<Vec<u8>, String> {
    if len > 262_144 {
        return Err("pread len exceeds 256 KiB cap".into());
    }
    if len == 0 {
        return Ok(Vec::new());
    }
    let fd = sys::open_fd(Path::new(path), O_RDONLY | O_CLOEXEC, 0)
        .map_err(|e| format!("open {}: {}", path, io::Error::from_raw_os_error(e)))?;
    let mut buf = vec![0u8; len];
    let mut got = 0usize;
    while got < len {
        let nr = loop {
            let r = unsafe {
                sys::pread(
                    fd.as_raw_fd(),
                    buf[got..].as_mut_ptr() as *mut c_void,
                    len - got,
                    (offset + got as u64) as i64,
                )
            };
            if r < 0 && sys::last_errno() == EINTR { continue; }
            break r;
        };
        if nr < 0 {
            return Err(format!("pread: {}", io::Error::from_raw_os_error(sys::last_errno())));
        }
        if nr == 0 {
            break;
        }
        got += nr as usize;
    }
    buf.truncate(got);
    Ok(buf)
}

pub fn flock_lock_verified(path: &Path, require_root: bool) -> Option<OwnedFd> {
    let fd = sys::open_fd(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600).ok()?;
    let st = sys::statx_fd(fd.as_raw_fd()).ok()?;
    let want_uid = if require_root { 0 } else { sys::current_euid() };
    if !st.is_reg() || st.stx_uid != want_uid || (st.stx_mode & 0o077) != 0 {
        return None;
    }
    loop {
        if unsafe { sys::flock(fd.as_raw_fd(), LOCK_EX) } == 0 {
            return Some(fd);
        }
        if sys::last_errno() != EINTR {
            return None;
        }
    }
}

pub fn flock_unlock_verified(fd: OwnedFd) {
    let _ = unsafe { sys::flock(fd.as_raw_fd(), LOCK_UN) };
    drop(fd);
}

static SECRET_INTERRUPTED: AtomicI32 = AtomicI32::new(0);

extern "C" fn secret_sig_handler(_sig: c_int) {
    SECRET_INTERRUPTED.store(1, Ordering::SeqCst);
}

pub fn read_secret_line() -> Option<String> {
    SECRET_INTERRUPTED.store(0, Ordering::SeqCst);
    let old_int = sys::install_signal_handler_save(SIGINT, secret_sig_handler, 0).ok();
    let old_term = sys::install_signal_handler_save(SIGTERM, secret_sig_handler, 0).ok();

    let mut orig_tio: Termios = unsafe { zeroed() };
    let is_tty = sys::is_tty(STDIN_FILENO) && unsafe { sys::tcgetattr(STDIN_FILENO, &mut orig_tio) } == 0;
    if is_tty {
        let mut noecho = orig_tio;
        noecho.c_lflag &= !ECHO;
        unsafe { let _ = sys::tcsetattr(STDIN_FILENO, TCSANOW, &noecho); }
    }

    let mut buf = [0u8; 1024];
    let mut len = 0usize;
    let mut ok = true;
    while len < 1023 {
        if SECRET_INTERRUPTED.load(Ordering::SeqCst) != 0 {
            ok = false;
            break;
        }
        let mut ch = 0u8;
        let n = unsafe { sys::read(STDIN_FILENO, &mut ch as *mut u8 as *mut c_void, 1) };
        if n < 0 {
            if sys::last_errno() == EINTR {
                if SECRET_INTERRUPTED.load(Ordering::SeqCst) != 0 {
                    ok = false;
                    break;
                }
                continue;
            }
            ok = false;
            break;
        }
        if n == 0 || ch == b'\n' {
            break;
        }
        if ch != b'\r' {
            buf[len] = ch;
            len += 1;
        }
    }

    if is_tty {
        unsafe {
            let _ = sys::tcsetattr(STDIN_FILENO, TCSANOW, &orig_tio);
            let _ = sys::write(STDERR_FILENO, b"\n".as_ptr() as *const c_void, 1);
        }
    }
    if let Some(o) = old_int { sys::restore_signal_handler(SIGINT, &o); }
    if let Some(o) = old_term { sys::restore_signal_handler(SIGTERM, &o); }

    let out = if ok && SECRET_INTERRUPTED.load(Ordering::SeqCst) == 0 {
        std::str::from_utf8(&buf[..len]).ok().map(|s| s.to_string())
    } else {
        None
    };
    for b in &mut buf {
        unsafe { ptr::write_volatile(b, 0) };
    }
    std::sync::atomic::compiler_fence(Ordering::SeqCst);
    out
}

// =============================================================================
// Substrate Self-Test (QMP Mock, Cloud Hypervisor Mock, Rollback & Sparse Copy)
// =============================================================================

pub fn run_storage_ops_self_test() -> Result<(), String> {
    if sys::statfs_bsize(Path::new("/")).unwrap_or(0) == 0 {
        return Err("statfs_bsize(/) failed".into());
    }
    if sys::mount_flags(Path::new("/")).is_none() {
        return Err("mount_flags(/) failed".into());
    }
    if valid_subvol_leaf("../evil") || valid_subvol_leaf("a/b") || !valid_subvol_leaf("vm1--snap") {
        return Err("valid_subvol_leaf failed".into());
    }

    let tmp = PathBuf::from(format!("/tmp/kikko-sys-ops-test-{}", unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).map_err(|e| e.to_string())?;

    // 1. flock + pread + read_root_file world-writable rejection
    let fpath = tmp.join("luks-mock.bin");
    let lfd = flock_lock_verified(&fpath, false).ok_or("flock_lock_verified failed")?;
    flock_unlock_verified(lfd);
    let mut blob = vec![0u8; 4105];
    blob[..6].copy_from_slice(b"LUKS\xba\xbe");
    blob[4096..4104].copy_from_slice(b"{\"ok\":1}");
    fs::write(&fpath, &blob).map_err(|e| e.to_string())?;
    let _ = fs::set_permissions(&fpath, std::os::unix::fs::PermissionsExt::from_mode(0o666));
    if pread_bytes(&fpath.to_string_lossy(), 0, 6)? != b"LUKS\xba\xbe" {
        let _ = fs::remove_dir_all(&tmp);
        return Err("pread offset 0 failed".into());
    }
    if pread_bytes(&fpath.to_string_lossy(), 4096, 8)? != b"{\"ok\":1}" {
        let _ = fs::remove_dir_all(&tmp);
        return Err("pread offset 4096 failed".into());
    }
    if sys::read_root_file_bytes(&fpath, 65536, false).is_some() {
        let _ = fs::remove_dir_all(&tmp);
        return Err("read_root_file must reject mode 0666".into());
    }

    // 2. Multi-backend copy-fallback: live-deny, cold RO sparse copy + FIFO skip, rollback preserving checkpoint
    let src_dir = tmp.join("vm1");
    let ckpt_dir = tmp.join(".checkpoints");
    fs::create_dir_all(&src_dir).map_err(|e| e.to_string())?;
    fs::create_dir_all(&ckpt_dir).map_err(|e| e.to_string())?;
    fs::write(src_dir.join("root.ext4.img"), b"ORIGINAL_STATE").map_err(|e| e.to_string())?;
    let fifo_c = CString::new(src_dir.join("ignored.fifo").to_string_lossy().as_bytes()).unwrap();
    let _ = unsafe { sys::mkfifo(fifo_c.as_ptr(), 0o600) };

    // Live copy-fallback must fail closed when allow_live_copy=false
    if qmp_live_bch_snapshot(
        "/tmp/nonexistent.sock",
        &ckpt_dir.to_string_lossy(),
        "live-deny",
        &src_dir.to_string_lossy(),
        0o750,
        false,
        false,
        SnapshotBackend::CopyFallback,
        false,
    )
    .is_ok()
    {
        let _ = fs::remove_dir_all(&tmp);
        return Err("copy-fallback live snapshot must fail closed".into());
    }

    // Cold RO snapshot
    bch_subvol_create(
        &ckpt_dir.to_string_lossy(),
        "vm1--c1",
        Some(&src_dir.to_string_lossy()),
        0o750,
        true,
        false,
        SnapshotBackend::CopyFallback,
    )
    .map_err(|e| e.message)?;
    if ckpt_dir.join("vm1--c1/ignored.fifo").exists() {
        let _ = fs::remove_dir_all(&tmp);
        return Err("FIFO should be skipped during snapshot clone".into());
    }

    // Mutate live state, then rollback and verify restoration + checkpoint preserved
    fs::write(src_dir.join("root.ext4.img"), b"MUTATED_STATE").map_err(|e| e.to_string())?;
    let _ = bch_subvol_rollback(
        &tmp.to_string_lossy(),
        &ckpt_dir.to_string_lossy(),
        "vm1",
        "vm1--c1",
        0o750,
        false,
        SnapshotBackend::CopyFallback,
    )
    .map_err(|e| e.message)?;
    let restored = fs::read(src_dir.join("root.ext4.img")).map_err(|e| e.to_string())?;
    if restored != b"ORIGINAL_STATE" || !ckpt_dir.join("vm1--c1/root.ext4.img").exists() {
        let _ = fs::remove_dir_all(&tmp);
        return Err("rollback did not restore original state or preserve checkpoint".into());
    }
    bch_subvol_destroy(&ckpt_dir.to_string_lossy(), "vm1--c1", false, SnapshotBackend::CopyFallback)
        .map_err(|e| e.message)?;

    // 3. Local mock QMP server test (async event skipping + guaranteed cont)
    let qmp_sock = tmp.join("qmp.sock");
    let qsrv = sys::bind_unix_listener(&qmp_sock.to_string_lossy(), 0o600, 4)
        .map_err(|e| format!("bind qmp: {}", e))?;
    let qh = thread::spawn(move || {
        let mut pfd = PollFd { fd: qsrv.as_raw_fd(), events: POLLIN, revents: 0 };
        if unsafe { sys::poll(&mut pfd, 1, 3000) } > 0 {
            let cfd_raw = unsafe { sys::accept4(qsrv.as_raw_fd(), ptr::null_mut(), ptr::null_mut(), sys::SOCK_CLOEXEC) };
            if cfd_raw >= 0 {
                let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };
                let _ = send_all_timeout(cfd.as_raw_fd(), b"{\"QMP\":{\"version\":{}}}\r\n", 1000);
                let mut lr = LineReader::new();
                if lr.read_line(cfd.as_raw_fd(), 1000).is_ok() {
                    let _ = send_all_timeout(cfd.as_raw_fd(), b"{\"return\":{}}\r\n", 1000);
                }
                if lr.read_line(cfd.as_raw_fd(), 1000).is_ok() {
                    let _ = send_all_timeout(cfd.as_raw_fd(), b"{\"return\":{\"running\":true,\"status\":\"running\"}}\r\n", 1000);
                }
                if lr.read_line(cfd.as_raw_fd(), 1000).is_ok() {
                    let _ = send_all_timeout(cfd.as_raw_fd(), b"{\"event\":\"STOP\"}\r\n{\"return\":{}}\r\n", 1000);
                }
                if lr.read_line(cfd.as_raw_fd(), 1000).is_ok() {
                    let _ = send_all_timeout(cfd.as_raw_fd(), b"{\"event\":\"RESUME\"}\r\n{\"return\":{}}\r\n", 1000);
                }
            }
        }
    });
    let qres = qmp_live_bch_snapshot(
        &qmp_sock.to_string_lossy(),
        &ckpt_dir.to_string_lossy(),
        "vm1--qmp",
        &src_dir.to_string_lossy(),
        0o750,
        false,
        false,
        SnapshotBackend::CopyFallback,
        true,
    )
    .map_err(|e| format!("mock QMP snapshot failed: {}", e.message))?;
    let _ = qh.join();
    if !qres.was_running || !qres.resumed {
        let _ = fs::remove_dir_all(&tmp);
        return Err("mock QMP did not stop/resume".into());
    }

    // 4. Local mock Cloud Hypervisor HTTP/1.1 server test
    let ch_sock = tmp.join("ch-api.sock");
    let csrv = sys::bind_unix_listener(&ch_sock.to_string_lossy(), 0o600, 4)
        .map_err(|e| format!("bind ch: {}", e))?;
    let chh = thread::spawn(move || {
        for resp in [
            "HTTP/1.1 200 OK\r\nContent-Length: 19\r\n\r\n{\"state\":\"Running\"}",
            "HTTP/1.1 204 No Content\r\n\r\n",
            "HTTP/1.1 204 No Content\r\n\r\n",
        ] {
            let mut pfd = PollFd { fd: csrv.as_raw_fd(), events: POLLIN, revents: 0 };
            if unsafe { sys::poll(&mut pfd, 1, 3000) } > 0 {
                let cfd_raw = unsafe { sys::accept4(csrv.as_raw_fd(), ptr::null_mut(), ptr::null_mut(), sys::SOCK_CLOEXEC) };
                if cfd_raw >= 0 {
                    let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };
                    let mut buf = [0u8; 512];
                    let _ = unsafe { sys::recv(cfd.as_raw_fd(), buf.as_mut_ptr() as *mut c_void, buf.len(), 0) };
                    let _ = send_all_timeout(cfd.as_raw_fd(), resp.as_bytes(), 1000);
                }
            }
        }
    });
    let cres = ch_live_bch_snapshot(
        &ch_sock.to_string_lossy(),
        &ckpt_dir.to_string_lossy(),
        "vm1--ch",
        &src_dir.to_string_lossy(),
        0o750,
        false,
        false,
        SnapshotBackend::CopyFallback,
        true,
    )
    .map_err(|e| format!("mock CH snapshot failed: {}", e.message))?;
    let _ = chh.join();
    let _ = fs::remove_dir_all(&tmp);
    if !cres.was_running || !cres.resumed {
        return Err("mock CH did not pause/resume".into());
    }
    if build_subvol_create_args(None, "/var/lib/ai-vms/vm1", false)
        != vec!["subvolume", "create", "/var/lib/ai-vms/vm1"]
    {
        return Err("subvol create argv mismatch".into());
    }
    if build_subvol_create_args(Some("/"), "/.snapshots/s1", true)
        != vec!["subvolume", "snapshot", "-r", "/", "/.snapshots/s1"]
    {
        return Err("subvol ro snapshot argv mismatch".into());
    }
    if build_subvol_delete_args("/.snapshots/s1")
        != vec!["subvolume", "delete", "/.snapshots/s1"]
    {
        return Err("subvol delete argv mismatch".into());
    }
    if SnapshotBackend::from_str("btrfs-subvol") != SnapshotBackend::BtrfsSubvol
        || SnapshotBackend::from_str("bcachefs-subvol") != SnapshotBackend::BcachefsSubvol
        || SnapshotBackend::BtrfsSubvol.as_str() != "btrfs-subvol"
    {
        return Err("SnapshotBackend BtrfsSubvol mapping mismatch".into());
    }
    if build_lvm_thin_snap_create_args("vg0", "root", "root-pre-upgrade")
        != vec!["-s", "-ky", "-p", "r", "-n", "root-pre-upgrade", "vg0/root"]
    {
        return Err("lvm thin snap create argv mismatch".into());
    }
    if build_lvm_thin_snap_remove_args("vg0", "root-pre-upgrade")
        != vec!["-f", "vg0/root-pre-upgrade"]
    {
        return Err("lvm thin snap remove argv mismatch".into());
    }
    if classify_subvol_cli_errno("ERROR: not a btrfs filesystem: /tmp") != ENOTTY
        || classify_subvol_cli_errno("Inappropriate ioctl for device") != ENOTTY
        || classify_subvol_cli_errno("ERROR: File exists") != EEXIST
        || classify_subvol_cli_errno("permission denied") != EIO
    {
        return Err("classify_subvol_cli_errno mismatch".into());
    }
    Ok(())
}
