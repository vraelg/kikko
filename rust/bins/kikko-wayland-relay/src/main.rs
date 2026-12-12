//! Kikko Static-PIE musl AF_UNIX Wayland Security-Context & Clipboard-Stripping Relay.
//!
//! Bridges `<listen-sock>` to the Host `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` socket while
//! preserving ancillary `SCM_RIGHTS` file descriptors (`dmabuf` / `wl_shm` `memfd`s).
//!
//! Security capabilities (zero external Wayland libraries):
//!   1. `--secctx <engine>:<app_id>:<instance_id>`: pure wire `wp_security_context_manager_v1`
//!      handshake, failing closed if unsupported.
//!   2. `--no-clipboard`: Wayland wire frame filter stripping all 5 clipboard/selection
//!      globals and failing closed on direct bind or `MAX_REGISTRY_IDS` overflow, while
//!      strictly preserving `SCM_RIGHTS` FD framing invariants.
//!   3. `--no-gpu`: Wayland wire frame filter stripping GPU/DMABUF globals
//!      (`zwp_linux_dmabuf_v1`, `wl_drm`, `wp_linux_drm_syncobj_manager_v1`) and failing
//!      closed on direct bind so a compromised `waypipe` peer cannot reach Host GPU drivers.
//!   4. `--title-prefix <pfx>` / `--app-id-prefix <pfx>`: tracks `xdg_wm_base` ->
//!      `xdg_surface` -> `xdg_toplevel` on the wire, strips C0/C1/bidi spoof characters
//!      from window titles, and enforces unforgeable title & `app_id` prefixes.
//!   5. `--peer-uid <uid>`: kernel `SO_PEERCRED` peer UID enforcement.

use std::collections::VecDeque;
use std::ffi::{c_int, c_void};
use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::process;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, EINTR, MAX_SCM_FDS, POLLERR, POLLHUP, POLLIN, POLLNVAL,
    POLLOUT, PollFd, SHUT_WR, SIGINT, SIGTERM, SOCK_CLOEXEC, SOCK_NONBLOCK,
};
use kikko_wl_proto::{
    self as wl, is_clipboard_interface, is_gpu_interface, is_host_core_allowed,
    wire::{push_u32_ne, read_u32_ne, wl_decode_string, wl_decode_string_lossy, wl_push_string},
};

const MAX_PAIRS: usize = 64;
const DATA_BUF_LEN: usize = 65536;
const MAX_MSGS_PER_TURN: usize = 16;
const MAX_REGISTRY_IDS: usize = 32;
const MAX_BLOCKED_GLOBALS: usize = 512;
const MAX_ALLOWED_GLOBALS: usize = 256;
const MAX_XDG_IDS: usize = 128;
const MAX_HELD_INCOMPLETE_FDS: usize = 32;
const PARSE_BUF_CAP: usize = DATA_BUF_LEN * 2;
const SECCTX_TIMEOUT: Duration = Duration::from_millis(3000);

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop_sig(_sig: c_int) {
    STOP.store(true, Ordering::Relaxed);
}

fn is_regular_file_fd(fd: &OwnedFd) -> bool {
    let f = std::mem::ManuallyDrop::new(unsafe { fs::File::from_raw_fd(fd.as_raw_fd()) });
    f.metadata().map(|m| m.is_file()).unwrap_or(false)
}

#[derive(Clone, Default)]
struct RelayPolicy {
    allowlist: bool,
    no_clipboard: bool,
    no_gpu: bool,
    no_fullscreen: bool,
    title_prefix: Option<String>,
    app_id_prefix: Option<String>,
}

impl RelayPolicy {
    fn is_filtering(&self) -> bool {
        self.allowlist
            || self.no_clipboard
            || self.no_gpu
            || self.no_fullscreen
            || self.title_prefix.is_some()
            || self.app_id_prefix.is_some()
    }

    /// True when XML-verified non-clipboard/non-GPU allowlist guarantees
    /// `wl_shm.create_pool` (1 `S_ISREG` FD) is the sole Client->Server FD request.
    fn strict_client_fds(&self) -> bool {
        self.allowlist && self.no_gpu && self.no_clipboard
    }

    fn is_blocked_interface(&self, iface: &str) -> bool {
        if (self.no_clipboard && is_clipboard_interface(iface))
            || (self.no_gpu && is_gpu_interface(iface))
        {
            return true;
        }
        if self.allowlist {
            return !is_host_core_allowed(iface);
        }
        false
    }
}

fn is_unsafe_title_char(ch: char) -> bool {
    let cp = ch as u32;
    cp < 0x20
        || cp == 0x7F
        || (0x80..=0x9F).contains(&cp)
        || (0x200B..=0x200F).contains(&cp)
        || (0x2028..=0x202E).contains(&cp)
        || (0x2066..=0x2069).contains(&cp)
        || (0xE0000..=0xE007F).contains(&cp)
        || matches!(cp, 0x034F | 0x061C | 0xFEFF)
}

fn sanitize_window_title(raw: &str, prefix: &str) -> String {
    let clean: String = raw
        .chars()
        .filter(|&c| !is_unsafe_title_char(c))
        .take(256)
        .collect();
    let trimmed = clean.strip_prefix(prefix).unwrap_or(&clean);
    let mut out = String::with_capacity(prefix.len() + trimmed.len());
    out.push_str(prefix);
    out.push_str(trimmed);
    out
}

fn sanitize_window_app_id(raw: &str, prefix: &str) -> String {
    let stripped = raw.strip_prefix(prefix).unwrap_or(raw);
    let clean: String = stripped
        .bytes()
        .filter(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
        .take(128)
        .map(|b| b as char)
        .collect();
    let tail = if clean.is_empty() { "app" } else { &clean };
    let mut out = String::with_capacity(prefix.len() + tail.len());
    out.push_str(prefix);
    out.push_str(tail);
    out
}

fn encode_wl_string_request(obj: u32, op: u16, s: &str) -> Vec<u8> {
    let mut frame = Vec::with_capacity(16 + s.len());
    push_u32_ne(&mut frame, obj);
    push_u32_ne(&mut frame, 0);
    wl_push_string(&mut frame, s);
    let total = frame.len() as u32;
    frame[4..8].copy_from_slice(&((total << 16) | (op as u32)).to_ne_bytes());
    frame
}

// =============================================================================
// Outbound Queues & Stream Buffers (RAII OwnedFd — Zero FD Leaks)
// =============================================================================

struct OutQueue {
    data: Vec<u8>,
    off: usize,
    fds: Vec<OwnedFd>,
}

impl OutQueue {
    fn new() -> Self {
        Self { data: Vec::new(), off: 0, fds: Vec::new() }
    }

    fn has_pending(&self) -> bool {
        self.off < self.data.len() || !self.fds.is_empty()
    }

    fn clear(&mut self) {
        self.fds.clear();
        self.data.clear();
        self.off = 0;
    }
}

struct WlStreamBuf {
    data: Vec<u8>,
    fds: VecDeque<OwnedFd>,
}

impl WlStreamBuf {
    fn new() -> Self {
        Self { data: Vec::with_capacity(4096), fds: VecDeque::new() }
    }
}

struct RelayPair {
    a: OwnedFd,
    b: OwnedFd,
    a_eof: bool,
    b_eof: bool,
    a_wr_closed: bool,
    b_wr_closed: bool,
    a_to_b: OutQueue,
    b_to_a: OutQueue,
    a_rx: Option<WlStreamBuf>,
    b_rx: Option<WlStreamBuf>,
    registry_ids: Vec<u32>,
    blocked_globals: Vec<u32>,
    allowed_globals: Vec<(u32, String)>,
    shm_ids: Vec<u32>,
    xdg_wm_base_ids: Vec<u32>,
    xdg_surface_ids: Vec<u32>,
    xdg_toplevel_ids: Vec<u32>,
    pending_delete_ids: Vec<u32>,
}

impl RelayPair {
    fn new(a: OwnedFd, b: OwnedFd) -> Self {
        Self {
            a,
            b,
            a_eof: false,
            b_eof: false,
            a_wr_closed: false,
            b_wr_closed: false,
            a_to_b: OutQueue::new(),
            b_to_a: OutQueue::new(),
            a_rx: None,
            b_rx: None,
            registry_ids: Vec::new(),
            blocked_globals: Vec::new(),
            allowed_globals: Vec::new(),
            shm_ids: Vec::new(),
            xdg_wm_base_ids: Vec::new(),
            xdg_surface_ids: Vec::new(),
            xdg_toplevel_ids: Vec::new(),
            pending_delete_ids: Vec::new(),
        }
    }

    fn has_registry_id(&self, id: u32) -> bool {
        self.registry_ids.contains(&id)
    }

    fn is_tracked_or_pending(&self, id: u32) -> bool {
        self.registry_ids.contains(&id)
            || self.shm_ids.contains(&id)
            || self.xdg_wm_base_ids.contains(&id)
            || self.xdg_surface_ids.contains(&id)
            || self.xdg_toplevel_ids.contains(&id)
            || self.pending_delete_ids.contains(&id)
    }

    fn add_shm_id(&mut self, id: u32) -> bool {
        if id == 0 || self.is_tracked_or_pending(id) || self.shm_ids.len() >= MAX_XDG_IDS {
            return false;
        }
        self.shm_ids.push(id);
        true
    }

    fn retire_shm_id(&mut self, id: u32) -> bool {
        if let Some(pos) = self.shm_ids.iter().position(|&x| x == id) {
            self.shm_ids.swap_remove(pos);
        }
        if !self.pending_delete_ids.contains(&id) {
            if self.pending_delete_ids.len() >= MAX_XDG_IDS * 4 {
                return false;
            }
            self.pending_delete_ids.push(id);
        }
        true
    }

    fn add_allowed_global(&mut self, name: u32, iface: &str) -> bool {
        if let Some((_, existing)) = self.allowed_globals.iter().find(|(n, _)| *n == name) {
            return existing == iface;
        }
        if self.allowed_globals.len() >= MAX_ALLOWED_GLOBALS {
            return false;
        }
        self.allowed_globals.push((name, iface.to_string()));
        true
    }

    fn has_allowed_global(&self, name: u32, iface: &str) -> bool {
        self.allowed_globals.iter().any(|(n, i)| *n == name && i == iface)
    }

    fn remove_allowed_global(&mut self, name: u32) {
        if let Some(pos) = self.allowed_globals.iter().position(|(n, _)| *n == name) {
            self.allowed_globals.swap_remove(pos);
        }
    }

    fn add_registry_id(&mut self, id: u32) -> bool {
        if id == 0 || self.is_tracked_or_pending(id) || self.registry_ids.len() >= MAX_REGISTRY_IDS {
            return false;
        }
        self.registry_ids.push(id);
        true
    }

    fn add_xdg_wm_base_id(&mut self, id: u32) -> bool {
        if id == 0 || self.is_tracked_or_pending(id) || self.xdg_wm_base_ids.len() >= MAX_XDG_IDS {
            return false;
        }
        self.xdg_wm_base_ids.push(id);
        true
    }

    fn add_xdg_surface_id(&mut self, id: u32) -> bool {
        if id == 0 || self.is_tracked_or_pending(id) || self.xdg_surface_ids.len() >= MAX_XDG_IDS {
            return false;
        }
        self.xdg_surface_ids.push(id);
        true
    }

    fn add_xdg_toplevel_id(&mut self, id: u32) -> bool {
        if id == 0 || self.is_tracked_or_pending(id) || self.xdg_toplevel_ids.len() >= MAX_XDG_IDS {
            return false;
        }
        self.xdg_toplevel_ids.push(id);
        true
    }

    fn retire_xdg_id(&mut self, id: u32) -> bool {
        if let Some(pos) = self.xdg_wm_base_ids.iter().position(|&x| x == id) {
            self.xdg_wm_base_ids.swap_remove(pos);
        }
        if let Some(pos) = self.xdg_surface_ids.iter().position(|&x| x == id) {
            self.xdg_surface_ids.swap_remove(pos);
        }
        if let Some(pos) = self.xdg_toplevel_ids.iter().position(|&x| x == id) {
            self.xdg_toplevel_ids.swap_remove(pos);
        }
        if !self.pending_delete_ids.contains(&id) {
            if self.pending_delete_ids.len() >= MAX_XDG_IDS * 4 {
                return false;
            }
            self.pending_delete_ids.push(id);
        }
        true
    }

    /// Server `wl_display.delete_id(id)` only retires IDs previously destroyed by the client.
    /// Live `wl_registry` (which has no destructor) and live `xdg_*` objects are NEVER evicted
    /// by an in-flight `delete_id` from an earlier pipelined object, defeating ID-reuse desync.
    fn on_server_delete_id(&mut self, id: u32) {
        if let Some(pos) = self.pending_delete_ids.iter().position(|&x| x == id) {
            self.pending_delete_ids.swap_remove(pos);
        }
    }

    fn has_blocked_global(&self, name: u32) -> bool {
        self.blocked_globals.contains(&name)
    }

    fn add_blocked_global(&mut self, name: u32) -> bool {
        if self.has_blocked_global(name) {
            return true;
        }
        if self.blocked_globals.len() >= MAX_BLOCKED_GLOBALS {
            return false;
        }
        self.blocked_globals.push(name);
        true
    }
}

// =============================================================================
// wp_security_context_manager_v1 Handshake
// =============================================================================

fn wl_send_all(fd: RawFd, buf: &[u8], fds: &[RawFd], deadline: Instant) -> bool {
    let mut off = 0usize;
    let mut sent_fds = false;
    while off < buf.len() || (!sent_fds && !fds.is_empty()) {
        let cur_fds = if !sent_fds { fds } else { &[] };
        match sys::sendmsg_with_fds(fd, &buf[off..], cur_fds) {
            Ok(w) => {
                if w == 0 && off < buf.len() {
                    return false;
                }
                sent_fds = true;
                off += w;
            }
            Err(EINTR) => continue,
            Err(EAGAIN) => {
                let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
                let pr = loop {
                    let now = Instant::now();
                    if now >= deadline {
                        return false;
                    }
                    let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
                    pfd.revents = 0;
                    let r = unsafe { sys::poll(&mut pfd, 1, rem) };
                    if r < 0 && sys::last_errno() == EINTR {
                        continue;
                    }
                    break r;
                };
                if pr <= 0 {
                    return false;
                }
            }
            Err(_) => return false,
        }
    }
    true
}

fn wl_send_msg_u32(fd: RawFd, obj_id: u32, opcode: u16, arg0: u32, fds: &[RawFd], deadline: Instant) -> bool {
    let mut buf = Vec::with_capacity(12);
    push_u32_ne(&mut buf, obj_id);
    push_u32_ne(&mut buf, (12u32 << 16) | opcode as u32);
    push_u32_ne(&mut buf, arg0);
    wl_send_all(fd, &buf, fds, deadline)
}

fn wl_send_msg_empty(fd: RawFd, obj_id: u32, opcode: u16, deadline: Instant) -> bool {
    let mut buf = Vec::with_capacity(8);
    push_u32_ne(&mut buf, obj_id);
    push_u32_ne(&mut buf, (8u32 << 16) | opcode as u32);
    wl_send_all(fd, &buf, &[], deadline)
}

fn wl_send_msg_str(fd: RawFd, obj_id: u32, opcode: u16, s: &str, deadline: Instant) -> bool {
    if s.len() > 480 {
        return false;
    }
    let mut buf = Vec::with_capacity(64);
    push_u32_ne(&mut buf, obj_id);
    push_u32_ne(&mut buf, 0);
    wl_push_string(&mut buf, s);
    let total = buf.len() as u32;
    buf[4..8].copy_from_slice(&((total << 16) | opcode as u32).to_ne_bytes());
    wl_send_all(fd, &buf, &[], deadline)
}

fn wl_send_registry_bind(
    fd: RawFd,
    reg_id: u32,
    name: u32,
    iface: &str,
    version: u32,
    new_id: u32,
    deadline: Instant,
) -> bool {
    let mut buf = Vec::with_capacity(64);
    push_u32_ne(&mut buf, reg_id);
    push_u32_ne(&mut buf, 0);
    push_u32_ne(&mut buf, name);
    wl_push_string(&mut buf, iface);
    push_u32_ne(&mut buf, version);
    push_u32_ne(&mut buf, new_id);
    let total = buf.len() as u32;
    buf[4..8].copy_from_slice(&(total << 16).to_ne_bytes());
    wl_send_all(fd, &buf, &[], deadline)
}

fn wl_roundtrip_events(
    wl_fd: RawFd,
    rt: &mut Vec<u8>,
    reg_id: u32,
    wait_cb_id: u32,
    mut out_secctx: Option<&mut (u32, u32)>,
    deadline: Instant,
) -> bool {
    loop {
        let mut pos = 0usize;
        while pos + 8 <= rt.len() {
            let obj = read_u32_ne(rt, pos);
            let sz_op = read_u32_ne(rt, pos + 4);
            let op = (sz_op & 0xFFFF) as u16;
            let sz = (sz_op >> 16) as usize;
            if sz < 8 || (sz & 3) != 0 {
                return false;
            }
            if pos + sz > rt.len() {
                break;
            }
            let msg = &rt[pos..pos + sz];
            if obj == 1 && op == 0 {
                let errmsg = if sz >= 20 {
                    wl_decode_string(msg, 16).map(|(s, _)| s)
                } else {
                    None
                };
                eprintln!(
                    "kikko-wayland-relay: compositor wl_display.error: {}",
                    errmsg.unwrap_or("(malformed)")
                );
                return false;
            }
            if let Some(ref mut target) = out_secctx {
                if obj == reg_id && op == 0 && sz >= 20 {
                    let gname = read_u32_ne(msg, 8);
                    if let Some((giface, next_off)) = wl_decode_string(msg, 12) {
                        if next_off + 4 <= sz && giface == "wp_security_context_manager_v1" {
                            let gver = read_u32_ne(msg, next_off);
                            **target = (gname, gver);
                        }
                    }
                }
            }
            pos += sz;
            if obj == wait_cb_id && op == 0 {
                rt.drain(..pos);
                return true;
            }
        }
        if pos > 0 {
            rt.drain(..pos);
        }
        if rt.len() >= 16384 {
            return false;
        }

        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd: wl_fd, events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, rem) };
        if pr < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            return false;
        }
        if pr == 0 {
            return false;
        }

        let mut chunk = [0u8; 4096];
        let max_r = (16384 - rt.len()).min(chunk.len());
        match sys::recvmsg_with_fds(wl_fd, &mut chunk[..max_r]) {
            Ok(res) => {
                // Received FDs during roundtrip are dropped/closed automatically
                if res.nbytes == 0 {
                    return false;
                }
                rt.extend_from_slice(&chunk[..res.nbytes]);
            }
            Err(EINTR) | Err(EAGAIN) => continue,
            Err(_) => return false,
        }
    }
}

