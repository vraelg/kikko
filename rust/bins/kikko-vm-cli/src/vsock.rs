//! Host-side AF_VSOCK & Cloud-Hypervisor IPC CLIs: `kikko-broker`, `kikko-clip`,
//! and `--mode=unix-bridge` (zero `socat`, guard-paged `SecBuf` clipboard transfers).

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::net::{TcpListener, TcpStream};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use kikko_secbuf::{FeedOpts, ReadError, SecBuf};
use kikko_sys::{self as sys, EINTR, POLLERR, POLLHUP, POLLIN, POLLNVAL, PollFd, SHUT_WR, WNOHANG};

use crate::config::{
    ETC_KIKKO_DIR, RuntimeConfig, bin_of, load_app_manifest, load_runtime_config,
    load_sandbox_manifest, resolve_app_key_pure, sanitize_vm_label, valid_instance_name,
};
use crate::proc_util::{
    BridgeTarget, accept_unix_with_timeout, accept_vsock_with_timeout, bridge_two_fds,
    ch_vsock_connect, fd_read_line, fd_write_all, poll_fds_ready, run_capture, run_capture_timeout,
    socket_exists, unix_bridge_serve,
};
use crate::tools::{batch_unit_states, resolve_vm_id};

pub const MAX_CLIP_BYTES: usize = 4 * 1024 * 1024;

pub fn valid_clip_mime(s: &str) -> bool {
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

fn select_host_clip_mime(wl_paste: &str) -> (String, bool) {
    let listed = run_capture(&[wl_paste.to_string(), "--list-types".into()], None)
        .filter(|o| o.exit_code == 0)
        .map(|o| o.stdout)
        .unwrap_or_default();
    let types: Vec<String> = listed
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
        ("text/plain;charset=utf-8".to_string(), false)
    } else {
        ("text/plain".to_string(), false)
    }
}

