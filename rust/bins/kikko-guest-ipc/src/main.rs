//! Kikko Guest-Side Static-PIE AF_VSOCK IPC & Broker Suite (`kikko-guest-ipc`):
//!   `kikko-open`, `xdg-open`, `kikko-clip`, `kikko-guest-clip-daemon`, `wayland-clip-proxy`.
//!
//! Pure static-PIE `musl` Rust (zero embedded scripting VM, zero Bash, zero `socat`),
//! reading root-owned `/etc/kikko/guest-broker.json` via `kikko-json` and streaming
//! clipboard secrets exclusively through guard-paged, `MADV_WIPEONFORK`-scrubbed `SecBuf`.

mod wl_clip;

use std::ffi::{CString, c_int, c_void};
use std::fs::{self, File};
use std::io::Read;
use std::mem::{size_of, zeroed};
use std::net::TcpListener;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::Path;
use std::process;
use std::ptr;
use std::thread;
use std::time::{Duration, Instant};

use kikko_json::JsonValue;
use kikko_secbuf::{FeedOpts, ReadError, SecBuf};
use kikko_sys::{
    self as sys, EAGAIN, EINTR, EWOULDBLOCK, LOCK_EX, LOCK_UN, O_CLOEXEC, O_CREAT, O_NONBLOCK,
    O_RDONLY, O_RDWR, O_WRONLY, POLLERR, POLLHUP, POLLIN, POLLNVAL, PollFd, SHUT_WR, SIGPIPE,
    SOCK_CLOEXEC, STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO, SockaddrStorage, VMADDR_CID_HOST,
};

const DEFAULT_GUEST_JSON: &str = "/etc/kikko/guest-broker.json";
const CLIP_FILE: &str = "/run/kikko-clip/buffer";
const CLIP_MIME_FILE: &str = "/run/kikko-clip/mime";
const AUDIO_SOCK: &str = "/run/kikko-audio/pulse.sock";
const WL_DIR: &str = "/run/kikko-wayland";
const WL_SOCK: &str = "/run/kikko-wayland/wayland-0";
const MAX_CLIP_BYTES: usize = 4 * 1024 * 1024;
const MAX_LAUNCH_BYTES: usize = 64 * 1024;
const MAX_ROOT_FILE_BYTES: u64 = 2 * 1024 * 1024;

fn valid_clip_mime(s: &str) -> bool {
    matches!(
        s,
        "text/plain"
            | "text/plain;charset=utf-8"
            | "text/html"
            | "text/uri-list"
            | "application/json"
            | "image/png"
            | "image/jpeg"
            | "image/gif"
            | "image/webp"
            | "image/svg+xml"
    )
}

// =============================================================================
// Configuration Loading (TOCTOU-Free Root-Owned File Reader)
// =============================================================================

struct GuestConfig {
    vm_name: String,
    broker_vsock_port: u32,
    default_clip_port: u32,
    default_vsock_port: u32,
    default_audio_port: u32,
    default_dev_preview_port: u32,
    dev_preview_ports: Vec<u16>,
    enable_clipboard: bool,
    is_app_vm: bool,
    is_crosvm_gpu: bool,
    waypipe_managed_by_systemd: bool,
    dev_user: String,
    app_command: String,
    bin_wl_copy: String,
    bin_wl_paste: String,
    bin_waypipe: String,
    bin_sleep: String,
    bin_sh: String,
}

impl Default for GuestConfig {
    fn default() -> Self {
        Self {
            vm_name: "sandbox".into(),
            broker_vsock_port: 9900,
            default_clip_port: 8200,
            default_vsock_port: 6000,
            default_audio_port: 6200,
            default_dev_preview_port: 9200,
            dev_preview_ports: Vec::new(),
            enable_clipboard: false,
            is_app_vm: false,
            is_crosvm_gpu: false,
            waypipe_managed_by_systemd: false,
            dev_user: "dev".into(),
            app_command: String::new(),
            bin_wl_copy: "wl-copy".into(),
            bin_wl_paste: "wl-paste".into(),
            bin_waypipe: "waypipe".into(),
            bin_sleep: "sleep".into(),
            bin_sh: "/bin/sh".into(),
        }
    }
}

impl GuestConfig {
    fn from_json(val: &JsonValue) -> Self {
        let mut cfg = Self::default();
        if let Some(s) = val.get_str("vmName") { cfg.vm_name = s.to_string(); }
        if let Some(p) = val.get_u64("brokerVsockPort").and_then(|v| u32::try_from(v).ok()) {
            cfg.broker_vsock_port = p;
        }
        if let Some(p) = val.get_u64("defaultClipPort").and_then(|v| u32::try_from(v).ok()) {
            cfg.default_clip_port = p;
        }
        if let Some(p) = val.get_u64("defaultVsockPort").and_then(|v| u32::try_from(v).ok()) {
            cfg.default_vsock_port = p;
        }
        if let Some(p) = val.get_u64("defaultAudioPort").and_then(|v| u32::try_from(v).ok()) {
            cfg.default_audio_port = p;
        }
        if let Some(p) = val.get_u64("defaultDevPreviewPort").and_then(|v| u32::try_from(v).ok()) {
            cfg.default_dev_preview_port = p;
        }
        if let Some(arr) = val.get_array("devPreviewPorts") {
            cfg.dev_preview_ports = arr
                .iter()
                .filter_map(|v| v.as_u64().and_then(|p| u16::try_from(p).ok()))
                .filter(|&p| p >= 1024)
                .collect();
        }
        if let Some(b) = val.get_bool("enableClipboard") { cfg.enable_clipboard = b; }
        if let Some(b) = val.get_bool("isAppVm") { cfg.is_app_vm = b; }
        if let Some(b) = val.get_bool("isCrosvmGpu") { cfg.is_crosvm_gpu = b; }
        if let Some(b) = val.get_bool("waypipeManagedBySystemd") { cfg.waypipe_managed_by_systemd = b; }
        if let Some(s) = val.get_str("devUser") { cfg.dev_user = s.to_string(); }
        if let Some(s) = val.get_str("appCommand") { cfg.app_command = s.to_string(); }
        if let Some(bins) = val.get("bins") {
            if let Some(s) = bins.get_str("wlCopy") { cfg.bin_wl_copy = s.to_string(); }
            if let Some(s) = bins.get_str("wlPaste") { cfg.bin_wl_paste = s.to_string(); }
            if let Some(s) = bins.get_str("waypipe") { cfg.bin_waypipe = s.to_string(); }
            if let Some(s) = bins.get_str("sleep") { cfg.bin_sleep = s.to_string(); }
            if let Some(s) = bins.get_str("sh") { cfg.bin_sh = s.to_string(); }
        }
        cfg
    }
}