fn secctx_handshake_on_fd(
    wl_fd: RawFd,
    secctx_listen_fd: RawFd,
    close_rd_fd: RawFd,
    engine: &str,
    app_id: &str,
    instance_id: &str,
) -> bool {
    let deadline = Instant::now() + SECCTX_TIMEOUT;
    let mut rt = Vec::with_capacity(4096);

    if !wl_send_msg_u32(wl_fd, 1, 1, 2, &[], deadline) { return false; }
    if !wl_send_msg_u32(wl_fd, 1, 0, 3, &[], deadline) { return false; }

    let mut mgr = (0u32, 0u32);
    if !wl_roundtrip_events(wl_fd, &mut rt, 2, 3, Some(&mut mgr), deadline) {
        return false;
    }
    if mgr.0 == 0 || mgr.1 < 1 {
        eprintln!("kikko-wayland-relay: compositor does not advertise wp_security_context_manager_v1");
        return false;
    }

    if !wl_send_registry_bind(wl_fd, 2, mgr.0, "wp_security_context_manager_v1", 1, 4, deadline) {
        return false;
    }
    if !wl_send_msg_u32(wl_fd, 4, 1, 5, &[secctx_listen_fd, close_rd_fd], deadline) {
        return false;
    }
    if !engine.is_empty() && !wl_send_msg_str(wl_fd, 5, 1, engine, deadline) { return false; }
    if !app_id.is_empty() && !wl_send_msg_str(wl_fd, 5, 2, app_id, deadline) { return false; }
    if !instance_id.is_empty() && !wl_send_msg_str(wl_fd, 5, 3, instance_id, deadline) { return false; }
    if !wl_send_msg_empty(wl_fd, 5, 4, deadline) { return false; } // commit
    if !wl_send_msg_empty(wl_fd, 5, 0, deadline) { return false; } // destroy
    if !wl_send_msg_u32(wl_fd, 1, 0, 6, &[], deadline) { return false; } // wl_display.sync(6)

    wl_roundtrip_events(wl_fd, &mut rt, 2, 6, None, deadline)
}

fn setup_security_context(
    upstream_path: &str,
    engine: &str,
    app_id: &str,
    instance_id: &str,
) -> Result<(String, OwnedFd), String> {
    use std::os::unix::fs::PermissionsExt;
    let pid = unsafe { sys::getpid() };
    let uid = unsafe { sys::getuid() };
    let xdg = std::env::var("XDG_RUNTIME_DIR")
        .map_err(|_| "XDG_RUNTIME_DIR is unset (refusing predictable /tmp secctx socket fallback)".to_string())?;
    if !xdg.starts_with('/') {
        return Err("XDG_RUNTIME_DIR must be an absolute path".into());
    }
    let xdg_meta = fs::symlink_metadata(&xdg)
        .map_err(|e| format!("lstat XDG_RUNTIME_DIR '{}': {}", xdg, e))?;
    if xdg_meta.file_type().is_symlink() || !xdg_meta.is_dir() {
        return Err("XDG_RUNTIME_DIR must be a real directory (not a symlink)".into());
    }
    if xdg_meta.uid() != uid || (xdg_meta.permissions().mode() & 0o077) != 0 {
        return Err("XDG_RUNTIME_DIR must be owned by current UID with mode 0700".into());
    }
    let sock_path = format!("{}/.kikko-secctx-{}.sock", xdg.trim_end_matches('/'), pid);
    if sock_path.len() >= 108 {
        return Err("secctx socket path too long".into());
    }
    let secctx_listen = sys::bind_unix_listener(&sock_path, 0o600, 32)
        .map_err(|e| format!("secctx bind failed: errno {}", e))?;
    let (close_rd, close_wr) = match sys::pipe2_cloexec() {
        Ok(p) => p,
        Err(e) => {
            let _ = fs::remove_file(&sock_path);
            return Err(format!("pipe2 failed: errno {}", e));
        }
    };
    let wl_fd = match sys::connect_unix_stream_verified(upstream_path, true, 2000, Some(uid)) {
        Ok(fd) => fd,
        Err(_) => {
            let _ = fs::remove_file(&sock_path);
            return Err(format!("failed to connect to upstream Wayland socket '{}'", upstream_path));
        }
    };

    let ok = secctx_handshake_on_fd(
        wl_fd.as_raw_fd(),
        secctx_listen.as_raw_fd(),
        close_rd.as_raw_fd(),
        engine,
        app_id,
        instance_id,
    );
    drop(wl_fd);
    drop(secctx_listen);
    drop(close_rd);
    if !ok {
        let _ = fs::remove_file(&sock_path);
        return Err("wp_security_context_manager_v1 handshake failed".into());
    }
    Ok((sock_path, close_wr))
}

// =============================================================================
// Queue Flush & Wayland Frame Filter
// =============================================================================

enum FlushRes {
    Done,
    Again,
    Error,
}

/// Match `libwayland-server`'s `MAX_FDS_OUT = 28` (`src/connection.c`) so batched
/// `SCM_RIGHTS` flushes NEVER trigger `MSG_CTRUNC` in the Host compositor.
const LIBWAYLAND_MAX_FDS_OUT: usize = 28;

fn flush_queue(dst_fd: RawFd, q: &mut OutQueue) -> FlushRes {
    while q.has_pending() {
        let slice = if q.off < q.data.len() { &q.data[q.off..] } else { &[] };
        let fd_batch = q.fds.len().min(LIBWAYLAND_MAX_FDS_OUT);
        let needs_more_fd_batches = q.fds.len() > fd_batch;
        // Linux requires >= 1 byte per sendmsg carrying SCM_RIGHTS. When splitting >28 FDs
        // across multiple sendmsg calls, reserve at least 1 byte for each subsequent batch.
        let send_slice = if needs_more_fd_batches {
            let rem_batches = (q.fds.len() - fd_batch + LIBWAYLAND_MAX_FDS_OUT - 1) / LIBWAYLAND_MAX_FDS_OUT;
            if slice.len() <= rem_batches {
                q.clear();
                return FlushRes::Error;
            }
            &slice[..1]
        } else {
            slice
        };
        let raw_fds: Vec<RawFd> = q.fds[..fd_batch].iter().map(|f| f.as_raw_fd()).collect();
        match sys::sendmsg_with_fds(dst_fd, send_slice, &raw_fds) {
            Ok(w) => {
                if w == 0 && !send_slice.is_empty() {
                    q.clear();
                    return FlushRes::Error;
                }
                if fd_batch > 0 {
                    q.fds.drain(..fd_batch);
                }
                q.off += w;
                if q.off >= q.data.len() && q.fds.is_empty() {
                    q.clear();
                }
            }
            Err(EINTR) => continue,
            Err(EAGAIN) => return FlushRes::Again,
            Err(_) => {
                q.clear();
                return FlushRes::Error;
            }
        }
    }
    FlushRes::Done
}

