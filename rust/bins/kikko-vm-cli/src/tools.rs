//! Unprivileged Host VM CLIs: `vmshell`, `vmgui`, `kikko-app`, `vmfind`/`vmf`,
//! and systemd `--user` supervised `kikko-vm-sidecar`.

use std::collections::BTreeMap;
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use kikko_json::JsonValue;
use kikko_sys::{self as sys, SIGTERM, STDIN_FILENO, WaitPathKind};

use crate::config::{
    ETC_KIKKO_DIR, RuntimeConfig, VmManifest, bin_of, load_app_manifest, load_runtime_config,
    load_sandbox_manifest, manifest_pending_update, priv_bin_of, resolve_app_key_pure,
    valid_instance_name,
};
use crate::proc_util::{
    SpawnOpts, ch_vsock_connect, ensure_dir, fd_read_line, fd_write_all, kill_pid, proc_cmdline,
    run_capture, run_capture_stdout_tty, run_interactive, socket_exists, spawn_detached, supervise,
    supervise_group, supervise_helpers_teardown, supervise_until_signal, unix_tty_attach,
};

// =============================================================================
// Shared Tool Helpers
// =============================================================================

pub fn resolve_vm_id(rt: &RuntimeConfig, raw_id: &str, nth: &str) -> Option<String> {
    let sys_cli = bin_of(rt, "kikkoSysCli", "kikko-sys-cli").to_string();
    let argv = vec![
        sys_cli,
        "--multicall=kikko-ctl".into(),
        "resolve-vm".into(),
        raw_id.to_string(),
        nth.to_string(),
    ];
    let (rc, stdout) = run_capture_stdout_tty(&argv, None)?;
    if rc != 0 {
        return None;
    }
    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Fail-closed PipeWire/PulseAudio socket selector: playback-only VMs strictly require
/// `pulse/kikko-vm-playback` and NEVER fall back to `pulse/native` (microphone).
pub fn resolve_pulse_target(
    caller: &str,
    label: &str,
    allow_mic: bool,
    xdg: &str,
) -> Option<String> {
    if xdg.is_empty() {
        return None;
    }
    if allow_mic {
        let p = format!("{}/pulse/native", xdg);
        if socket_exists(Path::new(&p)) {
            Some(p)
        } else {
            None
        }
    } else {
        let p = format!("{}/pulse/kikko-vm-playback", xdg);
        if socket_exists(Path::new(&p)) {
            Some(p)
        } else {
            eprintln!(
                "{}: playback-only audio requested for {}, but {} is missing; refusing fail-open fallback to native microphone socket.",
                caller, label, p
            );
            None
        }
    }
}

pub fn encode_launch_frame(extra_args: &[String]) -> Vec<u8> {
    let mut out = Vec::from(&b"LAUNCH\n"[..]);
    for a in extra_args {
        out.extend_from_slice(a.as_bytes());
        out.push(0);
    }
    out
}

pub fn cmdline_matches_token(argv: &[String], needle: &str) -> bool {
    if needle.is_empty() {
        return true;
    }
    argv.iter().any(|tok| tok.contains(needle))
}

pub fn batch_unit_states(rt: &RuntimeConfig, units: &[String]) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    if units.is_empty() {
        return map;
    }
    let sc = bin_of(rt, "systemctl", "systemctl").to_string();
    let mut argv = vec![sc, "is-active".into()];
    argv.extend(units.iter().cloned());
    if let Some(out) = run_capture(&argv, None) {
        let lines: Vec<&str> = out.stdout.lines().collect();
        for (i, u) in units.iter().enumerate() {
            let st = lines.get(i).map(|s| s.trim()).unwrap_or("");
            map.insert(
                u.clone(),
                if st.is_empty() { "inactive".to_string() } else { st.to_string() },
            );
        }
    } else {
        for u in units {
            map.insert(u.clone(), "inactive".to_string());
        }
    }
    map
}

fn user_systemd_available(rt: &RuntimeConfig) -> bool {
    let sc = bin_of(rt, "systemctl", "systemctl").to_string();
    match run_capture(&[sc, "--user".into(), "is-system-running".into()], None) {
        Some(out) => {
            let s = out.stdout.trim();
            out.exit_code == 0 || s == "running" || s == "degraded"
        }
        None => false,
    }
}

fn user_unit_active(rt: &RuntimeConfig, unit: &str) -> bool {
    let sc = bin_of(rt, "systemctl", "systemctl").to_string();
    run_capture(&[sc, "--user".into(), "is-active".into(), "--quiet".into(), unit.to_string()], None)
        .map(|o| o.exit_code == 0)
        .unwrap_or(false)
}

fn start_vm_sidecar_unit(rt: &RuntimeConfig, target: &str) -> bool {
    if !user_systemd_available(rt) {
        return false;
    }
    let sc = bin_of(rt, "systemctl", "systemctl").to_string();
    run_capture(
        &[sc, "--user".into(), "start".into(), format!("kikko-vm-sidecar@{}.service", target)],
        None,
    )
    .map(|o| o.exit_code == 0)
    .unwrap_or(false)
}

fn notify_tools(rt: &RuntimeConfig, summary: &str, body: &str) {
    if std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty() {
        return;
    }
    let bin = bin_of(rt, "notifySend", "");
    if !bin.is_empty() && Path::new(bin).exists() {
        let _ = run_capture(
            &[
                bin.to_string(),
                "-h".into(),
                "string:x-canonical-private-synchronous:kikko-vm".into(),
                "-t".into(),
                "2500".into(),
                summary.to_string(),
                body.to_string(),
            ],
            None,
        );
    }
}

fn run_priv_systemctl(rt: &RuntimeConfig, sc_args: &[String]) -> i32 {
    let sc = bin_of(rt, "systemctl", "systemctl").to_string();
    if sys::current_euid() == 0 {
        let mut argv = vec![sc];
        argv.extend(sc_args.iter().cloned());
        return run_interactive(&argv);
    }
    let priv_bin = priv_bin_of(rt);
    // Fast-path: try non-interactive NOPASSWD/noPass rule first (`sudo -n` / `doas -n`)
    // so scoped desktop `devUser` VM start/stop/restart runs silently with zero auth popup.
    let mut nonint_argv = vec![priv_bin.clone(), "-n".into(), sc.clone()];
    nonint_argv.extend(sc_args.iter().cloned());
    if let Some(out) = run_capture(&nonint_argv, None) {
        if out.exit_code == 0 {
            return 0;
        }
    }

    let mut argv = vec![priv_bin, sc];
    argv.extend(sc_args.iter().cloned());

    let wl_disp = std::env::var("WAYLAND_DISPLAY").unwrap_or_default();
    if sys::is_tty(STDIN_FILENO) || wl_disp.is_empty() {
        run_interactive(&argv)
    } else {
        let foot = bin_of(rt, "foot", "foot").to_string();
        let title = format!("Authenticate: systemctl {}", sc_args.join(" "));
        let mut fargv = vec![foot, "-a".into(), "kikko-auth".into(), "-T".into(), title, "-e".into()];
        fargv.extend(argv);
        run_interactive(&fargv)
    }
}

// =============================================================================
// PID + `/proc/<pid>/cmdline` Verified Sidecar State
// =============================================================================

fn sidecar_state_path(vm_key: &str, role: &str) -> Option<PathBuf> {
    let xdg = std::env::var("XDG_RUNTIME_DIR").ok().filter(|s| !s.is_empty())?;
    Some(PathBuf::from(format!("{}/kikko-sidecars/{}/{}.json", xdg, vm_key, role)))
}

