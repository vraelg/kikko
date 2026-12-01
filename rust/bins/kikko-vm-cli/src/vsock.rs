//! Host-side AF_VSOCK & Cloud-Hypervisor IPC CLIs: `kikko-broker`, `kikko-clip`,
//! and `--mode=unix-bridge` (zero `socat`, guard-paged `SecBuf` clipboard transfers).

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use kikko_secbuf::{FeedOpts, ReadError, SecBuf};
use kikko_sys::{self as sys, SHUT_WR};

use crate::config::{
    ETC_KIKKO_DIR, RuntimeConfig, bin_of, load_app_manifest, load_runtime_config,
    load_sandbox_manifest, resolve_app_key_pure, sanitize_vm_label, valid_instance_name,
};
use crate::proc_util::{
    BridgeTarget, SpawnOpts, accept_unix_with_timeout, accept_vsock_with_timeout, ch_vsock_connect,
    fd_read_line, fd_write_all, poll_fds_ready, run_capture, socket_exists, spawn_detached,
    unix_bridge_serve,
};
use crate::tools::{batch_unit_states, resolve_vm_id};

pub const MAX_CLIP_BYTES: usize = 4 * 1024 * 1024;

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

    let short_url = if url.len() > 96 {
        format!("{}...", &url[..93])
    } else {
        url.to_string()
    };
    let fuzzel = bin_of(rt, "fuzzel", "fuzzel").to_string();
    let menu = format!(
        "Open in Firefox App VM  │ {}\nCopy URL to Clipboard   │ {}\nDeny                    │ Block cross-realm request from {}\n",
        short_url, short_url, label
    );
    let prompt = format!("URL [{}] // ", label);
    let choice = run_capture(
        &[
            fuzzel,
            "--dmenu".into(),
            "--width=84".into(),
            "--lines=3".into(),
            format!("--prompt={}", prompt),
        ],
        Some(menu.as_bytes()),
    )
    .filter(|o| o.exit_code == 0)
    .map(|o| o.stdout.trim().to_string())
    .unwrap_or_default();

    let reply: &[u8] = if choice.starts_with("Open in Firefox App VM") {
        let vm_cli = bin_of(rt, "kikkoVmCli", "");
        if !vm_cli.is_empty() {
            let opts = SpawnOpts {
                setsid: true,
                null_stdio: true,
                ..SpawnOpts::default()
            };
            let _ = spawn_detached(
                vm_cli,
                &[
                    vm_cli.to_string(),
                    "--multicall=kikko-app".into(),
                    "firefox".into(),
                    url.to_string(),
                ],
                &opts,
            );
            best_effort_notify(
                rt,
                "URL Forwarded to app-firefox",
                &format!("From {}: {}", label, short_url),
            );
            b"OK\n"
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

    loop {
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
                    handle_broker_conn(&rt, cfd, lbl.as_deref());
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
                                // Fail closed: isolateVmUids is enabled but manifest lacks vmUid.
                                if let Some(cfd) = accept_unix_with_timeout(rfd, 100, None) {
                                    handle_broker_conn(&rt, cfd, None);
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
                        handle_broker_conn(&rt, cfd, lbl.as_deref());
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
        let Ok(mut sb) = SecBuf::alloc(MAX_CLIP_BYTES) else {
            eprintln!("kikko-clip: failed to allocate guard-paged SecBuf");
            return 1;
        };
        let cap_argv = vec![wl_paste, "--no-newline".into()];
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
        let sent_ok = kikko_secbuf::write_fd(fd.as_raw_fd(), b"PUSH\n", 5000).is_ok()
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
                &format!("{} bytes sent over AF_VSOCK", nbytes),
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
        if kikko_secbuf::write_fd(fd.as_raw_fd(), b"PULL\n", 5000).is_err() {
            eprintln!("kikko-clip: Failed sending PULL to {}.", target_label);
            return 1;
        }
        let _ = unsafe { sys::shutdown(fd.as_raw_fd(), SHUT_WR) };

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
        let rc = sb.spawn_feed(&[wl_copy], &[], &FeedOpts::default(), None, 0, 5000);
        drop(sb);
        match rc {
            Ok(0) => {
                best_effort_notify(
                    &rt,
                    &format!("Clipboard Pulled <- {}", target_label),
                    &format!("{} bytes copied to Host clipboard", nbytes),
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

pub fn run_vsock_self_test() -> Result<(), String> {
    if !valid_http_url("https://nixos.org/manual/")
        || valid_http_url("file:///etc/passwd")
        || valid_http_url("https://bad host/x")
    {
        return Err("valid_http_url check failed".into());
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
    kikko_secbuf::self_test()?;
    Ok(())
}
