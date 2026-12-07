//! Kikko Workstation Control Center (`kikko-ctl`), `ai-vm-ctl`, `resolve-vm`,
//! App/Sandbox/Windows checkpoints & rollbacks, root snapshots, `subvol`, `wifi`,
//! status dashboard, and interactive monochrome `fzf` TUI.

use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EEXIST, EINVAL, ENOTTY, EOPNOTSUPP, SIGHUP, SIGINT, SIGQUIT, SIGTERM,
    STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO,
};

use crate::airlock::{
    handle_airlock, handle_lan, handle_tmp, handle_wg, print_lan_status, print_ssh_status,
    print_tmp_status, reexec_as_root,
};
use crate::config::{
    CtlConfig, MAX_CTL_BYTES, app_vm_pending_update, batch_unit_states, bin_of, duration_to_ms,
    format_seconds_human, is_executable_file, parse_app_conf_hypervisor, priv_bin_of,
    rollback_state_allowed, run_capture, run_capture_stdout_tty, run_interactive,
    split_parent_and_leaf, unit_state, valid_snap_label, vm_pending_update,
};
use crate::storage_ops::{
    SnapshotBackend, bch_subvol_create, bch_subvol_destroy, bch_subvol_rollback,
    build_lvm_thin_snap_create_args, build_lvm_thin_snap_remove_args, ch_live_bch_snapshot,
    fsync_dir_path, guest_vsock_sync, open_verified_ctrl_sock_dir, qmp_live_bch_snapshot,
    read_secret_line,
};