/// TOCTOU-free root-owned file reader: opens first (following NixOS `/etc` symlinks),
/// then verifies `fstat` `is_file && uid == 0 && gid == 0 && (mode & 0o022) == 0`.
fn read_root_file(path: &Path) -> Option<String> {
    let fd = sys::open_fd(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK, 0).ok()?;
    let mut file = File::from(fd);
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file()
        || meta.uid() != 0
        || meta.gid() != 0
        || (meta.mode() & 0o022) != 0
        || meta.len() > MAX_ROOT_FILE_BYTES
    {
        return None;
    }
    let mut buf = Vec::with_capacity((meta.len() as usize).min(65536));
    let mut chunk = [0u8; 8192];
    loop {
        match file.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if buf.len() + n > MAX_ROOT_FILE_BYTES as usize {
                    return None;
                }
                buf.extend_from_slice(&chunk[..n]);
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    String::from_utf8(buf).ok()
}

fn load_guest_config() -> GuestConfig {
    let Some(raw) = read_root_file(Path::new(DEFAULT_GUEST_JSON)) else {
        return GuestConfig::default();
    };
    match kikko_json::parse(&raw) {
        Ok(val) => GuestConfig::from_json(&val),
        Err(_) => GuestConfig::default(),
    }
}

// =============================================================================
// Pure Parsing & Validation Helpers
// =============================================================================

fn parse_cmdline_param(cmdline: &str, key: &str) -> Option<String> {
    if key.is_empty() {
        return None;
    }
    let prefix = format!("{}=", key);
    let mut out: Option<String> = None;
    for tok in cmdline.trim().split(' ') {
        if let Some(v) = tok.strip_prefix(&prefix) {
            if !v.is_empty() {
                out = Some(v.to_string());
            }
        }
    }
    out
}

fn read_proc_cmdline() -> String {
    fs::read_to_string("/proc/cmdline").unwrap_or_default()
}

fn valid_http_url(u: &str) -> bool {
    if u.len() < 8 || u.len() > 2048 {
        return false;
    }
    let rest = if let Some(r) = u.strip_prefix("http://") {
        r
    } else if let Some(r) = u.strip_prefix("https://") {
        r
    } else {
        return false;
    };
    if rest.is_empty() {
        return false;
    }
    rest.bytes().all(|b| {
        b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'.' | b'_' | b'~' | b':' | b'/' | b'?' | b'#' | b'[' | b']' | b'@'
                    | b'!' | b'$' | b'&' | b'\'' | b'(' | b')' | b'*' | b'+' | b',' | b';'
                    | b'=' | b'%' | b'-'
            )
    })
}

fn parse_nul_args(buf: &[u8]) -> Vec<String> {
    if buf.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    for (i, &b) in buf.iter().enumerate() {
        if b == 0 {
            out.push(String::from_utf8_lossy(&buf[start..i]).to_string());
            start = i + 1;
        }
    }
    if start < buf.len() {
        out.push(String::from_utf8_lossy(&buf[start..]).to_string());
    }
    out
}

fn split_simple_cmd(cmd: &str) -> Vec<String> {
    cmd.trim()
        .split(' ')
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

fn socket_exists(path: &str) -> bool {
    fs::symlink_metadata(path)
        .map(|m| m.file_type().is_socket())
        .unwrap_or(false)
}

fn wl_env() -> Vec<(String, Option<String>)> {
    vec![
        ("XDG_RUNTIME_DIR".into(), Some(WL_DIR.into())),
        ("WAYLAND_DISPLAY".into(), Some("wayland-0".into())),
    ]
}

// =============================================================================
// Low-Level Stream & Subprocess Helpers
// =============================================================================

fn fd_read_line(fd: RawFd, max_len: usize, timeout_ms: i32) -> Option<String> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut out = Vec::with_capacity(64);
    let mut saw_nl = false;
    let mut saw_eof = false;
    // Loop up to `max_len + 1` bytes so over-long lines fail closed instead of silently
    // truncating and leaving the remainder unread to desync PUSH_LEN / LAUNCH_LEN bodies.
    while out.len() <= max_len {
        let now = Instant::now();
        if now >= deadline {
            return None;
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128).max(1) as c_int;
        let mut pfd = PollFd { fd, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR { continue; }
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
            saw_eof = true;
            break;
        }
        if ch == b'\n' {
            saw_nl = true;
            break;
        }
        if ch == b'\r' {
            continue;
        }
        if out.len() >= max_len {
            return None;
        }
        out.push(ch);
    }
    if (!saw_nl && !saw_eof) || out.is_empty() {
        return None;
    }
    String::from_utf8(out).ok()
}

fn fd_read_bounded(fd: RawFd, max_bytes: usize, timeout_ms: i32) -> Vec<u8> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.max(1) as u64);
    let mut out = Vec::new();
    let mut tmp = [0u8; 4096];
    while out.len() < max_bytes {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let rem = deadline.duration_since(now).as_millis().min(i32::MAX as u128) as c_int;
        let mut pfd = PollFd { fd, events: POLLIN, revents: 0 };
        let pr = loop {
            pfd.revents = 0;
            let r = unsafe { sys::poll(&mut pfd, 1, rem) };
            if r < 0 && sys::last_errno() == EINTR { continue; }
            break r;
        };
        if pr <= 0 || (pfd.revents & POLLNVAL) != 0 {
            break;
        }
        let want = (max_bytes - out.len()).min(tmp.len());
        let n = unsafe { sys::read(fd, tmp.as_mut_ptr() as *mut c_void, want) };
        if n < 0 {
            let err = sys::last_errno();
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue;
            }
            break;
        }
        if n == 0 {
            break;
        }
        out.extend_from_slice(&tmp[..n as usize]);
        if (pfd.revents & (POLLHUP | POLLERR)) != 0 {
            continue;
        }
    }
    out
}