pub fn valid_http_url(u: &str) -> bool {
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
    // Reject `@` userinfo in the authority portion (`https://trusted.org@evil.example/...`)
    // so attackers cannot spoof the visible domain in Fuzzel prompts.
    let auth_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..auth_end];
    if authority.is_empty() || authority.contains('@') {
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

fn format_broker_url_display(url: &str) -> String {
    if url.len() <= 96 {
        return url.to_string();
    }
    let scheme_end = url.find("://").map(|i| i + 3).unwrap_or(0);
    let rest = &url[scheme_end..];
    let auth_end = scheme_end + rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let origin = &url[..auth_end];
    let tail = &url[auth_end..];
    if origin.len() >= 90 {
        // Keep trailing suffix of an overlong host so the registrable domain stays visible.
        let keep = origin.len().saturating_sub(64);
        format!("{}...{}...", &url[..scheme_end], &origin[keep..])
    } else {
        let budget = 93usize.saturating_sub(origin.len());
        if tail.len() <= budget {
            format!("{}{}", origin, tail)
        } else {
            format!("{}{}...", origin, &tail[..budget])
        }
    }
}

pub fn resolve_vm_label_by_cid(etc_dir: &Path, cid: u32, require_root: bool) -> Option<String> {
    if cid <= 2 {
        return None;
    }
    if require_root && !sys::verify_etc_kikko_dir(etc_dir) {
        return None;
    }
    for (sub, id_key) in [("vms", "id"), ("app-vms", "appKey")] {
        let dir = etc_dir.join(sub);
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for ent in rd.flatten() {
            let p = ent.path();
            if p.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            let raw = if require_root {
                sys::read_root_file_string(&p, 2 * 1024 * 1024, true)
            } else {
                fs::read_to_string(&p).ok()
            };
            let Some(text) = raw else { continue };
            let Ok(val) = kikko_json::parse(&text) else { continue };
            if val.get_u64("guestCid") == Some(cid as u64) {
                if let Some(lbl) = val.get_str(id_key) {
                    let clean = sanitize_vm_label(lbl);
                    if !clean.is_empty() {
                        return Some(clean);
                    }
                }
            }
        }
    }
    None
}

fn best_effort_notify(rt: &RuntimeConfig, summary: &str, body: &str) {
    let bin = bin_of(rt, "notifySend", "");
    if !bin.is_empty() && Path::new(bin).exists() {
        let _ = run_capture(&[bin.to_string(), summary.to_string(), body.to_string()], None);
    }
}

fn feed_bytes_via_secbuf(cmd_bin: &str, bytes: &[u8], timeout_ms: i32) -> bool {
    if cmd_bin.is_empty() {
        return false;
    }
    let cap = bytes.len().max(64);
    let Ok(mut sb) = SecBuf::alloc(cap) else {
        return false;
    };
    if bytes.len() > sb.capacity() {
        return false;
    }
    sb.as_mut_capacity()[..bytes.len()].copy_from_slice(bytes);
    sb.set_len(bytes.len());
    let argv = vec![cmd_bin.to_string()];
    matches!(sb.spawn_feed(&argv, &[], &FeedOpts::default(), None, 0, timeout_ms), Ok(0))
}

// =============================================================================
// 1. `kikko-broker` (Cross-Realm URL Broker over AF_VSOCK & CH UNIX Sockets)
// =============================================================================

fn sync_ch_listeners(
    port: u32,
    listeners: &mut BTreeMap<String, (OwnedFd, PathBuf, (u64, u64))>,
) {
    let mut seen: BTreeSet<String> = BTreeSet::new();
    if let Ok(rd) = fs::read_dir("/run") {
        for ent in rd.flatten() {
            let name = ent.file_name().to_string_lossy().to_string();
            let Some(ak) = name.strip_prefix("kikko-app-") else { continue };
            if !valid_instance_name(ak) {
                continue;
            }
            let base_sock = ent.path().join("vsock.sock");
            if !socket_exists(&base_sock) {
                continue;
            }
            seen.insert(ak.to_string());
            let listen_sock = ent.path().join(format!("vsock.sock_{}", port));
            let need_bind = match listeners.get(ak) {
                None => true,
                Some((_, path, saved_di)) => {
                    match fs::symlink_metadata(path) {
                        Ok(m) => (m.dev(), m.ino()) != *saved_di,
                        Err(_) => true,
                    }
                }
            };
            if need_bind {
                listeners.remove(ak);
                if let Ok(lfd) = sys::bind_unix_listener(&listen_sock.to_string_lossy(), 0o660, 16) {
                    if let Ok(m) = fs::symlink_metadata(&listen_sock) {
                        listeners.insert(ak.to_string(), (lfd, listen_sock, (m.dev(), m.ino())));
                    }
                }
            }
        }
    }
    listeners.retain(|k, (_, path, saved_di)| {
        if seen.contains(k) {
            true
        } else {
            if let Ok(m) = fs::symlink_metadata(&*path) {
                if (m.dev(), m.ino()) == *saved_di {
                    let _ = fs::remove_file(&*path);
                }
            }
            false
        }
    });
}

fn handle_broker_conn(rt: &RuntimeConfig, cfd: OwnedFd, vm_label: Option<&str>) {
    let raw_fd = cfd.as_raw_fd();
    // Immediate fail-closed without blocking in read_line for unauthorized peers
    let Some(label) = vm_label.filter(|s| !s.is_empty()) else {
        let _ = fd_write_all(raw_fd, b"DENIED\n", true);
        return;
    };
    let Some(line) = fd_read_line(raw_fd, 4096, 5000) else {
        let _ = fd_write_all(raw_fd, b"DENIED\n", true);
        return;
    };
    let parts: Vec<&str> = line.split('\t').collect();
    if parts.len() != 3 || parts[0] != "OPEN_URL" {
        let _ = fd_write_all(raw_fd, b"DENIED\n", true);
        return;
    }
    let url = parts[2];
    if !valid_http_url(url) || std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty() {
        let _ = fd_write_all(raw_fd, b"DENIED\n", true);
        return;
    }

    let short_url = format_broker_url_display(url);
    let fuzzel = bin_of(rt, "fuzzel", "fuzzel").to_string();
    // Default line 1 to Deny so a focus-stealing popup during typing never opens a URL by accident.
    let menu = format!(
        "Deny                    │ Block cross-realm request from {}\nOpen in Firefox App VM  │ {}\nCopy URL to Clipboard   │ {}\n",
        label, short_url, short_url
    );
    let prompt = format!("URL [{}] // ", label);
    let choice = run_capture_timeout(
        &[
            fuzzel,
            "--dmenu".into(),
            "--width=84".into(),
            "--lines=3".into(),
            format!("--prompt={}", prompt),
        ],
        Some(menu.as_bytes()),
        30_000,
    )
    .filter(|o| o.exit_code == 0)
    .map(|o| o.stdout.trim().to_string())
    .unwrap_or_default();

    let reply: &[u8] = if choice.starts_with("Open in Firefox App VM") {
        let vm_cli = bin_of(rt, "kikkoVmCli", "");
        let browser_app = std::env::var("KIKKO_BROKER_BROWSER_APP")
            .ok()
            .filter(|s| valid_instance_name(s))
            .unwrap_or_else(|| "firefox".to_string());
        if !vm_cli.is_empty() {
            let launched = run_capture_timeout(
                &[
                    vm_cli.to_string(),
                    "--multicall=kikko-app".into(),
                    browser_app.clone(),
                    url.to_string(),
                ],
                None,
                30_000,
            )
            .map(|o| o.exit_code == 0)
            .unwrap_or(false);
            if launched {
                best_effort_notify(
                    rt,
                    &format!("URL Forwarded to app-{}", browser_app),
                    &format!("From {}: {}", label, short_url),
                );
                b"OK\n"
            } else {
                best_effort_notify(
                    rt,
                    &format!("Failed to Forward URL to app-{}", browser_app),
                    &format!("From {}: {}", label, short_url),
                );
                b"DENIED\n"
            }
        } else {
            b"DENIED\n"
        }
    } else if choice.starts_with("Copy URL to Clipboard") {
        let wl_copy = bin_of(rt, "wlCopy", "wl-copy");
        if feed_bytes_via_secbuf(wl_copy, url.as_bytes(), 5000) {
            best_effort_notify(
                rt,
                &format!("URL Copied from {}", label),
                &short_url,
            );
            b"OK_COPIED\n"
        } else {
            b"DENIED\n"
        }
    } else {
        b"DENIED\n"
    };
    let _ = fd_write_all(raw_fd, reply, true);
}

fn reap_broker_workers(workers: &mut Vec<i32>) {
    workers.retain(|&pid| {
        let mut st: std::ffi::c_int = 0;
        let w = unsafe { sys::waitpid(pid, &mut st, WNOHANG) };
        w == 0
    });
}

fn dispatch_broker_worker(
    rt: &RuntimeConfig,
    cfd: OwnedFd,
    lbl: Option<String>,
    workers: &mut Vec<i32>,
    last_by_vm: &mut BTreeMap<String, Instant>,
) {
    reap_broker_workers(workers);
    // Reject unauthorized or rate-limited/flooding peers immediately without blocking accept loop
    let Some(ref label) = lbl else {
        let _ = fd_write_all(cfd.as_raw_fd(), b"DENIED\n", true);
        return;
    };
    let now = Instant::now();
    if let Some(&prev) = last_by_vm.get(label) {
        if now.duration_since(prev) < Duration::from_secs(2) {
            let _ = fd_write_all(cfd.as_raw_fd(), b"DENIED\n", true);
            return;
        }
    }
    if workers.len() >= 4 {
        let _ = fd_write_all(cfd.as_raw_fd(), b"DENIED\n", true);
        return;
    }
    last_by_vm.insert(label.clone(), now);

    let pid = unsafe { sys::fork() };
    if pid < 0 {
        let _ = fd_write_all(cfd.as_raw_fd(), b"DENIED\n", true);
        return;
    }
    if pid == 0 {
        handle_broker_conn(rt, cfd, Some(label.as_str()));
        unsafe { sys::_exit(0) };
    }
    drop(cfd);
    workers.push(pid);
}

pub fn handle_broker(args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("daemon");
    if matches!(sub, "-h" | "--help" | "help") {
        println!("Usage: kikko-broker [daemon]");
        println!("Mediated Host AF_VSOCK cross-realm URL broker for Kikko Guest VMs.");
        return 0;
    }
    let _ = sys::harden_process();
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("kikko-broker: {}", e);
            return 1;
        }
    };
    let port = rt.broker_vsock_port;
    let vfd = match sys::vsock_listen(port, 32) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-broker: failed to bind AF_VSOCK port {} (errno {})", port, e);
            return 1;
        }
    };
    let mut ch_listeners: BTreeMap<String, (OwnedFd, PathBuf, (u64, u64))> = BTreeMap::new();
    let mut workers: Vec<i32> = Vec::new();
    let mut last_by_vm: BTreeMap<String, Instant> = BTreeMap::new();

    loop {
        reap_broker_workers(&mut workers);
        if rt.has_ch_app_vm {
            sync_ch_listeners(port, &mut ch_listeners);
        }
        let mut fds: Vec<RawFd> = Vec::with_capacity(1 + ch_listeners.len());
        fds.push(vfd.as_raw_fd());
        for (lfd, _, _) in ch_listeners.values() {
            fds.push(lfd.as_raw_fd());
        }
        let timeout = if rt.has_ch_app_vm { 2000 } else { 5000 };
        let ready = poll_fds_ready(&fds, timeout);

        for rfd in ready {
            if rfd == vfd.as_raw_fd() {
                if let Some((cfd, cid, _)) = accept_vsock_with_timeout(vfd.as_raw_fd(), 100) {
                    let lbl = resolve_vm_label_by_cid(Path::new(ETC_KIKKO_DIR), cid, true);
                    dispatch_broker_worker(&rt, cfd, lbl, &mut workers, &mut last_by_vm);
                }
            } else {
                let matched_ak = ch_listeners
                    .iter()
                    .find(|(_, (lfd, _, _))| lfd.as_raw_fd() == rfd)
                    .map(|(k, _)| k.clone());
                if let Some(ak) = matched_ak {
                    let app_meta = load_app_manifest(&ak).ok();
                    let expected_uid = if rt.isolate_vm_uids {
                        match app_meta.as_ref().and_then(|m| m.vm_uid) {
                            Some(uid) => Some(uid),
                            None => {
                                if let Some(cfd) = accept_unix_with_timeout(rfd, 100, None) {
                                    let _ = fd_write_all(cfd.as_raw_fd(), b"DENIED\n", true);
                                }
                                continue;
                            }
                        }
                    } else {
                        None
                    };
                    if let Some(cfd) = accept_unix_with_timeout(rfd, 100, expected_uid) {
                        let lbl = if app_meta.is_some() {
                            let s = sanitize_vm_label(&ak);
                            if s.is_empty() { None } else { Some(s) }
                        } else {
                            None
                        };
                        dispatch_broker_worker(&rt, cfd, lbl, &mut workers, &mut last_by_vm);
                    }
                }
            }
        }
    }
}