fn zeroize_string(s: &mut String) {
    // SAFETY: writing zero bytes preserves valid UTF-8 (all NULs) before clearing length.
    let bytes = unsafe { s.as_bytes_mut() };
    for b in bytes.iter_mut() {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    s.clear();
}

// =============================================================================
// Pre-Config Help Banner
// =============================================================================

pub fn print_mode_help(mode: &str) {
    match mode {
        "ssh" | "sftp" => {
            println!("Usage: kikko-{} {{status|up|window [dur]|down|toggle|reload}} [--ttl <dur>]", mode);
        }
        "lan" => {
            println!("Usage: kikko-lan {{status|up [target] [--ttl dur]|window [target] [dur]|down [all|target]|toggle [target]}}");
        }
        "tmp" => {
            println!("Usage: kikko-tmp {{status|up [--ttl dur]|window [dur]|down|toggle}}");
        }
        "wg" | "wg-up" | "wg-down" => {
            println!("Usage: kikko-ctl wg {{status|up [listen_addr]|down}}");
        }
        "ai-vm-ctl" => {
            println!("Usage: ai-vm-ctl {{list|start|stop|restart|restart-updated|status|logs|checkpoint|rollback|checkpoint-rm|checkpoints}} [vm|all] [label]");
        }
        _ => {
            println!("Usage: kikko-ctl [command]");
            println!("  (no args)              Interactive monochrome fzf TUI (or dashboard if non-TTY)");
            println!("  status | --dashboard   Print Host airlock, VM, App VM & snapshot status");
            println!("  ssh | sftp <args...>   Control SSH/SFTP airlock");
            println!("  lan <args...>          Control LAN app port airlock (localsend, syncthing, tcp/<p>)");
            println!("  tmp <args...>          Control /tmp noexec <-> exec timed airlock");
            println!("  wg <args...>           Control WireGuard server routing & dnscrypt-proxy");
            println!("  wifi <args...>         Manage Host Wi-Fi (wpa_cli / impala+iwctl / nmtui+nmcli)");
            println!("  vm <args...>           Manage Sandbox Guest VMs (list/shell/gui/start/stop/checkpoint/rollback)");
            println!("  app <args...>          Manage Isolated App VMs (list/launch/stop/checkpoint/rollback)");
            println!("  snapshot <args...>     Manage root snapshots (list/create/delete — Btrfs/bcachefs/ZFS/LVM-thin)");
            println!("  lvm-snapshot <lv> [l]  Create LVM dm-thin snapshot (root/nix/var/ai-vms/home)");
            println!("  subvol <args...>       Low-level Btrfs/bcachefs/reflink subvolume helper");
            println!("  win-checkpoint [n] [l] Create Windows KVM checkpoint snapshot");
            println!("  resolve-vm [raw] [nth] Resolve fuzzy VM identifier");
            println!("  doctor | docs          Run kikko-doctor or offline kikko-docs handbook");
        }
    }
}

// =============================================================================
// Fuzzy VM Resolver (`resolve-vm`)
// =============================================================================

fn fzf_pick_vm(cfg: &CtlConfig, candidates: &[String], prompt: &str) -> Option<String> {
    let units: Vec<String> = candidates.iter().map(|id| format!("ai-vm@{}.service", id)).collect();
    let states = batch_unit_states(cfg, &units);
    let mut rows = String::new();
    for id in candidates {
        let st = if states.get(&format!("ai-vm@{}.service", id)).map(String::as_str) == Some("active") {
            "ACTIVE"
        } else {
            "inactive"
        };
        rows.push_str(&format!("{}\t{:<18} {}\n", id, id, st));
    }
    let fzf = bin_of(cfg, "fzf", "fzf");
    let argv = vec![
        fzf,
        "--delimiter=\t".into(),
        "--with-nth=2".into(),
        format!("--prompt={}", prompt),
        "--height=40%".into(),
        "--reverse".into(),
        "--color=bw".into(),
    ];
    let (rc, out) = run_capture_stdout_tty(&argv, Some(rows.as_bytes()))?;
    if rc != 0 {
        return None;
    }
    let chosen = out.trim().split('\t').next().unwrap_or("");
    if chosen.is_empty() { None } else { Some(chosen.to_string()) }
}

pub fn resolve_vm_id_pure(
    vm_ids: &[String],
    active_ids: &[String],
    default_vm_id: &str,
    raw: &str,
    nth: &str,
) -> Result<Result<String, Vec<String>>, String> {
    if !nth.is_empty() {
        if !nth.bytes().all(|b| b.is_ascii_digit()) {
            return Err(format!("Error: No VM at position #{} ({} configured: {}).", nth, vm_ids.len(), vm_ids.join(", ")));
        }
        let n = nth.parse::<usize>().unwrap_or(0);
        if n >= 1 && n <= vm_ids.len() {
            return Ok(Ok(vm_ids[n - 1].clone()));
        }
        return Err(format!("Error: No VM at position #{} ({} configured: {}).", nth, vm_ids.len(), vm_ids.join(", ")));
    }
    if vm_ids.is_empty() {
        return Err("Error: No Sandbox VMs are configured on this Host.".into());
    }
    if raw.is_empty() {
        if vm_ids.len() == 1 {
            return Ok(Ok(vm_ids[0].clone()));
        }
        if active_ids.len() == 1 {
            return Ok(Ok(active_ids[0].clone()));
        }
        return Ok(Err(vm_ids.to_vec())); // Caller opens fzf if TTY else default_vm_id
    }
    if vm_ids.iter().any(|v| v == raw) {
        return Ok(Ok(raw.to_string()));
    }
    // 3. Dotted namespace match (`<raw>.`)
    let ns_prefix = format!("{}.", raw);
    let ns_matches: Vec<String> = vm_ids.iter().filter(|v| v.starts_with(&ns_prefix)).cloned().collect();
    if ns_matches.len() == 1 {
        return Ok(Ok(ns_matches[0].clone()));
    } else if ns_matches.len() > 1 {
        let act: Vec<String> = ns_matches.iter().filter(|v| active_ids.contains(v)).cloned().collect();
        if act.len() == 1 {
            return Ok(Ok(act[0].clone()));
        }
        return Ok(Err(ns_matches));
    }
    // 4. Exact leaf match
    let leaf = raw.strip_prefix('.').unwrap_or(raw);
    if !leaf.is_empty() {
        let suffix = format!(".{}", leaf);
        let leaf_matches: Vec<String> = vm_ids.iter().filter(|v| v.ends_with(&suffix)).cloned().collect();
        if leaf_matches.len() == 1 {
            return Ok(Ok(leaf_matches[0].clone()));
        }
    }
    // 5. Full-name prefix match
    let pref_matches: Vec<String> = vm_ids.iter().filter(|v| v.starts_with(raw)).cloned().collect();
    if pref_matches.len() == 1 {
        return Ok(Ok(pref_matches[0].clone()));
    }
    // 6. Segment-by-segment prefix match (`s.b` -> `sandbox.bravo`) or substring `.<leaf>`
    if raw.contains('.') && !raw.starts_with('.') {
        let segs: Vec<&str> = raw.split('.').collect();
        let seg_matches: Vec<String> = vm_ids
            .iter()
            .filter(|v| {
                let vsegs: Vec<&str> = v.split('.').collect();
                vsegs.len() == segs.len()
                    && segs.iter().zip(vsegs.iter()).all(|(a, b)| b.starts_with(a))
            })
            .cloned()
            .collect();
        if seg_matches.len() == 1 {
            return Ok(Ok(seg_matches[0].clone()));
        } else if seg_matches.len() > 1 {
            return Err(format!("Error: Ambiguous VM '{}' matches: {}", raw, seg_matches.join(", ")));
        }
    } else if !leaf.is_empty() {
        let needle = format!(".{}", leaf);
        let sub_matches: Vec<String> = vm_ids.iter().filter(|v| v.contains(&needle)).cloned().collect();
        if sub_matches.len() == 1 {
            return Ok(Ok(sub_matches[0].clone()));
        }
    }
    // 7. Ambiguous prefix
    if pref_matches.len() > 1 {
        return Err(format!("Error: Ambiguous VM prefix '{}' matches: {}", raw, pref_matches.join(", ")));
    }
    let _ = default_vm_id;
    Err(format!("Error: Unknown VM '{}'. Configured VMs: {}", raw, vm_ids.join(", ")))
}

fn resolve_vm_id(cfg: &CtlConfig, raw: &str, nth: &str) -> Result<String, Option<String>> {
    let vm_ids = cfg.vm_ids();
    let units: Vec<String> = vm_ids.iter().map(|id| format!("ai-vm@{}.service", id)).collect();
    let states = batch_unit_states(cfg, &units);
    let active: Vec<String> = vm_ids
        .iter()
        .filter(|id| states.get(&format!("ai-vm@{}.service", id)).map(String::as_str) == Some("active"))
        .cloned()
        .collect();
    match resolve_vm_id_pure(&vm_ids, &active, &cfg.default_vm_id, raw, nth) {
        Ok(Ok(id)) => Ok(id),
        Ok(Err(cands)) => {
            if sys::is_tty(STDIN_FILENO) && sys::is_tty(STDERR_FILENO) {
                let prompt = if raw.is_empty() {
                    "SELECT VM // ".to_string()
                } else {
                    format!("SELECT {}.* // ", raw)
                };
                match fzf_pick_vm(cfg, &cands, &prompt) {
                    Some(chosen) => Ok(chosen),
                    None => Err(None), // Silent cancel
                }
            } else if raw.is_empty() {
                Ok(cfg.default_vm_id.clone())
            } else {
                Ok(cands[0].clone())
            }
        }
        Err(msg) => Err(Some(msg)),
    }
}

pub fn handle_resolve_vm(cfg: &CtlConfig, args: &[String]) -> i32 {
    let raw = args.first().map(String::as_str).unwrap_or("");
    let nth = args.get(1).map(String::as_str).unwrap_or("");
    match resolve_vm_id(cfg, raw, nth) {
        Ok(id) => {
            println!("{}", id);
            0
        }
        Err(Some(msg)) => {
            eprintln!("{}", msg);
            1
        }
        Err(None) => 1,
    }
}

// =============================================================================
// Shared Checkpoint Helpers
// =============================================================================

fn ensure_ckpt_root(cfg: &CtlConfig) -> Result<PathBuf, String> {
    let ckpt_root = PathBuf::from(format!("{}/.checkpoints", cfg.vm_base_state_dir));
    if let Ok(m) = fs::symlink_metadata(&ckpt_root) {
        if !m.is_dir() || m.uid() != 0 {
            return Err(format!("refusing untrusted checkpoint root {}", ckpt_root.display()));
        }
    }
    let install_bin = bin_of(cfg, "install", "install");
    let (mode, group) = if cfg.isolate_vm_uids { ("0700", "root") } else { ("0750", "kvm") };
    let ok = run_capture(
        &[
            install_bin,
            "-d".into(),
            "-m".into(),
            mode.into(),
            "-o".into(),
            "root".into(),
            "-g".into(),
            group.into(),
            ckpt_root.to_string_lossy().to_string(),
        ],
        None,
        None,
    )
    .map(|o| o.exit_code == 0)
    .unwrap_or(false);
    if !ok {
        return Err(format!("failed to prepare checkpoint directory {}", ckpt_root.display()));
    }
    Ok(ckpt_root)
}

fn wait_for_socket(sock: &Path, attempts: usize, sleep_ms: u64) -> bool {
    let timeout_ms = (attempts as u64)
        .saturating_mul(sleep_ms)
        .min(i32::MAX as u64) as i32;
    sys::wait_path_inotify(sock, sys::WaitPathKind::Socket, timeout_ms, None)
}

fn read_manifest_vsock_sync_target(manifest_path: &Path) -> Option<(u32, u32)> {
    let text = sys::read_root_file_string(manifest_path, MAX_CTL_BYTES, false)?;
    let val = kikko_json::parse(&text).ok()?;
    let cid = val.get_u64("guestCid").and_then(|v| u32::try_from(v).ok())?;
    let port = val.get_u64("clipPort").and_then(|v| u32::try_from(v).ok())?;
    Some((cid, port))
}

// =============================================================================
// Sandbox VM Management (`ai-vm-ctl` & `kikko-ctl vm`)
// =============================================================================

pub fn handle_ai_vm_ctl(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("list");
    let sc = bin_of(cfg, "systemctl", "systemctl");
    let backend = SnapshotBackend::from_str(&cfg.storage.checkpoint_backend);

    match sub {
        "-h" | "--help" | "help" => {
            print_mode_help("ai-vm-ctl");
            0
        }
        "list" => {
            println!("{:<18} {:<10} {:<16} {:<18} {}", "VM", "STATE", "ROLE", "PROFILE_KEY", "DESCRIPTION");
            println!("{:<18} {:<10} {:<16} {:<18} {}", "--", "-----", "----", "-----------", "-----------");
            let units: Vec<String> = cfg.vms.iter().map(|v| format!("ai-vm@{}.service", v.id)).collect();
            let states = batch_unit_states(cfg, &units);
            let mut any_pending = false;
            for v in &cfg.vms {
                let active = states.get(&format!("ai-vm@{}.service", v.id)).map(String::as_str) == Some("active");
                let st_lbl = if active {
                    if vm_pending_update(&cfg.etc_kikko_dir, &cfg.run_dir, &v.id) {
                        any_pending = true;
                        "ACTIVE*"
                    } else {
                        "ACTIVE"
                    }
                } else {
                    "inactive"
                };
                println!("{:<18} {:<10} {:<16} {:<18} {}", v.id, st_lbl, v.name, v.profile_key, v.description);
            }
            if any_pending {
                println!("\n* Restart pending: declarative profile changed since boot. Run 'ai-vm-ctl restart-updated' to apply.");
            }
            0
        }
        "restart-updated" | "reload-updated" => {
            let units: Vec<String> = cfg.vms.iter().map(|v| format!("ai-vm@{}.service", v.id)).collect();
            let states = batch_unit_states(cfg, &units);
            let mut to_restart: Vec<String> = Vec::new();
            for v in &cfg.vms {
                let u = format!("ai-vm@{}.service", v.id);
                if states.get(&u).map(String::as_str) == Some("active")
                    && vm_pending_update(&cfg.etc_kikko_dir, &cfg.run_dir, &v.id)
                {
                    to_restart.push(u);
                }
            }
            if to_restart.is_empty() {
                println!("All active Sandbox VMs are already running their latest configuration.");
                return 0;
            }
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ai-vm-ctl", &["restart-updated".into()]);
            }
            let mut argv = vec![sc, "restart".into()];
            argv.extend(to_restart);
            run_interactive(&argv)
        }
        "status" => {
            let raw = args.get(1).map(String::as_str).unwrap_or("");
            if raw.is_empty() && cfg.vms.len() > 1 && !sys::is_tty(STDIN_FILENO) {
                eprintln!("ai-vm-ctl status: specify a VM ID when multiple VMs are configured.");
                return 1;
            }
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            run_interactive(&[sc, "status".into(), format!("ai-vm@{}.service", id)])
        }
        "logs" => {
            let raw = args.get(1).map(String::as_str).unwrap_or("");
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            let jctl = bin_of(cfg, "journalctl", "journalctl");
            run_interactive(&[jctl, "-u".into(), format!("ai-vm@{}.service", id), "-f".into()])
        }
        "start" | "stop" | "restart" => {
            let raw = args.get(1).map(String::as_str).unwrap_or("");
            if raw == "all" {
                let mut rc = 0;
                for v in &cfg.vms {
                    let unit = format!("ai-vm@{}.service", v.id);
                    let r = if sys::current_euid() == 0 {
                        run_interactive(&[sc.clone(), sub.into(), unit])
                    } else {
                        run_interactive(&[priv_bin_of(cfg), sc.clone(), sub.into(), unit])
                    };
                    if r != 0 {
                        rc = r;
                    }
                }
                return rc;
            }
            if raw.is_empty() && cfg.vms.len() > 1 && !sys::is_tty(STDIN_FILENO) {
                eprintln!("ai-vm-ctl {}: specify a VM ID or 'all'.", sub);
                return 1;
            }
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            let unit = format!("ai-vm@{}.service", id);
            if sys::current_euid() != 0 {
                return run_interactive(&[priv_bin_of(cfg), sc, sub.into(), unit]);
            }
            run_interactive(&[sc, sub.into(), unit])
        }
        "checkpoint" => {
            let raw = args.get(1).map(String::as_str).unwrap_or("");
            let label = args.get(2).map(String::as_str).unwrap_or("activated");
            if raw.is_empty() && cfg.vms.len() > 1 && !sys::is_tty(STDIN_FILENO) {
                eprintln!("ai-vm-ctl checkpoint: specify a VM ID.");
                return 1;
            }
            if !valid_snap_label(label) {
                eprintln!("ai-vm-ctl checkpoint: invalid label '{}'", label);
                return 2;
            }
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ai-vm-ctl", &["checkpoint".into(), id, label.into()]);
            }
            let src = PathBuf::from(format!("{}/{}", cfg.vm_base_state_dir, id));
            if !fs::symlink_metadata(&src).map(|m| m.is_dir()).unwrap_or(false) {
                eprintln!("ai-vm-ctl checkpoint: VM state directory {} missing or invalid.", src.display());
                return 1;
            }
            let ckpt_root = match ensure_ckpt_root(cfg) {
                Ok(p) => p,
                Err(e) => { eprintln!("ai-vm-ctl checkpoint: {}", e); return 1; }
            };
            let ckpt_leaf = format!("{}--{}", id, label);
            let dst = ckpt_root.join(&ckpt_leaf);
            if fs::symlink_metadata(&dst).is_ok() {
                eprintln!("ai-vm-ctl checkpoint: checkpoint {} already exists.", dst.display());
                return 1;
            }
            let st = unit_state(cfg, &format!("ai-vm@{}.service", id));
            let mode = if cfg.isolate_vm_uids { 0o700 } else { 0o750 };
            if st == "active" {
                let qmp = PathBuf::from(format!("{}/ai-vm-{}/qmp.sock", cfg.run_dir, id));
                if !wait_for_socket(&qmp, 40, 50) {
                    eprintln!("ai-vm-ctl checkpoint: QMP socket {} unavailable.", qmp.display());
                    return 1;
                }
                let vm_manifest = PathBuf::from(format!("{}/vms/{}.json", cfg.etc_kikko_dir, id));
                if let Some((cid, clip_port)) = read_manifest_vsock_sync_target(&vm_manifest) {
                    let _ = guest_vsock_sync(cid, clip_port, None, 2500);
                }
                match qmp_live_bch_snapshot(
                    &qmp.to_string_lossy(),
                    &ckpt_root.to_string_lossy(),
                    &ckpt_leaf,
                    &src.to_string_lossy(),
                    mode,
                    false,
                    true,
                    backend,
                    false,
                ) {
                    Ok(res) => {
                        println!(
                            "[KIKKO VM CHECKPOINT] Created live CoW checkpoint ({}, QMP pause {:.2} ms): {}",
                            backend.as_str(),
                            res.pause_ms,
                            dst.display()
                        );
                        0
                    }
                    Err(e) => {
                        eprintln!("ai-vm-ctl checkpoint: {}", e.message);
                        1
                    }
                }
            } else if rollback_state_allowed(&st) {
                match bch_subvol_create(
                    &ckpt_root.to_string_lossy(),
                    &ckpt_leaf,
                    Some(&src.to_string_lossy()),
                    mode,
                    false,
                    true,
                    backend,
                ) {
                    Ok(()) => {
                        println!(
                            "[KIKKO VM CHECKPOINT] Created cold checkpoint ({}): {}",
                            backend.as_str(),
                            dst.display()
                        );
                        0
                    }
                    Err(e) => {
                        eprintln!("ai-vm-ctl checkpoint: {}", e.message);
                        1
                    }
                }
            } else {
                eprintln!("ai-vm-ctl checkpoint: refusing checkpoint while VM is in state '{}'.", st);
                1
            }
        }
        "rollback" => {
            let (Some(raw), Some(label)) = (args.get(1), args.get(2)) else {
                eprintln!("Usage: ai-vm-ctl rollback <vm> <label>");
                return 2;
            };
            if raw.is_empty() || !valid_snap_label(label) {
                eprintln!("ai-vm-ctl rollback: invalid VM or label.");
                return 2;
            }
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ai-vm-ctl", &["rollback".into(), id, label.clone()]);
            }
            let st = unit_state(cfg, &format!("ai-vm@{}.service", id));
            if !rollback_state_allowed(&st) {
                eprintln!("ai-vm-ctl rollback: stop VM '{}' first (current state: {}).", id, st);
                return 1;
            }
            let ckpt_root = PathBuf::from(format!("{}/.checkpoints", cfg.vm_base_state_dir));
            let ckpt_leaf = format!("{}--{}", id, label);
            let ckpt_path = ckpt_root.join(&ckpt_leaf);
            if !fs::symlink_metadata(&ckpt_path).map(|m| m.is_dir()).unwrap_or(false) {
                eprintln!("ai-vm-ctl rollback: checkpoint {} not found.", ckpt_path.display());
                return 1;
            }
            let mode = if cfg.isolate_vm_uids { 0o700 } else { 0o750 };
            match bch_subvol_rollback(
                &cfg.vm_base_state_dir,
                &ckpt_root.to_string_lossy(),
                &id,
                &ckpt_leaf,
                mode,
                true,
                backend,
            ) {
                Ok(warn) => {
                    println!(
                        "[KIKKO VM ROLLBACK] Restored VM '{}' from checkpoint ({}): {}",
                        id,
                        backend.as_str(),
                        ckpt_path.display()
                    );
                    if let Some(w) = warn {
                        eprintln!("Warning: {}", w);
                    }
                    0
                }
                Err(e) => {
                    eprintln!("ai-vm-ctl rollback: {}", e.message);
                    1
                }
            }
        }
        "checkpoint-rm" => {
            let (Some(raw), Some(label)) = (args.get(1), args.get(2)) else {
                eprintln!("Usage: ai-vm-ctl checkpoint-rm <vm> <label>");
                return 2;
            };
            if !valid_snap_label(label) {
                eprintln!("ai-vm-ctl checkpoint-rm: invalid label '{}'", label);
                return 2;
            }
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ai-vm-ctl", &["checkpoint-rm".into(), id, label.clone()]);
            }
            let ckpt_root = format!("{}/.checkpoints", cfg.vm_base_state_dir);
            let ckpt_leaf = format!("{}--{}", id, label);
            match bch_subvol_destroy(&ckpt_root, &ckpt_leaf, true, backend) {
                Ok(()) => {
                    println!("[KIKKO VM CHECKPOINT] Destroyed checkpoint: {}/{}", ckpt_root, ckpt_leaf);
                    0
                }
                Err(e) => {
                    eprintln!("ai-vm-ctl checkpoint-rm: {}", e.message);
                    1
                }
            }
        }
        "checkpoints" => {
            let filter_id = match args.get(1) {
                Some(raw) if !raw.is_empty() => match resolve_vm_id(cfg, raw, "") {
                    Ok(v) => Some(v),
                    Err(Some(m)) => { eprintln!("{}", m); return 1; }
                    Err(None) => return 1,
                },
                _ => None,
            };
            let ckpt_root = format!("{}/.checkpoints", cfg.vm_base_state_dir);
            let perm_denied = matches!(
                fs::read_dir(&ckpt_root),
                Err(ref e) if e.kind() == io::ErrorKind::PermissionDenied
            );
            if (cfg.isolate_vm_uids && sys::current_euid() != 0)
                || (sys::current_euid() != 0 && perm_denied)
            {
                let mut sub_args = vec!["checkpoints".to_string()];
                if let Some(f) = filter_id {
                    sub_args.push(f);
                }
                return reexec_as_root(cfg, "ai-vm-ctl", &sub_args);
            }
            let vm_ids = cfg.vm_ids();
            let mut found = Vec::new();
            if let Ok(rd) = fs::read_dir(&ckpt_root) {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().to_string();
                    if let Some((prefix, _)) = name.split_once("--") {
                        let matched = match &filter_id {
                            Some(fid) => prefix == fid,
                            None => vm_ids.iter().any(|v| v == prefix),
                        };
                        if matched {
                            found.push(format!("{}/{}", ckpt_root, name));
                        }
                    }
                }
            }
            found.sort();
            if found.is_empty() {
                println!("No VM subvolume checkpoints found in {}.", ckpt_root);
            } else {
                for p in found {
                    println!("  {}", p);
                }
            }
            0
        }
        other => {
            eprintln!("ai-vm-ctl: unknown subcommand '{}'", other);
            print_mode_help("ai-vm-ctl");
            2
        }
    }
}