/// Double-fork detached process launcher with 4-byte PID pipe handoff so grandchild
/// processes are reparented to PID 1 (preventing zombies that break `kill(pid, 0)` checks).
fn spawn_detached(
    argv: &[String],
    env: &[(String, String)],
    cwd: Option<&str>,
) -> Option<i32> {
    if argv.is_empty() || argv.len() > 64 {
        return None;
    }
    let c_argv: Vec<CString> = argv.iter().map(|s| CString::new(s.as_str()).ok()).collect::<Option<_>>()?;
    let c_env: Vec<(CString, CString)> = env
        .iter()
        .map(|(k, v)| Some((CString::new(k.as_str()).ok()?, CString::new(v.as_str()).ok()?)))
        .collect::<Option<_>>()?;
    let c_cwd = match cwd {
        Some(c) => Some(CString::new(c).ok()?),
        None => None,
    };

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
            sys::reset_signal_default(SIGPIPE);
            let dn = sys::open(b"/dev/null\0".as_ptr() as *const _, O_RDWR, 0);
            if dn >= 0 {
                if dn != STDIN_FILENO { let _ = sys::dup2(dn, STDIN_FILENO); }
                if dn != STDOUT_FILENO { let _ = sys::dup2(dn, STDOUT_FILENO); }
                if dn != STDERR_FILENO { let _ = sys::dup2(dn, STDERR_FILENO); }
                if dn > STDERR_FILENO {
                    sys::close(dn);
                }
            }
            if let Some(ref d) = c_cwd {
                let _ = sys::chdir(d.as_ptr());
            }
            for (k, v) in &c_env {
                sys::setenv(k.as_ptr(), v.as_ptr(), 1);
            }
            let mut ptrs = [ptr::null(); 65];
            for (i, a) in c_argv.iter().enumerate() {
                ptrs[i] = a.as_ptr();
            }
            ptrs[c_argv.len()] = ptr::null();
            sys::execvp(ptrs[0], ptrs.as_ptr());
            sys::_exit(127);
        }
    }

    drop(pid_wr);
    let mut pid_bytes = [0u8; 4];
    let mut got = 0usize;
    while got < 4 {
        let n = unsafe {
            sys::read(raw_rd, pid_bytes[got..].as_mut_ptr() as *mut c_void, 4 - got)
        };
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

// =============================================================================
// 1. `kikko-open` & `xdg-open` (DIRECT AF_VSOCK TO HOST CID 2)
// =============================================================================

fn handle_open(cfg: &GuestConfig, args: &[String]) -> i32 {
    if args.is_empty() || args[0] == "-h" || args[0] == "--help" {
        eprintln!("Usage: kikko-open <https://url>");
        eprintln!("Sends an http(s) URL over AF_VSOCK to the Host kikko-url-broker for confirmation in app-firefox.");
        return 0;
    }
    let url = &args[0];
    if url.len() > 2048 {
        eprintln!("kikko-open: URL exceeds 2048-byte safety limit.");
        return 1;
    }
    if url.contains('\n') || url.contains('\r') {
        eprintln!("kikko-open: Refusing URL containing control newline characters.");
        return 1;
    }
    if !valid_http_url(url) {
        eprintln!("kikko-open: Refusing non-http(s) or malformed URI: {}", url);
        return 1;
    }

    let vm_id = parse_cmdline_param(&read_proc_cmdline(), "kikko.vm_id")
        .unwrap_or_else(|| cfg.vm_name.clone());
    let port = cfg.broker_vsock_port;

    let Ok(fd) = sys::vsock_connect(VMADDR_CID_HOST, port, 10_000) else {
        eprintln!("kikko-open: Host kikko-url-broker is unreachable on vsock 2:{}.", port);
        return 1;
    };
    let req = format!("OPEN_URL\t{}\t{}\n", vm_id, url);
    if kikko_secbuf::write_fd(fd.as_raw_fd(), req.as_bytes(), 10_000).is_err() {
        eprintln!("kikko-open: Host kikko-url-broker is unreachable on vsock 2:{}.", port);
        return 1;
    }
    unsafe { sys::shutdown(fd.as_raw_fd(), SHUT_WR) };
    let reply = fd_read_line(fd.as_raw_fd(), 128, 30_000);
    match reply.as_deref() {
        Some(r) if r.starts_with("OK") => 0,
        Some(r) if r.starts_with("DENIED") => {
            eprintln!("kikko-open: URL open request denied on Host.");
            1
        }
        _ => {
            eprintln!("kikko-open: Host kikko-url-broker is unreachable on vsock 2:{}.", port);
            1
        }
    }
}

fn which_in_path(prog: &str) -> Option<String> {
    let path_var = std::env::var("PATH").unwrap_or_else(|_| "/run/current-system/sw/bin:/usr/bin:/bin".into());
    for dir in path_var.split(':') {
        if dir.is_empty() { continue; }
        let cand = format!("{}/{}", dir.trim_end_matches('/'), prog);
        if let Ok(m) = fs::metadata(&cand) {
            if m.is_file() && (m.mode() & 0o111) != 0 {
                return Some(cand);
            }
        }
    }
    None
}

fn handle_xdg_open(cfg: &GuestConfig, args: &[String]) -> i32 {
    let a0 = args.first().map(String::as_str).unwrap_or("");
    if a0.starts_with("http://") || a0.starts_with("https://") {
        return handle_open(cfg, &[a0.to_string()]);
    }
    // Local file handling strictly inside this Guest VM (never crosses to Host):
    let local_path = a0.strip_prefix("file://").unwrap_or(a0);
    if !local_path.is_empty() && Path::new(local_path).exists() {
        let ext = Path::new(local_path)
            .extension()
            .and_then(|e| e.to_str())
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_default();
        let has_gui = !std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty() || socket_exists(WL_SOCK);
        let candidates: &[&str] = match ext.as_str() {
            "pdf" if has_gui => &["zathura", "firefox"],
            "png" | "jpg" | "jpeg" | "gif" | "webp" | "svg" if has_gui => &["imv", "firefox"],
            "html" | "htm" if has_gui => &["firefox", "nvim", "less"],
            _ => &["nvim", "vim", "less"],
        };
        for &bin in candidates {
            if let Some(abs) = which_in_path(bin) {
                let argv = vec![abs.clone(), local_path.to_string()];
                if has_gui && matches!(bin, "zathura" | "imv" | "firefox") {
                    let env = if std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty() {
                        vec![
                            ("XDG_RUNTIME_DIR".into(), WL_DIR.into()),
                            ("WAYLAND_DISPLAY".into(), "wayland-0".into()),
                        ]
                    } else {
                        Vec::new()
                    };
                    return if spawn_detached(&argv, &env, None).is_some() { 0 } else { 1 };
                } else if sys::is_tty(STDIN_FILENO) {
                    let _ = sys::execv_with_env(&abs, &argv, None, None);
                    return 127;
                }
            }
        }
        eprintln!("xdg-open: local Guest path '{}' exists, but no interactive viewer is installed/attached (open with '$EDITOR' or 'gui-run <viewer>').", local_path);
        return 1;
    }
    eprintln!("xdg-open: Only http(s) URLs (via kikko-open) or existing Guest-local files are supported.");
    1
}

// =============================================================================
// 2. GUEST `kikko-clip` CLI (`copy|paste|clear`) — GUARD-PAGED `SecBuf` + MIME
// =============================================================================

fn store_secbuf_to_clip(
    sb: &SecBuf,
    wl_copy_bin: &str,
    mime: &str,
    timeout_ms: i32,
    require_wayland: bool,
) -> bool {
    let clean_mime = if valid_clip_mime(mime) { mime } else { "text/plain;charset=utf-8" };
    let env = wl_env();
    let mut stored = false;
    if socket_exists(WL_SOCK) && !wl_copy_bin.is_empty() {
        let argv = vec![wl_copy_bin.to_string(), "--type".into(), clean_mime.to_string()];
        if matches!(sb.spawn_feed(&argv, &env, &FeedOpts::default(), None, 0, timeout_ms), Ok(0)) {
            stored = true;
            kikko_secbuf::wipe_and_unlink(Path::new(CLIP_FILE));
            let _ = fs::remove_file(CLIP_MIME_FILE);
        }
    }
    if !stored && !require_wayland {
        if kikko_secbuf::write_file_atomic(Path::new(CLIP_FILE), sb.as_slice(), 0o600).is_ok() {
            let _ = fs::write(CLIP_MIME_FILE, format!("{}\n", clean_mime));
            stored = true;
        }
    }
    stored
}

fn detect_guest_wl_mime(wl_paste_bin: &str, timeout_ms: i32) -> (String, bool) {
    let env = wl_env();
    let Ok(mut sb) = SecBuf::alloc(4096) else {
        return ("text/plain;charset=utf-8".into(), false);
    };
    let argv = vec![wl_paste_bin.to_string(), "--list-types".into()];
    if matches!(sb.spawn_capture(&argv, &env, 4096, timeout_ms), Ok(0)) {
        let text = String::from_utf8_lossy(sb.as_slice());
        let types: Vec<String> = text
            .lines()
            .map(|l| l.trim().to_ascii_lowercase())
            .filter(|l| !l.is_empty())
            .collect();
        let has_text = types.iter().any(|t| t == "text/plain;charset=utf-8" || t == "text/plain");
        if !has_text {
            for cand in ["image/png", "image/jpeg", "image/webp", "image/gif", "image/svg+xml"] {
                if types.iter().any(|t| t == cand) {
                    return (cand.to_string(), true);
                }
            }
        }
        if types.iter().any(|t| t == "text/plain;charset=utf-8") {
            return ("text/plain;charset=utf-8".into(), false);
        }
    }
    ("text/plain".into(), false)
}

fn load_clip_to_secbuf(
    sb: &mut SecBuf,
    wl_paste_bin: &str,
    max_bytes: usize,
    timeout_ms: i32,
) -> Result<String, ReadError> {
    let env = wl_env();
    let mut too_large = false;
    let mut mime = "text/plain;charset=utf-8".to_string();
    if socket_exists(WL_SOCK) && !wl_paste_bin.is_empty() {
        let (detected, is_bin) = detect_guest_wl_mime(wl_paste_bin, timeout_ms);
        let argv = if is_bin {
            vec![wl_paste_bin.to_string(), "--type".into(), detected.clone()]
        } else {
            vec![wl_paste_bin.to_string(), "-n".into()]
        };
        match sb.spawn_capture(&argv, &env, max_bytes, timeout_ms) {
            Ok(0) => {
                mime = detected;
            }
            Err(ReadError::TooLarge) => {
                too_large = true;
            }
            _ => sb.clear(),
        }
    }
    if too_large {
        return Err(ReadError::TooLarge);
    }
    if sb.is_empty() {
        match sb.read_file(Path::new(CLIP_FILE), max_bytes, true) {
            Ok(()) => {
                if let Ok(m) = fs::read_to_string(CLIP_MIME_FILE) {
                    let clean = m.trim().to_ascii_lowercase();
                    if valid_clip_mime(&clean) {
                        mime = clean;
                    }
                }
            }
            Err(ReadError::TooLarge) => return Err(ReadError::TooLarge),
            Err(_) => sb.clear(),
        }
    }
    Ok(mime)
}

fn handle_guest_clip_cli(cfg: &GuestConfig, args: &[String]) -> i32 {
    let _ = sys::harden_process();
    let act = args.first().map(String::as_str).unwrap_or("help");
    match act {
        "copy" | "set" | "in" => {
            let Ok(mut sb) = SecBuf::alloc(MAX_CLIP_BYTES) else { return 1; };
            if sb.read_fd(STDIN_FILENO, MAX_CLIP_BYTES, -1).is_err() {
                return 1;
            }
            if store_secbuf_to_clip(&sb, &cfg.bin_wl_copy, "text/plain;charset=utf-8", 5000, false) { 0 } else { 1 }
        }
        "paste" | "get" | "out" => {
            let Ok(mut sb) = SecBuf::alloc(MAX_CLIP_BYTES) else { return 1; };
            if load_clip_to_secbuf(&mut sb, &cfg.bin_wl_paste, MAX_CLIP_BYTES, 5000).is_err() {
                return 1;
            }
            if !sb.is_empty() && kikko_secbuf::write_fd(STDOUT_FILENO, sb.as_slice(), -1).is_err() {
                return 1;
            }
            0
        }
        "clear" => {
            kikko_secbuf::wipe_and_unlink(Path::new(CLIP_FILE));
            let _ = fs::remove_file(CLIP_MIME_FILE);
            if socket_exists(WL_SOCK) && !cfg.bin_wl_copy.is_empty() {
                let Ok(dummy) = SecBuf::alloc(64) else { return 1; };
                let argv = vec![cfg.bin_wl_copy.clone(), "--clear".into()];
                let env = wl_env();
                if matches!(dummy.spawn_feed(&argv, &env, &FeedOpts::default(), None, 0, 5000), Ok(0)) {
                    return 0;
                }
                return 1;
            }
            0
        }
        _ => {
            eprintln!("Usage: kikko-clip <copy|paste|clear>");
            eprintln!("  Pipe stdin to 'kikko-clip copy' inside a VM, then run 'kikko-clip pull <vm>' on the Host.");
            0
        }
    }
}

// =============================================================================
// 3. GUEST `kikko-guest-clip-daemon` (DIRECT AF_VSOCK, CID == 2 ENFORCED)
// =============================================================================

fn parse_valid_vsock_port(cmdline: &str, key: &str, fallback: u32) -> u32 {
    parse_cmdline_param(cmdline, key)
        .and_then(|s| s.parse::<u32>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(fallback)
}

fn build_guest_waypipe_argv(cfg: &GuestConfig, app_port: u32) -> Vec<String> {
    vec![
        cfg.bin_waypipe.clone(),
        "--no-gpu".into(),
        "--vsock".into(),
        "-s".into(),
        format!("2:{}", app_port),
        "--display".into(),
        "wayland-0".into(),
        "server".into(),
        "--".into(),
        cfg.bin_sleep.clone(),
        "infinity".into(),
    ]
}

fn wayland_sock_connectable() -> bool {
    sys::connect_unix_stream_timeout(WL_SOCK, true, 250).is_ok()
}

fn ensure_guest_waypipe_server(cfg: &GuestConfig) -> bool {
    if cfg.waypipe_managed_by_systemd {
        // Waypipe and (in explicit mode) wayland-clip-proxy are supervised by dedicated
        // systemd units; never unlink WL_SOCK or spawn a competing waypipe process.
        let dl = Instant::now() + Duration::from_millis(15000);
        while Instant::now() < dl {
            if wayland_sock_connectable() {
                return true;
            }
            thread::sleep(Duration::from_millis(25));
        }
        return wayland_sock_connectable();
    }
    if wayland_sock_connectable() {
        return true;
    }

    let lock_path = format!("{}/.waypipe.lock", WL_DIR);
    let pid_path = format!("{}/.waypipe.pid", WL_DIR);
    let Ok(lfd) = sys::open_fd(Path::new(&lock_path), O_CREAT | O_WRONLY | O_CLOEXEC, 0o600) else {
        return false;
    };
    while unsafe { sys::flock(lfd.as_raw_fd(), LOCK_EX) } < 0 {
        if sys::last_errno() != EINTR {
            return false;
        }
    }

    let wp_pid: Option<i32> = fs::read_to_string(&pid_path)
        .ok()
        .and_then(|s| s.trim().parse::<i32>().ok())
        .filter(|&p| p > 0);
    let alive = wayland_sock_connectable()
        || (socket_exists(WL_SOCK) && wp_pid.map(|p| unsafe { sys::kill(p, 0) } == 0).unwrap_or(false));

    if !alive {
        let _ = fs::remove_file(WL_SOCK);
        let _ = fs::remove_file(&pid_path);
        let app_port = parse_valid_vsock_port(&read_proc_cmdline(), "kikko.vsock_port", cfg.default_vsock_port);
        let argv = build_guest_waypipe_argv(cfg, app_port);
        let env = vec![("XDG_RUNTIME_DIR".into(), WL_DIR.into())];
        if let Some(new_pid) = spawn_detached(&argv, &env, None) {
            let _ = fs::write(&pid_path, format!("{}\n", new_pid));
            let dl = Instant::now() + Duration::from_millis(5000);
            while Instant::now() < dl {
                if socket_exists(WL_SOCK) {
                    break;
                }
                thread::sleep(Duration::from_millis(25));
            }
        }
    }

    let _ = unsafe { sys::flock(lfd.as_raw_fd(), LOCK_UN) };
    socket_exists(WL_SOCK)
}

fn spawn_guest_app(cfg: &GuestConfig, extra_args: &[String]) -> bool {
    let app_argv = split_simple_cmd(&cfg.app_command);
    if app_argv.is_empty() {
        return false;
    }
    if !cfg.is_crosvm_gpu {
        let _ = ensure_guest_waypipe_server(cfg);
    }
    let home_dir = format!("/home/{}", cfg.dev_user);
    let mut launch_argv = vec![
        cfg.bin_sh.clone(),
        "-c".into(),
        "if [ -r /etc/set-environment ]; then set +u; . /etc/set-environment; set -u; fi; export HOME=\"$KIKKO_HOME\" USER=\"$KIKKO_USER\" PATH=\"/run/wrappers/bin:$KIKKO_HOME/.local/bin:/run/current-system/sw/bin\" XDG_RUNTIME_DIR=\"/run/kikko-wayland\" WAYLAND_DISPLAY=\"wayland-0\"; exec \"$@\"".into(),
        "_".into(),
    ];
    launch_argv.extend(app_argv);
    launch_argv.extend_from_slice(extra_args);
    let env = vec![
        ("HOME".into(), home_dir.clone()),
        ("USER".into(), cfg.dev_user.clone()),
        ("KIKKO_HOME".into(), home_dir.clone()),
        ("KIKKO_USER".into(), cfg.dev_user.clone()),
        ("XDG_RUNTIME_DIR".into(), WL_DIR.into()),
        ("WAYLAND_DISPLAY".into(), "wayland-0".into()),
    ];
    spawn_detached(&launch_argv, &env, Some(&home_dir)).is_some()
}

fn handle_clip_daemon(cfg: &GuestConfig) -> i32 {
    let _ = sys::harden_process();
    let port: u32 = parse_cmdline_param(&read_proc_cmdline(), "kikko.clip_port")
        .and_then(|s| s.parse::<u32>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(cfg.default_clip_port);

    let enable_clip = cfg.enable_clipboard;
    let enable_launch = cfg.is_app_vm && !cfg.app_command.trim().is_empty();

    let lfd = match sys::vsock_listen(port, 32) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-guest-clip-daemon: failed to bind AF_VSOCK port {} (errno {})", port, e);
            return 1;
        }
    };

    loop {
        let mut peer_ss: SockaddrStorage = unsafe { zeroed() };
        let mut peer_len = size_of::<SockaddrStorage>() as u32;
        let cfd_raw = unsafe {
            sys::accept4(
                lfd.as_raw_fd(),
                &mut peer_ss as *mut SockaddrStorage as *mut c_void,
                &mut peer_len,
                SOCK_CLOEXEC,
            )
        };
        if cfd_raw < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            thread::sleep(Duration::from_millis(50));
            continue;
        }
        let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };

        // Kernel-enforced peer authentication: strictly accept Host CID 2 (`VMADDR_CID_HOST`)
        if sys::extract_vsock_cid(&peer_ss, peer_len) != Some(VMADDR_CID_HOST) {
            continue;
        }
        let raw_fd = cfd.as_raw_fd();
        let Some(cmd) = fd_read_line(raw_fd, 128, 5000) else {
            continue;
        };

        if cmd == "PING" {
            let _ = kikko_secbuf::write_fd(raw_fd, b"PONG\n", 5000);
            unsafe { sys::shutdown(raw_fd, SHUT_WR) };
        } else if cmd == "SYNC" {
            // Host-only (`VMADDR_CID_HOST == 2`) pre-checkpoint dirty page-cache flush:
            // unprivileged `sync(2)` flushes Guest ext4 dirty buffers to `virtio-blk`
            // without the root-deadlock hazard of `FIFREEZE`.
            unsafe { sys::sync() };
            let _ = kikko_secbuf::write_fd(raw_fd, b"OK\n", 5000);
            unsafe { sys::shutdown(raw_fd, SHUT_WR) };
        } else if let Some(rest) = cmd.strip_prefix("RESIZE ") {
            // Out-of-band Host-only (`VMADDR_CID_HOST == 2`) `TIOCSWINSZ` resize for
            // the `devUser` virtio-console (`/dev/hvc0`) — zero keystrokes injected into
            // active Neovim/Tmux/shell sessions, and zero access to admin `/dev/hvc1`.
            let mut it = rest.split_whitespace();
            let parsed = match (it.next(), it.next(), it.next()) {
                (Some(r), Some(c), None) => match (r.parse::<u16>(), c.parse::<u16>()) {
                    (Ok(rows), Ok(cols)) if (4..=500).contains(&rows) && (10..=1000).contains(&cols) => {
                        Some((rows, cols))
                    }
                    _ => None,
                },
                _ => None,
            };
            let ok = if let Some((rows, cols)) = parsed {
                sys::open_fd(
                    Path::new("/dev/hvc0"),
                    sys::O_RDWR | sys::O_NOCTTY | sys::O_NONBLOCK | sys::O_CLOEXEC,
                    0,
                )
                .map(|tfd| sys::set_tty_size(tfd.as_raw_fd(), rows, cols))
                .unwrap_or(false)
            } else {
                false
            };
            let reply: &[u8] = if ok { b"OK\n" } else { b"ERR\n" };
            let _ = kikko_secbuf::write_fd(raw_fd, reply, 5000);
            unsafe { sys::shutdown(raw_fd, SHUT_WR) };
        } else if enable_clip && (cmd == "PUSH" || cmd.starts_with("PUSH ") || cmd.starts_with("PUSH_LEN ")) {
            let (exact_len, req_mime) = if let Some(rest) = cmd.strip_prefix("PUSH_LEN ") {
                let mut parts = rest.trim().splitn(2, ' ');
                let n = parts.next().and_then(|s| s.parse::<usize>().ok());
                let mime = parts
                    .next()
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| valid_clip_mime(s))
                    .unwrap_or_else(|| "text/plain;charset=utf-8".to_string());
                (n, mime)
            } else {
                let mime = cmd
                    .strip_prefix("PUSH ")
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| valid_clip_mime(s))
                    .unwrap_or_else(|| "text/plain;charset=utf-8".to_string());
                (None, mime)
            };
            let stored = if cmd.starts_with("PUSH_LEN ") && exact_len.is_none() {
                false
            } else {
                match SecBuf::alloc(MAX_CLIP_BYTES) {
                    Ok(mut sb) => {
                        let read_res = match exact_len {
                            Some(n) => sb.read_exact_fd(raw_fd, n, MAX_CLIP_BYTES, 5000),
                            None => sb.read_fd(raw_fd, MAX_CLIP_BYTES, 5000),
                        };
                        if read_res.is_ok() {
                            store_secbuf_to_clip(&sb, &cfg.bin_wl_copy, &req_mime, 5000, cfg.is_app_vm)
                        } else {
                            false
                        }
                    }
                    Err(_) => false,
                }
            };
            let reply: &[u8] = if stored { b"OK\n" } else { b"ERR\n" };
            let _ = kikko_secbuf::write_fd(raw_fd, reply, 5000);
            unsafe { sys::shutdown(raw_fd, SHUT_WR) };
        } else if enable_clip && (cmd == "PULL" || cmd == "PULL_MIME") {
            let with_mime = cmd == "PULL_MIME";
            if let Ok(mut sb) = SecBuf::alloc(MAX_CLIP_BYTES) {
                if let Ok(mime) = load_clip_to_secbuf(&mut sb, &cfg.bin_wl_paste, MAX_CLIP_BYTES, 5000) {
                    if !sb.is_empty() {
                        let ok_hdr = if with_mime {
                            let hdr = format!("MIME {}\n", mime);
                            kikko_secbuf::write_fd(raw_fd, hdr.as_bytes(), 5000).is_ok()
                        } else {
                            true
                        };
                        if ok_hdr {
                            let _ = kikko_secbuf::write_fd(raw_fd, sb.as_slice(), 5000);
                        }
                    }
                }
            }
            unsafe { sys::shutdown(raw_fd, SHUT_WR) };
        } else if enable_launch && (cmd == "LAUNCH" || cmd.starts_with("LAUNCH_LEN ")) {
            let raw_args_opt = if let Some(rest) = cmd.strip_prefix("LAUNCH_LEN ") {
                match rest.trim().parse::<usize>() {
                    Ok(n) if n <= MAX_LAUNCH_BYTES => {
                        if n == 0 {
                            Some(Vec::new())
                        } else {
                            match SecBuf::alloc(MAX_LAUNCH_BYTES) {
                                Ok(mut sb) => {
                                    if sb.read_exact_fd(raw_fd, n, MAX_LAUNCH_BYTES, 2000).is_ok() {
                                        Some(sb.as_slice().to_vec())
                                    } else {
                                        None
                                    }
                                }
                                Err(_) => None,
                            }
                        }
                    }
                    _ => None,
                }
            } else {
                Some(fd_read_bounded(raw_fd, MAX_LAUNCH_BYTES, 2000))
            };
            let ok = match raw_args_opt {
                Some(raw_args) => {
                    let extra_args = parse_nul_args(&raw_args);
                    spawn_guest_app(cfg, &extra_args)
                }
                None => false,
            };
            let reply: &[u8] = if ok { b"OK\n" } else { b"ERR\n" };
            let _ = kikko_secbuf::write_fd(raw_fd, reply, 5000);
            unsafe { sys::shutdown(raw_fd, SHUT_WR) };
        }
    }
}