fn sidecar_write(vm_key: &str, role: &str, pid: i32, match_needle: &str, sock: &str) {
    let Some(path) = sidecar_state_path(vm_key, role) else { return };
    if let Some(parent) = path.parent() {
        let _ = ensure_dir(parent, Some(0o700));
    }
    let mut map = BTreeMap::new();
    map.insert("pid".into(), JsonValue::Int(pid as i64));
    map.insert("match".into(), JsonValue::Str(match_needle.to_string()));
    map.insert("sock".into(), JsonValue::Str(sock.to_string()));
    let payload = format!("{}\n", JsonValue::Object(map).encode());
    let tmp = PathBuf::from(format!("{}.tmp.{}", path.display(), unsafe { sys::getpid() }));
    if fs::write(&tmp, payload).is_ok() {
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        if fs::rename(&tmp, &path).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
}

fn sidecar_read(vm_key: &str, role: &str) -> Option<(i32, String, String)> {
    let path = sidecar_state_path(vm_key, role)?;
    let raw = fs::read_to_string(&path).ok()?;
    let val = kikko_json::parse(&raw).ok()?;
    let pid = val.get_i64("pid").and_then(|v| i32::try_from(v).ok())?;
    let needle = val.get_str("match").unwrap_or("").to_string();
    let sock = val.get_str("sock").unwrap_or("").to_string();
    Some((pid, needle, sock))
}

fn sidecar_alive(vm_key: &str, role: &str, expected_sock: Option<&str>) -> bool {
    let Some((pid, needle, _sock)) = sidecar_read(vm_key, role) else {
        return false;
    };
    if !kill_pid(pid, 0) {
        return false;
    }
    if !needle.is_empty() {
        let Some(argv) = proc_cmdline(pid) else { return false; };
        if !cmdline_matches_token(&argv, &needle) {
            return false;
        }
    }
    if let Some(es) = expected_sock {
        if !es.is_empty() && !socket_exists(Path::new(es)) {
            return false;
        }
    }
    true
}

fn sidecar_stop(vm_key: &str, role: &str) {
    let xdg = std::env::var("XDG_RUNTIME_DIR").unwrap_or_default();
    if let Some((pid, needle, sock)) = sidecar_read(vm_key, role) {
        if kill_pid(pid, 0) {
            let ok_match = if needle.is_empty() {
                true
            } else {
                proc_cmdline(pid).map(|a| cmdline_matches_token(&a, &needle)).unwrap_or(false)
            };
            if ok_match {
                let _ = kill_pid(pid, SIGTERM);
            }
        }
        if !xdg.is_empty() && !sock.is_empty() && sock.starts_with(&xdg) {
            let _ = fs::remove_file(&sock);
        }
    }
    if let Some(path) = sidecar_state_path(vm_key, role) {
        let _ = fs::remove_file(&path);
    }
}

fn cleanup_app_sidecars(ak: &str, rt: &RuntimeConfig) {
    if user_systemd_available(rt) {
        let sc = bin_of(rt, "systemctl", "systemctl").to_string();
        let _ = run_capture(
            &[sc, "--user".into(), "stop".into(), format!("kikko-vm-sidecar@{}.service", ak)],
            None,
        );
    }
    for role in ["wayland-relay", "clip-proxy", "audio", "fido2", "waypipe", "waypipe-gate"] {
        sidecar_stop(ak, role);
    }
    if let Ok(xdg) = std::env::var("XDG_RUNTIME_DIR") {
        if !xdg.is_empty() {
            let _ = fs::remove_file(format!("{}/.kikko-clip-proxy-{}.sock", xdg, ak));
            let _ = fs::remove_file(format!("{}/.kikko-waypipe-{}.sock", xdg, ak));
        }
    }
}

// =============================================================================
// 1. `vmshell`
// =============================================================================

fn send_guest_tty_resize(guest_cid: u32, clip_port: u32, rows: u16, cols: u16) -> bool {
    if guest_cid <= 2 || clip_port == 0 {
        return false;
    }
    let Ok(fd) = sys::vsock_connect_blocking(guest_cid, clip_port, 750) else {
        return false;
    };
    let req = format!("RESIZE {} {}\n", rows, cols);
    if !fd_write_all(fd.as_raw_fd(), req.as_bytes(), true) {
        return false;
    }
    fd_read_line(fd.as_raw_fd(), 32, 750).as_deref() == Some("OK")
}

pub fn handle_vmshell(args: &[String]) -> i32 {
    let mut use_admin = false;
    let mut do_resize = true;
    let mut explicit_resize = false;
    let mut auto_start = true;
    let mut nth = String::new();
    let mut raw_id = String::new();

    let mut i = 0usize;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => {
                println!("Usage: vmshell [vm] [-a|--admin] [--no-start] [--no-resize] [-n|--nth <N>]");
                println!("Attach directly to a Sandbox VM virtio-console over AF_UNIX (Ctrl+] to detach).");
                println!("Auto-starts stopped VMs and syncs TTY size over AF_VSOCK (SIGWINCH) by default.");
                return 0;
            }
            "-a" | "--admin" => { use_admin = true; i += 1; }
            "-r" | "--resize" => { do_resize = true; explicit_resize = true; i += 1; }
            "--no-resize" => { do_resize = false; explicit_resize = false; i += 1; }
            "-s" | "--auto-start" | "--start" => { auto_start = true; i += 1; }
            "--no-start" => { auto_start = false; i += 1; }
            "-n" | "--nth" => {
                if i + 1 >= args.len() {
                    eprintln!("vmshell: {} requires a position index", args[i]);
                    return 2;
                }
                nth = args[i + 1].clone();
                i += 2;
            }
            other => {
                if raw_id.is_empty() {
                    raw_id = other.to_string();
                }
                i += 1;
            }
        }
    }

    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("vmshell: {}", e);
            return 1;
        }
    };
    let Some(id) = resolve_vm_id(&rt, &raw_id, &nth) else {
        return 1;
    };
    let vm = match load_sandbox_manifest(&id) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("vmshell: {}", e);
            return 1;
        }
    };

    let sock = if use_admin {
        format!("/run/ai-vm-{}/admin-console.sock", id)
    } else {
        format!("/run/ai-vm-{}/console.sock", id)
    };
    if !socket_exists(Path::new(&sock)) && auto_start {
        println!("Starting VM {} [{}]...", id, vm.role);
        notify_tools(&rt, &format!("Starting {}...", id), &format!("Booting Sandbox VM [{}]", vm.role));
        let unit = format!("ai-vm@{}.service", id);
        let rc = run_priv_systemctl(&rt, &["start".into(), unit]);
        if rc != 0 {
            return rc;
        }
        let _ = sys::wait_path_inotify(Path::new(&sock), WaitPathKind::Socket, 15_000, None);
    }
    if !socket_exists(Path::new(&sock)) {
        eprintln!(
            "vmshell: console socket {} not found (start with 'ai-vm-ctl start {}' or omit --no-start).",
            sock, id
        );
        return 1;
    }

    if vm.audio_enable || vm.fido2_enable || !vm.dev_preview_ports.is_empty() {
        let _ = start_vm_sidecar_unit(&rt, &id);
    }

    let (rows, cols) = sys::tty_size().unwrap_or((40, 120));
    // Never inject raw `stty` keystrokes into `dev` console (which would corrupt an open Neovim
    // buffer on reattach) — sync `/dev/hvc0` out-of-band via `AF_VSOCK` `TIOCSWINSZ` + `SIGWINCH`.
    // For `--admin` (`/dev/hvc1`), keep raw `stty` strictly opt-in via explicit `-r` so `devUser`'s
    // Guest IPC daemon never touches `admin`'s tty.
    let init_bytes = if use_admin && explicit_resize {
        Some(format!("stty rows {} cols {}\n", rows, cols).into_bytes())
    } else {
        None
    };
    let user_lbl = if use_admin { &rt.admin_user } else { &rt.dev_user };
    println!(
        "Attached to VM {} [{}] as {} ({}x{}) -- Workspace: {}/{} (Ctrl+] to detach)",
        id, vm.role, user_lbl, cols, rows, rt.dev_workspaces_dir, id
    );
    if !use_admin && do_resize {
        let guest_cid = vm.guest_cid;
        let clip_port = vm.clip_port;
        let mut resize_cb = move |r: u16, c: u16| {
            let _ = send_guest_tty_resize(guest_cid, clip_port, r, c);
        };
        unix_tty_attach(&sock, None, 0x1d, Some(&mut resize_cb))
    } else {
        unix_tty_attach(&sock, init_bytes.as_deref(), 0x1d, None)
    }
}

// =============================================================================
// 2. `vmgui`
// =============================================================================

pub fn handle_vmgui(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("-h") || args.first().map(String::as_str) == Some("--help") {
        println!("Usage: vmgui [vm]");
        println!("Start a CID-verified Host Wayland forwarding listener (waypipe + mediated sidecars) for a Sandbox VM.");
        return 0;
    }
    let raw_id = args.first().map(String::as_str).unwrap_or("");
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("vmgui: {}", e);
            return 1;
        }
    };
    let Some(id) = resolve_vm_id(&rt, raw_id, "") else {
        return 1;
    };
    let vm = match load_sandbox_manifest(&id) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("vmgui: {}", e);
            return 1;
        }
    };
    let xdg = std::env::var("XDG_RUNTIME_DIR").unwrap_or_default();
    if xdg.is_empty() {
        eprintln!("vmgui: XDG_RUNTIME_DIR is unset.");
        return 1;
    }

    let waypipe_bin = bin_of(&rt, "waypipe", "waypipe").to_string();
    let gate_bin = bin_of(&rt, "kikkoVsockGate", "").to_string();
    let relay_bin = bin_of(&rt, "kikkoWaylandRelay", "").to_string();
    let fido2_bin = bin_of(&rt, "kikkoFido2Broker", "").to_string();
    if gate_bin.is_empty() || !Path::new(&gate_bin).exists() {
        eprintln!("vmgui: kikko-vsock-gate unavailable.");
        return 1;
    }

    let mut sidecar_pids: Vec<i32> = Vec::new();
    let sidecar_unit_up = user_unit_active(&rt, &format!("kikko-vm-sidecar@{}.service", id));

    if !sidecar_unit_up {
        if vm.audio_enable {
            if let Some(aport) = vm.audio_port {
                if let Some(pt) = resolve_pulse_target("vmgui", &id, vm.audio_mic, &xdg) {
                    if !sidecar_alive(&id, "audio", None) {
                        let argv = vec![
                            gate_bin.clone(),
                            "--listen".into(),
                            aport.to_string(),
                            vm.guest_cid.to_string(),
                            "--unix".into(),
                            pt,
                        ];
                        let opts = SpawnOpts { setsid: false, null_stdio: true, ..SpawnOpts::default() };
                        if let Some(pid) = spawn_detached(&gate_bin, &argv, &opts) {
                            sidecar_pids.push(pid);
                            sidecar_write(&id, "audio", pid, "kikko-vsock-gate", "");
                        }
                    }
                }
            }
        }
        if vm.fido2_enable {
            if let Some(fport) = vm.fido2_port {
                if !fido2_bin.is_empty() && !sidecar_alive(&id, "fido2", None) {
                    let argv = vec![
                        gate_bin.clone(),
                        "--listen".into(),
                        fport.to_string(),
                        vm.guest_cid.to_string(),
                        "--exec".into(),
                        fido2_bin,
                    ];
                    let opts = SpawnOpts {
                        setsid: false,
                        null_stdio: true,
                        env: vec![
                            ("KIKKO_VM_LABEL".into(), Some(id.clone())),
                            ("KIKKO_EXPECTED_CID".into(), Some(vm.guest_cid.to_string())),
                            ("KIKKO_FIDO2_CONFIRM".into(), Some(if vm.fido2_confirm { "1".into() } else { "0".into() })),
                            ("KIKKO_FUZZEL_BIN".into(), Some(bin_of(&rt, "fuzzel", "fuzzel").to_string())),
                            ("KIKKO_NOTIFY_BIN".into(), Some(bin_of(&rt, "notifySend", "notify-send").to_string())),
                        ],
                        ..SpawnOpts::default()
                    };
                    if let Some(pid) = spawn_detached(&gate_bin, &argv, &opts) {
                        sidecar_pids.push(pid);
                        sidecar_write(&id, "fido2", pid, "kikko-vsock-gate", "");
                    }
                }
            }
        }
    }

    let pid_self = unsafe { sys::getpid() };
    let wp_uds = format!("{}/.kikko-vmgui-wp-{}-{}.sock", xdg, id, pid_self);
    let _ = fs::remove_file(&wp_uds);

    let mut wp_argv = vec![
        waypipe_bin.clone(),
        "-s".into(),
        wp_uds.clone(),
        "--title-prefix".into(),
        format!("[{}] ", id),
    ];
    let mut wp_env: Vec<(String, Option<String>)> = Vec::new();
    let mut clip_proxy_sock: Option<String> = None;

    if vm.clipboard_mode == "explicit" {
        let wl_disp = std::env::var("WAYLAND_DISPLAY").unwrap_or_default();
        let upstream = format!("{}/{}", xdg, wl_disp);
        if wl_disp.is_empty() || !socket_exists(Path::new(&upstream)) {
            supervise_helpers_teardown(&sidecar_pids);
            eprintln!("vmgui: WAYLAND_DISPLAY socket missing ({}).", upstream);
            return 1;
        }
        let pname = format!(".kikko-clip-proxy-{}-{}.sock", id, pid_self);
        let csock = format!("{}/{}", xdg, pname);
        let _ = fs::remove_file(&csock);
        let rargv = vec![
            relay_bin.clone(),
            "--mode".into(),
            "0600".into(),
            "--secctx".into(),
            format!("kikko:kikko.{}:{}", id, id),
            "--no-clipboard".into(),
            csock.clone(),
            upstream,
        ];
        let opts = SpawnOpts { setsid: false, null_stdio: true, ..SpawnOpts::default() };
        let Some(rpid) = spawn_detached(&relay_bin, &rargv, &opts) else {
            supervise_helpers_teardown(&sidecar_pids);
            eprintln!("vmgui: failed to spawn kikko-wayland-relay");
            return 1;
        };
        sidecar_pids.push(rpid);
        if !sys::wait_path_inotify(Path::new(&csock), WaitPathKind::Socket, 3000, None) {
            supervise_helpers_teardown(&sidecar_pids);
            let _ = fs::remove_file(&csock);
            eprintln!("vmgui: timed out waiting for Wayland relay {}", csock);
            return 1;
        }
        clip_proxy_sock = Some(csock);
        wp_env.push(("WAYLAND_DISPLAY".into(), Some(pname)));
    } else {
        wp_argv.extend(["--secctx".into(), format!("kikko.{}", id)]);
    }
    wp_argv.push("client".into());

    let gate_argv = vec![
        gate_bin.clone(),
        "--listen".into(),
        vm.vsock_port.to_string(),
        vm.guest_cid.to_string(),
        "--unix".into(),
        wp_uds.clone(),
    ];
    let gopts = SpawnOpts { setsid: false, null_stdio: true, ..SpawnOpts::default() };
    let Some(gpid) = spawn_detached(&gate_bin, &gate_argv, &gopts) else {
        supervise_helpers_teardown(&sidecar_pids);
        if let Some(ref c) = clip_proxy_sock { let _ = fs::remove_file(c); }
        eprintln!("vmgui: failed to spawn kikko-vsock-gate for waypipe");
        return 1;
    };
    sidecar_pids.push(gpid);

    println!(
        "[vmgui] Listening for VM {} [{}] on CID-verified AF_VSOCK port {} (guest CID {}).",
        id, vm.role, vm.vsock_port, vm.guest_cid
    );
    println!("        Inside the VM, run 'gui-run <app>' or 'wine-gui <app.exe>'.");

    let env_opt = if wp_env.is_empty() { None } else { Some(wp_env.as_slice()) };
    let rc = supervise(&waypipe_bin, &wp_argv, &sidecar_pids, env_opt);

    let _ = fs::remove_file(&wp_uds);
    if let Some(ref c) = clip_proxy_sock {
        let _ = fs::remove_file(c);
    }
    sidecar_stop(&id, "audio");
    sidecar_stop(&id, "fido2");
    rc
}