fn handle_vm_sub(cfg: &CtlConfig, args: &[String]) -> i32 {
    let vsub = args.first().map(String::as_str).unwrap_or("list");
    match vsub {
        "list" | "restart-updated" | "reload-updated" | "logs" | "start" | "stop" | "restart"
        | "checkpoint" | "rollback" | "checkpoint-rm" | "checkpoints" => handle_ai_vm_ctl(cfg, args),
        "status" => {
            if args.len() <= 1 {
                handle_ai_vm_ctl(cfg, &["list".into()])
            } else {
                handle_ai_vm_ctl(cfg, args)
            }
        }
        "find" => {
            let vmfind = bin_of(cfg, "vmfind", "vmfind");
            let mut argv = vec![vmfind];
            argv.extend(args[1..].iter().cloned());
            run_interactive(&argv)
        }
        "shell" => {
            let raw = args.get(1).map(String::as_str).unwrap_or("");
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            let vmshell = bin_of(cfg, "vmshell", "vmshell");
            run_interactive(&[vmshell, id, "--auto-start".into(), "-r".into()])
        }
        "gui" => {
            let raw = args.get(1).map(String::as_str).unwrap_or("");
            let id = match resolve_vm_id(cfg, raw, "") {
                Ok(v) => v,
                Err(Some(m)) => { eprintln!("{}", m); return 1; }
                Err(None) => return 1,
            };
            let vmgui = bin_of(cfg, "vmgui", "vmgui");
            run_interactive(&[vmgui, id])
        }
        "-h" | "--help" | "help" => {
            print_mode_help("ai-vm-ctl");
            0
        }
        other => {
            eprintln!("kikko-ctl vm: unknown subcommand '{}'", other);
            2
        }
    }
}

// =============================================================================
// Isolated App VM Management (`kikko-ctl app`)
// =============================================================================

fn resolve_app_alias(cfg: &CtlConfig, raw: &str) -> Result<String, String> {
    let stripped = raw.strip_prefix("app-").unwrap_or(raw);
    if cfg.app_aliases.iter().any(|a| a == stripped) {
        Ok(stripped.to_string())
    } else {
        Err(format!("Unknown App VM '{}'. Configured aliases: {}", raw, cfg.app_aliases.join(", ")))
    }
}