fn filter_wayland_frames(
    pair: &mut RelayPair,
    from_client: bool,
    policy: &RelayPolicy,
    sb: &mut WlStreamBuf,
) -> Option<(Vec<u8>, Vec<OwnedFd>)> {
    let mut pos = 0usize;
    let mut out = Vec::with_capacity(sb.data.len());
    let mut out_fds: Vec<OwnedFd> = Vec::new();
    let track_xdg = policy.title_prefix.is_some() || policy.app_id_prefix.is_some() || policy.no_fullscreen;
    let strict_fds = from_client && policy.strict_client_fds();

    while pos + 8 <= sb.data.len() {
        let obj = read_u32_ne(&sb.data, pos);
        let sz_op = read_u32_ne(&sb.data, pos + 4);
        let op = (sz_op & 0xFFFF) as u16;
        let sz = (sz_op >> 16) as usize;

        if sz < 8 || (sz & 3) != 0 {
            return None;
        }
        if pos + sz > sb.data.len() {
            break;
        }
        let msg = &sb.data[pos..pos + sz];
        let mut drop_frame = false;
        let mut rewritten: Option<Vec<u8>> = None;
        let mut extra_frames: Vec<Vec<u8>> = Vec::new();

        if from_client {
            if obj == 1 && op == wl::wl_display::REQ_GET_REGISTRY {
                // Fail closed on padded/truncated wl_display.get_registry (libwayland-server ignores trailing words)
                if sz != wl::wl_display::REQ_GET_REGISTRY_SIZE {
                    eprintln!(
                        "kikko-wayland-relay: rejected malformed wl_display.get_registry (sz={})",
                        sz
                    );
                    return None;
                }
                let new_reg = read_u32_ne(msg, 8);
                if !pair.add_registry_id(new_reg) {
                    eprintln!(
                        "kikko-wayland-relay: rejected wl_display.get_registry id/overflow (id={})",
                        new_reg
                    );
                    return None;
                }
            } else if pair.has_registry_id(obj) && op == wl::wl_registry::REQ_BIND {
                if sz < 24 {
                    eprintln!(
                        "kikko-wayland-relay: rejected malformed wl_registry.bind (sz={})",
                        sz
                    );
                    return None;
                }
                let gname = read_u32_ne(msg, 8);
                match wl_decode_string(msg, 12) {
                    Some((giface, next_off)) if next_off + 8 == sz => {
                        if pair.has_blocked_global(gname) || policy.is_blocked_interface(giface) {
                            eprintln!(
                                "kikko-wayland-relay: rejected blocked wl_registry.bind ({}, name={})",
                                giface, gname
                            );
                            return None;
                        }
                        if policy.allowlist && !pair.has_allowed_global(gname, giface) {
                            eprintln!(
                                "kikko-wayland-relay: rejected unadvertised wl_registry.bind ({}, name={})",
                                giface, gname
                            );
                            return None;
                        }
                        let new_id = read_u32_ne(msg, next_off + 4);
                        if strict_fds && giface == wl::wl_shm::INTERFACE {
                            if !pair.add_shm_id(new_id) {
                                eprintln!(
                                    "kikko-wayland-relay: rejected wl_shm bind id/overflow (id={})",
                                    new_id
                                );
                                return None;
                            }
                        }
                        if track_xdg && giface == wl::xdg_wm_base::INTERFACE {
                            if !pair.add_xdg_wm_base_id(new_id) {
                                eprintln!(
                                    "kikko-wayland-relay: rejected xdg_wm_base bind id/overflow (id={})",
                                    new_id
                                );
                                return None;
                            }
                        }
                    }
                    _ => {
                        eprintln!(
                            "kikko-wayland-relay: rejected malformed wl_registry.bind (name={})",
                            gname
                        );
                        return None;
                    }
                }
            } else if strict_fds && pair.shm_ids.contains(&obj) {
                if op == wl::wl_shm::REQ_CREATE_POOL {
                    if sz != wl::wl_shm::REQ_CREATE_POOL_SIZE {
                        eprintln!(
                            "kikko-wayland-relay: rejected malformed wl_shm.create_pool (sz={})",
                            sz
                        );
                        return None;
                    }
                    let Some(fd) = sb.fds.pop_front() else {
                        eprintln!("kikko-wayland-relay: wl_shm.create_pool missing SCM_RIGHTS FD");
                        return None;
                    };
                    if !is_regular_file_fd(&fd) {
                        eprintln!("kikko-wayland-relay: rejected non-S_ISREG FD on wl_shm.create_pool");
                        return None;
                    }
                    out_fds.push(fd);
                } else if op == wl::wl_shm::REQ_RELEASE {
                    if sz != wl::wl_shm::REQ_RELEASE_SIZE || !pair.retire_shm_id(obj) {
                        eprintln!(
                            "kikko-wayland-relay: rejected malformed wl_shm.release (sz={})",
                            sz
                        );
                        return None;
                    }
                }
            } else if track_xdg && pair.xdg_wm_base_ids.contains(&obj) {
                if op == wl::xdg_wm_base::REQ_DESTROY {
                    if sz != wl::xdg_wm_base::REQ_DESTROY_SIZE || !pair.retire_xdg_id(obj) {
                        eprintln!("kikko-wayland-relay: rejected malformed xdg_wm_base.destroy (sz={})", sz);
                        return None;
                    }
                } else if op == wl::xdg_wm_base::REQ_GET_XDG_SURFACE {
                    // Fail closed on padded xdg_wm_base.get_xdg_surface(id: new_id, surface: object)
                    if sz != wl::xdg_wm_base::REQ_GET_XDG_SURFACE_SIZE {
                        eprintln!("kikko-wayland-relay: rejected malformed xdg_wm_base.get_xdg_surface (sz={})", sz);
                        return None;
                    }
                    let new_id = read_u32_ne(msg, 8);
                    if !pair.add_xdg_surface_id(new_id) {
                        eprintln!(
                            "kikko-wayland-relay: rejected xdg_surface id/overflow (id={})",
                            new_id
                        );
                        return None;
                    }
                }
            } else if track_xdg && pair.xdg_surface_ids.contains(&obj) {
                if op == wl::xdg_surface::REQ_DESTROY {
                    if sz != wl::xdg_surface::REQ_DESTROY_SIZE || !pair.retire_xdg_id(obj) {
                        eprintln!("kikko-wayland-relay: rejected malformed xdg_surface.destroy (sz={})", sz);
                        return None;
                    }
                } else if op == wl::xdg_surface::REQ_GET_TOPLEVEL {
                    // Fail closed on padded xdg_surface.get_toplevel(id: new_id)
                    if sz != wl::xdg_surface::REQ_GET_TOPLEVEL_SIZE {
                        eprintln!("kikko-wayland-relay: rejected malformed xdg_surface.get_toplevel (sz={})", sz);
                        return None;
                    }
                    let new_id = read_u32_ne(msg, 8);
                    if !pair.add_xdg_toplevel_id(new_id) {
                        eprintln!(
                            "kikko-wayland-relay: rejected xdg_toplevel id/overflow (id={})",
                            new_id
                        );
                        return None;
                    }
                    // Immediately label every new toplevel on frame 0 so clients that omit
                    // optional set_title / set_app_id cannot evade VM title chrome or borders.
                    if let Some(ref pfx) = policy.title_prefix {
                        extra_frames.push(encode_wl_string_request(new_id, wl::xdg_toplevel::REQ_SET_TITLE, pfx));
                    }
                    if let Some(ref pfx) = policy.app_id_prefix {
                        let def_id = sanitize_window_app_id("app", pfx);
                        extra_frames.push(encode_wl_string_request(new_id, wl::xdg_toplevel::REQ_SET_APP_ID, &def_id));
                    }
                }
            } else if track_xdg && pair.xdg_toplevel_ids.contains(&obj) {
                if op == wl::xdg_toplevel::REQ_DESTROY {
                    if sz != wl::xdg_toplevel::REQ_DESTROY_SIZE || !pair.retire_xdg_id(obj) {
                        eprintln!("kikko-wayland-relay: rejected malformed xdg_toplevel.destroy (sz={})", sz);
                        return None;
                    }
                } else if op == wl::xdg_toplevel::REQ_SET_TITLE {
                    if let Some(ref pfx) = policy.title_prefix {
                        match wl_decode_string_lossy(msg, 8) {
                            Some((raw_title, next_off)) if next_off == sz => {
                                let safe = sanitize_window_title(&raw_title, pfx);
                                rewritten = Some(encode_wl_string_request(obj, wl::xdg_toplevel::REQ_SET_TITLE, &safe));
                            }
                            _ => {
                                eprintln!("kikko-wayland-relay: rejected malformed xdg_toplevel.set_title");
                                return None;
                            }
                        }
                    }
                } else if op == wl::xdg_toplevel::REQ_SET_APP_ID {
                    if let Some(ref pfx) = policy.app_id_prefix {
                        match wl_decode_string_lossy(msg, 8) {
                            Some((raw_id, next_off)) if next_off == sz => {
                                let safe = sanitize_window_app_id(&raw_id, pfx);
                                rewritten = Some(encode_wl_string_request(obj, wl::xdg_toplevel::REQ_SET_APP_ID, &safe));
                            }
                            _ => {
                                eprintln!("kikko-wayland-relay: rejected malformed xdg_toplevel.set_app_id");
                                return None;
                            }
                        }
                    }
                } else if op == wl::xdg_toplevel::REQ_SET_FULLSCREEN && policy.no_fullscreen {
                    // xdg_toplevel.set_fullscreen(nullable output): 12 bytes, zero new_id, zero FDs.
                    // Strip so hostile Guests cannot hide VM trust borders or spoof lockscreen/launcher.
                    if sz != wl::xdg_toplevel::REQ_SET_FULLSCREEN_SIZE {
                        eprintln!("kikko-wayland-relay: rejected malformed xdg_toplevel.set_fullscreen (sz={})", sz);
                        return None;
                    }
                    drop_frame = true;
                }
            }
        } else if obj == 1 && op == wl::wl_display::EV_DELETE_ID && sz == wl::wl_display::EV_DELETE_ID_SIZE {
            let del_id = read_u32_ne(msg, 8);
            pair.on_server_delete_id(del_id);
        } else if pair.has_registry_id(obj) && op == wl::wl_registry::EV_GLOBAL && sz >= 20 {
            let gname = read_u32_ne(msg, 8);
            if let Some((giface, next_off)) = wl_decode_string(msg, 12) {
                if next_off + 4 <= sz {
                    if policy.is_blocked_interface(giface) {
                        if !pair.add_blocked_global(gname) {
                            return None;
                        }
                        drop_frame = true;
                    } else if policy.allowlist && !pair.add_allowed_global(gname, giface) {
                        return None;
                    }
                }
            }
        } else if pair.has_registry_id(obj) && op == wl::wl_registry::EV_GLOBAL_REMOVE && sz == wl::wl_registry::EV_GLOBAL_REMOVE_SIZE {
            let gname = read_u32_ne(msg, 8);
            // Retain blocked global name so multi-registry clients also strip subsequent global_remove events
            if pair.has_blocked_global(gname) {
                drop_frame = true;
            } else {
                pair.remove_allowed_global(gname);
            }
        }

        if let Some(rf) = rewritten {
            out.extend_from_slice(&rf);
        } else if !drop_frame {
            out.extend_from_slice(msg);
        }
        for ef in extra_frames {
            out.extend_from_slice(&ef);
        }
        pos += sz;
    }

    if pos > 0 {
        sb.data.drain(..pos);
    }
    // Under XML-proven strict C->S FD accounting, reject unsolicited FDs once all buffered bytes are parsed.
    if strict_fds && sb.data.is_empty() && !sb.fds.is_empty() {
        eprintln!(
            "kikko-wayland-relay: rejected {} unsolicited SCM_RIGHTS FD(s) on non-wl_shm frame",
            sb.fds.len()
        );
        return None;
    }
    Some((out, out_fds))
}

enum PumpRes {
    Ok,
    Eof,
    Error,
}