// =============================================================================
// 2. `kikko-clip` (Explicit 4 MiB SecBuf Host <-> Guest Clipboard Bridge)
// =============================================================================

fn connect_clip_target(
    ch_sock: Option<&str>,
    cid: u32,
    port: u32,
) -> Result<OwnedFd, i32> {
    if let Some(sock) = ch_sock {
        ch_vsock_connect(sock, port, 5000)
    } else {
        sys::vsock_connect_blocking(cid, port, 5000)
    }
}

pub fn handle_clip(args: &[String]) -> i32 {
    let _ = sys::harden_process();
    let act = args.first().map(String::as_str).unwrap_or("help");
    if matches!(act, "-h" | "--help" | "help") {
        println!("Usage: kikko-clip <push|pull> [vm-or-app] [--gui]");
        println!("Explicitly transfer clipboard contents across the Host <-> Guest AF_VSOCK boundary (4 MiB SecBuf cap).");
        return 0;
    }
    if act != "push" && act != "pull" {
        eprintln!("Usage: kikko-clip <push|pull> [vm-or-app] [--gui]");
        return 1;
    }

    let mut use_gui = false;
    let mut raw_target = String::new();
    for a in &args[1..] {
        if a == "--gui" || a == "-g" {
            use_gui = true;
        } else if raw_target.is_empty() {
            raw_target = a.clone();
        }
    }

    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("kikko-clip: {}", e);
            return 1;
        }
    };

    if use_gui && raw_target.is_empty() {
        let mut units: Vec<String> = Vec::new();
        for id in &rt.vm_ids {
            units.push(format!("ai-vm@{}.service", id));
        }
        for ak in &rt.app_keys {
            units.push(format!("kikko-app-vm@{}.service", ak));
        }
        let states = batch_unit_states(&rt, &units);
        let mut rows: Vec<String> = Vec::new();
        for id in &rt.vm_ids {
            if states.get(&format!("ai-vm@{}.service", id)).map(String::as_str) == Some("active") {
                rows.push(format!("{}  [sandbox active]", id));
            }
        }
        for ak in &rt.app_keys {
            if states.get(&format!("kikko-app-vm@{}.service", ak)).map(String::as_str) == Some("active") {
                rows.push(format!("{}  [app-vm active]", ak));
            }
        }
        if rows.is_empty() {
            best_effort_notify(&rt, "kikko-clip", "No active Sandbox or App VMs running");
            return 0;
        }
        let fuzzel = bin_of(&rt, "fuzzel", "fuzzel").to_string();
        let prompt = format!("CLIP {} // ", act.to_ascii_uppercase());
        let input = format!("{}\n", rows.join("\n"));
        let sel = run_capture(
            &[fuzzel, "--dmenu".into(), format!("--prompt={}", prompt)],
            Some(input.as_bytes()),
        )
        .filter(|o| o.exit_code == 0)
        .map(|o| o.stdout.trim().to_string())
        .unwrap_or_default();
        if sel.is_empty() {
            return 0;
        }
        raw_target = sel.split_whitespace().next().unwrap_or("").to_string();
    }

    let (target_label, target_cid, target_port, ch_sock): (String, u32, u32, Option<String>) =
        if let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, &raw_target) {
            let p = PathBuf::from(format!("{}/app-vms/{}.json", ETC_KIKKO_DIR, ak));
            if p.exists() {
                match load_app_manifest(&ak) {
                    Ok(vm) => {
                        let ch = if vm.hypervisor == "cloud-hypervisor" {
                            Some(format!("/run/kikko-app-{}/vsock.sock", ak))
                        } else {
                            None
                        };
                        (ak, vm.guest_cid, vm.clip_port, ch)
                    }
                    Err(e) => {
                        eprintln!("kikko-clip: {}", e);
                        return 1;
                    }
                }
            } else {
                let Some(id) = resolve_vm_id(&rt, &raw_target, "") else { return 1; };
                match load_sandbox_manifest(&id) {
                    Ok(vm) => (id, vm.guest_cid, vm.clip_port, None),
                    Err(e) => {
                        eprintln!("kikko-clip: {}", e);
                        return 1;
                    }
                }
            }
        } else {
            let Some(id) = resolve_vm_id(&rt, &raw_target, "") else { return 1; };
            match load_sandbox_manifest(&id) {
                Ok(vm) => (id, vm.guest_cid, vm.clip_port, None),
                Err(e) => {
                    eprintln!("kikko-clip: {}", e);
                    return 1;
                }
            }
        };

    if act == "push" {
        let wl_paste = bin_of(&rt, "wlPaste", "wl-paste").to_string();
        let (mime, is_binary) = select_host_clip_mime(&wl_paste);
        let Ok(mut sb) = SecBuf::alloc(MAX_CLIP_BYTES) else {
            eprintln!("kikko-clip: failed to allocate guard-paged SecBuf");
            return 1;
        };
        let cap_argv = if is_binary {
            vec![wl_paste, "--type".into(), mime.clone()]
        } else {
            vec![wl_paste, "--no-newline".into()]
        };
        match sb.spawn_capture(&cap_argv, &[], MAX_CLIP_BYTES, 5000) {
            Ok(0) if !sb.is_empty() => {}
            Err(ReadError::TooLarge) => {
                eprintln!("kikko-clip: Host clipboard exceeds 4 MiB safety limit; refusing truncation.");
                return 1;
            }
            _ => {
                eprintln!("kikko-clip: Host clipboard is empty or wl-paste failed.");
                return 1;
            }
        }
        let nbytes = sb.len();
        let Ok(fd) = connect_clip_target(ch_sock.as_deref(), target_cid, target_port) else {
            drop(sb);
            eprintln!(
                "kikko-clip: Failed to connect to {} (vsock {}:{}).",
                target_label, target_cid, target_port
            );
            return 1;
        };
        let hdr = format!("PUSH {}\n", mime);
        let sent_ok = kikko_secbuf::write_fd(fd.as_raw_fd(), hdr.as_bytes(), 5000).is_ok()
            && kikko_secbuf::write_fd(fd.as_raw_fd(), sb.as_slice(), 5000).is_ok();
        // Scrub & unmap clipboard secret BEFORE awaiting Guest acknowledgment!
        drop(sb);
        if !sent_ok {
            eprintln!("kikko-clip: Failed writing clipboard payload to {}.", target_label);
            return 1;
        }
        let _ = unsafe { sys::shutdown(fd.as_raw_fd(), SHUT_WR) };
        let ack = fd_read_line(fd.as_raw_fd(), 128, 5000);
        if ack.as_deref().map(|s| s.starts_with("OK")).unwrap_or(false) {
            best_effort_notify(
                &rt,
                &format!("Clipboard Pushed -> {}", target_label),
                &format!("{} bytes ({}) sent over AF_VSOCK", nbytes, mime),
            );
            0
        } else {
            eprintln!("kikko-clip: Guest {} rejected clipboard push.", target_label);
            1
        }
    } else {
        let Ok(fd) = connect_clip_target(ch_sock.as_deref(), target_cid, target_port) else {
            eprintln!(
                "kikko-clip: Failed to connect to {} (vsock {}:{}).",
                target_label, target_cid, target_port
            );
            return 1;
        };
        if kikko_secbuf::write_fd(fd.as_raw_fd(), b"PULL_MIME\n", 5000).is_err() {
            eprintln!("kikko-clip: Failed sending PULL_MIME to {}.", target_label);
            return 1;
        }
        let _ = unsafe { sys::shutdown(fd.as_raw_fd(), SHUT_WR) };

        let mime_hdr = fd_read_line(fd.as_raw_fd(), 128, 5000).unwrap_or_default();
        let mime = mime_hdr
            .strip_prefix("MIME ")
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| valid_clip_mime(s))
            .unwrap_or_else(|| "text/plain;charset=utf-8".to_string());

        let Ok(mut sb) = SecBuf::alloc(MAX_CLIP_BYTES) else {
            eprintln!("kikko-clip: failed to allocate guard-paged SecBuf");
            return 1;
        };
        match sb.read_fd(fd.as_raw_fd(), MAX_CLIP_BYTES, 5000) {
            Ok(()) => {}
            Err(ReadError::TooLarge) => {
                eprintln!("kikko-clip: Guest clipboard exceeds 4 MiB safety limit; Host clipboard left unchanged.");
                return 1;
            }
            Err(_) => {
                eprintln!(
                    "kikko-clip: Timed out or failed pulling clipboard from {} (vsock {}:{}).",
                    target_label, target_cid, target_port
                );
                return 1;
            }
        }
        if sb.is_empty() {
            eprintln!(
                "kikko-clip: Guest clipboard is empty or disabled for {}; Host clipboard left unchanged.",
                target_label
            );
            return 1;
        }
        let nbytes = sb.len();
        let wl_copy = bin_of(&rt, "wlCopy", "wl-copy").to_string();
        let copy_argv = vec![wl_copy, "--type".into(), mime.clone()];
        let rc = sb.spawn_feed(&copy_argv, &[], &FeedOpts::default(), None, 0, 5000);
        drop(sb);
        match rc {
            Ok(0) => {
                best_effort_notify(
                    &rt,
                    &format!("Clipboard Pulled <- {}", target_label),
                    &format!("{} bytes ({}) copied to Host clipboard", nbytes, mime),
                );
                0
            }
            Ok(code) => {
                eprintln!("kikko-clip: wl-copy failed (exit {}); Host clipboard not updated.", code);
                1
            }
            Err(_) => {
                eprintln!("kikko-clip: wl-copy failed; Host clipboard not updated.");
                1
            }
        }
    }
}