// =============================================================================
// 3. `kikko-app`
// =============================================================================

fn ensure_crosvm_wayland_relay(
    rt: &RuntimeConfig,
    vm: &VmManifest,
    ak: &str,
    old_dev_ino: Option<(u64, u64)>,
) {
    if vm.gui_accel != "crosvm-gpu" {
        return;
    }
    let xdg = std::env::var("XDG_RUNTIME_DIR").unwrap_or_default();
    let wl_disp = std::env::var("WAYLAND_DISPLAY").unwrap_or_default();
    let upstream = format!("{}/{}", xdg, wl_disp);
    let relay_bin = bin_of(rt, "kikkoWaylandRelay", "").to_string();
    if xdg.is_empty() || wl_disp.is_empty() || relay_bin.is_empty() || !socket_exists(Path::new(&upstream)) {
        return;
    }
    let host_dir = format!("/run/kikko-host-app-{}", ak);
    let host_sock = format!("{}/host-wayland.sock", host_dir);
    if old_dev_ino.is_none() && sidecar_alive(ak, "wayland-relay", Some(&host_sock)) {
        return;
    }
    sidecar_stop(ak, "wayland-relay");
    let mut rargv = vec![
        relay_bin.clone(),
        "--secctx".into(),
        format!("kikko:kikko.{}:{}", ak, ak),
    ];
    if rt.isolate_vm_uids {
        let Some(uid) = vm.vm_uid else {
            eprintln!("kikko-app: isolateVmUids is enabled but App VM '{}' manifest lacks vmUid; refusing fail-open relay.", ak);
            return;
        };
        rargv.extend(["--peer-uid".into(), uid.to_string()]);
    }
    if vm.clipboard_mode == "explicit" {
        rargv.push("--no-clipboard".into());
    }
    rargv.push(host_sock.clone());
    rargv.push(upstream);

    let opts = SpawnOpts {
        setsid: true,
        null_stdio: true,
        umask: Some(0o007),
        wait_dir: Some(host_dir),
        wait_timeout_ms: 60_000,
        wait_old_dev_ino: old_dev_ino,
        ..SpawnOpts::default()
    };
    if let Some(pid) = spawn_detached(&relay_bin, &rargv, &opts) {
        sidecar_write(ak, "wayland-relay", pid, "kikko-wayland-relay", &host_sock);
    }
}

fn ensure_app_audio_sidecar(rt: &RuntimeConfig, vm: &VmManifest, ak: &str, xdg: &str) {
    if !vm.audio_enable {
        return;
    }
    let Some(aport) = vm.audio_port else { return };
    let Some(pt) = resolve_pulse_target("kikko-app", ak, vm.audio_mic, xdg) else { return };
    if vm.hypervisor == "cloud-hypervisor" {
        let ch_sock = format!("/run/kikko-app-{}/vsock.sock_{}", ak, aport);
        if sidecar_alive(ak, "audio", Some(&ch_sock)) {
            return;
        }
        sidecar_stop(ak, "audio");
        let vm_cli = bin_of(rt, "kikkoVmCli", "kikko-vm-cli").to_string();
        let mut argv = vec![
            vm_cli.clone(),
            "--mode=unix-bridge".into(),
            "--listen".into(),
            ch_sock.clone(),
            "--mode".into(),
            "0660".into(),
        ];
        if rt.isolate_vm_uids {
            let Some(uid) = vm.vm_uid else {
                eprintln!("kikko-app: isolateVmUids enabled but '{}' lacks vmUid; refusing fail-open audio bridge.", ak);
                return;
            };
            argv.extend(["--peer-uid".into(), uid.to_string()]);
        }
        argv.extend(["--unix".into(), pt]);
        let opts = SpawnOpts { setsid: true, null_stdio: true, umask: Some(0o007), ..SpawnOpts::default() };
        if let Some(pid) = spawn_detached(&vm_cli, &argv, &opts) {
            sidecar_write(ak, "audio", pid, "kikko-vm-cli", &ch_sock);
        }
    } else {
        if sidecar_alive(ak, "audio", None) {
            return;
        }
        sidecar_stop(ak, "audio");
        let gate_bin = bin_of(rt, "kikkoVsockGate", "").to_string();
        if gate_bin.is_empty() {
            return;
        }
        let argv = vec![
            gate_bin.clone(),
            "--listen".into(),
            aport.to_string(),
            vm.guest_cid.to_string(),
            "--unix".into(),
            pt,
        ];
        let opts = SpawnOpts { setsid: true, null_stdio: true, ..SpawnOpts::default() };
        if let Some(pid) = spawn_detached(&gate_bin, &argv, &opts) {
            sidecar_write(ak, "audio", pid, "kikko-vsock-gate", "");
        }
    }
}

fn ensure_app_fido2_sidecar(rt: &RuntimeConfig, vm: &VmManifest, ak: &str) {
    if !vm.fido2_enable {
        return;
    }
    let Some(fport) = vm.fido2_port else { return };
    let fido2_bin = bin_of(rt, "kikkoFido2Broker", "").to_string();
    if fido2_bin.is_empty() {
        return;
    }
    let base_env = vec![
        ("KIKKO_VM_LABEL".into(), Some(ak.to_string())),
        ("KIKKO_FIDO2_CONFIRM".into(), Some(if vm.fido2_confirm { "1".into() } else { "0".into() })),
        ("KIKKO_FUZZEL_BIN".into(), Some(bin_of(rt, "fuzzel", "fuzzel").to_string())),
        ("KIKKO_NOTIFY_BIN".into(), Some(bin_of(rt, "notifySend", "notify-send").to_string())),
    ];
    if vm.hypervisor == "cloud-hypervisor" {
        let ch_sock = format!("/run/kikko-app-{}/vsock.sock_{}", ak, fport);
        if sidecar_alive(ak, "fido2", Some(&ch_sock)) {
            return;
        }
        sidecar_stop(ak, "fido2");
        let vm_cli = bin_of(rt, "kikkoVmCli", "kikko-vm-cli").to_string();
        let mut argv = vec![
            vm_cli.clone(),
            "--mode=unix-bridge".into(),
            "--listen".into(),
            ch_sock.clone(),
            "--mode".into(),
            "0660".into(),
        ];
        if rt.isolate_vm_uids {
            let Some(uid) = vm.vm_uid else {
                eprintln!("kikko-app: isolateVmUids enabled but '{}' lacks vmUid; refusing fail-open FIDO2 bridge.", ak);
                return;
            };
            argv.extend(["--peer-uid".into(), uid.to_string()]);
        }
        argv.extend(["--exec".into(), fido2_bin]);
        let mut env = base_env;
        env.push(("KIKKO_ALLOW_UNIX_PEER".into(), Some("1".into())));
        let opts = SpawnOpts {
            setsid: true,
            null_stdio: true,
            umask: Some(0o007),
            env,
            ..SpawnOpts::default()
        };
        if let Some(pid) = spawn_detached(&vm_cli, &argv, &opts) {
            sidecar_write(ak, "fido2", pid, "kikko-vm-cli", &ch_sock);
        }
    } else {
        if sidecar_alive(ak, "fido2", None) {
            return;
        }
        sidecar_stop(ak, "fido2");
        let gate_bin = bin_of(rt, "kikkoVsockGate", "").to_string();
        if gate_bin.is_empty() {
            return;
        }
        let argv = vec![
            gate_bin.clone(),
            "--listen".into(),
            fport.to_string(),
            vm.guest_cid.to_string(),
            "--exec".into(),
            fido2_bin,
        ];
        let mut env = base_env;
        env.push(("KIKKO_EXPECTED_CID".into(), Some(vm.guest_cid.to_string())));
        let opts = SpawnOpts { setsid: true, null_stdio: true, env, ..SpawnOpts::default() };
        if let Some(pid) = spawn_detached(&gate_bin, &argv, &opts) {
            sidecar_write(ak, "fido2", pid, "kikko-vsock-gate", "");
        }
    }
}

fn list_app_vms(rt: &RuntimeConfig) -> i32 {
    println!(
        "{:<16} {:<10} {:<14} {:<18} {}",
        "APP_VM", "STATE", "HYPERVISOR", "PROFILE_KEY", "DESCRIPTION"
    );
    println!(
        "{:<16} {:<10} {:<14} {:<18} {}",
        "------", "-----", "----------", "-----------", "-----------"
    );
    let units: Vec<String> = rt.app_keys.iter().map(|ak| format!("kikko-app-vm@{}.service", ak)).collect();
    let states = batch_unit_states(rt, &units);
    let mut any_pending = false;
    for ak in &rt.app_keys {
        let unit = format!("kikko-app-vm@{}.service", ak);
        let active = states.get(&unit).map(String::as_str) == Some("active");
        let etc_p = PathBuf::from(format!("{}/app-vms/{}.json", ETC_KIKKO_DIR, ak));
        let run_d = PathBuf::from(format!("/run/kikko-app-{}", ak));
        let st_lbl = if active {
            if manifest_pending_update(&etc_p, &run_d) {
                any_pending = true;
                "ACTIVE*"
            } else {
                "ACTIVE"
            }
        } else {
            "inactive"
        };
        let (hv, pkey, desc) = match load_app_manifest(ak) {
            Ok(v) => (v.hypervisor, v.profile_key, v.description),
            Err(_) => ("unknown".into(), "-".into(), "".into()),
        };
        println!("{:<16} {:<10} {:<14} {:<18} {}", ak, st_lbl, hv, pkey, desc);
    }
    if any_pending {
        println!("\n* Restart pending: declarative profile changed since boot. Run 'kikko-app restart-updated' to apply.");
    }
    0
}