fn handle_app_sub(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("list");
    let kikko_app = bin_of(cfg, "kikkoApp", "kikko-app");
    let backend = SnapshotBackend::from_str(&cfg.storage.checkpoint_backend);

    match sub {
        "list" => run_interactive(&[kikko_app, "list".into()]),
        "restart-updated" | "reload-updated" => run_interactive(&[kikko_app, "restart-updated".into()]),
        "status" => {
            if let Some(a) = args.get(1) {
                run_interactive(&[kikko_app, "status".into(), a.clone()])
            } else {
                run_interactive(&[kikko_app, "list".into()])
            }
        }
        "launch" | "start" => {
            let Some(a) = args.get(1) else {
                eprintln!("Usage: kikko-ctl app {} <alias>", sub);
                return 2;
            };
            run_interactive(&[kikko_app, a.clone()])
        }
        "shell" | "stop" | "restart" => {
            let Some(a) = args.get(1) else {
                eprintln!("Usage: kikko-ctl app {} <alias>", sub);
                return 2;
            };
            run_interactive(&[kikko_app, sub.into(), a.clone()])
        }
        "checkpoint" => {
            let Some(raw) = args.get(1) else {
                eprintln!("Usage: kikko-ctl app checkpoint <alias> [label]");
                return 2;
            };
            let label = args.get(2).map(String::as_str).unwrap_or("activated");
            if !valid_snap_label(label) {
                eprintln!("kikko-ctl app checkpoint: invalid label '{}'", label);
                return 2;
            }
            let alias = match resolve_app_alias(cfg, raw) {
                Ok(a) => a,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["app".into(), "checkpoint".into(), alias, label.into()]);
            }
            let app_key = format!("app-{}", alias);
            let src = PathBuf::from(format!("{}/{}", cfg.vm_base_state_dir, app_key));
            if !fs::symlink_metadata(&src).map(|m| m.is_dir()).unwrap_or(false) {
                eprintln!("kikko-ctl app checkpoint: state dir {} missing.", src.display());
                return 1;
            }
            let ckpt_root = match ensure_ckpt_root(cfg) {
                Ok(p) => p,
                Err(e) => { eprintln!("kikko-ctl app checkpoint: {}", e); return 1; }
            };
            let ckpt_leaf = format!("{}--{}", app_key, label);
            let dst = ckpt_root.join(&ckpt_leaf);
            if fs::symlink_metadata(&dst).is_ok() {
                eprintln!("kikko-ctl app checkpoint: {} already exists.", dst.display());
                return 1;
            }

            let st = unit_state(cfg, &format!("kikko-app-vm@{}.service", app_key));
            let mode = if cfg.isolate_vm_uids { 0o700 } else { 0o750 };
            if st == "active" {
                let conf_path = PathBuf::from(format!("{}/app-vms/{}.json", cfg.etc_kikko_dir, app_key));
                let fallback_hv = sys::read_root_file_string(&conf_path, MAX_CTL_BYTES, false)
                    .map(|t| parse_app_conf_hypervisor(&t))
                    .unwrap_or_else(|| "qemu-kvm".into());
                let app_run = PathBuf::from(format!("{}/kikko-app-{}", cfg.run_dir, app_key));
                let qmp_s = app_run.join("qmp.sock");
                let ch_s = app_run.join("ch-api.sock");
                let cr_s = app_run.join("crosvm.sock");

                let is_s = |p: &Path| fs::symlink_metadata(p).map(|m| m.file_type().is_socket()).unwrap_or(false);
                let pick_existing = || -> Option<(&str, PathBuf)> {
                    if fallback_hv == "cloud-hypervisor" && is_s(&ch_s) {
                        return Some(("cloud-hypervisor", ch_s.clone()));
                    } else if fallback_hv == "crosvm" && is_s(&cr_s) {
                        return Some(("crosvm", cr_s.clone()));
                    } else if matches!(fallback_hv.as_str(), "qemu-kvm" | "microvm") && is_s(&qmp_s) {
                        return Some(("qemu-kvm", qmp_s.clone()));
                    }
                    if is_s(&qmp_s) { return Some(("qemu-kvm", qmp_s.clone())); }
                    if is_s(&ch_s) { return Some(("cloud-hypervisor", ch_s.clone())); }
                    if is_s(&cr_s) { return Some(("crosvm", cr_s.clone())); }
                    None
                };

                let chosen = pick_existing().or_else(|| {
                    let pref = match fallback_hv.as_str() {
                        "cloud-hypervisor" => &ch_s,
                        "crosvm" => &cr_s,
                        _ => &qmp_s,
                    };
                    let _ = sys::wait_path_inotify(pref, sys::WaitPathKind::Socket, 2000, None);
                    pick_existing()
                });

                let Some((hv, ctrl_sock)) = chosen else {
                    eprintln!("kikko-ctl app checkpoint: no live control socket found in {}", app_run.display());
                    return 1;
                };

                if let Some((cid, clip_port)) = read_manifest_vsock_sync_target(&conf_path) {
                    let ch_vsock = app_run.join("vsock.sock");
                    let ch_opt = if hv == "cloud-hypervisor" {
                        Some(ch_vsock.as_path())
                    } else {
                        None
                    };
                    let _ = guest_vsock_sync(cid, clip_port, ch_opt, 2500);
                }

                match hv {
                    "cloud-hypervisor" => match ch_live_bch_snapshot(
                        &ctrl_sock.to_string_lossy(),
                        &ckpt_root.to_string_lossy(),
                        &ckpt_leaf,
                        &src.to_string_lossy(),
                        mode,
                        false,
                        true,
                        backend,
                        false,
                    ) {
                        Ok(res) => {
                            println!(
                                "[KIKKO APP CHECKPOINT] Created live CoW checkpoint ({}, Cloud Hypervisor pause {:.2} ms): {}",
                                backend.as_str(), res.pause_ms, dst.display()
                            );
                            0
                        }
                        Err(e) => { eprintln!("kikko-ctl app checkpoint: {}", e.message); 1 }
                    },
                    "crosvm" => {
                        if backend == SnapshotBackend::CopyFallback {
                            eprintln!("kikko-ctl app checkpoint: live crosvm checkpoints require CoW backend (stop App VM first for cold copy).");
                            return 1;
                        }
                        let crosvm_bin = bin_of(cfg, "crosvm", "crosvm");
                        if !is_executable_file(Path::new(&crosvm_bin)) {
                            eprintln!("kikko-ctl app checkpoint: crosvm binary unavailable.");
                            return 1;
                        }
                        let cs = ctrl_sock.to_string_lossy().to_string();
                        if let Err(e) = open_verified_ctrl_sock_dir(&cs) {
                            eprintln!("kikko-ctl app checkpoint: refusing untrusted crosvm socket {}: {}", cs, e.message);
                            return 1;
                        }
                        let old_mask = sys::block_signals(&[SIGINT, SIGTERM, SIGHUP, SIGQUIT]).ok();
                        let t0 = Instant::now();
                        let susp = run_capture(&[crosvm_bin.clone(), "suspend".into(), cs.clone()], None, None);
                        if !susp.map(|o| o.exit_code == 0).unwrap_or(false) {
                            let _ = run_capture(&[crosvm_bin, "resume".into(), cs], None, None);
                            if let Some(m) = old_mask { sys::restore_signals(&m); }
                            eprintln!("kikko-ctl app checkpoint: crosvm suspend failed.");
                            return 1;
                        }
                        // Flush Host page-cache writes while crosvm vCPUs are suspended
                        fsync_dir_path(&src);
                        let snap_res = bch_subvol_create(
                            &ckpt_root.to_string_lossy(),
                            &ckpt_leaf,
                            Some(&src.to_string_lossy()),
                            mode,
                            false,
                            true,
                            backend,
                        );
                        let mut resumed = run_capture(&[crosvm_bin.clone(), "resume".into(), cs.clone()], None, None)
                            .map(|o| o.exit_code == 0)
                            .unwrap_or(false);
                        if !resumed {
                            thread::sleep(Duration::from_millis(50));
                            resumed = run_capture(&[crosvm_bin, "resume".into(), cs], None, None)
                                .map(|o| o.exit_code == 0)
                                .unwrap_or(false);
                        }
                        let pause_ms = t0.elapsed().as_secs_f64() * 1000.0;
                        if let Some(m) = old_mask { sys::restore_signals(&m); }
                        match (snap_res, resumed) {
                            (Ok(()), true) => {
                                println!(
                                    "[KIKKO APP CHECKPOINT] Created live CoW checkpoint ({}, crosvm pause {:.2} ms): {}",
                                    backend.as_str(), pause_ms, dst.display()
                                );
                                0
                            }
                            (Ok(()), false) => {
                                eprintln!("kikko-ctl app checkpoint: snapshot created, but crosvm resume failed (VM remains SUSPENDED)!");
                                1
                            }
                            (Err(e), true) => {
                                eprintln!("kikko-ctl app checkpoint: {}", e.message);
                                1
                            }
                            (Err(e), false) => {
                                eprintln!("kikko-ctl app checkpoint: {} (WARNING: crosvm resume ALSO failed — VM remains SUSPENDED!)", e.message);
                                1
                            }
                        }
                    }
                    _ => match qmp_live_bch_snapshot(
                        &ctrl_sock.to_string_lossy(),
                        &ckpt_root.to_string_lossy(),
                        &ckpt_leaf,
                        &src.to_string_lossy(),
                        mode,
                        false,
                        true,
                        backend,
                        false,
                    ) {
                        Ok(res) => {
                            println!(
                                "[KIKKO APP CHECKPOINT] Created live CoW checkpoint ({}, QMP pause {:.2} ms): {}",
                                backend.as_str(), res.pause_ms, dst.display()
                            );
                            0
                        }
                        Err(e) => { eprintln!("kikko-ctl app checkpoint: {}", e.message); 1 }
                    },
                }
            } else if rollback_state_allowed(&st) {
                match bch_subvol_create(
                    &ckpt_root.to_string_lossy(),
                    &ckpt_leaf,
                    Some(&src.to_string_lossy()),
                    mode,
                    false,
                    true,
                    backend,
                ) {
                    Ok(()) => {
                        println!("[KIKKO APP CHECKPOINT] Created cold checkpoint ({}): {}", backend.as_str(), dst.display());
                        0
                    }
                    Err(e) => { eprintln!("kikko-ctl app checkpoint: {}", e.message); 1 }
                }
            } else {
                eprintln!("kikko-ctl app checkpoint: refusing checkpoint while App VM is in state '{}'.", st);
                1
            }
        }
        "rollback" => {
            let (Some(raw), Some(label)) = (args.get(1), args.get(2)) else {
                eprintln!("Usage: kikko-ctl app rollback <alias> <label>");
                return 2;
            };
            if !valid_snap_label(label) {
                eprintln!("kikko-ctl app rollback: invalid label '{}'", label);
                return 2;
            }
            let alias = match resolve_app_alias(cfg, raw) {
                Ok(a) => a,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["app".into(), "rollback".into(), alias, label.clone()]);
            }
            let app_key = format!("app-{}", alias);
            let st = unit_state(cfg, &format!("kikko-app-vm@{}.service", app_key));
            if !rollback_state_allowed(&st) {
                eprintln!("kikko-ctl app rollback: stop App VM '{}' first (state: {}).", alias, st);
                return 1;
            }
            let ckpt_root = format!("{}/.checkpoints", cfg.vm_base_state_dir);
            let ckpt_leaf = format!("{}--{}", app_key, label);
            let mode = if cfg.isolate_vm_uids { 0o700 } else { 0o750 };
            match bch_subvol_rollback(&cfg.vm_base_state_dir, &ckpt_root, &app_key, &ckpt_leaf, mode, true, backend) {
                Ok(warn) => {
                    println!(
                        "[KIKKO APP ROLLBACK] Restored App VM '{}' from checkpoint ({}): {}/{}",
                        alias, backend.as_str(), ckpt_root, ckpt_leaf
                    );
                    if let Some(w) = warn { eprintln!("Warning: {}", w); }
                    0
                }
                Err(e) => { eprintln!("kikko-ctl app rollback: {}", e.message); 1 }
            }
        }
        "checkpoint-rm" => {
            let (Some(raw), Some(label)) = (args.get(1), args.get(2)) else {
                eprintln!("Usage: kikko-ctl app checkpoint-rm <alias> <label>");
                return 2;
            };
            if !valid_snap_label(label) {
                eprintln!("kikko-ctl app checkpoint-rm: invalid label '{}'", label);
                return 2;
            }
            let alias = match resolve_app_alias(cfg, raw) {
                Ok(a) => a,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["app".into(), "checkpoint-rm".into(), alias, label.clone()]);
            }
            let ckpt_root = format!("{}/.checkpoints", cfg.vm_base_state_dir);
            let ckpt_leaf = format!("app-{}--{}", alias, label);
            match bch_subvol_destroy(&ckpt_root, &ckpt_leaf, true, backend) {
                Ok(()) => {
                    println!("[KIKKO APP CHECKPOINT] Destroyed checkpoint: {}/{}", ckpt_root, ckpt_leaf);
                    0
                }
                Err(e) => { eprintln!("kikko-ctl app checkpoint-rm: {}", e.message); 1 }
            }
        }
        "checkpoints" => {
            let filter_alias = match args.get(1) {
                Some(raw) if !raw.is_empty() => match resolve_app_alias(cfg, raw) {
                    Ok(a) => Some(a),
                    Err(e) => { eprintln!("{}", e); return 1; }
                },
                _ => None,
            };
            let ckpt_root = format!("{}/.checkpoints", cfg.vm_base_state_dir);
            let perm_denied = matches!(
                fs::read_dir(&ckpt_root),
                Err(ref e) if e.kind() == io::ErrorKind::PermissionDenied
            );
            if (cfg.isolate_vm_uids && sys::current_euid() != 0)
                || (sys::current_euid() != 0 && perm_denied)
            {
                let mut sub_args = vec!["app".into(), "checkpoints".into()];
                if let Some(a) = filter_alias { sub_args.push(a); }
                return reexec_as_root(cfg, "ctl", &sub_args);
            }
            let mut found = Vec::new();
            if let Ok(rd) = fs::read_dir(&ckpt_root) {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().to_string();
                    let matched = match &filter_alias {
                        Some(a) => name.starts_with(&format!("app-{}--", a)),
                        None => name.starts_with("app-") && name.contains("--"),
                    };
                    if matched {
                        found.push(format!("{}/{}", ckpt_root, name));
                    }
                }
            }
            found.sort();
            if found.is_empty() {
                println!("No App VM checkpoints found in {}.", ckpt_root);
            } else {
                for p in found { println!("  {}", p); }
            }
            0
        }
        "-h" | "--help" | "help" => {
            println!("Usage: kikko-ctl app {{list|launch|start|shell|stop|restart|restart-updated|status|checkpoint|rollback|checkpoint-rm|checkpoints}} [alias] [label]");
            0
        }
        other => {
            eprintln!("kikko-ctl app: unknown subcommand '{}'", other);
            2
        }
    }
}