// =============================================================================
// 3b. ZERO-SOCAT GUEST AUDIO & DEV-PREVIEW AF_VSOCK PROXIES
// =============================================================================

fn pump_pair(a: RawFd, b: RawFd) {
    let mut buf = [0u8; 16384];
    let mut a_eof = false;
    let mut b_eof = false;
    while !(a_eof && b_eof) {
        let mut pfds = [
            PollFd { fd: a, events: if a_eof { 0 } else { POLLIN }, revents: 0 },
            PollFd { fd: b, events: if b_eof { 0 } else { POLLIN }, revents: 0 },
        ];
        let r = unsafe { sys::poll(pfds.as_mut_ptr(), 2, 10_000) };
        if r < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if r == 0 {
            continue;
        }
        if !a_eof && (pfds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
            let n = unsafe { sys::read(a, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n < 0 {
                let err = sys::last_errno();
                if err != EINTR && err != EAGAIN && err != EWOULDBLOCK {
                    a_eof = true;
                    unsafe { sys::shutdown(b, SHUT_WR) };
                }
            } else if n == 0 {
                a_eof = true;
                unsafe { sys::shutdown(b, SHUT_WR) };
            } else if kikko_secbuf::write_fd(b, &buf[..n as usize], 10_000).is_err() {
                break;
            }
        }
        if !b_eof && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
            let n = unsafe { sys::read(b, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n < 0 {
                let err = sys::last_errno();
                if err != EINTR && err != EAGAIN && err != EWOULDBLOCK {
                    b_eof = true;
                    unsafe { sys::shutdown(a, SHUT_WR) };
                }
            } else if n == 0 {
                b_eof = true;
                unsafe { sys::shutdown(a, SHUT_WR) };
            } else if kikko_secbuf::write_fd(a, &buf[..n as usize], 10_000).is_err() {
                break;
            }
        }
    }
}

fn handle_audio_proxy(cfg: &GuestConfig) -> i32 {
    let _ = sys::harden_process();
    let audio_port: u32 = parse_cmdline_param(&read_proc_cmdline(), "kikko.audio_port")
        .and_then(|s| s.parse::<u32>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(cfg.default_audio_port);
    let _ = fs::remove_file(AUDIO_SOCK);
    let lfd = match sys::bind_unix_listener(AUDIO_SOCK, 0o600, 32) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-guest-audio: failed to bind {} (errno {})", AUDIO_SOCK, e);
            return 1;
        }
    };
    loop {
        let mut pfd = PollFd { fd: lfd.as_raw_fd(), events: POLLIN, revents: 0 };
        let pr = unsafe { sys::poll(&mut pfd, 1, 5000) };
        if pr <= 0 {
            continue;
        }
        let mut ss: SockaddrStorage = unsafe { zeroed() };
        let mut len = size_of::<SockaddrStorage>() as u32;
        let cfd_raw = unsafe {
            sys::accept4(
                lfd.as_raw_fd(),
                &mut ss as *mut SockaddrStorage as *mut c_void,
                &mut len,
                SOCK_CLOEXEC,
            )
        };
        if cfd_raw < 0 {
            let err = sys::last_errno();
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue;
            }
            thread::sleep(Duration::from_millis(50));
            continue;
        }
        let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };
        thread::spawn(move || {
            let Ok(vfd) = sys::vsock_connect(VMADDR_CID_HOST, audio_port, 5000) else {
                return;
            };
            pump_pair(cfd.as_raw_fd(), vfd.as_raw_fd());
        });
    }
}