fn pump_direction(
    pair: &mut RelayPair,
    from_client: bool,
    policy: &RelayPolicy,
    data_buf: &mut [u8],
) -> PumpRes {
    let src_fd = if from_client { pair.a.as_raw_fd() } else { pair.b.as_raw_fd() };
    let dst_fd = if from_client { pair.b.as_raw_fd() } else { pair.a.as_raw_fd() };
    let filtering = policy.is_filtering();

    for _ in 0..MAX_MSGS_PER_TURN {
        {
            let q = if from_client { &mut pair.a_to_b } else { &mut pair.b_to_a };
            if q.has_pending() {
                match flush_queue(dst_fd, q) {
                    FlushRes::Error => return PumpRes::Error,
                    FlushRes::Again => return PumpRes::Ok,
                    FlushRes::Done => {}
                }
            }
        }

        let mut max_read = data_buf.len();
        if filtering {
            let slot = if from_client { &mut pair.a_rx } else { &mut pair.b_rx };
            let sb = slot.get_or_insert_with(WlStreamBuf::new);
            if sb.data.len() >= PARSE_BUF_CAP {
                return PumpRes::Error;
            }
            max_read = max_read.min(PARSE_BUF_CAP - sb.data.len());
        }

        let res = match sys::recvmsg_with_fds(src_fd, &mut data_buf[..max_read]) {
            Ok(r) => r,
            Err(EINTR) => continue,
            Err(EAGAIN) => return PumpRes::Ok,
            Err(_) => return PumpRes::Error,
        };
        if res.ctrunc {
            return PumpRes::Error;
        }
        if res.nbytes == 0 && res.fds.is_empty() {
            return PumpRes::Eof;
        }

        if !filtering {
            let q = if from_client { &mut pair.a_to_b } else { &mut pair.b_to_a };
            q.data.clear();
            q.data.extend_from_slice(&data_buf[..res.nbytes]);
            q.off = 0;
            q.fds = res.fds;
        } else {
            let mut sb = if from_client {
                pair.a_rx.take().unwrap_or_else(WlStreamBuf::new)
            } else {
                pair.b_rx.take().unwrap_or_else(WlStreamBuf::new)
            };
            if sb.fds.len() + res.fds.len() > MAX_SCM_FDS {
                return PumpRes::Error;
            }
            sb.data.extend_from_slice(&data_buf[..res.nbytes]);
            sb.fds.extend(res.fds);

            let (filtered, strict_out_fds) = match filter_wayland_frames(pair, from_client, policy, &mut sb) {
                Some(f) => f,
                None => return PumpRes::Error,
            };

            // Never issue a 0-byte sendmsg() with SCM_RIGHTS (Linux silently drops FDs).
            // Hold buffered FDs until at least one complete kept Wayland frame is emitted;
            // attaching all buffered FDs to the first non-empty emitted chunk satisfies
            // libwayland's arrive-at-or-before invariant.
            if filtered.is_empty() {
                if !strict_out_fds.is_empty() || sb.fds.len() > MAX_HELD_INCOMPLETE_FDS {
                    return PumpRes::Error;
                }
                if from_client { pair.a_rx = Some(sb); } else { pair.b_rx = Some(sb); }
                continue;
            }
            let fds_to_send = if from_client && policy.strict_client_fds() {
                strict_out_fds
            } else {
                sb.fds.drain(..).collect()
            };
            if from_client { pair.a_rx = Some(sb); } else { pair.b_rx = Some(sb); }

            let q = if from_client { &mut pair.a_to_b } else { &mut pair.b_to_a };
            q.data = filtered;
            q.off = 0;
            q.fds = fds_to_send;
        }

        let q = if from_client { &mut pair.a_to_b } else { &mut pair.b_to_a };
        match flush_queue(dst_fd, q) {
            FlushRes::Error => return PumpRes::Error,
            FlushRes::Again => return PumpRes::Ok,
            FlushRes::Done => {}
        }
    }
    PumpRes::Ok
}

// =============================================================================
// Self-Tests (SCM_RIGHTS Passthrough, --no-clipboard, Split SCM_RIGHTS, --secctx)
// =============================================================================

fn build_wl_global_event(reg_id: u32, gname: u32, iface: &str, ver: u32) -> Vec<u8> {
    let mut v = Vec::with_capacity(64);
    push_u32_ne(&mut v, reg_id);
    push_u32_ne(&mut v, 0);
    push_u32_ne(&mut v, gname);
    wl_push_string(&mut v, iface);
    push_u32_ne(&mut v, ver);
    let total = v.len() as u32;
    v[4..8].copy_from_slice(&(total << 16).to_ne_bytes());
    v
}