pub fn handle_kikko_app(args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("list");
    if matches!(sub, "-h" | "--help" | "help") {
        println!("Usage:");
        println!("  kikko-app <alias> [args...]             Launch or focus an isolated GUI App VM");
        println!("  kikko-app list | status [alias]         Show App VM state & pending updates");
        println!("  kikko-app shell <alias>                 Attach console to an App VM");
        println!("  kikko-app stop|restart <alias>          Stop or restart an App VM & sidecars");
        println!("  kikko-app restart-updated               Restart active App VMs with pending updates");
        println!("  kikko-app checkpoint <alias> [label]    Create CoW checkpoint");
        println!("  kikko-app rollback <alias> <label>      Rollback stopped App VM to checkpoint");
        println!("  kikko-app checkpoint-rm <alias> <label> Delete checkpoint");
        println!("  kikko-app checkpoints [alias]           List App VM checkpoints");
        return 0;
    }

    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("kikko-app: {}", e);
            return 1;
        }
    };
    let sys_cli = bin_of(&rt, "kikkoSysCli", "kikko-sys-cli").to_string();

    match sub {
        "list" | "--list" | "-l" => list_app_vms(&rt),

        "status" | "--status" => {
            let Some(raw) = args.get(1) else {
                return list_app_vms(&rt);
            };
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw) else {
                eprintln!("kikko-app: unknown App VM '{}'", raw);
                return 1;
            };
            let sc = bin_of(&rt, "systemctl", "systemctl").to_string();
            run_interactive(&[sc, "status".into(), "--no-pager".into(), format!("kikko-app-vm@{}.service", ak)])
        }

        "checkpoint" | "--checkpoint" => {
            let Some(raw) = args.get(1) else {
                eprintln!("Usage: kikko-app checkpoint <app> [label]");
                return 2;
            };
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw) else {
                eprintln!("kikko-app: unknown App VM '{}'", raw);
                return 1;
            };
            let short = ak.strip_prefix("app-").unwrap_or(&ak).to_string();
            let label = args.get(2).cloned().unwrap_or_else(|| "activated".into());
            run_interactive(&[sys_cli, "--multicall=kikko-ctl".into(), "app".into(), "checkpoint".into(), short, label])
        }

        "rollback" | "--rollback" => {
            if args.len() < 3 {
                eprintln!("Usage: kikko-app rollback <app> <label>");
                return 2;
            }
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, &args[1]) else {
                eprintln!("kikko-app: unknown App VM '{}'", args[1]);
                return 1;
            };
            let short = ak.strip_prefix("app-").unwrap_or(&ak).to_string();
            run_interactive(&[sys_cli, "--multicall=kikko-ctl".into(), "app".into(), "rollback".into(), short, args[2].clone()])
        }

        "checkpoint-rm" | "--checkpoint-rm" => {
            if args.len() < 3 {
                eprintln!("Usage: kikko-app checkpoint-rm <app> <label>");
                return 2;
            }
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, &args[1]) else {
                eprintln!("kikko-app: unknown App VM '{}'", args[1]);
                return 1;
            };
            let short = ak.strip_prefix("app-").unwrap_or(&ak).to_string();
            run_interactive(&[sys_cli, "--multicall=kikko-ctl".into(), "app".into(), "checkpoint-rm".into(), short, args[2].clone()])
        }

        "checkpoints" | "--checkpoints" => {
            let mut argv = vec![sys_cli, "--multicall=kikko-ctl".into(), "app".into(), "checkpoints".into()];
            if let Some(raw) = args.get(1) {
                let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw) else {
                    eprintln!("kikko-app: unknown App VM '{}'", raw);
                    return 1;
                };
                argv.push(ak.strip_prefix("app-").unwrap_or(&ak).to_string());
            }
            run_interactive(&argv)
        }

        "shell" | "--shell" => {
            let Some(raw) = args.get(1) else {
                eprintln!("Usage: kikko-app shell <app>");
                return 1;
            };
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw) else {
                eprintln!("kikko-app: unknown App VM '{}'", raw);
                return 1;
            };
            let sock = format!("/run/kikko-app-{}/console.sock", ak);
            if !socket_exists(Path::new(&sock)) {
                eprintln!("kikko-app: console socket {} not found.", sock);
                return 1;
            }
            println!("Attached to App VM {} console (Ctrl+] to detach)", ak);
            if let Ok(vm) = load_app_manifest(&ak) {
                let guest_cid = vm.guest_cid;
                let clip_port = vm.clip_port;
                let mut resize_cb = move |r: u16, c: u16| {
                    let _ = send_guest_tty_resize(guest_cid, clip_port, r, c);
                };
                unix_tty_attach(&sock, None, 0x1d, Some(&mut resize_cb))
            } else {
                unix_tty_attach(&sock, None, 0x1d, None)
            }
        }

        "stop" | "--stop" => {
            let Some(raw) = args.get(1) else {
                eprintln!("Usage: kikko-app stop <app>");
                return 1;
            };
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw) else {
                eprintln!("kikko-app: unknown App VM '{}'", raw);
                return 1;
            };
            cleanup_app_sidecars(&ak, &rt);
            run_priv_systemctl(&rt, &["stop".into(), format!("kikko-app-vm@{}.service", ak)])
        }

        "restart" | "--restart" => {
            let Some(raw) = args.get(1) else {
                eprintln!("Usage: kikko-app restart <app>");
                return 1;
            };
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw) else {
                eprintln!("kikko-app: unknown App VM '{}'", raw);
                return 1;
            };
            let vm = match load_app_manifest(&ak) {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("kikko-app: {}", e);
                    return 1;
                }
            };
            cleanup_app_sidecars(&ak, &rt);
            let is_ch = vm.hypervisor == "cloud-hypervisor";
            if !is_ch && !start_vm_sidecar_unit(&rt, &ak) {
                ensure_crosvm_wayland_relay(&rt, &vm, &ak, None);
            }
            let rc = run_priv_systemctl(&rt, &["restart".into(), format!("kikko-app-vm@{}.service", ak)]);
            if rc == 0 && is_ch {
                let _ = start_vm_sidecar_unit(&rt, &ak);
            }
            rc
        }

        "restart-updated" | "reload-updated" => {
            let units: Vec<String> = rt.app_keys.iter().map(|ak| format!("kikko-app-vm@{}.service", ak)).collect();
            let states = batch_unit_states(&rt, &units);
            let mut to_restart: Vec<(String, VmManifest)> = Vec::new();
            for ak in &rt.app_keys {
                let unit = format!("kikko-app-vm@{}.service", ak);
                if states.get(&unit).map(String::as_str) == Some("active") {
                    let etc_p = PathBuf::from(format!("{}/app-vms/{}.json", ETC_KIKKO_DIR, ak));
                    let run_d = PathBuf::from(format!("/run/kikko-app-{}", ak));
                    if manifest_pending_update(&etc_p, &run_d) {
                        if let Ok(vm) = load_app_manifest(ak) {
                            to_restart.push((ak.clone(), vm));
                        }
                    }
                }
            }
            if to_restart.is_empty() {
                println!("All active App VMs are already running their latest configuration.");
                return 0;
            }
            // Loop per-unit so tightly enumerated single-unit NOPASSWD sudo/doas rules match
            // when restarting 2+ updated App VMs cleanly for both `devUser` and `adminUser`.
            let mut rc = 0i32;
            for (ak, vm) in &to_restart {
                cleanup_app_sidecars(ak, &rt);
                if vm.hypervisor != "cloud-hypervisor" && !start_vm_sidecar_unit(&rt, ak) {
                    ensure_crosvm_wayland_relay(&rt, vm, ak, None);
                }
                let unit = format!("kikko-app-vm@{}.service", ak);
                let urc = run_priv_systemctl(&rt, &["restart".into(), unit]);
                if urc != 0 {
                    rc = urc;
                } else if vm.hypervisor == "cloud-hypervisor" {
                    let _ = start_vm_sidecar_unit(&rt, ak);
                }
            }
            rc
        }

        raw_alias => {
            let Some(ak) = resolve_app_key_pure(&rt.app_alias_map, raw_alias) else {
                eprintln!("kikko-app: unknown App VM '{}'", raw_alias);
                return 1;
            };
            let extra_args = &args[1..];
            let vm = match load_app_manifest(&ak) {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("kikko-app: {}", e);
                    return 1;
                }
            };
            let is_ch = vm.hypervisor == "cloud-hypervisor";
            let mut using_user_sidecar = false;
            if !is_ch {
                using_user_sidecar = start_vm_sidecar_unit(&rt, &ak);
                if !using_user_sidecar {
                    ensure_crosvm_wayland_relay(&rt, &vm, &ak, None);
                }
            }

            let unit = format!("kikko-app-vm@{}.service", ak);
            let console_sock = PathBuf::from(format!("/run/kikko-app-{}/console.sock", ak));
            let states = batch_unit_states(&rt, &[unit.clone()]);
            if states.get(&unit).map(String::as_str) != Some("active") {
                notify_tools(&rt, &format!("Starting {}...", ak), &format!("Booting isolated App VM ({})", vm.short_alias));
                let rc = run_priv_systemctl(&rt, &["start".into(), unit]);
                if rc != 0 {
                    return rc;
                }
                let _ = sys::wait_path_inotify(&console_sock, WaitPathKind::Socket, 15_000, None);
            }
            if is_ch {
                using_user_sidecar = start_vm_sidecar_unit(&rt, &ak);
            }
            let xdg = std::env::var("XDG_RUNTIME_DIR").unwrap_or_default();
            if !using_user_sidecar {
                ensure_app_audio_sidecar(&rt, &vm, &ak, &xdg);
                ensure_app_fido2_sidecar(&rt, &vm, &ak);
            }
            if !socket_exists(&console_sock) {
                eprintln!("kikko-app: App VM '{}' failed to expose {}", ak, console_sock.display());
                return 1;
            }

            // Probe Guest readiness on clipPort (PING -> PONG, up to 20s)
            let ch_vsock = format!("/run/kikko-app-{}/vsock.sock", ak);
            let mut ready = false;
            for _ in 0..80 {
                let conn = if is_ch {
                    ch_vsock_connect(&ch_vsock, vm.clip_port, 2000)
                } else {
                    sys::vsock_connect_blocking(vm.guest_cid, vm.clip_port, 2000)
                };
                if let Ok(fd) = conn {
                    if fd_write_all(fd.as_raw_fd(), b"PING\n", true) {
                        if let Some(reply) = fd_read_line(fd.as_raw_fd(), 128, 1500) {
                            if reply.starts_with("PONG") {
                                ready = true;
                                break;
                            }
                        }
                    }
                }
                thread::sleep(Duration::from_millis(250));
            }
            if !ready {
                eprintln!("kikko-app: timed out waiting for Guest broker in {} (port {}).", ak, vm.clip_port);
                return 1;
            }

            if !using_user_sidecar && vm.gui_accel != "crosvm-gpu" && !xdg.is_empty() {
                let waypipe_bin = bin_of(&rt, "waypipe", "waypipe").to_string();
                let wl_disp = std::env::var("WAYLAND_DISPLAY").unwrap_or_default();
                let upstream = format!("{}/{}", xdg, wl_disp);
                if wl_disp.is_empty() || !socket_exists(Path::new(&upstream)) {
                    eprintln!("kikko-app: Host Wayland display socket '{}' unavailable.", upstream);
                    return 1;
                }
                let mut wp_wl_display = wl_disp.clone();
                let mut wp_extra: Vec<String> = Vec::new();
                if vm.clipboard_mode == "explicit" {
                    let relay_bin = bin_of(&rt, "kikkoWaylandRelay", "").to_string();
                    if relay_bin.is_empty() || !Path::new(&relay_bin).exists() {
                        eprintln!("kikko-app: explicit clipboard isolation requires kikko-wayland-relay (refusing fail-open).");
                        return 1;
                    }
                    let cname = format!(".kikko-clip-proxy-{}.sock", ak);
                    let csock = format!("{}/{}", xdg, cname);
                    if !sidecar_alive(&ak, "clip-proxy", Some(&csock)) {
                        sidecar_stop(&ak, "clip-proxy");
                        let _ = fs::remove_file(&csock);
                        let rargv = vec![
                            relay_bin.clone(),
                            "--mode".into(),
                            "0600".into(),
                            "--secctx".into(),
                            format!("kikko:kikko.{}:{}", ak, ak),
                            "--no-clipboard".into(),
                            csock.clone(),
                            upstream,
                        ];
                        let opts = SpawnOpts { setsid: true, null_stdio: true, ..SpawnOpts::default() };
                        let Some(pid) = spawn_detached(&relay_bin, &rargv, &opts) else {
                            eprintln!("kikko-app: failed to start explicit clipboard relay for '{}'.", ak);
                            return 1;
                        };
                        sidecar_write(&ak, "clip-proxy", pid, "kikko-wayland-relay", &csock);
                        if !sys::wait_path_inotify(Path::new(&csock), WaitPathKind::Socket, 3000, None) {
                            sidecar_stop(&ak, "clip-proxy");
                            eprintln!("kikko-app: timed out waiting for explicit clipboard relay '{}'.", csock);
                            return 1;
                        }
                    }
                    wp_wl_display = cname;
                } else {
                    wp_extra.extend(["--secctx".into(), format!("kikko.{}", ak)]);
                }

                if is_ch {
                    let ch_wsock = format!("/run/kikko-app-{}/vsock.sock_{}", ak, vm.vsock_port);
                    if !sidecar_alive(&ak, "waypipe", Some(&ch_wsock)) {
                        sidecar_stop(&ak, "waypipe");
                        let _ = fs::remove_file(&ch_wsock);
                        let mut wargv = vec![
                            waypipe_bin.clone(),
                            "-s".into(),
                            ch_wsock.clone(),
                            "--title-prefix".into(),
                            format!("[{}] ", ak),
                        ];
                        wargv.extend(wp_extra);
                        wargv.push("client".into());
                        let opts = SpawnOpts {
                            setsid: true,
                            null_stdio: true,
                            umask: Some(0o007),
                            env: vec![("WAYLAND_DISPLAY".into(), Some(wp_wl_display))],
                            ..SpawnOpts::default()
                        };
                        if let Some(pid) = spawn_detached(&waypipe_bin, &wargv, &opts) {
                            sidecar_write(&ak, "waypipe", pid, "waypipe", &ch_wsock);
                            let _ = sys::wait_path_inotify(Path::new(&ch_wsock), WaitPathKind::Socket, 2000, None);
                        }
                    }
                } else {
                    let wp_uds = format!("{}/.kikko-waypipe-{}.sock", xdg, ak);
                    if !sidecar_alive(&ak, "waypipe", Some(&wp_uds)) {
                        sidecar_stop(&ak, "waypipe");
                        let _ = fs::remove_file(&wp_uds);
                        let mut wargv = vec![
                            waypipe_bin.clone(),
                            "-s".into(),
                            wp_uds.clone(),
                            "--title-prefix".into(),
                            format!("[{}] ", ak),
                        ];
                        wargv.extend(wp_extra);
                        wargv.push("client".into());
                        let opts = SpawnOpts {
                            setsid: true,
                            null_stdio: true,
                            umask: Some(0o077),
                            env: vec![("WAYLAND_DISPLAY".into(), Some(wp_wl_display))],
                            ..SpawnOpts::default()
                        };
                        if let Some(pid) = spawn_detached(&waypipe_bin, &wargv, &opts) {
                            sidecar_write(&ak, "waypipe", pid, "waypipe", &wp_uds);
                            let _ = sys::wait_path_inotify(Path::new(&wp_uds), WaitPathKind::Socket, 2000, None);
                        }
                    }
                    let gate_bin = bin_of(&rt, "kikkoVsockGate", "").to_string();
                    if !gate_bin.is_empty() && !sidecar_alive(&ak, "waypipe-gate", None) {
                        sidecar_stop(&ak, "waypipe-gate");
                        let gargv = vec![
                            gate_bin.clone(),
                            "--listen".into(),
                            vm.vsock_port.to_string(),
                            vm.guest_cid.to_string(),
                            "--unix".into(),
                            wp_uds,
                        ];
                        let opts = SpawnOpts { setsid: true, null_stdio: true, ..SpawnOpts::default() };
                        if let Some(pid) = spawn_detached(&gate_bin, &gargv, &opts) {
                            sidecar_write(&ak, "waypipe-gate", pid, "kikko-vsock-gate", "");
                            thread::sleep(Duration::from_millis(150));
                        }
                    }
                }
            }

            let frame = encode_launch_frame(extra_args);
            let conn = if is_ch {
                ch_vsock_connect(&ch_vsock, vm.clip_port, 3000)
            } else {
                sys::vsock_connect_blocking(vm.guest_cid, vm.clip_port, 3000)
            };
            let Ok(fd) = conn else {
                eprintln!("kikko-app: failed to connect to {} for LAUNCH", ak);
                return 1;
            };
            if !fd_write_all(fd.as_raw_fd(), &frame, true) {
                eprintln!("kikko-app: failed sending LAUNCH frame to {}", ak);
                return 1;
            }
            match fd_read_line(fd.as_raw_fd(), 128, 3000).as_deref() {
                Some(r) if r.starts_with("OK") => 0,
                _ => {
                    eprintln!("kikko-app: Guest {} did not confirm LAUNCH.", ak);
                    1
                }
            }
        }
    }
}