fn handle_dev_preview(cfg: &GuestConfig) -> i32 {
    let _ = sys::harden_process();
    if cfg.dev_preview_ports.is_empty() {
        return 0;
    }
    let dp_vsock_port: u32 = parse_cmdline_param(&read_proc_cmdline(), "kikko.dev_preview_port")
        .and_then(|s| s.parse::<u32>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(cfg.default_dev_preview_port);

    let mut handles = Vec::new();
    for &port in &cfg.dev_preview_ports {
        let listener = match TcpListener::bind(("127.0.0.1", port)) {
            Ok(l) => l,
            Err(e) => {
                eprintln!("kikko-guest-dev-preview: bind 127.0.0.1:{} failed: {}", port, e);
                continue;
            }
        };
        handles.push(thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(tcp) = stream else { continue };
                thread::spawn(move || {
                    let Ok(vfd) = sys::vsock_connect(VMADDR_CID_HOST, dp_vsock_port, 5000) else {
                        return;
                    };
                    let req = format!("CONNECT {}\n", port);
                    if kikko_secbuf::write_fd(vfd.as_raw_fd(), req.as_bytes(), 5000).is_err() {
                        return;
                    }
                    let ack = fd_read_line(vfd.as_raw_fd(), 32, 5000);
                    if ack.as_deref() != Some("OK") {
                        return;
                    }
                    pump_pair(tcp.as_raw_fd(), vfd.as_raw_fd());
                });
            }
        }));
    }
    for h in handles {
        let _ = h.join();
    }
    0
}