// =============================================================================
// 3. `--mode=unix-bridge`
// =============================================================================

pub fn handle_unix_bridge(args: &[String]) -> i32 {
    let mut listen_path = String::new();
    let mut mode: u32 = 0o660;
    let mut peer_uid: Option<u32> = None;
    let mut target: Option<BridgeTarget> = None;

    let mut i = 0usize;
    while i < args.len() {
        match args[i].as_str() {
            "--listen" => {
                if i + 1 >= args.len() {
                    eprintln!("unix-bridge: --listen requires a path");
                    return 2;
                }
                listen_path = args[i + 1].clone();
                i += 2;
            }
            "--mode" => {
                if i + 1 >= args.len() {
                    eprintln!("unix-bridge: --mode requires 0600|0640|0660");
                    return 2;
                }
                mode = match args[i + 1].as_str() {
                    "0600" => 0o600,
                    "0640" => 0o640,
                    "0660" => 0o660,
                    other => {
                        eprintln!("unix-bridge: invalid mode '{}' (expected 0600|0640|0660)", other);
                        return 2;
                    }
                };
                i += 2;
            }
            "--peer-uid" => {
                if i + 1 >= args.len() {
                    eprintln!("unix-bridge: --peer-uid requires numeric UID; refusing fail-open bridge");
                    return 2;
                }
                let raw = &args[i + 1];
                if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
                    eprintln!("unix-bridge: invalid --peer-uid '{}'; refusing fail-open bridge", raw);
                    return 2;
                }
                match raw.parse::<u32>() {
                    Ok(u) => peer_uid = Some(u),
                    Err(_) => {
                        eprintln!("unix-bridge: --peer-uid overflow '{}'; refusing fail-open bridge", raw);
                        return 2;
                    }
                }
                i += 2;
            }
            "--unix" => {
                if i + 1 >= args.len() {
                    eprintln!("unix-bridge: --unix requires target socket path");
                    return 2;
                }
                target = Some(BridgeTarget::Unix(args[i + 1].clone()));
                i += 2;
            }
            "--exec" => {
                if i + 1 >= args.len() {
                    eprintln!("unix-bridge: --exec requires program path");
                    return 2;
                }
                target = Some(BridgeTarget::Exec(args[i + 1..].to_vec()));
                break;
            }
            other => {
                eprintln!("unix-bridge: unknown flag '{}'", other);
                return 2;
            }
        }
    }

    let Some(tgt) = target else {
        eprintln!("Usage: kikko-vm-cli --mode=unix-bridge --listen <sock> [--mode 0660] [--peer-uid <uid>] {{--unix <sock> | --exec <prog> [args...]}}");
        return 2;
    };
    if listen_path.is_empty() {
        eprintln!("unix-bridge: --listen is required");
        return 2;
    }
    unix_bridge_serve(&listen_path, mode, &tgt, peer_uid)
}