// =============================================================================
// 4. `vmfind` (`vmf`)
// =============================================================================

/// Parse a repository's current branch/HEAD strictly in pure Rust via `openat(..., O_NOFOLLOW)`
/// at every directory and file hop (zero `git` subprocess, zero `.git/config` execution, zero
/// symlink escape out of Guest workspaces, and zero `CVE-2022-24765` ownership noise).
fn read_git_head_branch_at(repo_fd: i32) -> Option<String> {
    let head_bytes = if let Some(bytes) = sys::read_bounded_file_at(repo_fd, &[".git"], "HEAD", 4096) {
        bytes
    } else {
        // Git worktree / submodule `.git` file: `gitdir: <rel-path>`
        let raw = sys::read_bounded_file_at(repo_fd, &[], ".git", 4096)?;
        let line = std::str::from_utf8(&raw).ok()?.lines().next()?.trim();
        let gdir = line.strip_prefix("gitdir:")?.trim();
        if gdir.is_empty() || gdir.contains('\0') {
            return None;
        }
        let gpath = Path::new(gdir);
        if gpath.is_absolute() {
            return None;
        }
        let mut rel_comps: Vec<&str> = Vec::new();
        for comp in gpath.components() {
            match comp {
                std::path::Component::CurDir => {}
                std::path::Component::Normal(s) => rel_comps.push(s.to_str()?),
                _ => return None,
            }
        }
        if rel_comps.is_empty() {
            return None;
        }
        sys::read_bounded_file_at(repo_fd, &rel_comps, "HEAD", 4096)?
    };
    let head_line = std::str::from_utf8(&head_bytes).ok()?.lines().next()?.trim();
    if let Some(ref_target) = head_line.strip_prefix("ref:") {
        let r = ref_target.trim();
        let branch = r
            .strip_prefix("refs/heads/")
            .or_else(|| r.strip_prefix("refs/tags/"))
            .unwrap_or(r);
        if !branch.is_empty() && branch.bytes().all(|b| (0x21..=0x7E).contains(&b)) {
            return Some(branch.to_string());
        }
        return Some("detached".into());
    }
    if head_line.len() >= 7 && head_line.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(head_line[..7].to_string());
    }
    Some("detached".into())
}

fn list_workspace_git_repos(ws_dir: &Path) -> Vec<(String, String)> {
    use std::os::fd::AsRawFd;
    let mut repos = Vec::new();
    let ws_fd = match sys::open_fd(ws_dir, sys::O_RDONLY | sys::O_DIRECTORY | sys::O_NOFOLLOW | sys::O_CLOEXEC, 0) {
        Ok(fd) => fd,
        Err(_) => return repos,
    };
    let ws_name = ws_dir.file_name().and_then(|s| s.to_str()).unwrap_or("ws");
    if let Some(br) = read_git_head_branch_at(ws_fd.as_raw_fd()) {
        repos.push((ws_name.to_string(), br));
    }
    if let Ok(rd) = fs::read_dir(ws_dir) {
        let mut names: Vec<String> = rd
            .flatten()
            .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
            .filter_map(|e| e.file_name().into_string().ok())
            .collect();
        names.sort();
        for name in names {
            if let Ok(sub_fd) = sys::openat_component(
                ws_fd.as_raw_fd(),
                &name,
                sys::O_RDONLY | sys::O_DIRECTORY | sys::O_NOFOLLOW | sys::O_CLOEXEC,
            ) {
                if let Some(br) = read_git_head_branch_at(sub_fd.as_raw_fd()) {
                    repos.push((name, br));
                }
            }
        }
    }
    repos
}

fn detect_git_tag(_rt: &RuntimeConfig, ws_dir: &Path) -> String {
    if let Some((name, branch)) = list_workspace_git_repos(ws_dir).into_iter().next() {
        format!("git:{}@{}", name, branch)
    } else {
        "git:none".to_string()
    }
}

fn emit_vmfind_rows(rt: &RuntimeConfig) -> String {
    let units: Vec<String> = rt.vm_ids.iter().map(|id| format!("ai-vm@{}.service", id)).collect();
    let states = batch_unit_states(rt, &units);
    let mut out = String::new();
    for id in &rt.vm_ids {
        let Ok(vm) = load_sandbox_manifest(id) else { continue };
        let unit = format!("ai-vm@{}.service", id);
        let active = states.get(&unit).map(String::as_str) == Some("active");
        let etc_p = PathBuf::from(format!("{}/vms/{}.json", ETC_KIKKO_DIR, id));
        let run_d = PathBuf::from(format!("/run/ai-vm-{}", id));
        let st_lbl = if active {
            if manifest_pending_update(&etc_p, &run_d) { "ACTIVE*" } else { "ACTIVE" }
        } else {
            "inactive"
        };
        let ws_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, id));
        let git_tag = detect_git_tag(rt, &ws_dir);
        let desc: String = vm.description.chars().take(38).collect();
        out.push_str(&format!(
            "{:<16} {:<8} {:<14} {:<38} | {} kernel:{} net:{} ports:{} gui:{} cross:{} lang:{} lsp:{} cpu:{}% ram:{}% disk:{}G quota:{}G profile:{}\n",
            id, st_lbl, vm.role, desc, git_tag, vm.kernel_tag, vm.net_mode,
            vm.ports_csv, vm.gui_csv, vm.cross_csv, vm.lang_csv, vm.lsp_csv,
            vm.max_cpu_percent, vm.max_ram_percent, vm.disk_size_gib,
            vm.workspace_quota_gib, vm.profile_key
        ));
    }
    out
}

fn print_vmfind_preview(rt: &RuntimeConfig, id: &str) -> i32 {
    let Ok(vm) = load_sandbox_manifest(id) else {
        println!("VM '{}' manifest not found.", id);
        return 0;
    };
    let unit = format!("ai-vm@{}.service", id);
    let states = batch_unit_states(rt, &[unit.clone()]);
    let active = states.get(&unit).map(String::as_str) == Some("active");
    let etc_p = PathBuf::from(format!("{}/vms/{}.json", ETC_KIKKO_DIR, id));
    let run_d = PathBuf::from(format!("/run/ai-vm-{}", id));
    let st = if active {
        if manifest_pending_update(&etc_p, &run_d) { "ACTIVE* (restart pending)" } else { "ACTIVE" }
    } else {
        "inactive"
    };
    let ws_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, id));
    println!("=== VM {} [{}] ===", id, vm.role);
    println!("State       : {}", st);
    println!("Description : {}", vm.description);
    println!("Profile Key : {} ({})", vm.profile_key, vm.store_backend);
    println!("Resources   : {}% CPU | {}% RAM | {}G disk | {}G quota", vm.max_cpu_percent, vm.max_ram_percent, vm.disk_size_gib, vm.workspace_quota_gib);
    println!("Network     : {} (ports: {})", vm.net_mode, vm.ports_str);
    println!("GUI / Cross : {} | {}", vm.gui_caps, vm.cross_caps);
    println!("Languages   : {}", vm.langs_str);
    println!("LSP Servers : {}", vm.lsps_str);
    println!("Workspace   : {}", ws_dir.display());
    let repos = list_workspace_git_repos(&ws_dir);
    if !repos.is_empty() {
        println!("\nGit Repositories (read-only HEAD inspection):");
        for (name, branch) in repos.iter().take(8) {
            println!("  {} @ {}", name, branch);
        }
    }
    println!("\nHotkeys: Ctrl-A Admin | Ctrl-D Dev | Ctrl-G GUI | Ctrl-X Stop | Ctrl-R Restart | Ctrl-S Checkpoint");
    0
}