// =============================================================================
// 4. SELF-TEST & MAIN DISPATCH
// =============================================================================

fn run_self_test() -> Result<(), String> {
    if !valid_http_url("https://nixos.org/channels/") { return Err("valid https URL rejected".into()); }
    if valid_http_url("file:///etc/passwd") { return Err("file URI must be rejected".into()); }
    if valid_http_url("javascript:alert(1)") { return Err("javascript URI must be rejected".into()); }

    let cl = "init=/nix/store/x/init kikko.vm_id=dev.rust kikko.clip_port=310042 kikko.vsock_port=10042";
    if parse_cmdline_param(cl, "kikko.vm_id").as_deref() != Some("dev.rust") {
        return Err("cmdline vm_id parse failed".into());
    }
    if parse_cmdline_param(cl, "kikko.clip_port").as_deref() != Some("310042") {
        return Err("cmdline clip_port parse failed".into());
    }
    if parse_cmdline_param(cl, "kikko.missing").is_some() {
        return Err("missing cmdline param must be None".into());
    }

    if parse_nul_args(b"https://a.example\0--new-tab\0") != vec!["https://a.example", "--new-tab"] {
        return Err("NUL-delimited LAUNCH arg parsing failed".into());
    }
    if !parse_nul_args(b"").is_empty() {
        return Err("empty LAUNCH args must parse empty".into());
    }
    if split_simple_cmd("syncthingtray --windowed --wait") != vec!["syncthingtray", "--windowed", "--wait"] {
        return Err("appCommand tokenization failed".into());
    }

    // Validate JSON parsing & GuestConfig extraction
    let sample_json = r#"{"vmName":"dev","brokerVsockPort":9900,"defaultClipPort":8201,"enableClipboard":true,"bins":{"wlCopy":"/bin/wl-copy"}}"#;
    let parsed = kikko_json::parse(sample_json).map_err(|e| e.to_string())?;
    let cfg = GuestConfig::from_json(&parsed);
    if cfg.vm_name != "dev" || cfg.default_clip_port != 8201 || !cfg.enable_clipboard || cfg.bin_wl_copy != "/bin/wl-copy" {
        return Err("GuestConfig JSON decode mismatch".into());
    }
    if parse_valid_vsock_port("kikko.vsock_port=0", "kikko.vsock_port", 8100) != 8100
        || parse_valid_vsock_port("kikko.vsock_port=abc", "kikko.vsock_port", 8100) != 8100
        || parse_valid_vsock_port("kikko.vsock_port=8199", "kikko.vsock_port", 8100) != 8199
    {
        return Err("parse_valid_vsock_port validation failed".into());
    }
    let wp_argv = build_guest_waypipe_argv(&cfg, 8199);
    if !wp_argv.iter().any(|a| a == "--no-gpu") || !wp_argv.iter().any(|a| a == "2:8199") {
        return Err("build_guest_waypipe_argv missing --no-gpu or vsock target".into());
    }

    // Verify length-prefixed read_exact_fd completes WITHOUT peer SHUT_WR (vhost-device-vsock v0.3.0)
    let (sp0, sp1) = sys::socketpair_unix(sys::SOCK_CLOEXEC).map_err(|e| format!("sp {}", e))?;
    kikko_secbuf::write_fd(sp0.as_raw_fd(), b"EXACT12BYTES", 2000).map_err(|e| format!("wr {:?}", e))?;
    let mut sb_ex = SecBuf::alloc(64).map_err(|e| format!("alloc {:?}", e))?;
    sb_ex
        .read_exact_fd(sp1.as_raw_fd(), 12, 64, 2000)
        .map_err(|e| format!("read_exact_fd without SHUT_WR failed: {:?}", e))?;
    if sb_ex.as_slice() != b"EXACT12BYTES" {
        return Err("read_exact_fd payload mismatch".into());
    }
    drop((sp0, sp1));

    // App-VM fail-closed PUSH guard: require_wayland = true must return false if wl-copy unavailable
    if store_secbuf_to_clip(&sb_ex, "", "text/plain;charset=utf-8", 1000, true) {
        return Err("store_secbuf_to_clip(require_wayland=true) must fail closed without wl-copy".into());
    }

    wl_clip::run_self_test().map_err(|e| format!("wl_clip: {}", e))?;
    kikko_secbuf::self_test()?;
    println!("kikko-guest-ipc self-test ok");
    Ok(())
}