/// Ephemeral single-client loopback TCP (`127.0.0.1:0`) -> local `AF_UNIX` VNC socket bridge.
/// Used exclusively during interactive `kikko-win-vm install`/`console` so `wlvncc` can attach
/// to a `0660 <winVmUser>:<winVmUser>` Unix socket without leaving any persistent loopback VNC port open.
pub fn handle_vnc_bridge(args: &[String]) -> i32 {
    let mut unix_path = String::new();
    let mut port_file = String::new();
    let mut i = 0usize;
    while i < args.len() {
        match args[i].as_str() {
            "--unix" if i + 1 < args.len() => {
                unix_path = args[i + 1].clone();
                i += 2;
            }
            "--port-file" if i + 1 < args.len() => {
                port_file = args[i + 1].clone();
                i += 2;
            }
            other => {
                eprintln!("vnc-bridge: unknown flag '{}'", other);
                return 2;
            }
        }
    }
    if unix_path.is_empty() {
        eprintln!("Usage: kikko-vm-cli --mode=vnc-bridge --unix <sock> [--port-file <path>]");
        return 2;
    }
    let listener = match TcpListener::bind("127.0.0.1:0") {
        Ok(l) => l,
        Err(e) => {
            eprintln!("vnc-bridge: bind failed: {}", e);
            return 1;
        }
    };
    let port = match listener.local_addr() {
        Ok(a) => a.port(),
        Err(_) => return 1,
    };
    if !port_file.is_empty() {
        if fs::write(&port_file, format!("{}\n", port)).is_err() {
            return 1;
        }
    } else {
        println!("{}", port);
    }

    // Accept strictly ONE local client within 15 seconds, then close listener immediately.
    let mut lpfd = [PollFd { fd: listener.as_raw_fd(), events: POLLIN, revents: 0 }];
    let pr = unsafe { sys::poll(lpfd.as_mut_ptr(), 1, 15_000) };
    if pr <= 0 || (lpfd[0].revents & POLLIN) == 0 {
        return 1;
    }
    let Ok((tcp_stream, _)) = listener.accept() else {
        return 1;
    };
    drop(listener);
    let Ok(unix_fd) = sys::connect_unix_timeout(&unix_path, 5000) else {
        eprintln!("vnc-bridge: failed to connect to {}", unix_path);
        return 1;
    };

    let tfd = tcp_stream.as_raw_fd();
    let ufd = unix_fd.as_raw_fd();
    let mut buf = [0u8; 16384];
    let mut tcp_eof = false;
    let mut unix_eof = false;
    while !(tcp_eof && unix_eof) {
        let mut pfds = [
            PollFd { fd: tfd, events: if tcp_eof { 0 } else { POLLIN }, revents: 0 },
            PollFd { fd: ufd, events: if unix_eof { 0 } else { POLLIN }, revents: 0 },
        ];
        let r = unsafe { sys::poll(pfds.as_mut_ptr(), 2, 5000) };
        if r < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if r == 0 {
            continue;
        }
        if !tcp_eof && (pfds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
            let n = unsafe { sys::read(tfd, buf.as_mut_ptr() as *mut std::ffi::c_void, buf.len()) };
            if n <= 0 {
                tcp_eof = true;
                let _ = unsafe { sys::shutdown(ufd, SHUT_WR) };
            } else if !fd_write_all(ufd, &buf[..n as usize], false) {
                break;
            }
        }
        if !unix_eof && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
            let n = unsafe { sys::read(ufd, buf.as_mut_ptr() as *mut std::ffi::c_void, buf.len()) };
            if n <= 0 {
                unix_eof = true;
                let _ = unsafe { sys::shutdown(tfd, SHUT_WR) };
            } else if !fd_write_all(tfd, &buf[..n as usize], false) {
                break;
            }
        }
    }
    0
}