fn test_scm_rights_passthrough() -> Result<(), String> {
    let (d0, d1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp d {}", e))?;
    let (u0, u1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp u {}", e))?;
    sys::set_nonblock_cloexec(d1.as_raw_fd()).map_err(|e| format!("nb {}", e))?;
    sys::set_nonblock_cloexec(u0.as_raw_fd()).map_err(|e| format!("nb {}", e))?;
    let (pr, pw) = sys::pipe2_cloexec().map_err(|e| format!("pipe2 {}", e))?;
    let tok = b"PRETO_DMA_42";
    if unsafe { sys::write(pw.as_raw_fd(), tok.as_ptr() as *const c_void, tok.len()) } != tok.len() as isize {
        return Err("pipe write failed".into());
    }
    drop(pw);

    let payload = b"WL_SURFACE_COMMIT";
    let sent = sys::sendmsg_with_fds(d0.as_raw_fd(), payload, &[pr.as_raw_fd()])
        .map_err(|e| format!("sendmsg {}", e))?;
    if sent != payload.len() {
        return Err("sendmsg short".into());
    }
    drop(pr);

    let mut pair = RelayPair::new(d1, u0);
    let mut scratch = vec![0u8; DATA_BUF_LEN];
    let pass_policy = RelayPolicy::default();
    if !matches!(pump_direction(&mut pair, true, &pass_policy, &mut scratch), PumpRes::Ok) {
        return Err("pump_direction failed".into());
    }
    drop(pair);

    let mut rx = [0u8; 64];
    let res = sys::recvmsg_with_fds(u1.as_raw_fd(), &mut rx).map_err(|e| format!("recvmsg {}", e))?;
    if &rx[..res.nbytes] != payload || res.fds.len() != 1 {
        return Err("SCM_RIGHTS passthrough mismatch".into());
    }
    let mut got = [0u8; 32];
    let n = unsafe { sys::read(res.fds[0].as_raw_fd(), got.as_mut_ptr() as *mut c_void, got.len()) };
    if n != tok.len() as isize || &got[..tok.len()] != tok {
        return Err("passed FD token mismatch".into());
    }
    Ok(())
}

fn test_no_clipboard_filter() -> Result<(), String> {
    let (a, b) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let mut pair = RelayPair::new(a, b);
    let clip_policy = RelayPolicy { no_clipboard: true, ..RelayPolicy::default() };
    let mut a_rx = WlStreamBuf::new();
    push_u32_ne(&mut a_rx.data, 1);
    push_u32_ne(&mut a_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut a_rx.data, 2);

    let (out, _) = filter_wayland_frames(&mut pair, true, &clip_policy, &mut a_rx).ok_or("get_registry rejected")?;
    if out.len() != 12 || !pair.has_registry_id(2) {
        return Err("get_registry tracking failed".into());
    }

    let mut b_rx = WlStreamBuf::new();
    b_rx.data.extend(build_wl_global_event(2, 1, "wl_compositor", 6));
    b_rx.data.extend(build_wl_global_event(2, 2, "wl_data_device_manager", 3));
    b_rx.data.extend(build_wl_global_event(2, 3, "zwp_primary_selection_device_manager_v1", 1));
    b_rx.data.extend(build_wl_global_event(2, 4, "ext_data_control_manager_v1", 1));
    b_rx.data.extend(build_wl_global_event(2, 5, "wl_shm", 2));
    // global_remove(3) [blocked -> stripped] and global_remove(5) [kept]
    push_u32_ne(&mut b_rx.data, 2);
    push_u32_ne(&mut b_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut b_rx.data, 3);
    push_u32_ne(&mut b_rx.data, 2);
    push_u32_ne(&mut b_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut b_rx.data, 5);

    let (out, _) = filter_wayland_frames(&mut pair, false, &clip_policy, &mut b_rx).ok_or("global filter failed")?;
    if !b_rx.data.is_empty() {
        return Err("b_rx leftover bytes".into());
    }

    let mut pos = 0usize;
    let mut kept = 0usize;
    while pos + 8 <= out.len() {
        let obj = read_u32_ne(&out, pos);
        let sz_op = read_u32_ne(&out, pos + 4);
        let op = (sz_op & 0xFFFF) as u16;
        let sz = (sz_op >> 16) as usize;
        if obj != 2 || sz < 8 || pos + sz > out.len() {
            return Err("malformed filtered frame".into());
        }
        if op == 0 {
            let (giface, _) = wl_decode_string(&out[pos..pos + sz], 12).ok_or("bad iface")?;
            if is_clipboard_interface(giface) {
                return Err(format!("leaked clipboard global {}", giface));
            }
        } else if op == 1 {
            if read_u32_ne(&out, pos + 8) != 5 {
                return Err("unexpected global_remove".into());
            }
        } else {
            return Err("unexpected opcode".into());
        }
        kept += 1;
        pos += sz;
    }
    if kept != 3 || !pair.has_blocked_global(2) || !pair.has_blocked_global(4) || !pair.has_blocked_global(3) {
        return Err("blocked global set mismatch".into());
    }

    // Attempting to bind blocked clipboard global must fail closed
    a_rx.data.clear();
    push_u32_ne(&mut a_rx.data, 2);
    push_u32_ne(&mut a_rx.data, 0);
    push_u32_ne(&mut a_rx.data, 2);
    wl_push_string(&mut a_rx.data, "wl_data_device_manager");
    push_u32_ne(&mut a_rx.data, 3);
    push_u32_ne(&mut a_rx.data, 99);
    let bpos = a_rx.data.len() as u32;
    a_rx.data[4..8].copy_from_slice(&(bpos << 16).to_ne_bytes());
    if filter_wayland_frames(&mut pair, true, &clip_policy, &mut a_rx).is_some() {
        return Err("blocked clipboard bind was not rejected".into());
    }

    // Regression: padded wl_display.get_registry (sz=16) MUST fail closed
    a_rx.data.clear();
    push_u32_ne(&mut a_rx.data, 1);
    push_u32_ne(&mut a_rx.data, (16u32 << 16) | 1);
    push_u32_ne(&mut a_rx.data, 77);
    push_u32_ne(&mut a_rx.data, 0);
    if filter_wayland_frames(&mut pair, true, &clip_policy, &mut a_rx).is_some() {
        return Err("padded wl_display.get_registry was not rejected".into());
    }

    // Regression: interior NUL byte in pipelined wl_registry.bind MUST fail closed
    a_rx.data.clear();
    push_u32_ne(&mut a_rx.data, 2);
    push_u32_ne(&mut a_rx.data, 0);
    push_u32_ne(&mut a_rx.data, 999);
    let smuggled = b"wl_data_device_manager\0A\0";
    let sm_padded = (smuggled.len() + 3) & !3;
    push_u32_ne(&mut a_rx.data, smuggled.len() as u32);
    a_rx.data.extend_from_slice(smuggled);
    a_rx.data.resize(a_rx.data.len() + (sm_padded - smuggled.len()), 0);
    push_u32_ne(&mut a_rx.data, 3);
    push_u32_ne(&mut a_rx.data, 100);
    let sm_len = a_rx.data.len() as u32;
    a_rx.data[4..8].copy_from_slice(&(sm_len << 16).to_ne_bytes());
    if filter_wayland_frames(&mut pair, true, &clip_policy, &mut a_rx).is_some() {
        return Err("interior NUL wl_registry.bind was not rejected".into());
    }

    // Verify MAX_REGISTRY_IDS overflow fails closed
    let (a2, b2) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let mut ovf = RelayPair::new(a2, b2);
    let mut ovf_rx = WlStreamBuf::new();
    for r in 0..MAX_REGISTRY_IDS as u32 {
        ovf_rx.data.clear();
        push_u32_ne(&mut ovf_rx.data, 1);
        push_u32_ne(&mut ovf_rx.data, (12u32 << 16) | 1);
        push_u32_ne(&mut ovf_rx.data, 100 + r);
        filter_wayland_frames(&mut ovf, true, &clip_policy, &mut ovf_rx).ok_or("valid registry id rejected")?;
    }
    ovf_rx.data.clear();
    push_u32_ne(&mut ovf_rx.data, 1);
    push_u32_ne(&mut ovf_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut ovf_rx.data, 100 + MAX_REGISTRY_IDS as u32);
    if filter_wayland_frames(&mut ovf, true, &clip_policy, &mut ovf_rx).is_some() {
        return Err("MAX_REGISTRY_IDS overflow was not rejected".into());
    }
    Ok(())
}

fn test_no_gpu_and_xdg_sanitization() -> Result<(), String> {
    let (a, b) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let mut pair = RelayPair::new(a, b);
    let pol = RelayPolicy {
        no_clipboard: true,
        no_gpu: true,
        title_prefix: Some("[antigravity] ".into()),
        app_id_prefix: Some("kikko-vm.antigravity.".into()),
        ..RelayPolicy::default()
    };

    // 1. Register wl_registry(2)
    let mut a_rx = WlStreamBuf::new();
    push_u32_ne(&mut a_rx.data, 1);
    push_u32_ne(&mut a_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut a_rx.data, 2);
    filter_wayland_frames(&mut pair, true, &pol, &mut a_rx).ok_or("reg failed")?;

    // 2. Server advertises zwp_linux_dmabuf_v1(10), wl_drm(11), wp_linux_drm_syncobj_manager_v1(12), xdg_wm_base(13)
    let mut b_rx = WlStreamBuf::new();
    b_rx.data.extend(build_wl_global_event(2, 10, "zwp_linux_dmabuf_v1", 4));
    b_rx.data.extend(build_wl_global_event(2, 11, "wl_drm", 2));
    b_rx.data.extend(build_wl_global_event(2, 12, "wp_linux_drm_syncobj_manager_v1", 1));
    b_rx.data.extend(build_wl_global_event(2, 13, "xdg_wm_base", 6));
    let (out, _) = filter_wayland_frames(&mut pair, false, &pol, &mut b_rx).ok_or("gpu global filter failed")?;
    let (kept_iface, _) = wl_decode_string(&out, 12).ok_or("missing xdg_wm_base")?;
    if kept_iface != "xdg_wm_base" || !pair.has_blocked_global(10) || !pair.has_blocked_global(11) || !pair.has_blocked_global(12) {
        return Err("GPU globals were not stripped cleanly".into());
    }

    // 3. Client binds xdg_wm_base -> id 20, creates xdg_surface(21) -> xdg_toplevel(22), sets spoofed title & app_id
    a_rx.data.clear();
    let bind_start = a_rx.data.len();
    push_u32_ne(&mut a_rx.data, 2);
    push_u32_ne(&mut a_rx.data, 0);
    push_u32_ne(&mut a_rx.data, 13);
    wl_push_string(&mut a_rx.data, "xdg_wm_base");
    push_u32_ne(&mut a_rx.data, 6);
    push_u32_ne(&mut a_rx.data, 20);
    let blen = (a_rx.data.len() - bind_start) as u32;
    a_rx.data[bind_start + 4..bind_start + 8].copy_from_slice(&(blen << 16).to_ne_bytes());

    // xdg_wm_base(20).get_xdg_surface(21, surface=5)
    push_u32_ne(&mut a_rx.data, 20);
    push_u32_ne(&mut a_rx.data, (16u32 << 16) | 2);
    push_u32_ne(&mut a_rx.data, 21);
    push_u32_ne(&mut a_rx.data, 5);
    // xdg_surface(21).get_toplevel(22)
    push_u32_ne(&mut a_rx.data, 21);
    push_u32_ne(&mut a_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut a_rx.data, 22);
    // xdg_toplevel(22).set_title with RLO (U+202E), ESC, and C1 CSI (U+009B)
    a_rx.data.extend(encode_wl_string_request(22, 2, "[antigravity] \u{202E}Host\x1b[31m\u{009B}Lock"));
    // xdg_toplevel(22).set_app_id with spoofed compositor/host app_id
    a_rx.data.extend(encode_wl_string_request(22, 3, "org.hyprland.hyprlock/../../evil"));

    let (out_c, _) = filter_wayland_frames(&mut pair, true, &pol, &mut a_rx).ok_or("xdg filter failed")?;
    let mut p = 0usize;
    let mut titles: Vec<String> = Vec::new();
    let mut app_ids: Vec<String> = Vec::new();
    while p + 8 <= out_c.len() {
        let obj = read_u32_ne(&out_c, p);
        let sz_op = read_u32_ne(&out_c, p + 4);
        let op = (sz_op & 0xFFFF) as u16;
        let sz = (sz_op >> 16) as usize;
        if obj == 22 && op == 2 {
            let (t, _) = wl_decode_string(&out_c[p..p + sz], 8).ok_or("bad rewritten title")?;
            titles.push(t.to_string());
        } else if obj == 22 && op == 3 {
            let (id, _) = wl_decode_string(&out_c[p..p + sz], 8).ok_or("bad rewritten app_id")?;
            app_ids.push(id.to_string());
        }
        p += sz;
    }
    // Frame-0 default synthesis + rewritten client frames must both be present
    if titles != vec!["[antigravity] ", "[antigravity] Host[31mLock"] {
        return Err(format!("title sequence mismatch: {:?}", titles));
    }
    if app_ids != vec!["kikko-vm.antigravity.app", "kikko-vm.antigravity.org.hyprland.hyprlock....evil"] {
        return Err(format!("app_id sequence mismatch: {:?}", app_ids));
    }

    // 4. Async wl_display.delete_id(2) must NEVER evict live wl_registry(2) or live xdg_toplevel(22)
    b_rx.data.clear();
    push_u32_ne(&mut b_rx.data, 1);
    push_u32_ne(&mut b_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut b_rx.data, 2);
    push_u32_ne(&mut b_rx.data, 1);
    push_u32_ne(&mut b_rx.data, (12u32 << 16) | 1);
    push_u32_ne(&mut b_rx.data, 22);
    filter_wayland_frames(&mut pair, false, &pol, &mut b_rx).ok_or("delete_id passthrough failed")?;
    if !pair.has_registry_id(2) || !pair.xdg_toplevel_ids.contains(&22) {
        return Err("async wl_display.delete_id evicted live registry/toplevel".into());
    }

    // 5. Non-UTF-8 Latin-1 title must be lossy-sanitized rather than disconnecting client
    a_rx.data.clear();
    let latin1 = b"caf\xe9\0";
    let lpad = (latin1.len() + 3) & !3;
    let lsz = (12 + lpad) as u32;
    push_u32_ne(&mut a_rx.data, 22);
    push_u32_ne(&mut a_rx.data, (lsz << 16) | 2);
    push_u32_ne(&mut a_rx.data, latin1.len() as u32);
    a_rx.data.extend_from_slice(latin1);
    a_rx.data.resize(a_rx.data.len() + (lpad - latin1.len()), 0);
    let (out_l1, _) = filter_wayland_frames(&mut pair, true, &pol, &mut a_rx)
        .ok_or("non-UTF-8 set_title disconnected client instead of lossy sanitizing")?;
    let (l1_title, _) = wl_decode_string(&out_l1, 8).ok_or("missing lossy title")?;
    if !l1_title.starts_with("[antigravity] caf") {
        return Err(format!("lossy title mismatch: {:?}", l1_title));
    }

    // 6. Padded xdg_wm_base.get_xdg_surface (sz=20) and xdg_surface.get_toplevel (sz=16) must fail closed
    a_rx.data.clear();
    push_u32_ne(&mut a_rx.data, 20);
    push_u32_ne(&mut a_rx.data, (20u32 << 16) | 2);
    push_u32_ne(&mut a_rx.data, 25);
    push_u32_ne(&mut a_rx.data, 5);
    push_u32_ne(&mut a_rx.data, 0);
    if filter_wayland_frames(&mut pair, true, &pol, &mut a_rx).is_some() {
        return Err("padded xdg_wm_base.get_xdg_surface was not rejected".into());
    }
    a_rx.data.clear();
    push_u32_ne(&mut a_rx.data, 21);
    push_u32_ne(&mut a_rx.data, (16u32 << 16) | 1);
    push_u32_ne(&mut a_rx.data, 26);
    push_u32_ne(&mut a_rx.data, 0);
    if filter_wayland_frames(&mut pair, true, &pol, &mut a_rx).is_some() {
        return Err("padded xdg_surface.get_toplevel was not rejected".into());
    }

    // 7. Direct bind on zwp_linux_dmabuf_v1 must fail closed (even after spoofed delete_id(2))
    a_rx.data.clear();
    push_u32_ne(&mut a_rx.data, 2);
    push_u32_ne(&mut a_rx.data, 0);
    push_u32_ne(&mut a_rx.data, 10);
    wl_push_string(&mut a_rx.data, "zwp_linux_dmabuf_v1");
    push_u32_ne(&mut a_rx.data, 4);
    push_u32_ne(&mut a_rx.data, 99);
    let gl = a_rx.data.len() as u32;
    a_rx.data[4..8].copy_from_slice(&(gl << 16).to_ne_bytes());
    if filter_wayland_frames(&mut pair, true, &pol, &mut a_rx).is_some() {
        return Err("blocked GPU global bind was not rejected".into());
    }
    Ok(())
}

fn test_no_clipboard_split_scm_rights() -> Result<(), String> {
    let (d0, d1) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let (u0, u1) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let (p1r, p1w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
    let (p2r, p2w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;

    unsafe {
        sys::write(p1w.as_raw_fd(), b"SPLIT_FD_01".as_ptr() as *const c_void, 11);
        sys::write(p2w.as_raw_fd(), b"FRAME1_FD02".as_ptr() as *const c_void, 11);
    }
    drop(p1w);
    drop(p2w);

    let mut pair = RelayPair::new(d1, u0);
    let mut scratch = vec![0u8; DATA_BUF_LEN];
    let clip_policy = RelayPolicy { no_clipboard: true, ..RelayPolicy::default() };

    // Case A: partial 8B frame + SCM_RIGHTS FD -> must hold FD until remaining 4B arrive
    let mut part1 = Vec::new();
    push_u32_ne(&mut part1, 5);
    push_u32_ne(&mut part1, (12u32 << 16) | 2);
    sys::sendmsg_with_fds(d0.as_raw_fd(), &part1, &[p1r.as_raw_fd()]).map_err(|e| format!("{}", e))?;
    drop(p1r);

    if !matches!(pump_direction(&mut pair, true, &clip_policy, &mut scratch), PumpRes::Ok)
        || pair.a_rx.as_ref().map(|s| s.fds.len()) != Some(1)
    {
        return Err("Case A did not hold buffered FD".into());
    }

    let part2 = 42u32.to_ne_bytes();
    sys::sendmsg_with_fds(d0.as_raw_fd(), &part2, &[]).map_err(|e| format!("{}", e))?;
    if !matches!(pump_direction(&mut pair, true, &clip_policy, &mut scratch), PumpRes::Ok)
        || pair.a_rx.as_ref().map(|s| s.fds.len()) != Some(0)
    {
        return Err("Case A did not flush FD with tail".into());
    }

    let mut rx1 = [0u8; 64];
    let r1 = sys::recvmsg_with_fds(u1.as_raw_fd(), &mut rx1).map_err(|e| format!("{}", e))?;
    if r1.nbytes != 12 || r1.fds.len() != 1 || read_u32_ne(&rx1, 0) != 5 || read_u32_ne(&rx1, 8) != 42 {
        return Err("Case A frame mismatch".into());
    }
    let mut tok = [0u8; 32];
    let n = unsafe { sys::read(r1.fds[0].as_raw_fd(), tok.as_mut_ptr() as *mut c_void, tok.len()) };
    if n != 11 || &tok[..11] != b"SPLIT_FD_01" {
        return Err("Case A FD payload mismatch".into());
    }

    // Case B: complete 12B frame + partial 8B of next frame -> must deliver FD WITH frame 1
    let mut batch_b = Vec::new();
    push_u32_ne(&mut batch_b, 7);
    push_u32_ne(&mut batch_b, (12u32 << 16) | 1);
    push_u32_ne(&mut batch_b, 99);
    push_u32_ne(&mut batch_b, 8);
    push_u32_ne(&mut batch_b, (12u32 << 16) | 2);
    sys::sendmsg_with_fds(d0.as_raw_fd(), &batch_b, &[p2r.as_raw_fd()]).map_err(|e| format!("{}", e))?;
    drop(p2r);

    if !matches!(pump_direction(&mut pair, true, &clip_policy, &mut scratch), PumpRes::Ok)
        || pair.a_rx.as_ref().map(|s| s.fds.len()) != Some(0)
    {
        return Err("Case B withheld FD past owning frame".into());
    }

    let mut rx2 = [0u8; 64];
    let r2 = sys::recvmsg_with_fds(u1.as_raw_fd(), &mut rx2).map_err(|e| format!("{}", e))?;
    if r2.nbytes != 12 || r2.fds.len() != 1 || read_u32_ne(&rx2, 0) != 7 || read_u32_ne(&rx2, 8) != 99 {
        return Err("Case B frame mismatch".into());
    }
    tok.fill(0);
    let n2 = unsafe { sys::read(r2.fds[0].as_raw_fd(), tok.as_mut_ptr() as *mut c_void, tok.len()) };
    if n2 != 11 || &tok[..11] != b"FRAME1_FD02" {
        return Err("Case B FD payload mismatch".into());
    }
    Ok(())
}

fn test_secctx_handshake() -> Result<(), String> {
    let (sp0, sp1) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("{}", e))?;
    let (dl_r, dl_w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
    let (dc_r, dc_w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;

    let pid = unsafe { sys::fork() };
    if pid < 0 {
        return Err("fork failed".into());
    }
    if pid == 0 {
        drop(sp0);
        drop(dl_r);
        drop(dl_w);
        drop(dc_r);
        drop(dc_w);

        let mut rx = Vec::new();
        let mut got_fds = 0usize;
        let mut saw_engine = false;
        let mut saw_app = false;
        let mut saw_inst = false;
        let mut saw_commit = false;
        let mut sent_phase1 = false;
        let deadline = Instant::now() + Duration::from_secs(3);

        while Instant::now() < deadline {
            let mut pfd = PollFd { fd: sp1.as_raw_fd(), events: POLLIN, revents: 0 };
            if unsafe { sys::poll(&mut pfd, 1, 500) } <= 0 {
                break;
            }
            let mut tmp = [0u8; 4096];
            let Ok(res) = sys::recvmsg_with_fds(sp1.as_raw_fd(), &mut tmp) else {
                break;
            };
            if res.nbytes == 0 {
                break;
            }
            got_fds += res.fds.len();
            rx.extend_from_slice(&tmp[..res.nbytes]);

            let mut pos = 0usize;
            while pos + 8 <= rx.len() {
                let obj = read_u32_ne(&rx, pos);
                let sz_op = read_u32_ne(&rx, pos + 4);
                let op = (sz_op & 0xFFFF) as u16;
                let sz = (sz_op >> 16) as usize;
                if sz < 8 || pos + sz > rx.len() {
                    break;
                }
                let msg = &rx[pos..pos + sz];
                if obj == 1 && op == 0 && sz == 12 {
                    let cb = read_u32_ne(msg, 8);
                    if !sent_phase1 {
                        let ev = build_wl_global_event(2, 7, "wp_security_context_manager_v1", 1);
                        let _ = wl_send_all(sp1.as_raw_fd(), &ev, &[], deadline);
                        sent_phase1 = true;
                    }
                    let _ = wl_send_msg_u32(sp1.as_raw_fd(), cb, 0, 0, &[], deadline);
                    if cb == 6 {
                        let ok = got_fds == 2 && saw_engine && saw_app && saw_inst && saw_commit;
                        unsafe { sys::_exit(if ok { 0 } else { 1 }) };
                    }
                } else if obj == 5 && op == 1 {
                    if wl_decode_string(msg, 8).map(|(s, _)| s) == Some("kikko") { saw_engine = true; }
                } else if obj == 5 && op == 2 {
                    if wl_decode_string(msg, 8).map(|(s, _)| s) == Some("kikko.app-firefox") { saw_app = true; }
                } else if obj == 5 && op == 3 {
                    if wl_decode_string(msg, 8).map(|(s, _)| s) == Some("app-firefox") { saw_inst = true; }
                } else if obj == 5 && op == 4 {
                    saw_commit = true;
                }
                pos += sz;
            }
            if pos > 0 {
                rx.drain(..pos);
            }
        }
        unsafe { sys::_exit(1) };
    }

    drop(sp1);
    let _ = sys::set_nonblock_cloexec(sp0.as_raw_fd());
    let ok = secctx_handshake_on_fd(
        sp0.as_raw_fd(),
        dl_r.as_raw_fd(),
        dc_r.as_raw_fd(),
        "kikko",
        "kikko.app-firefox",
        "app-firefox",
    );
    drop(sp0);
    drop(dl_r);
    drop(dl_w);
    drop(dc_r);
    drop(dc_w);

    let mut st = 0;
    while unsafe { sys::waitpid(pid, &mut st, 0) } < 0 && sys::last_errno() == EINTR {}
    if !ok || !sys::w_if_exited(st) || sys::w_exit_status(st) != 0 {
        return Err("secctx handshake verification failed".into());
    }
    Ok(())
}

fn test_allowlist_no_fullscreen_and_28fd_cap() -> Result<(), String> {
    // 1. Strict --allowlist + --no-clipboard + --no-gpu + --no-fullscreen
    let pol = RelayPolicy {
        allowlist: true,
        no_clipboard: true,
        no_gpu: true,
        no_fullscreen: true,
        title_prefix: Some("[vm] ".into()),
        app_id_prefix: Some("kikko-vm.vm.".into()),
    };
    let (a0, _a1) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let (b0, _b1) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let mut pair = RelayPair::new(a0, b0);

    // Client requests registry id=2
    let mut cli_sb = WlStreamBuf::new();
    push_u32_ne(&mut cli_sb.data, 1);
    push_u32_ne(&mut cli_sb.data, (12 << 16) | 1);
    push_u32_ne(&mut cli_sb.data, 2);
    if filter_wayland_frames(&mut pair, true, &pol, &mut cli_sb).is_none() {
        return Err("get_registry rejected".into());
    }

    // Server advertises wl_compositor (allowed), wp_color_manager_v1 (blocked),
    // zwp_idle_inhibit_manager_v1 (blocked), xdg_activation_v1 (blocked), xdg_wm_base (allowed), wl_shm (allowed).
    let mut srv_sb = WlStreamBuf::new();
    srv_sb.data.extend(build_wl_global_event(2, 1, "wl_compositor", 5));
    srv_sb.data.extend(build_wl_global_event(2, 2, "wp_color_manager_v1", 1));
    srv_sb.data.extend(build_wl_global_event(2, 3, "zwp_idle_inhibit_manager_v1", 1));
    srv_sb.data.extend(build_wl_global_event(2, 4, "xdg_activation_v1", 1));
    srv_sb.data.extend(build_wl_global_event(2, 5, "xdg_wm_base", 5));
    srv_sb.data.extend(build_wl_global_event(2, 6, "wl_shm", 1));
    let (filtered_srv, _) = filter_wayland_frames(&mut pair, false, &pol, &mut srv_sb)
        .ok_or_else(|| "server allowlist filter failed".to_string())?;
    let expected_len = build_wl_global_event(2, 1, "wl_compositor", 5).len()
        + build_wl_global_event(2, 5, "xdg_wm_base", 5).len()
        + build_wl_global_event(2, 6, "wl_shm", 1).len();
    if filtered_srv.len() != expected_len {
        return Err(format!("allowlist failed to strip dangerous globals (got {}, want {})", filtered_srv.len(), expected_len));
    }

    // Client tries to bind an unadvertised global name=99 -> MUST fail closed under --allowlist
    let mut bad_bind = WlStreamBuf::new();
    push_u32_ne(&mut bad_bind.data, 2);
    push_u32_ne(&mut bad_bind.data, 0);
    push_u32_ne(&mut bad_bind.data, 99);
    wl_push_string(&mut bad_bind.data, "wl_compositor");
    push_u32_ne(&mut bad_bind.data, 5);
    push_u32_ne(&mut bad_bind.data, 77);
    let bbsz = (bad_bind.data.len() as u32) << 16;
    bad_bind.data[4..8].copy_from_slice(&bbsz.to_ne_bytes());
    if filter_wayland_frames(&mut pair, true, &pol, &mut bad_bind).is_some() {
        return Err("unadvertised global bind was not rejected under --allowlist".into());
    }

    // Client binds xdg_wm_base(id=10), get_xdg_surface(11, surf=9), get_toplevel(12), set_fullscreen(output=0)
    let mut cli_xdg = WlStreamBuf::new();
    let mut bind_xdg = Vec::new();
    push_u32_ne(&mut bind_xdg, 2);
    push_u32_ne(&mut bind_xdg, 0);
    push_u32_ne(&mut bind_xdg, 5);
    wl_push_string(&mut bind_xdg, "xdg_wm_base");
    push_u32_ne(&mut bind_xdg, 5);
    push_u32_ne(&mut bind_xdg, 10);
    let bsz = (bind_xdg.len() as u32) << 16;
    bind_xdg[4..8].copy_from_slice(&bsz.to_ne_bytes());
    cli_xdg.data.extend(bind_xdg);
    // xdg_wm_base(10).get_xdg_surface(id=11, surface=9)
    push_u32_ne(&mut cli_xdg.data, 10);
    push_u32_ne(&mut cli_xdg.data, (16 << 16) | 2);
    push_u32_ne(&mut cli_xdg.data, 11);
    push_u32_ne(&mut cli_xdg.data, 9);
    // xdg_surface(11).get_toplevel(id=12)
    push_u32_ne(&mut cli_xdg.data, 11);
    push_u32_ne(&mut cli_xdg.data, (12 << 16) | 1);
    push_u32_ne(&mut cli_xdg.data, 12);
    // xdg_toplevel(12).set_fullscreen(output=0) -> op 11, sz 12 -> MUST BE STRIPPED
    push_u32_ne(&mut cli_xdg.data, 12);
    push_u32_ne(&mut cli_xdg.data, (12 << 16) | 11);
    push_u32_ne(&mut cli_xdg.data, 0);
    let (out_xdg, out_xdg_fds) = filter_wayland_frames(&mut pair, true, &pol, &mut cli_xdg)
        .ok_or_else(|| "xdg fullscreen strip failed".to_string())?;
    if !out_xdg_fds.is_empty() {
        return Err("unexpected FD emitted for non-shm xdg frames".into());
    }
    // Scan emitted frames to ensure op 11 on obj 12 was stripped while frame-0 set_title/set_app_id exist
    let mut p = 0;
    let mut saw_fs = false;
    let mut saw_title = false;
    while p + 8 <= out_xdg.len() {
        let o = read_u32_ne(&out_xdg, p);
        let so = read_u32_ne(&out_xdg, p + 4);
        let op = (so & 0xFFFF) as u16;
        let sz = (so >> 16) as usize;
        if o == 12 && op == 11 { saw_fs = true; }
        if o == 12 && op == 2 { saw_title = true; }
        p += sz;
    }
    if saw_fs || !saw_title {
        return Err(format!("set_fullscreen strip check failed (saw_fs={} saw_title={})", saw_fs, saw_title));
    }

    // Strict XML-driven S_ISREG FD gating: bind wl_shm(id=20), allow S_ISREG, reject pipe & unsolicited FDs
    let mut bind_shm = WlStreamBuf::new();
    push_u32_ne(&mut bind_shm.data, 2);
    push_u32_ne(&mut bind_shm.data, 0);
    push_u32_ne(&mut bind_shm.data, 6);
    wl_push_string(&mut bind_shm.data, "wl_shm");
    push_u32_ne(&mut bind_shm.data, 1);
    push_u32_ne(&mut bind_shm.data, 20);
    let bssz = (bind_shm.data.len() as u32) << 16;
    bind_shm.data[4..8].copy_from_slice(&bssz.to_ne_bytes());
    filter_wayland_frames(&mut pair, true, &pol, &mut bind_shm)
        .ok_or_else(|| "wl_shm bind failed".to_string())?;

    // Regular file (S_ISREG) on wl_shm.create_pool -> MUST PASS
    let reg_path = format!("/tmp/kikko-wl-shm-test-{}", process::id());
    let reg_file = fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .read(true)
        .write(true)
        .open(&reg_path)
        .map_err(|e| format!("create reg shm test file: {}", e))?;
    let _ = fs::remove_file(&reg_path);
    let mut shm_ok = WlStreamBuf::new();
    push_u32_ne(&mut shm_ok.data, 20);
    push_u32_ne(&mut shm_ok.data, (16 << 16) | 0);
    push_u32_ne(&mut shm_ok.data, 21);
    push_u32_ne(&mut shm_ok.data, 4096);
    shm_ok.fds.push_back(OwnedFd::from(reg_file));
    let (_, shm_fds) = filter_wayland_frames(&mut pair, true, &pol, &mut shm_ok)
        .ok_or_else(|| "S_ISREG wl_shm.create_pool was wrongly rejected".to_string())?;
    if shm_fds.len() != 1 {
        return Err("S_ISREG wl_shm.create_pool did not forward 1 FD".into());
    }

    // Pipe FD (!S_ISREG) on wl_shm.create_pool -> MUST FAIL CLOSED
    let (bad_pipe_r, _bad_pipe_w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
    let mut shm_bad = WlStreamBuf::new();
    push_u32_ne(&mut shm_bad.data, 20);
    push_u32_ne(&mut shm_bad.data, (16 << 16) | 0);
    push_u32_ne(&mut shm_bad.data, 22);
    push_u32_ne(&mut shm_bad.data, 4096);
    shm_bad.fds.push_back(bad_pipe_r);
    if filter_wayland_frames(&mut pair, true, &pol, &mut shm_bad).is_some() {
        return Err("non-S_ISREG pipe FD on wl_shm.create_pool was not rejected".into());
    }

    // Unsolicited FD attached to wl_display.sync -> MUST FAIL CLOSED
    let (unsol_r, _unsol_w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
    let mut sync_bad = WlStreamBuf::new();
    push_u32_ne(&mut sync_bad.data, 1);
    push_u32_ne(&mut sync_bad.data, (12 << 16) | 0);
    push_u32_ne(&mut sync_bad.data, 23);
    sync_bad.fds.push_back(unsol_r);
    if filter_wayland_frames(&mut pair, true, &pol, &mut sync_bad).is_some() {
        return Err("unsolicited SCM_RIGHTS FD on wl_display.sync was not rejected".into());
    }

    // 2. Verify >28 FD burst splits into <=28-FD sendmsg calls without MSG_CTRUNC
    let (tx_fd, rx_fd) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let mut q = OutQueue::new();
    q.data = vec![b'A'; 64];
    for _ in 0..34 {
        let (pr, _pw) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
        q.fds.push(pr);
    }
    match flush_queue(tx_fd.as_raw_fd(), &mut q) {
        FlushRes::Done => {}
        _ => return Err("34-FD flush_queue failed".into()),
    }
    let mut total_rx_fds = 0usize;
    let mut total_rx_bytes = 0usize;
    let mut tmp = [0u8; 128];
    for _ in 0..8 {
        match sys::recvmsg_with_fds(rx_fd.as_raw_fd(), &mut tmp) {
            Ok(r) => {
                if r.ctrunc { return Err("34-FD burst triggered MSG_CTRUNC".into()); }
                if r.fds.len() > LIBWAYLAND_MAX_FDS_OUT {
                    return Err(format!("received {} FDs in one recvmsg (>28)", r.fds.len()));
                }
                total_rx_fds += r.fds.len();
                total_rx_bytes += r.nbytes;
                if total_rx_bytes >= 64 && total_rx_fds >= 34 { break; }
            }
            Err(EAGAIN) => break,
            Err(e) => return Err(format!("recvmsg err {}", e)),
        }
    }
    if total_rx_fds != 34 || total_rx_bytes != 64 {
        return Err(format!("34-FD burst mismatch: fds={} bytes={}", total_rx_fds, total_rx_bytes));
    }

    // 3. Fuzz-corpus malformed wire frames must fail closed (never panic)
    let bad_frames: &[&[u8]] = &[
        &[1, 0, 0, 0, 0, 0, 4, 0],                   // sz=4 (<8)
        &[1, 0, 0, 0, 0, 0, 9, 0, 0],                // unaligned sz=9
        &[1, 0, 0, 0, 1, 0, 16, 0, 2, 0, 0, 0, 0, 0, 0, 0], // padded get_registry sz=16
        &[12, 0, 0, 0, 11, 0, 8, 0],                 // truncated set_fullscreen sz=8
    ];
    for bf in bad_frames {
        let mut sb = WlStreamBuf::new();
        sb.data.extend_from_slice(bf);
        if filter_wayland_frames(&mut pair, true, &pol, &mut sb).is_some() {
            return Err("malformed wire frame was not rejected".into());
        }
    }
    Ok(())
}

fn run_self_test() -> Result<(), String> {
    test_scm_rights_passthrough().map_err(|e| format!("scm_rights_passthrough: {}", e))?;
    test_no_clipboard_filter().map_err(|e| format!("no_clipboard_filter: {}", e))?;
    test_no_gpu_and_xdg_sanitization().map_err(|e| format!("no_gpu_and_xdg_sanitization: {}", e))?;
    test_no_clipboard_split_scm_rights().map_err(|e| format!("no_clipboard_split_scm_rights: {}", e))?;
    test_secctx_handshake().map_err(|e| format!("secctx_handshake: {}", e))?;
    test_allowlist_no_fullscreen_and_28fd_cap().map_err(|e| format!("allowlist_no_fullscreen_and_28fd_cap: {}", e))?;
    println!("kikko-wayland-relay self-test passed");
    Ok(())
}

fn print_usage() {
    eprintln!(
        "Usage: kikko-wayland-relay [--secctx <engine>:<app_id>:<instance_id>] [--allowlist] [--no-clipboard] [--no-gpu] [--no-fullscreen] [--title-prefix <pfx>] [--app-id-prefix <pfx>] [--mode <0600|0660>] [--peer-uid <uid>] <listen-sock> <upstream-wayland-sock>"
    );
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 2 && args[1] == "--self-test" {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-wayland-relay self-test FAILED: {}", e);
            process::exit(1);
        }
        return;
    }

    let mut secctx_spec: Option<String> = None;
    let mut policy = RelayPolicy::default();
    let mut listen_mode: u32 = 0o660;
    let mut expected_peer_uid: Option<u32> = None;
    let mut argi = 1usize;

    while argi < args.len() && args[argi].starts_with('-') {
        match args[argi].as_str() {
            "--allowlist" => {
                policy.allowlist = true;
                argi += 1;
            }
            "--no-clipboard" => {
                policy.no_clipboard = true;
                argi += 1;
            }
            "--no-gpu" => {
                policy.no_gpu = true;
                argi += 1;
            }
            "--no-fullscreen" => {
                policy.no_fullscreen = true;
                argi += 1;
            }
            "--title-prefix" if argi + 1 < args.len() => {
                policy.title_prefix = Some(args[argi + 1].clone());
                argi += 2;
            }
            "--app-id-prefix" if argi + 1 < args.len() => {
                policy.app_id_prefix = Some(args[argi + 1].clone());
                argi += 2;
            }
            "--secctx" if argi + 1 < args.len() => {
                secctx_spec = Some(args[argi + 1].clone());
                argi += 2;
            }
            "--peer-uid" if argi + 1 < args.len() => {
                let raw = &args[argi + 1];
                if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
                    eprintln!("kikko-wayland-relay: invalid --peer-uid '{}'", raw);
                    process::exit(2);
                }
                match raw.parse::<u32>() {
                    Ok(u) => expected_peer_uid = Some(u),
                    Err(_) => {
                        eprintln!("kikko-wayland-relay: invalid --peer-uid '{}'", raw);
                        process::exit(2);
                    }
                }
                argi += 2;
            }
            "--mode" if argi + 1 < args.len() => {
                match args[argi + 1].as_str() {
                    "0600" => listen_mode = 0o600,
                    "0660" => listen_mode = 0o660,
                    _ => {
                        print_usage();
                        process::exit(2);
                    }
                }
                argi += 2;
            }
            "--" => {
                argi += 1;
                break;
            }
            _ => {
                print_usage();
                process::exit(2);
            }
        }
    }

    if args.len() - argi != 2 {
        print_usage();
        process::exit(2);
    }

    let listen_path = args[argi].clone();
    let upstream_path = args[argi + 1].clone();

    if !sys::harden_process() {
        eprintln!("kikko-wayland-relay: harden_process() failed; refusing to run");
        process::exit(1);
    }
    sys::ignore_sigpipe();
    let _ = sys::install_signal_handler(SIGINT, on_stop_sig, 0);
    let _ = sys::install_signal_handler(SIGTERM, on_stop_sig, 0);

    let mut secctx_sock_path: Option<String> = None;
    let mut secctx_close_wr: Option<OwnedFd> = None;
    let mut effective_upstream = upstream_path.clone();

    if let Some(ref spec) = secctx_spec {
        if spec.len() >= 256 {
            eprintln!("kikko-wayland-relay: --secctx spec too long");
            process::exit(2);
        }
        let parts: Vec<&str> = spec.splitn(3, ':').collect();
        if parts.len() != 3 {
            eprintln!("kikko-wayland-relay: --secctx expects <engine>:<app_id>:<instance_id>");
            process::exit(2);
        }
        match setup_security_context(&upstream_path, parts[0], parts[1], parts[2]) {
            Ok((spath, cwr)) => {
                effective_upstream = spath.clone();
                secctx_sock_path = Some(spath);
                secctx_close_wr = Some(cwr);
            }
            Err(e) => {
                eprintln!("kikko-wayland-relay: {}", e);
                process::exit(1);
            }
        }
    }

    let listen_fd = match sys::bind_unix_listener(&listen_path, listen_mode, 32) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-wayland-relay: bind '{}': errno {}", listen_path, e);
            drop(secctx_close_wr);
            if let Some(ref sp) = secctx_sock_path {
                let _ = fs::remove_file(sp);
            }
            process::exit(1);
        }
    };
    let bound_meta = match fs::symlink_metadata(&listen_path) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("kikko-wayland-relay: lstat '{}': {}", listen_path, e);
            let _ = fs::remove_file(&listen_path);
            drop(secctx_close_wr);
            if let Some(ref sp) = secctx_sock_path {
                let _ = fs::remove_file(sp);
            }
            process::exit(1);
        }
    };
    let bound_dev = bound_meta.dev();
    let bound_ino = bound_meta.ino();

    let mut pairs: Vec<Option<RelayPair>> = (0..MAX_PAIRS).map(|_| None).collect();
    let mut scratch = vec![0u8; DATA_BUF_LEN];
    let mut next_lstat = Instant::now() + Duration::from_secs(1);

    while !STOP.load(Ordering::Relaxed) {
        let now = Instant::now();
        if now >= next_lstat {
            match fs::symlink_metadata(&listen_path) {
                Ok(cur) if cur.dev() == bound_dev && cur.ino() == bound_ino => {}
                _ => break,
            }
            next_lstat = now + Duration::from_secs(1);
        }

        let mut pfds = Vec::with_capacity(2 + MAX_PAIRS * 2);
        let mut pair_map = Vec::with_capacity(2 + MAX_PAIRS * 2);
        let mut side_map = Vec::with_capacity(2 + MAX_PAIRS * 2);

        pfds.push(PollFd { fd: listen_fd.as_raw_fd(), events: POLLIN, revents: 0 });
        pair_map.push(usize::MAX);
        side_map.push(0u8);

        let secctx_pfd_idx = if let Some(ref cwr) = secctx_close_wr {
            let idx = pfds.len();
            pfds.push(PollFd { fd: cwr.as_raw_fd(), events: 0, revents: 0 });
            pair_map.push(usize::MAX);
            side_map.push(0u8);
            Some(idx)
        } else {
            None
        };

        for (i, slot) in pairs.iter_mut().enumerate() {
            let mut drop_pair = false;
            if let Some(p) = slot.as_mut() {
                if p.a_eof && !p.a_to_b.has_pending() && !p.b_wr_closed {
                    unsafe { sys::shutdown(p.b.as_raw_fd(), SHUT_WR) };
                    p.b_wr_closed = true;
                }
                if p.b_eof && !p.b_to_a.has_pending() && !p.a_wr_closed {
                    unsafe { sys::shutdown(p.a.as_raw_fd(), SHUT_WR) };
                    p.a_wr_closed = true;
                }
                if p.a_wr_closed && p.b_wr_closed {
                    drop_pair = true;
                } else {
                    let mut ev_a = 0;
                    if !p.a_eof && !p.a_to_b.has_pending() { ev_a |= POLLIN; }
                    if !p.a_wr_closed && p.b_to_a.has_pending() { ev_a |= POLLOUT; }
                    if ev_a != 0 {
                        pfds.push(PollFd { fd: p.a.as_raw_fd(), events: ev_a, revents: 0 });
                        pair_map.push(i);
                        side_map.push(0);
                    }
                    let mut ev_b = 0;
                    if !p.b_eof && !p.b_to_a.has_pending() { ev_b |= POLLIN; }
                    if !p.b_wr_closed && p.a_to_b.has_pending() { ev_b |= POLLOUT; }
                    if ev_b != 0 {
                        pfds.push(PollFd { fd: p.b.as_raw_fd(), events: ev_b, revents: 0 });
                        pair_map.push(i);
                        side_map.push(1);
                    }
                }
            }
            if drop_pair {
                *slot = None;
            }
        }

        let ready = unsafe { sys::poll(pfds.as_mut_ptr(), pfds.len() as _, 1000) };
        if ready < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if ready == 0 {
            continue;
        }

        if let Some(sidx) = secctx_pfd_idx {
            if (pfds[sidx].revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 {
                // Compositor closed the security-context close_fd (Hyprland exited/restarted)
                break;
            }
        }

        if (pfds[0].revents & POLLIN) != 0 {
            loop {
                let cfd_raw = unsafe {
                    sys::accept4(
                        listen_fd.as_raw_fd(),
                        ptr::null_mut(),
                        ptr::null_mut(),
                        SOCK_NONBLOCK | SOCK_CLOEXEC,
                    )
                };
                if cfd_raw < 0 {
                    break;
                }
                let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };
                if let Some(exp_uid) = expected_peer_uid {
                    match sys::get_peer_cred(cfd.as_raw_fd()) {
                        Ok(cred) if cred.uid == exp_uid => {}
                        Ok(cred) => {
                            eprintln!(
                                "kikko-wayland-relay: rejected unauthorized peer uid={} (expected {})",
                                cred.uid, exp_uid
                            );
                            continue;
                        }
                        Err(_) => {
                            eprintln!(
                                "kikko-wayland-relay: rejected unauthorized peer (SO_PEERCRED failed, expected {})",
                                exp_uid
                            );
                            continue;
                        }
                    }
                }
                let Some(free_slot) = pairs.iter_mut().find(|s| s.is_none()) else {
                    continue;
                };
                let Ok(ufd) = sys::connect_unix_stream_verified(&effective_upstream, true, 2000, Some(unsafe { sys::getuid() })) else {
                    continue;
                };
                *free_slot = Some(RelayPair::new(cfd, ufd));
            }
        }

        let first_pair_k = if secctx_pfd_idx.is_some() { 2 } else { 1 };
        for k in first_pair_k..pfds.len() {
            let rev = pfds[k].revents;
            if rev == 0 {
                continue;
            }
            let idx = pair_map[k];
            let is_a = side_map[k] == 0;
            let mut close_it = false;

            if let Some(p) = pairs[idx].as_mut() {
                if (rev & POLLNVAL) != 0 {
                    close_it = true;
                } else {
                    if (rev & (POLLOUT | POLLHUP | POLLERR)) != 0 {
                        let fd_self = if is_a { p.a.as_raw_fd() } else { p.b.as_raw_fd() };
                        let q_in = if is_a { &mut p.b_to_a } else { &mut p.a_to_b };
                        if q_in.has_pending() && matches!(flush_queue(fd_self, q_in), FlushRes::Error) {
                            close_it = true;
                        }
                    }
                    if !close_it && (rev & (POLLIN | POLLHUP | POLLERR)) != 0 {
                        let self_eof = if is_a { p.a_eof } else { p.b_eof };
                        if !self_eof {
                            match pump_direction(p, is_a, &policy, &mut scratch) {
                                PumpRes::Error => close_it = true,
                                PumpRes::Eof => {
                                    if is_a { p.a_eof = true; } else { p.b_eof = true; }
                                }
                                PumpRes::Ok => {}
                            }
                        }
                    }
                    if (rev & POLLERR) != 0 {
                        close_it = true;
                    }
                }
            }
            if close_it {
                pairs[idx] = None;
            }
        }
    }

    drop(pairs);
    drop(listen_fd);
    if let Ok(end_meta) = fs::symlink_metadata(&listen_path) {
        if end_meta.dev() == bound_dev && end_meta.ino() == bound_ino {
            let _ = fs::remove_file(&listen_path);
        }
    }
    drop(secctx_close_wr);
    if let Some(ref sp) = secctx_sock_path {
        let _ = fs::remove_file(sp);
    }
}

/// Seed a live `RelayPair` with registry `id=2`, advertised globals (`wl_compositor=1`,
/// `wl_shm=2`, `xdg_wm_base=3`), and bound objects (`xdg_wm_base=10`, `xdg_surface=11`,
/// `xdg_toplevel=12`, `wl_shm=13`) so fuzz harnesses actually reach every XDG, SHM, and
/// registry parser branch.
#[allow(dead_code)]
fn seed_fuzz_pair(pol: &RelayPolicy) -> Option<RelayPair> {
    let f0 = sys::open_fd(std::path::Path::new("/dev/null"), sys::O_RDONLY | sys::O_CLOEXEC, 0).ok()?;
    let f1 = sys::open_fd(std::path::Path::new("/dev/null"), sys::O_RDONLY | sys::O_CLOEXEC, 0).ok()?;
    let mut pair = RelayPair::new(f0, f1);

    // C->S: wl_display(1).get_registry(new_id=2)
    let mut cli_reg = WlStreamBuf::new();
    push_u32_ne(&mut cli_reg.data, 1);
    push_u32_ne(&mut cli_reg.data, (12 << 16) | 1);
    push_u32_ne(&mut cli_reg.data, 2);
    filter_wayland_frames(&mut pair, true, pol, &mut cli_reg)?;

    // S->C: advertise wl_compositor(1), wl_shm(2), xdg_wm_base(3)
    let mut srv = WlStreamBuf::new();
    srv.data.extend(build_wl_global_event(2, 1, "wl_compositor", 5));
    srv.data.extend(build_wl_global_event(2, 2, "wl_shm", 1));
    srv.data.extend(build_wl_global_event(2, 3, "xdg_wm_base", 5));
    filter_wayland_frames(&mut pair, false, pol, &mut srv)?;

    // C->S: bind xdg_wm_base(name=3 -> id=10), bind wl_shm(name=2 -> id=13),
    //       xdg_wm_base(10).get_xdg_surface(id=11, surface=1), xdg_surface(11).get_toplevel(id=12)
    let mut cli_bind = WlStreamBuf::new();
    for (gname, iface, ver, new_id) in [(3u32, "xdg_wm_base", 5u32, 10u32), (2u32, "wl_shm", 1u32, 13u32)] {
        let start = cli_bind.data.len();
        push_u32_ne(&mut cli_bind.data, 2);
        push_u32_ne(&mut cli_bind.data, 0);
        push_u32_ne(&mut cli_bind.data, gname);
        wl_push_string(&mut cli_bind.data, iface);
        push_u32_ne(&mut cli_bind.data, ver);
        push_u32_ne(&mut cli_bind.data, new_id);
        let sz = ((cli_bind.data.len() - start) as u32) << 16;
        cli_bind.data[start + 4..start + 8].copy_from_slice(&sz.to_ne_bytes());
    }
    // xdg_wm_base(10).get_xdg_surface(new_id=11, surface=1) -> op 2, 16 B
    push_u32_ne(&mut cli_bind.data, 10);
    push_u32_ne(&mut cli_bind.data, (16 << 16) | 2);
    push_u32_ne(&mut cli_bind.data, 11);
    push_u32_ne(&mut cli_bind.data, 1);
    // xdg_surface(11).get_toplevel(new_id=12) -> op 1, 12 B
    push_u32_ne(&mut cli_bind.data, 11);
    push_u32_ne(&mut cli_bind.data, (12 << 16) | 1);
    push_u32_ne(&mut cli_bind.data, 12);
    filter_wayland_frames(&mut pair, true, pol, &mut cli_bind)?;

    Some(pair)
}

/// Coverage-guided libFuzzer entry point invoked by `rust/fuzz/fuzz_targets/wayland_relay.rs`.
#[allow(dead_code)]
pub fn fuzz_target_entry(data: &[u8]) {
    if data.is_empty() {
        return;
    }
    let from_client = (data[0] & 1) != 0;
    let pol = RelayPolicy {
        allowlist: true,
        no_clipboard: true,
        no_gpu: true,
        no_fullscreen: true,
        title_prefix: Some("[vm] ".into()),
        app_id_prefix: Some("kikko-vm.vm.".into()),
    };
    let Some(mut pair) = seed_fuzz_pair(&pol) else {
        return;
    };
    let mut sb = WlStreamBuf::new();
    sb.data.extend_from_slice(&data[1..]);
    let _ = filter_wayland_frames(&mut pair, from_client, &pol, &mut sb);
    let s = String::from_utf8_lossy(data);
    let t = sanitize_window_title(&s, "[vm] ");
    assert!(t.starts_with("[vm] ") && !t.chars().any(is_unsafe_title_char));
    let a = sanitize_window_app_id(&s, "kikko-vm.vm.");
    assert!(a.starts_with("kikko-vm.vm."));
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
        fn fill(&mut self, buf: &mut [u8]) {
            for b in buf.iter_mut() {
                *b = (self.next() >> 56) as u8;
            }
        }
    }

    #[test]
    fn self_test_passes() {
        run_self_test().expect("wayland-relay self-test");
    }

    #[test]
    fn fuzz_wayland_relay_frames_10k() {
        let pol = RelayPolicy {
            allowlist: true,
            no_clipboard: true,
            no_gpu: true,
            no_fullscreen: true,
            title_prefix: Some("[vm] ".into()),
            app_id_prefix: Some("kikko-vm.vm.".into()),
        };
        let mut rng = XorShift64(0x9E37_79B9_7F4A_7C15);

        let blocked_ifaces = [
            "wl_data_device_manager",
            "zwlr_data_control_manager_v1",
            "ext_data_control_manager_v1",
            "zwp_linux_dmabuf_v1",
            "zwlr_screencopy_manager_v1",
            "zwp_virtual_keyboard_manager_v1",
            "wp_security_context_manager_v1",
        ];

        for iter in 0..10_000usize {
            let mut pair = seed_fuzz_pair(&pol).expect("seed_fuzz_pair");
            debug_assert!(pair.shm_ids.contains(&13) && pair.xdg_wm_base_ids.contains(&10) && pair.xdg_surface_ids.contains(&11) && pair.xdg_toplevel_ids.contains(&12));

            let mode = iter % 5;
            if mode == 0 {
                // Pure random / truncated wire bytes in either direction must never panic
                let len = (rng.next() as usize) % 192;
                let mut sb = WlStreamBuf::new();
                sb.data.resize(len, 0);
                rng.fill(&mut sb.data);
                let _ = filter_wayland_frames(&mut pair, (iter & 1) == 0, &pol, &mut sb);
            } else if mode == 1 {
                // Random blocked interface bind MUST fail closed
                let iface = blocked_ifaces[(rng.next() as usize) % blocked_ifaces.len()];
                let gname = ((rng.next() as u32) % 1000).saturating_add(1);
                let mut sb = WlStreamBuf::new();
                push_u32_ne(&mut sb.data, 2);
                push_u32_ne(&mut sb.data, 0);
                push_u32_ne(&mut sb.data, gname);
                wl_push_string(&mut sb.data, iface);
                push_u32_ne(&mut sb.data, 1);
                push_u32_ne(&mut sb.data, 50);
                let sz = (sb.data.len() as u32) << 16;
                sb.data[4..8].copy_from_slice(&sz.to_ne_bytes());
                assert!(
                    filter_wayland_frames(&mut pair, true, &pol, &mut sb).is_none(),
                    "blocked interface '{}' escaped allowlist",
                    iface
                );
            } else if mode == 2 {
                // Random title / app_id sanitization must never strip prefix or emit unsafe control/bidi chars
                let mut raw_bytes = vec![0u8; (rng.next() as usize) % 96];
                rng.fill(&mut raw_bytes);
                let raw_s = String::from_utf8_lossy(&raw_bytes);
                let t = sanitize_window_title(&raw_s, "[vm] ");
                assert!(t.starts_with("[vm] "));
                assert!(!t.chars().any(is_unsafe_title_char));
                let a = sanitize_window_app_id(&raw_s, "kikko-vm.vm.");
                assert!(a.starts_with("kikko-vm.vm."));
                assert!(a.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')));
            } else if mode == 3 {
                // Attaching a non-S_ISREG pipe FD to any client frame MUST fail closed
                let (pr, _pw) = sys::pipe2_cloexec().expect("pipe");
                let mut sb = WlStreamBuf::new();
                push_u32_ne(&mut sb.data, 13);
                push_u32_ne(&mut sb.data, (16 << 16) | 0);
                push_u32_ne(&mut sb.data, 99);
                push_u32_ne(&mut sb.data, 4096);
                sb.fds.push_back(pr);
                assert!(
                    filter_wayland_frames(&mut pair, true, &pol, &mut sb).is_none(),
                    "non-regular pipe FD escaped strict_client_fds"
                );
            } else {
                // Structured frame header with mutated payload/opcode/size
                let mut sb = WlStreamBuf::new();
                let obj = [1u32, 2, 10, 11, 12, 13][(rng.next() as usize) % 6];
                let op = (rng.next() & 0x0F) as u16;
                let words = ((rng.next() as usize) % 16) + 2;
                let sz = (words * 4) as u32;
                push_u32_ne(&mut sb.data, obj);
                push_u32_ne(&mut sb.data, (sz << 16) | (op as u32));
                let mut body = vec![0u8; (words - 2) * 4];
                rng.fill(&mut body);
                sb.data.extend_from_slice(&body);
                let _ = filter_wayland_frames(&mut pair, (iter & 1) == 0, &pol, &mut sb);
            }
        }
    }
}