// =============================================================================
// Root Snapshots, Low-Level `subvol`, Windows KVM Checkpoint & Wi-Fi
// =============================================================================

fn handle_snapshot(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("list");
    match sub {
        "list" => {
            if !cfg.storage.supports_root_snapshots {
                println!("Root snapshots are unavailable on filesystem '{}'.", cfg.storage.filesystem);
                return 0;
            }
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["snapshot".into(), "list".into()]);
            }
            if cfg.storage.filesystem == "zfs" && !cfg.storage.zfs_root_dataset.is_empty() {
                let zfs = bin_of(cfg, "zfs", "zfs");
                if let Some(o) = run_capture(
                    &[zfs, "list".into(), "-H".into(), "-o".into(), "name,creation,used".into(), "-t".into(), "snapshot".into(), "-r".into(), cfg.storage.zfs_root_dataset.clone()],
                    None,
                    None,
                ) {
                    for ln in o.stdout.lines() {
                        println!("  {}", ln);
                    }
                }
            } else if cfg.storage.lvm && cfg.storage.thin_pool {
                let lvs = bin_of(cfg, "lvs", "lvs");
                if let Some(o) = run_capture(
                    &[lvs, "--noheadings".into(), "--separator".into(), "|".into(), "-o".into(), "lv_name,origin,lv_size,lv_time".into(), cfg.storage.lvm_vg_name.clone()],
                    None,
                    None,
                ) {
                    let mut count = 0usize;
                    for ln in o.stdout.lines() {
                        let cols: Vec<&str> = ln.trim().split('|').collect();
                        if cols.len() >= 2 && !cols[1].trim().is_empty() {
                            count += 1;
                            let sz = cols.get(2).map(|s| s.trim()).unwrap_or("");
                            let tm = cols.get(3).map(|s| s.trim()).unwrap_or("");
                            println!("  {}/{} (origin={}, size={}, created={})", cfg.storage.lvm_vg_name, cols[0].trim(), cols[1].trim(), sz, tm);
                        }
                    }
                    if count == 0 {
                        println!("  (no LVM thin snapshots in VG '{}')", cfg.storage.lvm_vg_name);
                    }
                }
            } else if let Ok(rd) = fs::read_dir("/.snapshots") {
                let mut entries: Vec<String> = rd.flatten().map(|e| e.file_name().to_string_lossy().to_string()).collect();
                entries.sort();
                for e in entries {
                    println!("  /.snapshots/{}", e);
                }
            }
            0
        }
        "create" => {
            let label = args.get(1).map(String::as_str).unwrap_or("manual");
            if !valid_snap_label(label) {
                eprintln!("kikko-ctl snapshot create: invalid label '{}'", label);
                return 2;
            }
            if !cfg.storage.supports_root_snapshots {
                eprintln!("kikko-ctl snapshot create: root snapshots unsupported on '{}'.", cfg.storage.filesystem);
                return 1;
            }
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["snapshot".into(), "create".into(), label.into()]);
            }
            let snap_id = format!("{}-{}", label, sys::format_timestamp_compact(false));
            if cfg.storage.filesystem == "zfs" && !cfg.storage.zfs_root_dataset.is_empty() {
                let zfs = bin_of(cfg, "zfs", "zfs");
                let target = format!("{}@{}", cfg.storage.zfs_root_dataset, snap_id);
                if run_capture(&[zfs, "snapshot".into(), target.clone()], None, None)
                    .map(|o| o.exit_code == 0)
                    .unwrap_or(false)
                {
                    println!("[KIKKO SNAPSHOT] Created ZFS root snapshot: {}", target);
                    0
                } else {
                    eprintln!("kikko-ctl snapshot create: zfs snapshot failed");
                    1
                }
            } else if cfg.storage.lvm && cfg.storage.thin_pool {
                let lvcreate = bin_of(cfg, "lvcreate", "lvcreate");
                let snap_lv = format!("root-{}", snap_id);
                let mut argv = vec![lvcreate];
                argv.extend(build_lvm_thin_snap_create_args(&cfg.storage.lvm_vg_name, "root", &snap_lv));
                if run_capture(&argv, None, None).map(|o| o.exit_code == 0).unwrap_or(false) {
                    println!("[KIKKO SNAPSHOT] Created LVM dm-thin root snapshot: {}/{}", cfg.storage.lvm_vg_name, snap_lv);
                    0
                } else {
                    eprintln!("kikko-ctl snapshot create: lvcreate -s failed");
                    1
                }
            } else {
                if !Path::new("/.snapshots").exists() {
                    let inst = bin_of(cfg, "install", "install");
                    let _ = run_capture(&[inst, "-d".into(), "-m".into(), "0700".into(), "-o".into(), "root".into(), "-g".into(), "root".into(), "/.snapshots".into()], None, None);
                }
                let root_backend = if cfg.storage.filesystem == "bcachefs" {
                    SnapshotBackend::BcachefsSubvol
                } else {
                    SnapshotBackend::BtrfsSubvol
                };
                match bch_subvol_create("/.snapshots", &snap_id, Some("/"), 0o700, true, true, root_backend) {
                    Ok(()) => {
                        println!("[KIKKO SNAPSHOT] Created read-only root snapshot ({}): /.snapshots/{}", root_backend.as_str(), snap_id);
                        0
                    }
                    Err(e) => { eprintln!("kikko-ctl snapshot create: {}", e.message); 1 }
                }
            }
        }
        "delete" | "rm" => {
            let Some(name) = args.get(1) else {
                eprintln!("Usage: kikko-ctl snapshot delete <name>");
                return 2;
            };
            if !valid_snap_label(name) {
                eprintln!("kikko-ctl snapshot delete: invalid snapshot name '{}'", name);
                return 2;
            }
            if !cfg.storage.supports_root_snapshots {
                eprintln!("kikko-ctl snapshot delete: unsupported on '{}'.", cfg.storage.filesystem);
                return 1;
            }
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["snapshot".into(), "delete".into(), name.clone()]);
            }
            if cfg.storage.filesystem == "zfs" && !cfg.storage.zfs_root_dataset.is_empty() {
                let zfs = bin_of(cfg, "zfs", "zfs");
                let target = format!("{}@{}", cfg.storage.zfs_root_dataset, name);
                if run_capture(&[zfs, "destroy".into(), target.clone()], None, None)
                    .map(|o| o.exit_code == 0)
                    .unwrap_or(false)
                {
                    println!("[KIKKO SNAPSHOT] Destroyed ZFS snapshot: {}", target);
                    0
                } else {
                    eprintln!("kikko-ctl snapshot delete: zfs destroy failed");
                    1
                }
            } else if cfg.storage.lvm && cfg.storage.thin_pool {
                let lvs = bin_of(cfg, "lvs", "lvs");
                let full_lv = format!("{}/{}", cfg.storage.lvm_vg_name, name);
                let is_snap = run_capture(
                    &[lvs, "--noheadings".into(), "-o".into(), "origin".into(), full_lv.clone()],
                    None,
                    None,
                )
                .map(|o| o.exit_code == 0 && !o.stdout.trim().is_empty())
                .unwrap_or(false);
                if !is_snap {
                    eprintln!("kikko-ctl snapshot delete: refusing to delete '{}' (not an LVM snapshot with an origin LV)", full_lv);
                    return 1;
                }
                let lvremove = bin_of(cfg, "lvremove", "lvremove");
                let mut argv = vec![lvremove];
                argv.extend(build_lvm_thin_snap_remove_args(&cfg.storage.lvm_vg_name, name));
                if run_capture(&argv, None, None).map(|o| o.exit_code == 0).unwrap_or(false) {
                    println!("[KIKKO SNAPSHOT] Destroyed LVM thin snapshot: {}", full_lv);
                    0
                } else {
                    eprintln!("kikko-ctl snapshot delete: lvremove failed for {}", full_lv);
                    1
                }
            } else {
                let root_backend = if cfg.storage.filesystem == "bcachefs" {
                    SnapshotBackend::BcachefsSubvol
                } else {
                    SnapshotBackend::BtrfsSubvol
                };
                match bch_subvol_destroy("/.snapshots", name, true, root_backend) {
                    Ok(()) => {
                        println!("[KIKKO SNAPSHOT] Destroyed snapshot: /.snapshots/{}", name);
                        0
                    }
                    Err(e) => { eprintln!("kikko-ctl snapshot delete: {}", e.message); 1 }
                }
            }
        }
        "-h" | "--help" | "help" => {
            println!("Usage: kikko-ctl snapshot {{list|create|delete}} [label|name]");
            0
        }
        other => {
            eprintln!("kikko-ctl snapshot: unknown subcommand '{}'", other);
            2
        }
    }
}

fn handle_lvm_snapshot(cfg: &CtlConfig, args: &[String]) -> i32 {
    if !(cfg.storage.lvm && cfg.storage.thin_pool) {
        eprintln!("kikko-ctl lvm-snapshot: requires storage.lvm.enable = true and storage.lvm.thinPool = true.");
        return 1;
    }
    let Some(lv) = args.first().map(String::as_str) else {
        eprintln!("Usage: kikko-ctl lvm-snapshot {{root|nix|var|ai-vms|home}} [label]");
        return 2;
    };
    if !matches!(lv, "root" | "nix" | "var" | "ai-vms" | "home") {
        eprintln!("kikko-ctl lvm-snapshot: unsupported LV '{}' (expected root, nix, var, ai-vms, or home)", lv);
        return 2;
    }
    let label = args.get(1).map(String::as_str).unwrap_or("manual");
    if !valid_snap_label(label) {
        eprintln!("kikko-ctl lvm-snapshot: invalid label '{}'", label);
        return 2;
    }
    if sys::current_euid() != 0 {
        return reexec_as_root(cfg, "ctl", &["lvm-snapshot".into(), lv.into(), label.into()]);
    }
    let snap_lv = format!("{}-{}-{}", lv, label, sys::format_timestamp_compact(false));
    let lvcreate = bin_of(cfg, "lvcreate", "lvcreate");
    let mut argv = vec![lvcreate];
    argv.extend(build_lvm_thin_snap_create_args(&cfg.storage.lvm_vg_name, lv, &snap_lv));
    if run_capture(&argv, None, None).map(|o| o.exit_code == 0).unwrap_or(false) {
        println!("[KIKKO LVM SNAPSHOT] Created dm-thin snapshot: {}/{}", cfg.storage.lvm_vg_name, snap_lv);
        0
    } else {
        eprintln!("kikko-ctl lvm-snapshot: lvcreate -s failed for {}/{}", cfg.storage.lvm_vg_name, lv);
        1
    }
}