fn exec_or_foot(rt: &RuntimeConfig, gui_mode: bool, title: &str, argv: &[String]) -> i32 {
    if gui_mode {
        let foot = bin_of(rt, "foot", "foot").to_string();
        let mut fargv = vec![foot.clone(), "-T".into(), title.to_string(), "-e".into()];
        fargv.extend(argv.iter().cloned());
        let _ = sys::execv_with_env(&foot, &fargv, None, None);
        127
    } else {
        let _ = sys::execv_with_env(&argv[0], argv, None, None);
        127
    }
}

fn run_vmfind_action(rt: &RuntimeConfig, id: &str, action: &str, gui_mode: bool) -> i32 {
    let vm_cli = bin_of(rt, "kikkoVmCli", "kikko-vm-cli").to_string();
    let sys_cli = bin_of(rt, "kikkoSysCli", "kikko-sys-cli").to_string();
    let ws_dir = format!("{}/{}", rt.dev_workspaces_dir, id);

    match action {
        "A" | "admin" | "ctrl-a" => exec_or_foot(
            rt,
            gui_mode,
            &format!("vm-{}-admin", id),
            &[vm_cli, "--multicall=vmshell".into(), id.into(), "--admin".into()],
        ),
        "B" | "dev" | "ctrl-d" => exec_or_foot(
            rt,
            gui_mode,
            &format!("vm-{}-dev", id),
            &[vm_cli, "--multicall=vmshell".into(), id.into()],
        ),
        "C" | "gui" | "ctrl-g" => exec_or_foot(
            rt,
            gui_mode,
            &format!("vmgui-{}", id),
            &[vm_cli, "--multicall=vmgui".into(), id.into()],
        ),
        "D" | "stop" | "ctrl-x" => {
            if gui_mode {
                let unit = format!("ai-vm@{}.service", id);
                let rc = run_priv_systemctl(rt, &["stop".into(), unit]);
                if rc == 0 {
                    notify_tools(rt, &format!("Stopped {}", id), "Sandbox VM stopped cleanly");
                } else {
                    notify_tools(rt, &format!("Failed to stop {}", id), &format!("systemctl stop exited {}", rc));
                }
                rc
            } else {
                let argv = vec![sys_cli.clone(), "--multicall=ai-vm-ctl".into(), "stop".into(), id.into()];
                let _ = sys::execv_with_env(&sys_cli, &argv, None, None);
                127
            }
        }
        "E" | "start" => {
            if gui_mode {
                let unit = format!("ai-vm@{}.service", id);
                notify_tools(rt, &format!("Starting {}...", id), "Booting Sandbox VM");
                let rc = run_priv_systemctl(rt, &["start".into(), unit]);
                if rc == 0 {
                    notify_tools(rt, &format!("Started {}", id), "Sandbox VM is running");
                } else {
                    notify_tools(rt, &format!("Failed to start {}", id), &format!("systemctl start exited {}", rc));
                }
                rc
            } else {
                let argv = vec![sys_cli.clone(), "--multicall=ai-vm-ctl".into(), "start".into(), id.into()];
                let _ = sys::execv_with_env(&sys_cli, &argv, None, None);
                127
            }
        }
        "F" | "restart" | "ctrl-r" => {
            if gui_mode {
                let unit = format!("ai-vm@{}.service", id);
                notify_tools(rt, &format!("Restarting {}...", id), "Restarting Sandbox VM");
                let rc = run_priv_systemctl(rt, &["restart".into(), unit]);
                if rc == 0 {
                    notify_tools(rt, &format!("Restarted {}", id), "Sandbox VM restarted");
                } else {
                    notify_tools(rt, &format!("Failed to restart {}", id), &format!("systemctl restart exited {}", rc));
                }
                rc
            } else {
                let argv = vec![sys_cli.clone(), "--multicall=ai-vm-ctl".into(), "restart".into(), id.into()];
                let _ = sys::execv_with_env(&sys_cli, &argv, None, None);
                127
            }
        }
        "G" | "snapshot" | "ctrl-s" => {
            let ts = sys::format_timestamp_compact(true);
            if gui_mode {
                let res = run_capture(
                    &[sys_cli, "--multicall=ai-vm-ctl".into(), "checkpoint".into(), id.into(), ts.clone()],
                    None,
                );
                let ok = res.as_ref().map(|o| o.exit_code == 0).unwrap_or(false);
                if ok {
                    notify_tools(rt, &format!("Checkpoint Created ({})", id), &format!("Label: {}", ts));
                    0
                } else {
                    let msg = res
                        .as_ref()
                        .map(|o| {
                            let s = o.stderr.trim();
                            if s.is_empty() { o.stdout.trim() } else { s }
                        })
                        .filter(|s| !s.is_empty())
                        .unwrap_or("checkpoint failed");
                    notify_tools(rt, &format!("Checkpoint Failed ({})", id), msg);
                    1
                }
            } else {
                let argv = vec![sys_cli.clone(), "--multicall=ai-vm-ctl".into(), "checkpoint".into(), id.into(), ts];
                let _ = sys::execv_with_env(&sys_cli, &argv, None, None);
                127
            }
        }
        "H" | "reset" => {
            // Explicit confirmation guardrail before wiping `root.ext4.img` (Windows-7-style destructive safety)
            if gui_mode {
                let fuzzel = bin_of(rt, "fuzzel", "fuzzel").to_string();
                let confirm_yes = format!("RESET  Wipe root.ext4.img for '{}' (workspace preserved)", id);
                let confirm_menu = format!("CANCEL  Keep root disk intact\n{}\n", confirm_yes);
                let sel = run_capture(
                    &[
                        fuzzel,
                        "--dmenu".into(),
                        "--width=72".into(),
                        "--lines=2".into(),
                        format!("--prompt=CONFIRM RESET {} // ", id),
                    ],
                    Some(confirm_menu.as_bytes()),
                )
                .filter(|o| o.exit_code == 0)
                .map(|o| o.stdout.trim().to_string())
                .unwrap_or_default();
                if !sel.starts_with("RESET") {
                    return 0;
                }
            } else {
                use std::io::Write;
                let expected = format!("reset-{}", id);
                eprint!(
                    "WARNING: This stops '{}' and permanently wipes root.ext4.img (workspace preserved).\nType '{}' to confirm: ",
                    id, expected
                );
                let _ = std::io::stderr().flush();
                let mut answer = String::new();
                if std::io::stdin().read_line(&mut answer).is_err() || answer.trim() != expected {
                    eprintln!("Aborted: root disk left untouched.");
                    return 0;
                }
            }
            let unit = format!("ai-vm@{}.service", id);
            let state_img = format!("{}/{}/root.ext4.img", rt.vm_base_state_dir, id);
            let sc = bin_of(rt, "systemctl", "systemctl").to_string();
            let euid = sys::current_euid();
            let user = sys::current_username();
            if euid == 0 || (!rt.isolate_vm_uids && user == rt.dev_user) {
                let rc = if euid == 0 {
                    run_interactive(&[sc.clone(), "stop".into(), unit.clone()])
                } else {
                    run_priv_systemctl(rt, &["stop".into(), unit.clone()])
                };
                if rc != 0 {
                    return rc;
                }
                let active = run_capture(&[sc, "is-active".into(), "--quiet".into(), unit], None)
                    .map(|o| o.exit_code == 0)
                    .unwrap_or(true);
                if active {
                    eprintln!("vmfind reset: refusing to unlink {} while VM is still active.", state_img);
                    return 1;
                }
                let _ = fs::remove_file(&state_img);
                println!("Reset root image for VM '{}' (workspace preserved).", id);
                0
            } else {
                let priv_abs = priv_bin_of(rt);
                let bash = bin_of(rt, "bash", "bash").to_string();
                let reset_argv = vec![
                    priv_abs,
                    bash,
                    "-euo".into(),
                    "pipefail".into(),
                    "-c".into(),
                    "\"$1\" stop \"$2\"; ! \"$1\" is-active --quiet \"$2\"; rm -f -- \"$3\"".into(),
                    "_".into(),
                    sc,
                    unit,
                    state_img,
                ];
                if !sys::is_tty(STDIN_FILENO) && !std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty() {
                    let foot = bin_of(rt, "foot", "foot").to_string();
                    let mut fargv = vec![
                        foot,
                        "-a".into(),
                        "kikko-auth".into(),
                        "-T".into(),
                        format!("Authenticate: reset VM {}", id),
                        "-e".into(),
                    ];
                    fargv.extend(reset_argv);
                    run_interactive(&fargv)
                } else {
                    run_interactive(&reset_argv)
                }
            }
        }
        "I" | "quota" => {
            let du = bin_of(rt, "du", "du").to_string();
            let _ = run_interactive(&[du, "-sh".into(), ws_dir.clone()]);
            if rt.filesystem == "zfs" {
                let zfs = bin_of(rt, "zfs", "zfs").to_string();
                let ds = run_capture(
                    &[zfs.clone(), "list".into(), "-H".into(), "-o".into(), "name".into(), rt.dev_workspaces_dir.clone()],
                    None,
                )
                .filter(|o| o.exit_code == 0 && !o.stdout.trim().is_empty())
                .map(|o| o.stdout.trim().to_string())
                .unwrap_or_else(|| format!("{}/home", rt.zfs_pool_name));
                let _ = run_interactive(&[zfs, "projectspace".into(), ds]);
            } else if rt.filesystem == "btrfs" {
                let btrfs = bin_of(rt, "btrfs", "btrfs").to_string();
                match run_capture(&[btrfs, "qgroup".into(), "show".into(), "-re".into(), rt.workspace_quota_mount.clone()], None) {
                    Some(o) if o.exit_code == 0 && !o.stdout.trim().is_empty() => {
                        print!("{}", o.stdout);
                    }
                    _ => {
                        println!("Btrfs simple quota inspection requires root: run `{} btrfs qgroup show -re {}`", rt.priv_cmd, rt.workspace_quota_mount);
                    }
                }
            } else {
                let repq = bin_of(rt, "repquota", "repquota").to_string();
                if let Some(o) = run_capture(&[repq, "-P".into(), rt.workspace_quota_mount.clone()], None) {
                    for ln in o.stdout.lines() {
                        if ln.contains("Project") || ln.contains(id) {
                            println!("{}", ln);
                        }
                    }
                }
            }
            let repos = list_workspace_git_repos(Path::new(&ws_dir));
            if !repos.is_empty() {
                println!("\nWorkspace Git Repositories (read-only HEAD inspection):");
                for (name, branch) in &repos {
                    println!("  {} @ {}", name, branch);
                }
            }
            0
        }
        "J" | "logs" => exec_or_foot(
            rt,
            gui_mode,
            &format!("vm-{}-logs", id),
            &[sys_cli, "--multicall=ai-vm-ctl".into(), "logs".into(), id.into()],
        ),
        "K" | "workspace" => {
            let _ = std::env::set_current_dir(&ws_dir);
            println!("Opening shell in workspace: {}", ws_dir);
            let sh = std::env::var("SHELL")
                .ok()
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| bin_of(rt, "bash", "/bin/sh").to_string());
            let _ = sys::execv_with_env(&sh, &[sh.clone()], None, None);
            127
        }
        other => {
            eprintln!("vmfind: unknown action '{}'", other);
            2
        }
    }
}