/// Strictly allowlisted Host-side AF_VSOCK -> `127.0.0.1:<port>` dev-preview proxy.
/// Spawned by `kikko-vm-sidecar` ONLY when a VM opts in via `network.devPreviewPorts = [ ... ]`.
/// Enforces peer CID (QEMU/crosvm) or `SO_PEERCRED` UID (Cloud-Hypervisor) AND explicit port allowlist.
pub fn handle_dev_preview_proxy(args: &[String]) -> i32 {
    let Some(target) = args.first().filter(|s| !s.is_empty()) else {
        eprintln!("Usage: kikko-vm-cli --mode=dev-preview-proxy <vm-id|app-key>");
        return 2;
    };
    if !valid_instance_name(target) {
        eprintln!("dev-preview-proxy: invalid target '{}'", target);
        return 2;
    }
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("dev-preview-proxy: {}", e);
            return 1;
        }
    };
    let app_path = PathBuf::from(format!("{}/app-vms/{}.json", ETC_KIKKO_DIR, target));
    let sb_path = PathBuf::from(format!("{}/vms/{}.json", ETC_KIKKO_DIR, target));
    let (is_app, vm) = if app_path.exists() {
        match load_app_manifest(target) {
            Ok(v) => (true, v),
            Err(e) => {
                eprintln!("dev-preview-proxy: {}", e);
                return 1;
            }
        }
    } else if sb_path.exists() {
        match load_sandbox_manifest(target) {
            Ok(v) => (false, v),
            Err(e) => {
                eprintln!("dev-preview-proxy: {}", e);
                return 1;
            }
        }
    } else {
        eprintln!("dev-preview-proxy: no manifest for '{}'", target);
        return 1;
    };

    if vm.dev_preview_ports.is_empty() {
        return 0;
    }
    let allowed: BTreeSet<u16> = vm.dev_preview_ports.iter().copied().collect();
    let dport = vm.dev_preview_port.unwrap_or(if is_app { 9200 } else { 410_001 });
    let is_ch = is_app && vm.hypervisor == "cloud-hypervisor";

    const MAX_DEV_PREVIEW_CONNS: usize = 64;
    struct ConnGuard(Arc<AtomicUsize>);
    impl Drop for ConnGuard {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::AcqRel);
        }
    }
    let active_conns = Arc::new(AtomicUsize::new(0));

    let handle_client = |cfd: OwnedFd, allowed_ports: BTreeSet<u16>| {
        if active_conns.fetch_add(1, Ordering::AcqRel) >= MAX_DEV_PREVIEW_CONNS {
            active_conns.fetch_sub(1, Ordering::AcqRel);
            let _ = fd_write_all(cfd.as_raw_fd(), b"BUSY\n", true);
            return;
        }
        let guard = ConnGuard(Arc::clone(&active_conns));
        thread::spawn(move || {
            let _guard = guard;
            let raw = cfd.as_raw_fd();
            let Some(line) = fd_read_line(raw, 64, 5000) else {
                return;
            };
            let Some(port_s) = line.strip_prefix("CONNECT ") else {
                let _ = fd_write_all(raw, b"DENIED\n", true);
                return;
            };
            let Ok(port) = port_s.trim().parse::<u16>() else {
                let _ = fd_write_all(raw, b"DENIED\n", true);
                return;
            };
            if !allowed_ports.contains(&port) {
                let _ = fd_write_all(raw, b"DENIED\n", true);
                return;
            }
            let Ok(tcp) = TcpStream::connect(("127.0.0.1", port)) else {
                let _ = fd_write_all(raw, b"ERR\n", true);
                return;
            };
            if !fd_write_all(raw, b"OK\n", false) {
                return;
            }
            bridge_two_fds(raw, tcp.as_raw_fd());
        });
    };

    if is_ch {
        let ch_peer_uid = if rt.isolate_vm_uids {
            match vm.vm_uid {
                Some(u) => Some(u),
                None => {
                    eprintln!("dev-preview-proxy: isolateVmUids enabled without vmUid");
                    return 1;
                }
            }
        } else {
            None
        };
        let sock_path = format!("/run/kikko-app-{}/vsock.sock_{}", target, dport);
        let _ = fs::remove_file(&sock_path);
        let Ok(lfd) = sys::bind_unix_listener(&sock_path, 0o660, 32) else {
            eprintln!("dev-preview-proxy: failed to bind {}", sock_path);
            return 1;
        };
        loop {
            if let Some(cfd) = accept_unix_with_timeout(lfd.as_raw_fd(), 2000, ch_peer_uid) {
                handle_client(cfd, allowed.clone());
            }
        }
    } else {
        let Ok(vfd) = sys::vsock_listen(dport, 32) else {
            eprintln!("dev-preview-proxy: failed to listen AF_VSOCK port {}", dport);
            return 1;
        };
        loop {
            if let Some((cfd, cid, _)) = accept_vsock_with_timeout(vfd.as_raw_fd(), 2000) {
                if cid == vm.guest_cid {
                    handle_client(cfd, allowed.clone());
                } else {
                    let _ = fd_write_all(cfd.as_raw_fd(), b"DENIED\n", true);
                }
            }
        }
    }
}