fn handle_subvol(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("");
    let backend = SnapshotBackend::from_str(&cfg.storage.checkpoint_backend);
    match sub {
        "create" => {
            let mut fallback_mkdir = false;
            let mut target = String::new();
            for a in &args[1..] {
                if a == "--fallback-mkdir" {
                    fallback_mkdir = true;
                } else if target.is_empty() {
                    target = a.clone();
                }
            }
            let Some((parent, leaf)) = split_parent_and_leaf(&target) else {
                eprintln!("Usage: kikko-ctl subvol create [--fallback-mkdir] <abs-path>");
                return 2;
            };
            if sys::current_euid() != 0 {
                let mut fwd = vec!["subvol".into(), "create".into()];
                if fallback_mkdir { fwd.push("--fallback-mkdir".into()); }
                fwd.push(target);
                return reexec_as_root(cfg, "ctl", &fwd);
            }
            if fs::symlink_metadata(&target).map(|m| m.is_dir()).unwrap_or(false) {
                return 0;
            }
            match bch_subvol_create(&parent, &leaf, None, 0o755, false, false, backend) {
                Ok(()) => 0,
                Err(e) if e.errno == EEXIST && fs::symlink_metadata(&target).map(|m| m.is_dir()).unwrap_or(false) => 0,
                Err(e) if fallback_mkdir && matches!(e.errno, ENOTTY | EOPNOTSUPP | EINVAL) => {
                    match fs::create_dir(&target) {
                        Ok(()) => 0,
                        Err(err) if err.kind() == io::ErrorKind::AlreadyExists
                            && fs::symlink_metadata(&target).map(|m| m.is_dir()).unwrap_or(false) => 0,
                        Err(err) => {
                            eprintln!("kikko-ctl subvol create --fallback-mkdir: {}", err);
                            1
                        }
                    }
                }
                Err(e) => {
                    eprintln!("kikko-ctl subvol create: {}", e.message);
                    1
                }
            }
        }
        "snapshot" => {
            let mut ro = false;
            let mut pos: Vec<String> = Vec::new();
            for a in &args[1..] {
                if a == "-r" { ro = true; } else { pos.push(a.clone()); }
            }
            if pos.len() != 2 {
                eprintln!("Usage: kikko-ctl subvol snapshot [-r] <src> <dst>");
                return 2;
            }
            let Some((parent, leaf)) = split_parent_and_leaf(&pos[1]) else {
                eprintln!("kikko-ctl subvol snapshot: invalid destination path '{}'", pos[1]);
                return 2;
            };
            if sys::current_euid() != 0 {
                let mut fwd = vec!["subvol".into(), "snapshot".into()];
                if ro { fwd.push("-r".into()); }
                fwd.extend(pos);
                return reexec_as_root(cfg, "ctl", &fwd);
            }
            match bch_subvol_create(&parent, &leaf, Some(&pos[0]), 0o755, ro, false, backend) {
                Ok(()) => 0,
                Err(e) => { eprintln!("kikko-ctl subvol snapshot: {}", e.message); 1 }
            }
        }
        "destroy" => {
            let Some(target) = args.get(1) else {
                eprintln!("Usage: kikko-ctl subvol destroy <abs-path>");
                return 2;
            };
            let Some((parent, leaf)) = split_parent_and_leaf(target) else {
                eprintln!("kikko-ctl subvol destroy: invalid path '{}'", target);
                return 2;
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "ctl", &["subvol".into(), "destroy".into(), target.clone()]);
            }
            match bch_subvol_destroy(&parent, &leaf, false, backend) {
                Ok(()) => 0,
                Err(e) => { eprintln!("kikko-ctl subvol destroy: {}", e.message); 1 }
            }
        }
        "-h" | "--help" | "help" => {
            println!("Usage: kikko-ctl subvol {{create|snapshot|destroy}} ...");
            0
        }
        _ => {
            eprintln!("Usage: kikko-ctl subvol {{create|snapshot|destroy}} ...");
            2
        }
    }
}

fn handle_win_checkpoint(cfg: &CtlConfig, args: &[String]) -> i32 {
    let name = args.first().map(String::as_str).unwrap_or("ux");
    let label = args.get(1).map(String::as_str).unwrap_or("activated");
    if !valid_snap_label(name) || !valid_snap_label(label) {
        eprintln!("kikko-ctl win-checkpoint: invalid name or label");
        return 2;
    }
    if sys::current_euid() != 0 {
        return reexec_as_root(cfg, "ctl", &["win-checkpoint".into(), name.into(), label.into()]);
    }
    let conf = format!("/var/lib/kikko/win-vms/{}.conf", name);
    if !fs::symlink_metadata(&conf).map(|m| m.is_file() && m.uid() == 0).unwrap_or(false) {
        eprintln!("kikko-ctl win-checkpoint: missing or untrusted {}", conf);
        return 1;
    }
    let src = PathBuf::from(format!("{}/win-{}", cfg.vm_base_state_dir, name));
    if !fs::symlink_metadata(&src).map(|m| m.is_dir()).unwrap_or(false) {
        eprintln!("kikko-ctl win-checkpoint: state dir {} missing.", src.display());
        return 1;
    }
    let ckpt_root = match ensure_ckpt_root(cfg) {
        Ok(p) => p,
        Err(e) => { eprintln!("kikko-ctl win-checkpoint: {}", e); return 1; }
    };
    let ckpt_leaf = format!("win-{}--{}", name, label);
    let dst = ckpt_root.join(&ckpt_leaf);
    if fs::symlink_metadata(&dst).is_ok() {
        eprintln!("kikko-ctl win-checkpoint: {} already exists.", dst.display());
        return 1;
    }
    let backend = SnapshotBackend::from_str(&cfg.storage.checkpoint_backend);
    let mode = if cfg.isolate_vm_uids { 0o700 } else { 0o750 };
    let st = unit_state(cfg, &format!("kikko-win-vm@{}.service", name));
    if st == "active" {
        let qmp = PathBuf::from(format!("{}/kikko-win-{}/qmp.sock", cfg.run_dir, name));
        if !wait_for_socket(&qmp, 40, 50) {
            eprintln!("kikko-ctl win-checkpoint: QMP socket {} unavailable.", qmp.display());
            return 1;
        }
        match qmp_live_bch_snapshot(
            &qmp.to_string_lossy(),
            &ckpt_root.to_string_lossy(),
            &ckpt_leaf,
            &src.to_string_lossy(),
            mode,
            false,
            true,
            backend,
            false,
        ) {
            Ok(res) => {
                println!(
                    "[KIKKO WIN CHECKPOINT] Created live CoW checkpoint ({}, QMP pause {:.2} ms): {}",
                    backend.as_str(), res.pause_ms, dst.display()
                );
                0
            }
            Err(e) => { eprintln!("kikko-ctl win-checkpoint: {}", e.message); 1 }
        }
    } else if rollback_state_allowed(&st) {
        match bch_subvol_create(
            &ckpt_root.to_string_lossy(),
            &ckpt_leaf,
            Some(&src.to_string_lossy()),
            mode,
            false,
            true,
            backend,
        ) {
            Ok(()) => {
                println!("[KIKKO WIN CHECKPOINT] Created cold checkpoint ({}): {}", backend.as_str(), dst.display());
                0
            }
            Err(e) => { eprintln!("kikko-ctl win-checkpoint: {}", e.message); 1 }
        }
    } else {
        eprintln!("kikko-ctl win-checkpoint: refusing checkpoint in state '{}'.", st);
        1
    }
}