fn validate_json_file(path: &str) -> Result<(), String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("read {}: {}", path, e))?;
    let val = kikko_json::parse(&raw).map_err(|e| e.to_string())?;
    if !val.as_object().is_some() {
        return Err("guest-broker.json root must be a JSON object".into());
    }
    for req in ["schemaVersion", "devUser", "brokerVsockPort", "defaultClipPort", "defaultVsockPort", "bins"] {
        if val.get(req).is_none() {
            return Err(format!("guest-broker.json missing required key '{}'", req));
        }
    }
    let cfg = GuestConfig::from_json(&val);
    if cfg.vm_name.is_empty() || cfg.broker_vsock_port == 0 {
        return Err("invalid guest-broker.json fields".into());
    }
    Ok(())
}

fn main() {
    sys::ignore_sigpipe();
    let args: Vec<String> = std::env::args().collect();
    let argv0 = args.first().map(String::as_str).unwrap_or("kikko-open");
    let generic = argv0.ends_with("kikko-guest-ipc");

    if generic && args.len() == 2 && (args[1] == "--self-test" || args[1] == "--self-test-all") {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-guest-ipc self-test FAILED: {}", e);
            process::exit(1);
        }
        return;
    }
    if generic && args.len() == 3 && args[1] == "--validate-json" {
        if let Err(e) = validate_json_file(&args[2]) {
            eprintln!("kikko-guest-ipc --validate-json FAILED: {}", e);
            process::exit(1);
        }
        return;
    }

    let mut mode: String = if argv0.ends_with("xdg-open") {
        "xdg-open".into()
    } else if argv0.ends_with("kikko-clip") {
        "clip".into()
    } else if argv0.ends_with("kikko-guest-clip-daemon") {
        "clip-daemon".into()
    } else {
        "open".into()
    };

    let mut start_idx = 1usize;
    if generic && args.len() >= 2 {
        if let Some(m) = args[1].strip_prefix("--mode=") {
            mode = m.to_string();
            start_idx = 2;
        }
    }
    let clean = &args[start_idx..];
    let cfg = load_guest_config();

    let rc = match mode.as_str() {
        "open" => handle_open(&cfg, clean),
        "xdg-open" => handle_xdg_open(&cfg, clean),
        "clip" => handle_guest_clip_cli(&cfg, clean),
        "clip-daemon" => handle_clip_daemon(&cfg),
        "audio-proxy" => handle_audio_proxy(&cfg),
        "dev-preview" => handle_dev_preview(&cfg),
        "wayland-clip-proxy" => {
            if clean.len() != 2 {
                eprintln!("Usage: kikko-guest-ipc --mode=wayland-clip-proxy <listen-sock> <upstream-sock>");
                2
            } else {
                wl_clip::run_wayland_clip_proxy(&clean[0], &clean[1])
            }
        }
        _ => {
            eprintln!("kikko-guest-ipc: unknown mode '{}'", mode);
            2
        }
    };
    process::exit(rc);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test_passes() {
        run_self_test().expect("guest-ipc self-test");
    }
}