pub fn handle_vmfind(args: &[String]) -> i32 {
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("vmfind: {}", e);
            return 1;
        }
    };

    let mut gui_mode = false;
    let mut action_opt: Option<String> = None;
    let mut query_parts: Vec<String> = Vec::new();
    let mut i = 0usize;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => {
                println!("Usage: vmfind [--gui] [--action <act>] [--preview [id]] [query...]");
                return 0;
            }
            "--preview" => {
                let id = args.get(i + 1).map(String::as_str).unwrap_or(rt.default_vm_id.as_str());
                return print_vmfind_preview(&rt, id);
            }
            "-g" | "--gui" => { gui_mode = true; i += 1; }
            "-a" | "--action" => {
                if i + 1 >= args.len() {
                    eprintln!("vmfind: {} requires an action", args[i]);
                    return 2;
                }
                action_opt = Some(args[i + 1].clone());
                i += 2;
            }
            other => {
                query_parts.push(other.to_string());
                i += 1;
            }
        }
    }

    let init_query = query_parts.join(" ");
    let rows = emit_vmfind_rows(&rt);
    if rows.is_empty() {
        eprintln!("vmfind: no Sandbox VMs configured.");
        return 1;
    }

    if gui_mode {
        let fuzzel = bin_of(&rt, "fuzzel", "fuzzel").to_string();
        let mut fargv = vec![
            fuzzel.clone(),
            "--dmenu".into(),
            "--width=110".into(),
            "--prompt=VMFIND // ".into(),
        ];
        if !init_query.is_empty() {
            fargv.push(format!("--search={}", init_query));
        }
        let Some(sel) = run_capture(&fargv, Some(rows.as_bytes())).filter(|o| o.exit_code == 0) else {
            return 0;
        };
        let vm_id = sel.stdout.split_whitespace().next().unwrap_or("");
        if vm_id.is_empty() {
            return 0;
        }
        let act = if let Some(a) = action_opt {
            a
        } else {
            let menu = "A  Attach Admin Console (root/wheel)\nB  Attach Dev Console\nC  Start GUI Forwarding (vmgui)\nD  Stop VM\nE  Start VM\nF  Restart VM\nG  Create Checkpoint Snapshot\nH  Reset Root Disk (keep workspace)\nJ  Follow VM Logs\n";
            let Some(msel) = run_capture(
                &[
                    fuzzel,
                    "--dmenu".into(),
                    "--width=75".into(),
                    format!("--prompt=VM {} ACTION // ", vm_id),
                ],
                Some(menu.as_bytes()),
            )
            .filter(|o| o.exit_code == 0) else {
                return 0;
            };
            msel.stdout.split_whitespace().next().unwrap_or("").to_string()
        };
        if act.is_empty() { return 0; }
        run_vmfind_action(&rt, vm_id, &act, true)
    } else {
        let fzf = bin_of(&rt, "fzf", "fzf").to_string();
        let vm_cli = bin_of(&rt, "kikkoVmCli", "kikko-vm-cli").to_string();
        let preview_cmd = format!("'{}' --multicall=vmfind --preview {{1}}", vm_cli);
        let fargv = vec![
            fzf.clone(),
            "--ansi".into(),
            format!("--query={}", init_query),
            "--header=Match: NAME | ACTIVE/inactive | role | git:<repo>@<branch> | kernel:* | net:* | gui:* | cross:* | lang:* | lsp:*".into(),
            "--prompt=VMFIND // ".into(),
            "--expect=ctrl-a,ctrl-d,ctrl-g,ctrl-x,ctrl-r,ctrl-s".into(),
            format!("--preview={}", preview_cmd),
            "--preview-window=right:52%:wrap".into(),
        ];
        let Some((rc, stdout)) = run_capture_stdout_tty(&fargv, Some(rows.as_bytes())) else {
            return 1;
        };
        if rc != 0 {
            return 0;
        }
        let mut lines = stdout.lines();
        let hotkey = lines.next().unwrap_or("").trim().to_string();
        let chosen_row = lines.next().unwrap_or("").trim();
        let vm_id = chosen_row.split_whitespace().next().unwrap_or("");
        if vm_id.is_empty() {
            return 0;
        }
        let act = if let Some(a) = action_opt {
            a
        } else if !hotkey.is_empty() {
            hotkey
        } else {
            let menu = "A  Attach Admin Console\nB  Attach Dev Console\nC  Start GUI Forwarding (vmgui)\nD  Stop VM\nE  Start VM\nF  Restart VM\nG  Create Checkpoint Snapshot\nH  Reset Root Disk (preserve workspace)\nI  Inspect Workspace Quota & Git Status\nJ  Follow VM Logs\nK  Open Shell in Host Workspace\n";
            let margv = vec![
                fzf,
                format!("--prompt=VM {} ACTION // ", vm_id),
                format!("--preview='{}' --multicall=vmfind --preview {}", vm_cli, vm_id),
                "--preview-window=right:52%:wrap".into(),
            ];
            let Some((mrc, mout)) = run_capture_stdout_tty(&margv, Some(menu.as_bytes())) else {
                return 0;
            };
            if mrc != 0 {
                return 0;
            }
            mout.split_whitespace().next().unwrap_or("").to_string()
        };
        if act.is_empty() { return 0; }
        run_vmfind_action(&rt, vm_id, &act, false)
    }
}

// =============================================================================
// 5. `kikko-vm-sidecar` (`--mode=vm-sidecar <vm-id|app-key>`)
// =============================================================================