fn wpa_quote(s: &str) -> Result<String, String> {
    if s.bytes().any(|b| b < 32 || b == 127) {
        return Err("control character rejected in Wi-Fi credential".into());
    }
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        if ch == '\\' || ch == '"' {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    Ok(out)
}

fn handle_wifi(cfg: &CtlConfig, args: &[String]) -> i32 {
    if cfg.airgap || !cfg.enable_wifi {
        eprintln!("kikko-ctl wifi: Wi-Fi is disabled on this Host (system.enableWifi = false or system.airgap = true).");
        return 1;
    }
    let sub = args.first().map(String::as_str).unwrap_or("status");
    if matches!(sub, "-h" | "--help" | "help") {
        println!(
            "Usage: kikko-ctl wifi {{status|scan|list|cli|tui|connect <ssid>|disconnect}}  (backend: {})",
            cfg.network_backend
        );
        return 0;
    }

    if cfg.network_backend == "iwd" {
        let iwctl = bin_of(cfg, "iwctl", "iwctl");
        let iface = cfg.inet_interface.as_str();
        return match sub {
            "cli" | "tui" => {
                if let Some(impala) = cfg.bins.get("impala") {
                    run_interactive(&[impala.clone()])
                } else {
                    run_interactive(&[iwctl])
                }
            }
            "status" => run_interactive(&[iwctl, "station".into(), "list".into()]),
            "list" => run_interactive(&[iwctl, "known-networks".into(), "list".into()]),
            "scan" => {
                let rc = run_interactive(&[iwctl.clone(), "station".into(), iface.into(), "scan".into()]);
                if rc != 0 { return rc; }
                thread::sleep(Duration::from_millis(1500));
                run_interactive(&[iwctl, "station".into(), iface.into(), "get-networks".into()])
            }
            "connect" => {
                let Some(ssid) = args.get(1).filter(|s| !s.is_empty()) else {
                    eprintln!("Usage: kikko-ctl wifi connect <ssid>");
                    return 2;
                };
                run_interactive(&[iwctl, "station".into(), iface.into(), "connect".into(), ssid.clone()])
            }
            "disconnect" => run_interactive(&[iwctl, "station".into(), iface.into(), "disconnect".into()]),
            other => {
                eprintln!("kikko-ctl wifi: unknown subcommand '{}'", other);
                2
            }
        };
    }

    if cfg.network_backend == "networkmanager" {
        let nmcli = bin_of(cfg, "nmcli", "nmcli");
        let nmtui = bin_of(cfg, "nmtui", "nmtui");
        let iface = cfg.inet_interface.as_str();
        return match sub {
            "cli" | "tui" => run_interactive(&[nmtui]),
            "status" => run_interactive(&[nmcli, "device".into(), "status".into()]),
            "list" => run_interactive(&[nmcli, "connection".into(), "show".into()]),
            "scan" => run_interactive(&[nmcli, "device".into(), "wifi".into(), "list".into(), "--rescan".into(), "yes".into()]),
            "connect" => {
                let Some(ssid) = args.get(1).filter(|s| !s.is_empty()) else {
                    eprintln!("Usage: kikko-ctl wifi connect <ssid>");
                    return 2;
                };
                run_interactive(&[nmcli, "--ask".into(), "device".into(), "wifi".into(), "connect".into(), ssid.clone()])
            }
            "disconnect" => run_interactive(&[nmcli, "device".into(), "disconnect".into(), iface.into()]),
            other => {
                eprintln!("kikko-ctl wifi: unknown subcommand '{}'", other);
                2
            }
        };
    }

    let has_sock = sys::current_euid() == 0 || fs::read_dir("/run/wpa_supplicant").is_ok();
    let wpa_cli = bin_of(cfg, "wpaCli", "wpa_cli");
    let wrap_cmd = |sub_args: &[&str]| -> Vec<String> {
        let mut argv = Vec::new();
        if !has_sock {
            argv.push(priv_bin_of(cfg));
        }
        argv.push(wpa_cli.clone());
        for &a in sub_args {
            argv.push(a.to_string());
        }
        argv
    };

    match sub {
        "status" => run_interactive(&wrap_cmd(&["status"])),
        "list" => run_interactive(&wrap_cmd(&["list_networks"])),
        "cli" | "tui" => run_interactive(&wrap_cmd(&[])),
        "scan" => {
            let rc = run_interactive(&wrap_cmd(&["scan"]));
            if rc != 0 { return rc; }
            thread::sleep(Duration::from_millis(1500));
            run_interactive(&wrap_cmd(&["scan_results"]))
        }
        "connect" => {
            let Some(ssid) = args.get(1).filter(|s| !s.is_empty()) else {
                eprintln!("Usage: kikko-ctl wifi connect <ssid>");
                return 2;
            };
            if !has_sock {
                return reexec_as_root(cfg, "ctl", &["wifi".into(), "connect".into(), ssid.clone()]);
            }
            let q_ssid = match wpa_quote(ssid) {
                Ok(q) => q,
                Err(e) => { eprintln!("kikko-ctl wifi: {}", e); return 2; }
            };
            let add_out = run_capture(&[wpa_cli.clone(), "add_network".into()], None, None);
            let net_id = add_out
                .filter(|o| o.exit_code == 0)
                .and_then(|o| {
                    o.stdout
                        .lines()
                        .rev()
                        .map(str::trim)
                        .find(|l| !l.is_empty() && l.bytes().all(|b| b.is_ascii_digit()))
                        .map(String::from)
                });
            let Some(net_id) = net_id else {
                eprintln!("kikko-ctl wifi: failed to allocate wpa_supplicant network slot.");
                return 1;
            };

            print!("WPA2/WPA3 Passphrase (leave empty for open network): ");
            let _ = io::stdout().flush();
            let Some(mut psk) = read_secret_line() else {
                let _ = run_capture(&[wpa_cli, "remove_network".into(), net_id], None, None);
                return 130;
            };
            if !psk.is_empty() && psk.len() < 8 {
                zeroize_string(&mut psk);
                let _ = run_capture(&[wpa_cli, "remove_network".into(), net_id], None, None);
                eprintln!("kikko-ctl wifi: WPA2/WPA3 passphrase must be at least 8 bytes.");
                return 2;
            }
            let mut auth_line = if psk.is_empty() {
                format!("set_network {} key_mgmt NONE", net_id)
            } else {
                match wpa_quote(&psk) {
                    Ok(mut qp) => {
                        let line = format!("set_network {} psk {}", net_id, qp);
                        zeroize_string(&mut qp);
                        line
                    }
                    Err(e) => {
                        zeroize_string(&mut psk);
                        let _ = run_capture(&[wpa_cli, "remove_network".into(), net_id], None, None);
                        eprintln!("kikko-ctl wifi: {}", e);
                        return 2;
                    }
                }
            };
            zeroize_string(&mut psk);
            let mut batch = format!(
                "set_network {} ssid {}\n{}\nenable_network {}\nselect_network {}\nsave_config\nquit\n",
                net_id, q_ssid, auth_line, net_id, net_id
            );
            zeroize_string(&mut auth_line);
            let res = run_capture(&[wpa_cli.clone()], Some(batch.as_bytes()), None);
            zeroize_string(&mut batch);
            let ok = res
                .as_ref()
                .map(|o| {
                    if o.exit_code != 0 { return false; }
                    let mut oks = 0usize;
                    for raw in o.stdout.lines() {
                        let ln = raw.trim().strip_prefix("> ").unwrap_or(raw.trim());
                        if ln == "FAIL" { return false; }
                        if ln == "OK" { oks += 1; }
                    }
                    oks >= 5
                })
                .unwrap_or(false);
            if !ok {
                let _ = run_capture(&[wpa_cli, "remove_network".into(), net_id], None, None);
                eprintln!("kikko-ctl wifi: failed to configure network '{}'.", ssid);
                return 1;
            }
            println!("[KIKKO WIFI] Enabled & saved network '{}' (id {}).", ssid, net_id);
            0
        }
        "disconnect" => run_interactive(&wrap_cmd(&["disconnect"])),
        other => {
            eprintln!("kikko-ctl wifi: unknown subcommand '{}'", other);
            2
        }
    }
}

// =============================================================================
// Dashboard & Interactive Monochrome `fzf` TUI
// =============================================================================

pub fn render_dashboard(cfg: &CtlConfig) {
    println!("=========================================================================");
    println!(" KIKKO WORKSTATION CONTROL CENTER // {}", cfg.host_name.to_ascii_uppercase());
    println!("=========================================================================\n");
    println!("[SSH & CHROOTED SFTP AIRLOCK]");
    print_ssh_status(cfg);
    print_lan_status(cfg);
    print_tmp_status(cfg);

    println!("\n[SANDBOX GUEST VMs]");
    if cfg.vms.is_empty() {
        println!("  (none configured)");
    } else {
        let units: Vec<String> = cfg.vms.iter().map(|v| format!("ai-vm@{}.service", v.id)).collect();
        let st = batch_unit_states(cfg, &units);
        for v in &cfg.vms {
            let active = st.get(&format!("ai-vm@{}.service", v.id)).map(String::as_str) == Some("active");
            let lbl = if active {
                if vm_pending_update(&cfg.etc_kikko_dir, &cfg.run_dir, &v.id) { "ACTIVE*" } else { "ACTIVE" }
            } else {
                "inactive"
            };
            println!("  {:<14} : {}", v.id, lbl);
        }
    }

    if !cfg.app_aliases.is_empty() {
        println!("\n[ISOLATED APP VMs]");
        let units: Vec<String> = cfg.app_aliases.iter().map(|a| format!("kikko-app-vm@app-{}.service", a)).collect();
        let st = batch_unit_states(cfg, &units);
        for a in &cfg.app_aliases {
            let ak = format!("app-{}", a);
            let active = st.get(&format!("kikko-app-vm@{}.service", ak)).map(String::as_str) == Some("active");
            let lbl = if active {
                if app_vm_pending_update(&cfg.etc_kikko_dir, &cfg.run_dir, &ak) { "ACTIVE*" } else { "ACTIVE" }
            } else {
                "inactive"
            };
            println!("  {:<14} : {}", ak, lbl);
        }
    }

    println!("\n[ROOT SNAPSHOTS ({})]", cfg.storage.filesystem.to_ascii_uppercase());
    if !cfg.storage.supports_root_snapshots {
        println!("  unavailable on filesystem '{}'", cfg.storage.filesystem);
    } else if cfg.storage.filesystem == "zfs" && !cfg.storage.zfs_root_dataset.is_empty() {
        println!("  ZFS dataset: {}", cfg.storage.zfs_root_dataset);
    } else if cfg.storage.lvm && cfg.storage.thin_pool {
        println!("  LVM dm-thin VG: {} (pool: {})", cfg.storage.lvm_vg_name, cfg.storage.lvm_thin_pool_name);
    } else if let Ok(rd) = fs::read_dir("/.snapshots") {
        println!("  /.snapshots: {} snapshot(s)", rd.count());
    } else {
        println!("  not mounted / unavailable");
    }
}

fn pause_tty() {
    print!("\nPress Enter to return to Kikko Control Center...");
    let _ = io::stdout().flush();
    let mut line = String::new();
    let _ = io::stdin().read_line(&mut line);
}

fn run_tui(cfg: &CtlConfig) -> i32 {
    let fzf = bin_of(cfg, "fzf", "fzf");
    let ctl_bin = bin_of(cfg, "kikkoCtl", "/run/current-system/sw/bin/kikko-ctl");
    let quoted_ctl = ctl_bin.replace('\'', "'\\''");
    let preview_cmd = format!("'{}' --dashboard", quoted_ctl);

    loop {
        let mut rows = String::new();
        let mut add = |key: &str, cat: &str, sum: &str| {
            rows.push_str(&format!("{}\t{:<14} :: {}\n", key, cat, sum));
        };
        add("sftp-toggle", "SFTP AIRLOCK", "Toggle chrooted SFTP-only dropbox");
        add("sftp-30m", "SFTP AIRLOCK", "Open SFTP-only airlock for 30m");
        add("sftp-1h", "SFTP AIRLOCK", "Open SFTP-only airlock for 1h");
        add("sftp-up", "SFTP AIRLOCK", "Open SFTP-only airlock (unbounded)");
        add("ssh-toggle", "SSH AIRLOCK", "Toggle full SSH+SFTP airlock");
        add("ssh-30m", "SSH AIRLOCK", "Open full SSH+SFTP airlock for 30m");
        add("ssh-1h", "SSH AIRLOCK", "Open full SSH+SFTP airlock for 1h");
        add("ssh-up", "SSH AIRLOCK", "Open full SSH+SFTP airlock (unbounded)");
        add("ssh-down", "SSH AIRLOCK", "Seal SSH & SFTP airlocks immediately");
        add("lan-ls-15m", "LAN AIRLOCK", "Open LocalSend LAN ports for 15m");
        add("lan-ls-toggle", "LAN AIRLOCK", "Toggle LocalSend LAN ports");
        add("lan-st-30m", "LAN AIRLOCK", "Open Syncthing LAN ports for 30m");
        add("lan-st-toggle", "LAN AIRLOCK", "Toggle Syncthing LAN ports");
        add("lan-down", "LAN AIRLOCK", "Close all LAN app airlock ports");
        add("tmp-15m", "/TMP AIRLOCK", "Allow /tmp exec for 15m");
        add("tmp-toggle", "/TMP AIRLOCK", "Toggle /tmp noexec <-> exec");
        add("tmp-down", "/TMP AIRLOCK", "Lock /tmp back to noexec");
        add("ssh-reload", "FIREWALL", "Reload nftables preserving live windows");
        add("vm-restart-up", "SANDBOX VMs", "Restart active Sandbox VMs with pending updates");
        for v in &cfg.vms {
            add(&format!("vm-shell:{}", v.id), "VM CONSOLE", &format!("Attach vmshell to {}", v.id));
            add(&format!("vm-gui:{}", v.id), "VM GUI", &format!("Start vmgui listener for {}", v.id));
            add(&format!("vm-start:{}", v.id), "VM LIFECYCLE", &format!("Start Sandbox VM {}", v.id));
            add(&format!("vm-stop:{}", v.id), "VM LIFECYCLE", &format!("Stop Sandbox VM {}", v.id));
        }
        for a in &cfg.app_aliases {
            add(&format!("app-run:{}", a), "APP VMs", &format!("Launch isolated App VM '{}'", a));
            add(&format!("app-sh:{}", a), "APP VMs", &format!("Attach console to App VM '{}'", a));
            add(&format!("app-stop:{}", a), "APP VMs", &format!("Stop App VM '{}'", a));
        }
        let wifi_label = match cfg.network_backend.as_str() {
            "iwd" if cfg.bins.contains_key("impala") => "Open interactive impala (iwd) Wi-Fi TUI",
            "iwd" => "Open interactive iwctl (iwd) Wi-Fi console",
            "networkmanager" => "Open interactive nmtui (NetworkManager) TUI",
            _ => "Open interactive wpa_cli Wi-Fi console",
        };
        add("wifi-cli", "NETWORK", wifi_label);
        if cfg.storage.supports_root_snapshots {
            add("snap-create", "SNAPSHOTS", "Create read-only root snapshot");
            add("snap-list", "SNAPSHOTS", "List root snapshots");
        }
        add("doctor", "DIAGNOSTICS", "Run kikko-doctor security & 4K alignment audit");
        add("docs", "HANDBOOK", "Browse offline Kikko documentation (kikko-docs)");
        add("quit", "CONTROL", "Exit Kikko Control Center");

        let argv = vec![
            fzf.clone(),
            "--delimiter=\t".into(),
            "--with-nth=2".into(),
            "--layout=reverse".into(),
            "--border=sharp".into(),
            "--color=bw".into(),
            "--prompt=KIKKO-CTL // ".into(),
            "--header=Enter: run | Ctrl-R: refresh | Esc: quit".into(),
            "--preview".into(),
            preview_cmd.clone(),
            "--preview-window=right:52%:wrap".into(),
            "--bind=ctrl-r:refresh-preview".into(),
        ];
        let Some((rc, out)) = run_capture_stdout_tty(&argv, Some(rows.as_bytes())) else {
            render_dashboard(cfg);
            return 0;
        };
        if rc != 0 {
            return 0;
        }
        let key = out.trim().split('\t').next().unwrap_or("");
        if key.is_empty() || key == "quit" {
            return 0;
        }
        let mut should_pause = true;
        match key {
            "sftp-toggle" => { handle_airlock(cfg, "sftp", &["toggle".into()]); }
            "sftp-30m" => { handle_airlock(cfg, "sftp", &["window".into(), "30m".into()]); }
            "sftp-1h" => { handle_airlock(cfg, "sftp", &["window".into(), "1h".into()]); }
            "sftp-up" => { handle_airlock(cfg, "sftp", &["up".into()]); }
            "ssh-toggle" => { handle_airlock(cfg, "ssh", &["toggle".into()]); }
            "ssh-30m" => { handle_airlock(cfg, "ssh", &["window".into(), "30m".into()]); }
            "ssh-1h" => { handle_airlock(cfg, "ssh", &["window".into(), "1h".into()]); }
            "ssh-up" => { handle_airlock(cfg, "ssh", &["up".into()]); }
            "ssh-down" => { handle_airlock(cfg, "ssh", &["down".into()]); }
            "lan-ls-15m" => { handle_lan(cfg, &["window".into(), "localsend".into(), "15m".into()]); }
            "lan-ls-toggle" => { handle_lan(cfg, &["toggle".into(), "localsend".into()]); }
            "lan-st-30m" => { handle_lan(cfg, &["window".into(), "syncthing".into(), "30m".into()]); }
            "lan-st-toggle" => { handle_lan(cfg, &["toggle".into(), "syncthing".into()]); }
            "lan-down" => { handle_lan(cfg, &["down".into(), "all".into()]); }
            "tmp-15m" => { handle_tmp(cfg, &["window".into(), "15m".into()]); }
            "tmp-toggle" => { handle_tmp(cfg, &["toggle".into()]); }
            "tmp-down" => { handle_tmp(cfg, &["down".into()]); }
            "ssh-reload" => { handle_airlock(cfg, "ssh", &["reload".into()]); }
            "vm-restart-up" => { handle_ai_vm_ctl(cfg, &["restart-updated".into()]); }
            "wifi-cli" => { should_pause = false; handle_wifi(cfg, &["cli".into()]); }
            "snap-create" => { handle_snapshot(cfg, &["create".into()]); }
            "snap-list" => { handle_snapshot(cfg, &["list".into()]); }
            "doctor" => {
                let doc_bin = bin_of(cfg, "kikkoDoc", "kikko-doctor");
                if sys::current_euid() == 0 {
                    run_interactive(&[doc_bin]);
                } else {
                    run_interactive(&[priv_bin_of(cfg), doc_bin]);
                }
            }
            "docs" => {
                should_pause = false;
                let docs_bin = bin_of(cfg, "kikkoDocs", "kikko-docs");
                run_interactive(&[docs_bin]);
            }
            other => {
                if let Some(id) = other.strip_prefix("vm-shell:") {
                    should_pause = false;
                    let vmshell = bin_of(cfg, "vmshell", "vmshell");
                    run_interactive(&[vmshell, id.into(), "--auto-start".into(), "-r".into()]);
                } else if let Some(id) = other.strip_prefix("vm-gui:") {
                    let vmgui = bin_of(cfg, "vmgui", "vmgui");
                    run_interactive(&[vmgui, id.into()]);
                } else if let Some(id) = other.strip_prefix("vm-start:") {
                    handle_ai_vm_ctl(cfg, &["start".into(), id.into()]);
                } else if let Some(id) = other.strip_prefix("vm-stop:") {
                    handle_ai_vm_ctl(cfg, &["stop".into(), id.into()]);
                } else if let Some(a) = other.strip_prefix("app-run:") {
                    handle_app_sub(cfg, &["launch".into(), a.into()]);
                } else if let Some(a) = other.strip_prefix("app-sh:") {
                    should_pause = false;
                    handle_app_sub(cfg, &["shell".into(), a.into()]);
                } else if let Some(a) = other.strip_prefix("app-stop:") {
                    handle_app_sub(cfg, &["stop".into(), a.into()]);
                }
            }
        }
        if should_pause {
            pause_tty();
        }
    }
}

pub fn handle_ctl(cfg: &CtlConfig, args: &[String]) -> i32 {
    if args.is_empty() {
        if sys::is_tty(STDIN_FILENO) && sys::is_tty(STDOUT_FILENO) {
            return run_tui(cfg);
        } else {
            render_dashboard(cfg);
            return 0;
        }
    }
    match args[0].as_str() {
        "--dashboard" | "status" => { render_dashboard(cfg); 0 }
        "tui" => run_tui(cfg),
        "ssh" => handle_airlock(cfg, "ssh", &args[1..]),
        "sftp" => handle_airlock(cfg, "sftp", &args[1..]),
        "lan" => handle_lan(cfg, &args[1..]),
        "tmp" => handle_tmp(cfg, &args[1..]),
        "wg" => handle_wg(cfg, &args[1..]),
        "wifi" => handle_wifi(cfg, &args[1..]),
        "snapshot" => handle_snapshot(cfg, &args[1..]),
        "lvm-snapshot" => handle_lvm_snapshot(cfg, &args[1..]),
        "subvol" => handle_subvol(cfg, &args[1..]),
        "win-checkpoint" => handle_win_checkpoint(cfg, &args[1..]),
        "resolve-vm" => handle_resolve_vm(cfg, &args[1..]),
        "vm" => handle_vm_sub(cfg, &args[1..]),
        "app" => handle_app_sub(cfg, &args[1..]),
        "doctor" => {
            let mut argv = vec![bin_of(cfg, "kikkoDoc", "kikko-doctor")];
            argv.extend(args[1..].iter().cloned());
            run_interactive(&argv)
        }
        "docs" => {
            let mut argv = vec![bin_of(cfg, "kikkoDocs", "kikko-docs")];
            argv.extend(args[1..].iter().cloned());
            run_interactive(&argv)
        }
        "-h" | "--help" | "help" => {
            print_mode_help("ctl");
            0
        }
        other => {
            eprintln!("kikko-ctl: unknown command '{}'", other);
            print_mode_help("ctl");
            2
        }
    }
}

pub fn run_ctl_self_test() -> Result<(), String> {
    if duration_to_ms("30m") != Some(1_800_000)
        || duration_to_ms("0m").is_some()
        || duration_to_ms("366d").is_some()
    {
        return Err("duration_to_ms check failed".into());
    }
    if format_seconds_human(1794) != "29m54s" || format_seconds_human(0) != "0s" {
        return Err("format_seconds_human check failed".into());
    }
    if !valid_snap_label("snap-1.0_ok") || valid_snap_label("../bad") || valid_snap_label("-bad") {
        return Err("valid_snap_label check failed".into());
    }
    if split_parent_and_leaf("/var/lib/ai-vms/vm1") != Some(("/var/lib/ai-vms".into(), "vm1".into()))
        || split_parent_and_leaf("/.snapshots") != Some(("/".into(), ".snapshots".into()))
        || split_parent_and_leaf("relative/path").is_some()
    {
        return Err("split_parent_and_leaf check failed".into());
    }
    if parse_app_conf_hypervisor(r#"{"hypervisor":"cloud-hypervisor"}"#) != "cloud-hypervisor"
        || parse_app_conf_hypervisor("VM_HYPERVISOR=\"crosvm\"\n") != "crosvm"
    {
        return Err("parse_app_conf_hypervisor check failed".into());
    }
    let ids = vec!["sandbox.alpha".into(), "sandbox.bravo".into()];
    if resolve_vm_id_pure(&ids, &[], "sandbox.alpha", "s.b", "")? != Ok("sandbox.bravo".into()) {
        return Err("resolve_vm_id_pure segment match failed".into());
    }
    if resolve_vm_id_pure(&ids, &[], "sandbox.alpha", "", "2")? != Ok("sandbox.bravo".into()) {
        return Err("resolve_vm_id_pure nth match failed".into());
    }
    let sample = kikko_json::parse(
        r#"{"schemaVersion":1,"hostName":"kikko","privCmd":"sudo","sshPort":22,"disableIpv6":true,"enablePolkit":false,"networkBackend":"iwd","inetInterface":"wlp2s0","targetDisk":"/dev/nvme0n1","luksRootSectorSize":4096,"devWorkspacesDir":"/home/dev/workspaces","defaultVmId":"vm1","vmRangeLabel":"vm1","sftpUploadDir":"/var/lib/sftp/upload","etcKikkoDir":"/etc/kikko","runDir":"/run","vms":[{"id":"vm1","name":"sandbox","description":"","profileKey":"pk1"}],"appAliases":[],"bins":{"systemctl":"/nix/store/mock/bin/systemctl"}}"#,
    )
    .map_err(|e| e.to_string())?;
    let vcfg = crate::config::validate_ctl_config(&sample, false)?;
    if vcfg.bins.get("systemctl").map(String::as_str) != Some("/nix/store/mock/bin/systemctl")
        || vcfg.network_backend != "iwd"
        || vcfg.inet_interface != "wlp2s0"
        || vcfg.enable_polkit
    {
        return Err("ctl.json decode failed".into());
    }
    if wpa_quote("my\"wifi\\1").ok().as_deref() != Some("\"my\\\"wifi\\\\1\"")
        || wpa_quote("bad\nssid").is_ok()
    {
        return Err("wpa_quote check failed".into());
    }
    Ok(())
}