pub fn run_vsock_self_test() -> Result<(), String> {
    if !valid_clip_mime("image/png") || !valid_clip_mime("text/plain;charset=utf-8") || valid_clip_mime("text/plain\nINJECT") {
        return Err("valid_clip_mime check failed".into());
    }
    if !valid_http_url("https://nixos.org/manual/")
        || valid_http_url("file:///etc/passwd")
        || valid_http_url("https://bad host/x")
        || valid_http_url("https://nixos.org@evil.example/login")
    {
        return Err("valid_http_url check failed".into());
    }
    let long_url = format!("https://{}.evil.example/{}", "a".repeat(90), "b".repeat(40));
    let shown_url = format_broker_url_display(&long_url);
    if !shown_url.contains("evil.example") {
        return Err(format!("format_broker_url_display hid real host: {}", shown_url));
    }
    if sanitize_vm_label("app-firefox;rm -rf /") != "app-firefoxrm-rf" {
        return Err("sanitize_vm_label failed".into());
    }
    let tmp = PathBuf::from(format!("/tmp/kikko-vm-cli-cid-test-{}", unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(tmp.join("vms")).map_err(|e| e.to_string())?;
    fs::write(
        tmp.join("vms/sandbox.alpha.json"),
        r#"{"schemaVersion":1,"id":"sandbox.alpha","guestCid":1234}"#,
    )
    .map_err(|e| e.to_string())?;
    let lbl = resolve_vm_label_by_cid(&tmp, 1234, false);
    let neg = resolve_vm_label_by_cid(&tmp, 2, false);
    let _ = fs::remove_dir_all(&tmp);
    if lbl.as_deref() != Some("sandbox.alpha") || neg.is_some() {
        return Err("resolve_vm_label_by_cid failed".into());
    }
    // Verify `fd_write_all(..., false)` keeps write-half open for post-handshake streaming
    let (sa, sb) = sys::socketpair_unix(sys::SOCK_CLOEXEC).map_err(|e| format!("socketpair: {}", e))?;
    if !fd_write_all(sa.as_raw_fd(), b"OK\n", false)
        || !fd_write_all(sa.as_raw_fd(), b"HTTP/1.1 200 OK\r\n", true)
    {
        return Err("fd_write_all multi-write streaming failed".into());
    }
    if fd_read_line(sb.as_raw_fd(), 32, 2000).as_deref() != Some("OK")
        || fd_read_line(sb.as_raw_fd(), 64, 2000).as_deref() != Some("HTTP/1.1 200 OK")
    {
        return Err("fd_write_all post-OK streaming verification failed".into());
    }
    kikko_secbuf::self_test()?;
    Ok(())
}