pub fn handle_vm_sidecar(args: &[String]) -> i32 {
    let Some(target) = args.first().filter(|s| !s.is_empty()) else {
        eprintln!("Usage: kikko-vm-sidecar <vm-id|app-key>");
        return 2;
    };
    if !valid_instance_name(target) {
        eprintln!("kikko-vm-sidecar: invalid target name '{}'", target);
        return 2;
    }
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("kikko-vm-sidecar: {}", e);
            return 1;
        }
    };

    let app_path = PathBuf::from(format!("{}/app-vms/{}.json", ETC_KIKKO_DIR, target));
    let sb_path = PathBuf::from(format!("{}/vms/{}.json", ETC_KIKKO_DIR, target));
    let (is_app, vm) = if app_path.exists() {
        match load_app_manifest(target) {
            Ok(v) => (true, v),
            Err(e) => {
                eprintln!("kikko-vm-sidecar: {}", e);
                return 1;
            }
        }
    } else if sb_path.exists() {
        match load_sandbox_manifest(target) {
            Ok(v) => (false, v),
            Err(e) => {
                eprintln!("kikko-vm-sidecar: {}", e);
                return 1;
            }
        }
    } else {
        eprintln!("kikko-vm-sidecar: no VM manifest found for '{}'", target);
        return 1;
    };

    let is_ch = is_app && vm.hypervisor == "cloud-hypervisor";
    let app_run_dir = PathBuf::from(format!("/run/kikko-app-{}", target));
    if is_ch {
        let _ = sys::wait_path_inotify(&app_run_dir, WaitPathKind::Directory, 5000, None);
        if !app_run_dir.is_dir() {
            eprintln!("kikko-vm-sidecar: Cloud-Hypervisor runtime dir {} not ready.", app_run_dir.display());
            return 1;
        }
    }

    let xdg = std::env::var("XDG_RUNTIME_DIR").unwrap_or_default();
    let wl_disp = std::env::var("WAYLAND_DISPLAY").unwrap_or_default();
    let gate_bin = bin_of(&rt, "kikkoVsockGate", "").to_string();
    let vm_cli = bin_of(&rt, "kikkoVmCli", "kikko-vm-cli").to_string();
    let relay_bin = bin_of(&rt, "kikkoWaylandRelay", "").to_string();
    let fido2_bin = bin_of(&rt, "kikkoFido2Broker", "").to_string();
    let waypipe_bin = bin_of(&rt, "waypipe", "waypipe").to_string();

    let mut child_pids: Vec<i32> = Vec::new();
    let mut cleanup_socks: Vec<String> = Vec::new();

    let ch_peer_uid = if is_ch && rt.isolate_vm_uids {
        match vm.vm_uid {
            Some(uid) => Some(uid),
            None => {
                eprintln!("kikko-vm-sidecar: isolateVmUids enabled but '{}' lacks vmUid; refusing fail-open.", target);
                return 1;
            }
        }
    } else {
        None
    };

    // Audio child
    if vm.audio_enable && !xdg.is_empty() {
        if let Some(aport) = vm.audio_port {
            if let Some(pt) = resolve_pulse_target("kikko-vm-sidecar", target, vm.audio_mic, &xdg) {
                if is_ch {
                    let ch_sock = format!("/run/kikko-app-{}/vsock.sock_{}", target, aport);
                    let _ = fs::remove_file(&ch_sock);
                    let mut argv = vec![
                        vm_cli.clone(),
                        "--mode=unix-bridge".into(),
                        "--listen".into(),
                        ch_sock.clone(),
                        "--mode".into(),
                        "0660".into(),
                    ];
                    if let Some(uid) = ch_peer_uid {
                        argv.extend(["--peer-uid".into(), uid.to_string()]);
                    }
                    argv.extend(["--unix".into(), pt]);
                    let opts = SpawnOpts { setsid: false, null_stdio: true, umask: Some(0o007), ..SpawnOpts::default() };
                    if let Some(pid) = spawn_detached(&vm_cli, &argv, &opts) {
                        child_pids.push(pid);
                        cleanup_socks.push(ch_sock);
                    }
                } else if !gate_bin.is_empty() {
                    let argv = vec![
                        gate_bin.clone(),
                        "--listen".into(),
                        aport.to_string(),
                        vm.guest_cid.to_string(),
                        "--unix".into(),
                        pt,
                    ];
                    let opts = SpawnOpts { setsid: false, null_stdio: true, ..SpawnOpts::default() };
                    if let Some(pid) = spawn_detached(&gate_bin, &argv, &opts) {
                        child_pids.push(pid);
                    }
                }
            }
        }
    }

    // FIDO2 child
    if vm.fido2_enable && !fido2_bin.is_empty() {
        if let Some(fport) = vm.fido2_port {
            let base_env = vec![
                ("KIKKO_VM_LABEL".into(), Some(target.to_string())),
                ("KIKKO_FIDO2_CONFIRM".into(), Some(if vm.fido2_confirm { "1".into() } else { "0".into() })),
                ("KIKKO_FUZZEL_BIN".into(), Some(bin_of(&rt, "fuzzel", "fuzzel").to_string())),
                ("KIKKO_NOTIFY_BIN".into(), Some(bin_of(&rt, "notifySend", "notify-send").to_string())),
            ];
            if is_ch {
                let ch_sock = format!("/run/kikko-app-{}/vsock.sock_{}", target, fport);
                let _ = fs::remove_file(&ch_sock);
                let mut argv = vec![
                    vm_cli.clone(),
                    "--mode=unix-bridge".into(),
                    "--listen".into(),
                    ch_sock.clone(),
                    "--mode".into(),
                    "0660".into(),
                ];
                if let Some(uid) = ch_peer_uid {
                    argv.extend(["--peer-uid".into(), uid.to_string()]);
                }
                argv.extend(["--exec".into(), fido2_bin]);
                let mut env = base_env;
                env.push(("KIKKO_ALLOW_UNIX_PEER".into(), Some("1".into())));
                let opts = SpawnOpts { setsid: false, null_stdio: true, umask: Some(0o007), env, ..SpawnOpts::default() };
                if let Some(pid) = spawn_detached(&vm_cli, &argv, &opts) {
                    child_pids.push(pid);
                    cleanup_socks.push(ch_sock);
                }
            } else if !gate_bin.is_empty() {
                let argv = vec![
                    gate_bin.clone(),
                    "--listen".into(),
                    fport.to_string(),
                    vm.guest_cid.to_string(),
                    "--exec".into(),
                    fido2_bin,
                ];
                let mut env = base_env;
                env.push(("KIKKO_EXPECTED_CID".into(), Some(vm.guest_cid.to_string())));
                let opts = SpawnOpts { setsid: false, null_stdio: true, env, ..SpawnOpts::default() };
                if let Some(pid) = spawn_detached(&gate_bin, &argv, &opts) {
                    child_pids.push(pid);
                }
            }
        }
    }

    // Opt-in localhost Dev-Preview AF_VSOCK -> Host 127.0.0.1:<port> proxy child
    if !vm.dev_preview_ports.is_empty() {
        let dp_argv = vec![
            vm_cli.clone(),
            "--mode=dev-preview-proxy".into(),
            target.to_string(),
        ];
        let opts = SpawnOpts { setsid: false, null_stdio: true, umask: Some(0o007), ..SpawnOpts::default() };
        if let Some(pid) = spawn_detached(&vm_cli, &dp_argv, &opts) {
            child_pids.push(pid);
            if is_ch {
                let dport = vm.dev_preview_port.unwrap_or(9200);
                cleanup_socks.push(format!("/run/kikko-app-{}/vsock.sock_{}", target, dport));
            }
        }
    }

    // App VM primary Wayland relay / Waypipe process
    let mut primary: Option<(String, Vec<String>, Vec<(String, Option<String>)>)> = None;
    let upstream = format!("{}/{}", xdg, wl_disp);
    if is_app && !xdg.is_empty() && !wl_disp.is_empty() && socket_exists(Path::new(&upstream)) {
        if vm.gui_accel == "crosvm-gpu" {
            if relay_bin.is_empty() || !Path::new(&relay_bin).exists() {
                eprintln!("kikko-vm-sidecar: crosvm-gpu requires kikko-wayland-relay (refusing fallback).");
                supervise_helpers_teardown(&child_pids);
                for s in &cleanup_socks { let _ = fs::remove_file(s); }
                return 1;
            }
            let host_sock = format!("/run/kikko-host-app-{}/host-wayland.sock", target);
            let mut rargv = vec![
                relay_bin.clone(),
                "--secctx".into(),
                format!("kikko:kikko.{}:{}", target, target),
            ];
            if rt.isolate_vm_uids {
                let Some(uid) = vm.vm_uid else {
                    eprintln!("kikko-vm-sidecar: isolateVmUids enabled but '{}' lacks vmUid; refusing fail-open relay.", target);
                    supervise_helpers_teardown(&child_pids);
                    for s in &cleanup_socks { let _ = fs::remove_file(s); }
                    return 1;
                };
                rargv.extend(["--peer-uid".into(), uid.to_string()]);
            }
            if vm.clipboard_mode == "explicit" {
                rargv.push("--no-clipboard".into());
            }
            rargv.push(host_sock);
            rargv.push(upstream);
            primary = Some((relay_bin, rargv, Vec::new()));
        } else {
            let mut wp_wl_display = wl_disp.clone();
            let mut wp_extra: Vec<String> = Vec::new();
            if vm.clipboard_mode == "explicit" {
                if relay_bin.is_empty() || !Path::new(&relay_bin).exists() {
                    eprintln!("kikko-vm-sidecar: explicit clipboard isolation requires kikko-wayland-relay (refusing fail-open).");
                    supervise_helpers_teardown(&child_pids);
                    for s in &cleanup_socks { let _ = fs::remove_file(s); }
                    return 1;
                }
                let cname = format!(".kikko-clip-proxy-{}.sock", target);
                let csock = format!("{}/{}", xdg, cname);
                let _ = fs::remove_file(&csock);
                let rargv = vec![
                    relay_bin.clone(),
                    "--mode".into(),
                    "0600".into(),
                    "--secctx".into(),
                    format!("kikko:kikko.{}:{}", target, target),
                    "--no-clipboard".into(),
                    csock.clone(),
                    upstream,
                ];
                let opts = SpawnOpts { setsid: false, null_stdio: true, ..SpawnOpts::default() };
                let Some(rpid) = spawn_detached(&relay_bin, &rargv, &opts) else {
                    supervise_helpers_teardown(&child_pids);
                    for s in &cleanup_socks { let _ = fs::remove_file(s); }
                    return 1;
                };
                child_pids.push(rpid);
                cleanup_socks.push(csock.clone());
                if !sys::wait_path_inotify(Path::new(&csock), WaitPathKind::Socket, 3000, None) {
                    supervise_helpers_teardown(&child_pids);
                    for s in &cleanup_socks { let _ = fs::remove_file(s); }
                    return 1;
                }
                wp_wl_display = cname;
            } else {
                wp_extra.extend(["--secctx".into(), format!("kikko.{}", target)]);
            }

            if is_ch {
                let ch_wsock = format!("/run/kikko-app-{}/vsock.sock_{}", target, vm.vsock_port);
                let _ = fs::remove_file(&ch_wsock);
                cleanup_socks.push(ch_wsock.clone());
                let mut wargv = vec![
                    waypipe_bin.clone(),
                    "-s".into(),
                    ch_wsock,
                    "--title-prefix".into(),
                    format!("[{}] ", target),
                ];
                wargv.extend(wp_extra);
                wargv.push("client".into());
                primary = Some((waypipe_bin, wargv, vec![("WAYLAND_DISPLAY".into(), Some(wp_wl_display))]));
            } else if !gate_bin.is_empty() {
                let wp_uds = format!("{}/.kikko-waypipe-{}.sock", xdg, target);
                let _ = fs::remove_file(&wp_uds);
                cleanup_socks.push(wp_uds.clone());
                // Start `waypipe client` FIRST and await its bound UDS before starting
                // `kikko-vsock-gate`, eliminating the App VM boot connection race.
                let mut wargv = vec![
                    waypipe_bin.clone(),
                    "-s".into(),
                    wp_uds.clone(),
                    "--title-prefix".into(),
                    format!("[{}] ", target),
                ];
                wargv.extend(wp_extra);
                wargv.push("client".into());
                let wopts = SpawnOpts {
                    setsid: false,
                    null_stdio: true,
                    env: vec![("WAYLAND_DISPLAY".into(), Some(wp_wl_display))],
                    ..SpawnOpts::default()
                };
                let Some(wpid) = spawn_detached(&waypipe_bin, &wargv, &wopts) else {
                    supervise_helpers_teardown(&child_pids);
                    for s in &cleanup_socks { let _ = fs::remove_file(s); }
                    return 1;
                };
                child_pids.push(wpid);
                if !sys::wait_path_inotify(Path::new(&wp_uds), WaitPathKind::Socket, 5000, None) {
                    eprintln!("kikko-vm-sidecar: timed out waiting for waypipe UDS {}", wp_uds);
                    supervise_helpers_teardown(&child_pids);
                    for s in &cleanup_socks { let _ = fs::remove_file(s); }
                    return 1;
                }
                let gargv = vec![
                    gate_bin.clone(),
                    "--listen".into(),
                    vm.vsock_port.to_string(),
                    vm.guest_cid.to_string(),
                    "--unix".into(),
                    wp_uds,
                ];
                primary = Some((gate_bin, gargv, Vec::new()));
            }
        }
    }

    let rc = if let Some((pbin, pargv, penv)) = primary {
        let env_opt = if penv.is_empty() { None } else { Some(penv.as_slice()) };
        supervise_group(&pbin, &pargv, &child_pids, env_opt)
    } else if !child_pids.is_empty() {
        supervise_until_signal(&child_pids)
    } else {
        0
    };

    for s in &cleanup_socks {
        let _ = fs::remove_file(s);
    }
    rc
}

pub fn run_tools_self_test() -> Result<(), String> {
    let mut amap = BTreeMap::new();
    amap.insert("firefox".into(), "app-firefox".into());
    amap.insert("app-firefox".into(), "app-firefox".into());
    if resolve_app_key_pure(&amap, "firefox").as_deref() != Some("app-firefox")
        || resolve_app_key_pure(&amap, "app-firefox").as_deref() != Some("app-firefox")
        || resolve_app_key_pure(&amap, "unknown").is_some()
    {
        return Err("resolve_app_key_pure failed".into());
    }
    let frame = encode_launch_frame(&["https://nixos.org".into(), "--new-tab".into()]);
    if frame != b"LAUNCH\nhttps://nixos.org\0--new-tab\0" {
        return Err("encode_launch_frame mismatch".into());
    }
    if !cmdline_matches_token(&["/nix/store/x/bin/kikko-wayland-relay".into(), "--no-clipboard".into()], "kikko-wayland-relay") {
        return Err("cmdline_matches_token failed".into());
    }
    // Fail-closed playback-only PipeWire guard: must return None when kikko-vm-playback is absent even if native exists
    let tmp = PathBuf::from(format!("/tmp/kikko-pw-test-{}", unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(tmp.join("pulse")).map_err(|e| e.to_string())?;
    let native_sock = tmp.join("pulse/native");
    let _lfd = sys::bind_unix_listener(&native_sock.to_string_lossy(), 0o600, 4).map_err(|e| format!("bind: {}", e))?;
    let denied = resolve_pulse_target("self-test", "vm1", false, &tmp.to_string_lossy());
    let allowed_mic = resolve_pulse_target("self-test", "vm1", true, &tmp.to_string_lossy());
    drop(_lfd);
    let _ = fs::remove_dir_all(&tmp);
    if denied.is_some() || allowed_mic.is_none() {
        return Err("resolve_pulse_target fail-closed guard broken".into());
    }
    // Pure-Rust `.git/HEAD` inspection (zero Host `git` subprocess, zero symlink escape)
    let gtmp = PathBuf::from(format!("/tmp/kikko-githead-test-{}", unsafe { sys::getpid() }));
    let decoy = PathBuf::from(format!("/tmp/kikko-githead-decoy-{}", unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&gtmp);
    let _ = fs::remove_dir_all(&decoy);
    fs::create_dir_all(decoy.join(".git")).map_err(|e| e.to_string())?;
    fs::write(decoy.join(".git/HEAD"), b"ref: refs/heads/host-secret\n").map_err(|e| e.to_string())?;
    fs::create_dir_all(gtmp.join("app/.git")).map_err(|e| e.to_string())?;
    fs::write(gtmp.join("app/.git/HEAD"), b"ref: refs/heads/feat/wave5i\n").map_err(|e| e.to_string())?;
    fs::create_dir_all(gtmp.join("det/.git")).map_err(|e| e.to_string())?;
    fs::write(gtmp.join("det/.git/HEAD"), b"0123456789abcdef0123456789abcdef01234567\n").map_err(|e| e.to_string())?;
    // Symlink escape attempts: symlinked repo dir + symlinked intermediate `gitdir:` hop
    let _ = std::os::unix::fs::symlink(&decoy, gtmp.join("evil-dir"));
    fs::create_dir_all(gtmp.join("evil-wt")).map_err(|e| e.to_string())?;
    let _ = std::os::unix::fs::symlink(decoy.join(".git"), gtmp.join("evil-wt/link"));
    fs::write(gtmp.join("evil-wt/.git"), b"gitdir: link\n").map_err(|e| e.to_string())?;
    let repos = list_workspace_git_repos(&gtmp);
    let _ = fs::remove_dir_all(&gtmp);
    let _ = fs::remove_dir_all(&decoy);
    if repos != vec![("app".into(), "feat/wave5i".into()), ("det".into(), "0123456".into())] {
        return Err(format!("list_workspace_git_repos mismatch: {:?}", repos));
    }
    Ok(())
}
