//! SSH/SFTP/LAN/`/tmp` airlocks, monotonic `airlock-state.json` persistence,
//! systemd `nft-sync` hook, and WireGuard server routing + TOML-aware `dnscrypt-proxy` rewriter.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Read;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use kikko_json::JsonValue;
use kikko_sys::{self as sys, O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_NONBLOCK, O_RDONLY};

use crate::config::{
    CtlConfig, MAX_CTL_BYTES, MAX_DURATION_MS, batch_unit_states, bin_of, duration_to_ms,
    format_seconds_human, priv_bin_of, run_capture, run_interactive, unit_active_or_starting,
    unit_state,
};
use crate::netlink::{
    NftBatchOp, NftSetElem, nft_netlink_apply_ops, nft_netlink_dump_set, nft_netlink_flush_ssh,
    nft_netlink_open_ssh,
};
use crate::storage_ops::{flock_lock_verified, flock_unlock_verified, remount_tmp_exec};

// =============================================================================
// Privilege Escalation Helper
// =============================================================================

pub fn reexec_as_root(cfg: &CtlConfig, mode: &str, sub_args: &[String]) -> i32 {
    if cfg.custom_cfg_override {
        eprintln!("kikko-ctl: refusing root escalation with custom --ctl-json override.");
        return 2;
    }
    let priv_bin = priv_bin_of(cfg);
    let ctl_bin = bin_of(cfg, "kikkoCtl", "/run/current-system/sw/bin/kikko-ctl");
    let mut argv = vec![priv_bin, ctl_bin, format!("--mode={}", mode)];
    argv.extend(sub_args.iter().cloned());
    run_interactive(&argv)
}

// =============================================================================
// Monotonic Airlock State (`/run/kikko/airlock-state.json`)
// =============================================================================

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Expiry {
    Unbounded,
    MonoMs(u64),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AirlockState {
    pub ssh: Option<Expiry>,
    pub lan_tcp: BTreeMap<u16, Expiry>,
    pub lan_udp: BTreeMap<u16, Expiry>,
}

fn airlock_state_dir(cfg: &CtlConfig) -> PathBuf {
    PathBuf::from(format!("{}/kikko", cfg.run_dir))
}

fn airlock_state_path(cfg: &CtlConfig) -> PathBuf {
    airlock_state_dir(cfg).join("airlock-state.json")
}

fn airlock_lock_path(cfg: &CtlConfig) -> PathBuf {
    airlock_state_dir(cfg).join(".airlock-state.lock")
}

fn ensure_root_state_dir(dir: &Path) -> bool {
    if let Ok(m) = fs::symlink_metadata(dir) {
        if m.file_type().is_symlink() || !m.is_dir() || m.uid() != 0 {
            return false;
        }
    } else {
        let old = unsafe { sys::umask(0o077) };
        let ok = fs::create_dir_all(dir).is_ok();
        unsafe { sys::umask(old) };
        if !ok {
            return false;
        }
    }
    let Ok(dfd) = sys::open_fd(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0) else {
        return false;
    };
    let Ok(st) = sys::statx_fd(dfd.as_raw_fd()) else {
        return false;
    };
    if !st.is_dir() || st.stx_uid != 0 {
        return false;
    }
    if (st.stx_mode as u32 & 0o077) != 0 {
        if unsafe { sys::fchmod(dfd.as_raw_fd(), 0o700) } != 0 {
            return false;
        }
    }
    true
}

pub fn encode_airlock_state_json(st: &AirlockState) -> String {
    let mut root = BTreeMap::new();
    root.insert("schemaVersion".into(), JsonValue::Int(2));
    let ssh_val = match st.ssh {
        None => JsonValue::Null,
        Some(Expiry::Unbounded) => {
            let mut m = BTreeMap::new();
            m.insert("open".into(), JsonValue::Bool(true));
            m.insert("expiresMonoMs".into(), JsonValue::Str("unbounded".into()));
            JsonValue::Object(m)
        }
        Some(Expiry::MonoMs(ms)) => {
            let mut m = BTreeMap::new();
            m.insert("open".into(), JsonValue::Bool(true));
            m.insert("expiresMonoMs".into(), JsonValue::Int(ms as i64));
            JsonValue::Object(m)
        }
    };
    root.insert("ssh".into(), ssh_val);

    let encode_ports = |map: &BTreeMap<u16, Expiry>| -> JsonValue {
        let mut obj = BTreeMap::new();
        for (&p, exp) in map {
            let v = match exp {
                Expiry::Unbounded => JsonValue::Str("unbounded".into()),
                Expiry::MonoMs(ms) => JsonValue::Int(*ms as i64),
            };
            obj.insert(p.to_string(), v);
        }
        JsonValue::Object(obj)
    };
    root.insert("lanTcp".into(), encode_ports(&st.lan_tcp));
    root.insert("lanUdp".into(), encode_ports(&st.lan_udp));
    format!("{}\n", JsonValue::Object(root).encode())
}

fn decode_expiry_strict(v: &JsonValue) -> Option<Expiry> {
    match v {
        JsonValue::Int(n) if *n > 0 => Some(Expiry::MonoMs(*n as u64)),
        JsonValue::Str(s) if s == "unbounded" => Some(Expiry::Unbounded),
        _ => None, // Fail closed on 0, negative, float, null, or malformed expiry
    }
}

pub fn decode_airlock_state_json(raw: &str) -> AirlockState {
    let mut st = AirlockState::default();
    let Ok(val) = kikko_json::parse(raw) else {
        return st;
    };
    if val.get_i64("schemaVersion") != Some(2) {
        return st;
    }
    if let Some(ssh) = val.get("ssh").and_then(|v| v.as_object()) {
        if ssh.get("open").and_then(|v| v.as_bool()) == Some(true) {
            if let Some(exp_val) = ssh.get("expiresMonoMs") {
                st.ssh = decode_expiry_strict(exp_val);
            }
        }
    }
    let parse_ports = |key: &str| -> BTreeMap<u16, Expiry> {
        let mut out = BTreeMap::new();
        if let Some(obj) = val.get_object(key) {
            for (k, v) in obj {
                if !k.is_empty() && k.bytes().all(|b| b.is_ascii_digit()) {
                    if let Ok(p) = k.parse::<u16>() {
                        if p > 0 {
                            if let Some(exp) = decode_expiry_strict(v) {
                                out.insert(p, exp);
                            }
                        }
                    }
                }
            }
        }
        out
    };
    st.lan_tcp = parse_ports("lanTcp");
    st.lan_udp = parse_ports("lanUdp");
    st
}

fn load_airlock_state_unlocked(cfg: &CtlConfig) -> AirlockState {
    let dir = airlock_state_dir(cfg);
    let dir_ok = fs::symlink_metadata(&dir)
        .map(|m| !m.file_type().is_symlink() && m.is_dir() && m.uid() == 0 && (m.mode() & 0o077) == 0)
        .unwrap_or(false);
    if !dir_ok {
        return AirlockState::default();
    }
    let path = airlock_state_path(cfg);
    let Ok(fd) = sys::open_fd(&path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0) else {
        return AirlockState::default();
    };
    let file = File::from(fd);
    let Ok(meta) = file.metadata() else {
        return AirlockState::default();
    };
    if !meta.is_file() || meta.uid() != 0 || (meta.mode() & 0o077) != 0 || meta.len() > MAX_CTL_BYTES {
        return AirlockState::default();
    }
    let mut raw = String::new();
    if file.take(MAX_CTL_BYTES + 1).read_to_string(&mut raw).is_err() || raw.len() as u64 > MAX_CTL_BYTES {
        return AirlockState::default();
    }
    decode_airlock_state_json(&raw)
}

fn load_airlock_state(cfg: &CtlConfig) -> AirlockState {
    if sys::current_euid() == 0 {
        let dir = airlock_state_dir(cfg);
        let dir_ok = fs::symlink_metadata(&dir)
            .map(|m| !m.file_type().is_symlink() && m.is_dir() && m.uid() == 0 && (m.mode() & 0o077) == 0)
            .unwrap_or(false);
        if !dir_ok {
            return AirlockState::default();
        }
        if let Some(lfd) = flock_lock_verified(&airlock_lock_path(cfg), true) {
            let st = load_airlock_state_unlocked(cfg);
            flock_unlock_verified(lfd);
            return st;
        }
        return AirlockState::default();
    }
    load_airlock_state_unlocked(cfg)
}

fn update_airlock_state<F>(cfg: &CtlConfig, f: F)
where
    F: FnOnce(&mut AirlockState),
{
    let dir = airlock_state_dir(cfg);
    if !ensure_root_state_dir(&dir) {
        return;
    }
    let Some(lfd) = flock_lock_verified(&airlock_lock_path(cfg), true) else {
        return;
    };
    let mut st = load_airlock_state_unlocked(cfg);
    f(&mut st);
    let payload = encode_airlock_state_json(&st);
    let dst = airlock_state_path(cfg);
    let tmp = PathBuf::from(format!("{}.tmp-{}", dst.display(), unsafe { sys::getpid() }));
    let old = unsafe { sys::umask(0o077) };
    let wrote = fs::write(&tmp, payload).is_ok();
    if wrote {
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        if fs::rename(&tmp, &dst).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
    unsafe { sys::umask(old) };
    flock_unlock_verified(lfd);
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SshRestorePlan {
    pub open: bool,
    pub expired: bool,
    pub ttl_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RestorePlan {
    pub ssh: SshRestorePlan,
    pub lan_tcp: BTreeMap<u16, Option<u64>>,
    pub lan_udp: BTreeMap<u16, Option<u64>>,
}

pub fn compute_airlock_restore_plan(
    persisted: &AirlockState,
    now_mono_ms: u64,
    ssh_up: bool,
    localsend_up: bool,
) -> RestorePlan {
    let ssh = if !ssh_up {
        SshRestorePlan { open: false, expired: false, ttl_ms: None }
    } else {
        match persisted.ssh {
            Some(Expiry::MonoMs(exp)) => {
                if exp > now_mono_ms {
                    let rem = (exp - now_mono_ms).min(MAX_DURATION_MS);
                    SshRestorePlan { open: true, expired: false, ttl_ms: Some(rem) }
                } else {
                    SshRestorePlan { open: false, expired: true, ttl_ms: None }
                }
            }
            _ => SshRestorePlan { open: true, expired: false, ttl_ms: None },
        }
    };

    let mut lan_tcp = BTreeMap::new();
    let mut lan_udp = BTreeMap::new();
    for (&p, exp) in &persisted.lan_tcp {
        match exp {
            Expiry::Unbounded => { lan_tcp.insert(p, None); }
            Expiry::MonoMs(e) if *e > now_mono_ms => {
                lan_tcp.insert(p, Some((*e - now_mono_ms).min(MAX_DURATION_MS)));
            }
            _ => {}
        }
    }
    for (&p, exp) in &persisted.lan_udp {
        match exp {
            Expiry::Unbounded => { lan_udp.insert(p, None); }
            Expiry::MonoMs(e) if *e > now_mono_ms => {
                lan_udp.insert(p, Some((*e - now_mono_ms).min(MAX_DURATION_MS)));
            }
            _ => {}
        }
    }
    if localsend_up {
        lan_tcp.entry(53317).or_insert(None);
        lan_udp.entry(53317).or_insert(None);
    }
    RestorePlan { ssh, lan_tcp, lan_udp }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum NftSyncSshOp {
    Flush,
    Replace(u64),
    Open,
    Noop,
}

pub fn plan_nft_sync_ssh_op(plan: &SshRestorePlan, cur_open: bool) -> NftSyncSshOp {
    if !plan.open {
        if cur_open { NftSyncSshOp::Flush } else { NftSyncSshOp::Noop }
    } else if let Some(ms) = plan.ttl_ms {
        NftSyncSshOp::Replace(ms)
    } else if !cur_open {
        NftSyncSshOp::Open
    } else {
        NftSyncSshOp::Noop
    }
}

// =============================================================================
// SSH & SFTP Airlock (`kikko-ssh`, `kikko-sftp`, `kikko-ctl ssh|sftp`)
// =============================================================================

fn stop_expiry_timer(cfg: &CtlConfig, base_name: &str) {
    let sc = bin_of(cfg, "systemctl", "systemctl");
    let timer = format!("{}.timer", base_name);
    let svc = format!("{}.service", base_name);
    let _ = run_capture(&[sc.clone(), "stop".into(), timer.clone(), svc.clone()], None, None);
    let _ = run_capture(&[sc, "reset-failed".into(), timer, svc], None, None);
}

fn active_airlock_mode(cfg: &CtlConfig) -> Option<&'static str> {
    let st = batch_unit_states(cfg, &["sshd.service".into(), "sshd-sftp.service".into()]);
    if st.get("sshd.service").map(String::as_str) == Some("active") {
        Some("ssh")
    } else if st.get("sshd-sftp.service").map(String::as_str) == Some("active") {
        Some("sftp")
    } else {
        None
    }
}

pub fn print_ssh_status(cfg: &CtlConfig) {
    let units = vec![
        "sshd.service".into(),
        "sshd-sftp.service".into(),
        "nftables.service".into(),
        "kikko-ssh-window-expiry.timer".into(),
    ];
    let st = batch_unit_states(cfg, &units);
    let ssh_up = st.get("sshd.service").map(String::as_str) == Some("active");
    let sftp_up = st.get("sshd-sftp.service").map(String::as_str) == Some("active");
    let nft_up = st.get("nftables.service").map(String::as_str) == Some("active");
    let timer_up = st.get("kikko-ssh-window-expiry.timer").map(String::as_str) == Some("active");

    let (daemon_lbl, posture_lbl) = if ssh_up {
        ("ACTIVE (sshd.service)", "OPEN — Full SSH + SFTP")
    } else if sftp_up {
        ("ACTIVE (sshd-sftp.service)", "OPEN — Chrooted SFTP-only dropbox")
    } else {
        ("inactive", "CLOSED (airlock sealed)")
    };

    let nft_port_lbl = if sys::current_euid() == 0 {
        match nft_netlink_dump_set("ssh_allowed_ports", cfg.nft_family_id()) {
            Ok(elems) => {
                if let Some(el) = elems.iter().find(|e| e.port == cfg.ssh_port) {
                    if let Some(exp) = el.expires_ms {
                        format!("OPEN (tcp/{}, expires {})", cfg.ssh_port, format_seconds_human(exp / 1000))
                    } else {
                        format!("OPEN (tcp/{}, unbounded)", cfg.ssh_port)
                    }
                } else {
                    "CLOSED (empty set)".into()
                }
            }
            Err(_) => "unavailable".into(),
        }
    } else if ssh_up || sftp_up {
        if timer_up {
            format!("OPEN (tcp/{}, timed window active — run '{}' for exact TTL)", cfg.ssh_port, cfg.priv_cmd)
        } else {
            format!("OPEN (tcp/{} inferred; run '{}' to query Netlink)", cfg.ssh_port, cfg.priv_cmd)
        }
    } else {
        "CLOSED".into()
    };

    let upload_count = fs::read_dir(&cfg.sftp_upload_dir)
        .map(|rd| rd.count())
        .ok();
    let dropbox_lbl = match upload_count {
        Some(n) => format!("{} ({} item(s))", cfg.sftp_upload_dir, n),
        None => format!("{} (restricted)", cfg.sftp_upload_dir),
    };

    println!("  SSH Daemon                : {}", daemon_lbl);
    println!("  Airlock Posture           : {}", posture_lbl);
    println!("  Firewall (nftables)       : {}", if nft_up { "active" } else { "inactive" });
    println!("  Airlock (@ssh_allowed)    : {}", nft_port_lbl);
    println!("  Chrooted SFTP Dropbox     : {}", dropbox_lbl);
}

fn airlock_open(cfg: &CtlConfig, target_mode: &str, ttl_arg: Option<(&str, u64)>) -> i32 {
    let sc = bin_of(cfg, "systemctl", "systemctl");
    let (target_unit, other_unit) = if target_mode == "sftp" {
        ("sshd-sftp.service", "sshd.service")
    } else {
        ("sshd.service", "sshd-sftp.service")
    };

    stop_expiry_timer(cfg, "kikko-ssh-window-expiry");

    if !run_capture(&[sc.clone(), "start".into(), "nftables.service".into()], None, None)
        .map(|o| o.exit_code == 0)
        .unwrap_or(false)
    {
        eprintln!("kikko-ctl: failed to start nftables.service");
        return 1;
    }
    let _ = run_capture(&[sc.clone(), "stop".into(), other_unit.into()], None, None);
    if !run_capture(&[sc.clone(), "start".into(), target_unit.into()], None, None)
        .map(|o| o.exit_code == 0)
        .unwrap_or(false)
    {
        eprintln!("kikko-ctl: failed to start {}", target_unit);
        return 1;
    }

    let ttl_ms = ttl_arg.map(|(_, ms)| ms);
    if let Err(e) = nft_netlink_open_ssh(cfg.ssh_port, ttl_ms, true, cfg.nft_family_id()) {
        let _ = run_capture(&[sc, "stop".into(), target_unit.into()], None, None);
        eprintln!("kikko-ctl: Netlink @ssh_allowed_ports open failed: {}", e);
        return 1;
    }

    if let Some((dur_str, _)) = ttl_arg {
        let srun = bin_of(cfg, "systemdRun", "systemd-run");
        let ctl_bin = bin_of(cfg, "kikkoCtl", "/run/current-system/sw/bin/kikko-ctl");
        let ok = run_capture(
            &[
                srun,
                "--quiet".into(),
                "--collect".into(),
                "--unit=kikko-ssh-window-expiry".into(),
                format!("--on-active={}", dur_str),
                ctl_bin,
                format!("--mode={}", target_mode),
                "down".into(),
            ],
            None,
            None,
        )
        .map(|o| o.exit_code == 0)
        .unwrap_or(false);
        if !ok {
            let _ = nft_netlink_flush_ssh(cfg.nft_family_id());
            let _ = run_capture(&[sc, "stop".into(), target_unit.into()], None, None);
            update_airlock_state(cfg, |s| s.ssh = None);
            eprintln!("kikko-ctl: failed to arm kikko-ssh-window-expiry timer; airlock rolled back.");
            return 1;
        }
    }

    let now_ms = sys::monotonic_ms();
    update_airlock_state(cfg, |s| {
        s.ssh = Some(match ttl_ms {
            Some(ms) => Expiry::MonoMs(now_ms.saturating_add(ms)),
            None => Expiry::Unbounded,
        });
    });

    let ttl_note = match ttl_arg {
        Some((d, _)) => format!("TTL {}", d),
        None => "unbounded".into(),
    };
    if target_mode == "sftp" {
        println!("[KIKKO AIRLOCK // SFTP-ONLY] OPEN — tcp/{} ({}) via sshd-sftp.service.", cfg.ssh_port, ttl_note);
    } else {
        println!("[KIKKO AIRLOCK // SSH+SFTP] OPEN — tcp/{} ({}) via sshd.service.", cfg.ssh_port, ttl_note);
    }
    0
}

fn airlock_close(cfg: &CtlConfig) -> i32 {
    let sc = bin_of(cfg, "systemctl", "systemctl");
    stop_expiry_timer(cfg, "kikko-ssh-window-expiry");
    let _ = nft_netlink_flush_ssh(cfg.nft_family_id());
    update_airlock_state(cfg, |s| s.ssh = None);
    let _ = run_capture(&[sc, "stop".into(), "sshd.service".into(), "sshd-sftp.service".into()], None, None);
    println!("[KIKKO AIRLOCK] CLOSED — sshd/sshd-sftp stopped and @ssh_allowed_ports flushed.");
    0
}

pub fn airlock_reload(cfg: &CtlConfig) -> Result<(), String> {
    let fam = cfg.nft_family_id();
    let sc = bin_of(cfg, "systemctl", "systemctl");
    let snap_ssh = nft_netlink_dump_set("ssh_allowed_ports", fam).unwrap_or_default();
    let snap_tcp = nft_netlink_dump_set("app_tcp_allowed_ports", fam).unwrap_or_default();
    let snap_udp = nft_netlink_dump_set("app_udp_allowed_ports", fam).unwrap_or_default();

    let ok = run_capture(&[sc, "reload-or-restart".into(), "nftables.service".into()], None, None)
        .map(|o| o.exit_code == 0)
        .unwrap_or(false);
    if !ok {
        return Err("systemctl reload-or-restart nftables.service failed".into());
    }

    let mut restore_ops: Vec<NftBatchOp> = Vec::new();
    let push_elems = |set: &str, elems: &[NftSetElem], ops: &mut Vec<NftBatchOp>| {
        for el in elems {
            if el.timeout_ms.is_some() && el.expires_ms.unwrap_or(0) == 0 {
                continue; // Never promote an expired timed element to permanent!
            }
            let ttl = el.timeout_ms.and_then(|_| el.expires_ms.filter(|&e| e > 0));
            ops.push(NftBatchOp::Del { set: set.into(), ports: vec![el.port] });
            ops.push(NftBatchOp::Add { set: set.into(), ports: vec![el.port], ttl_ms: ttl });
        }
    };
    push_elems("app_tcp_allowed_ports", &snap_tcp, &mut restore_ops);
    push_elems("app_udp_allowed_ports", &snap_udp, &mut restore_ops);
    if !restore_ops.is_empty() {
        nft_netlink_apply_ops(&restore_ops, fam)?;
    }

    let st = load_airlock_state(cfg);
    let ssh_up = active_airlock_mode(cfg).is_some();
    let plan = compute_airlock_restore_plan(&st, sys::monotonic_ms(), ssh_up, false);
    if !plan.ssh.open {
        nft_netlink_flush_ssh(fam)?;
    } else {
        let snap_elem = snap_ssh.iter().find(|e| e.port == cfg.ssh_port);
        let snap_expired = snap_elem
            .map(|e| e.timeout_ms.is_some() && e.expires_ms.unwrap_or(0) == 0)
            .unwrap_or(false);
        if snap_expired && plan.ssh.ttl_ms.is_none() {
            // Never promote an already-expired timed SSH element to permanent unbounded access.
            nft_netlink_flush_ssh(fam)?;
        } else {
            let snap_ttl = snap_elem
                .and_then(|e| e.timeout_ms.and_then(|_| e.expires_ms.filter(|&x| x > 0)));
            let keep_ms = plan.ssh.ttl_ms.or(snap_ttl);
            nft_netlink_open_ssh(cfg.ssh_port, keep_ms, true, fam)?;
        }
    }
    Ok(())
}

fn parse_ttl_args(args: &[String]) -> Result<Option<(String, u64)>, String> {
    if args.is_empty() {
        return Ok(None);
    }
    let dur_str = if args.len() == 1 {
        if let Some(v) = args[0].strip_prefix("--ttl=") {
            v
        } else {
            args[0].as_str()
        }
    } else if args.len() == 2 && (args[0] == "--ttl" || args[0] == "-t") {
        args[1].as_str()
    } else {
        return Err(format!("unexpected arguments: {}", args.join(" ")));
    };
    let ms = duration_to_ms(dur_str)
        .ok_or_else(|| format!("invalid duration '{}' (expected e.g. 15m, 1h, 90s)", dur_str))?;
    Ok(Some((dur_str.to_string(), ms)))
}

pub fn handle_airlock(cfg: &CtlConfig, target_mode: &str, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("status");
    match sub {
        "status" => {
            print_ssh_status(cfg);
            0
        }
        "up" | "on" | "open" | "start" => {
            let ttl = match parse_ttl_args(&args[1..]) {
                Ok(t) => t,
                Err(e) => { eprintln!("kikko-{}: {}", target_mode, e); return 2; }
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, target_mode, args);
            }
            airlock_open(cfg, target_mode, ttl.as_ref().map(|(s, m)| (s.as_str(), *m)))
        }
        "window" => {
            if args.len() > 2 {
                eprintln!("Usage: kikko-{} window [duration]", target_mode);
                return 2;
            }
            let dur = args.get(1).map(String::as_str).unwrap_or("30m");
            let Some(ms) = duration_to_ms(dur) else {
                eprintln!("kikko-{}: invalid duration '{}'", target_mode, dur);
                return 2;
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, target_mode, &["up".into(), "--ttl".into(), dur.to_string()]);
            }
            airlock_open(cfg, target_mode, Some((dur, ms)))
        }
        "down" | "off" | "close" | "stop" => {
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, target_mode, &["down".into()]);
            }
            airlock_close(cfg)
        }
        "toggle" => {
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, target_mode, &["toggle".into()]);
            }
            if active_airlock_mode(cfg) == Some(target_mode) {
                airlock_close(cfg)
            } else {
                airlock_open(cfg, target_mode, None)
            }
        }
        "reload" => {
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, target_mode, &["reload".into()]);
            }
            match airlock_reload(cfg) {
                Ok(()) => {
                    println!("[KIKKO AIRLOCK] Reloaded nftables while preserving live airlock windows.");
                    0
                }
                Err(e) => {
                    eprintln!("kikko-{}: {}", target_mode, e);
                    1
                }
            }
        }
        "-h" | "--help" | "help" => {
            crate::ctl::print_mode_help(target_mode);
            0
        }
        other => {
            eprintln!("kikko-{}: unknown subcommand '{}'", target_mode, other);
            2
        }
    }
}

// =============================================================================
// LAN App Port Airlock (`kikko-lan`, `kikko-ctl lan`)
// =============================================================================

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LanSpec {
    pub label: String,
    pub tcp: Vec<u16>,
    pub udp: Vec<u16>,
}

pub fn resolve_lan_spec(raw: &str) -> Option<LanSpec> {
    let low = raw.to_ascii_lowercase();
    match low.as_str() {
        "localsend" | "app-localsend" => Some(LanSpec {
            label: "localsend".into(),
            tcp: vec![53317],
            udp: vec![53317],
        }),
        "syncthing" | "app-syncthing" => Some(LanSpec {
            label: "syncthing".into(),
            tcp: vec![22000],
            udp: vec![22000, 21027],
        }),
        _ => {
            let (proto, port_s) = low.split_once('/')?;
            if port_s.is_empty() || !port_s.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let p: u16 = port_s.parse().ok()?;
            if p == 0 {
                return None;
            }
            match proto {
                "tcp" => Some(LanSpec { label: format!("tcp/{}", p), tcp: vec![p], udp: Vec::new() }),
                "udp" => Some(LanSpec { label: format!("udp/{}", p), tcp: Vec::new(), udp: vec![p] }),
                "port" => Some(LanSpec { label: format!("tcp+udp/{}", p), tcp: vec![p], udp: vec![p] }),
                _ => None,
            }
        }
    }
}

pub fn print_lan_status(cfg: &CtlConfig) {
    if sys::current_euid() == 0 {
        let fam = cfg.nft_family_id();
        let tcp = nft_netlink_dump_set("app_tcp_allowed_ports", fam);
        let udp = nft_netlink_dump_set("app_udp_allowed_ports", fam);
        match (tcp, udp) {
            (Ok(t), Ok(u)) => {
                let mut entries: Vec<String> = Vec::new();
                for el in t {
                    let s = if let Some(exp) = el.expires_ms {
                        format!("{}/tcp (expires {})", el.port, format_seconds_human(exp / 1000))
                    } else {
                        format!("{}/tcp", el.port)
                    };
                    entries.push(s);
                }
                for el in u {
                    let s = if let Some(exp) = el.expires_ms {
                        format!("{}/udp (expires {})", el.port, format_seconds_human(exp / 1000))
                    } else {
                        format!("{}/udp", el.port)
                    };
                    entries.push(s);
                }
                entries.sort();
                let lbl = if entries.is_empty() { "CLOSED".into() } else { entries.join(", ") };
                println!("  LAN App Airlock           : {}", lbl);
            }
            _ => println!("  LAN App Airlock           : unavailable"),
        }
    } else {
        let ls_up = unit_state(cfg, "kikko-app-vm@app-localsend.service") == "active";
        if ls_up {
            println!("  LAN App Airlock           : LocalSend active (run '{} kikko-lan status' for live Netlink sets)", cfg.priv_cmd);
        } else {
            println!("  LAN App Airlock           : run '{} kikko-lan status' to inspect live Netlink sets", cfg.priv_cmd);
        }
    }
}

fn lan_open_spec(cfg: &CtlConfig, spec: &LanSpec, ttl_ms: Option<u64>) -> Result<(), String> {
    let mut ops = Vec::new();
    if !spec.tcp.is_empty() {
        ops.push(NftBatchOp::Del { set: "app_tcp_allowed_ports".into(), ports: spec.tcp.clone() });
        ops.push(NftBatchOp::Add { set: "app_tcp_allowed_ports".into(), ports: spec.tcp.clone(), ttl_ms });
    }
    if !spec.udp.is_empty() {
        ops.push(NftBatchOp::Del { set: "app_udp_allowed_ports".into(), ports: spec.udp.clone() });
        ops.push(NftBatchOp::Add { set: "app_udp_allowed_ports".into(), ports: spec.udp.clone(), ttl_ms });
    }
    nft_netlink_apply_ops(&ops, cfg.nft_family_id())
}

fn lan_close_spec(cfg: &CtlConfig, spec: &LanSpec) -> Result<(), String> {
    let mut ops = Vec::new();
    if !spec.tcp.is_empty() {
        ops.push(NftBatchOp::Del { set: "app_tcp_allowed_ports".into(), ports: spec.tcp.clone() });
    }
    if !spec.udp.is_empty() {
        ops.push(NftBatchOp::Del { set: "app_udp_allowed_ports".into(), ports: spec.udp.clone() });
    }
    nft_netlink_apply_ops(&ops, cfg.nft_family_id())
}

pub fn handle_lan(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("status");
    match sub {
        "status" => {
            print_lan_status(cfg);
            0
        }
        "up" | "on" | "open" | "start" => {
            let rest = &args[1..];
            let mut spec: Option<LanSpec> = None;
            let mut ttl_tokens: Vec<String> = Vec::new();
            let mut i = 0usize;
            while i < rest.len() {
                let tok = rest[i].as_str();
                if tok == "--ttl" || tok == "-t" {
                    ttl_tokens.push(rest[i].clone());
                    if i + 1 < rest.len() {
                        ttl_tokens.push(rest[i + 1].clone());
                        i += 2;
                    } else {
                        i += 1;
                    }
                } else if tok.starts_with("--ttl=") {
                    ttl_tokens.push(rest[i].clone());
                    i += 1;
                } else if spec.is_none() {
                    if let Some(sp) = resolve_lan_spec(tok) {
                        spec = Some(sp);
                        i += 1;
                    } else if duration_to_ms(tok).is_some() {
                        ttl_tokens.push(rest[i].clone());
                        i += 1;
                    } else {
                        eprintln!("kikko-lan: unknown LAN profile/port '{}'", tok);
                        return 2;
                    }
                } else {
                    ttl_tokens.push(rest[i].clone());
                    i += 1;
                }
            }
            let spec = spec.unwrap_or_else(|| resolve_lan_spec("localsend").unwrap());
            let ttl = match parse_ttl_args(&ttl_tokens) {
                Ok(t) => t,
                Err(e) => { eprintln!("kikko-lan: {}", e); return 2; }
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "lan", args);
            }
            let sc = bin_of(cfg, "systemctl", "systemctl");
            let nft_ok = run_capture(&[sc, "start".into(), "nftables.service".into()], None, None)
                .map(|o| o.exit_code == 0)
                .unwrap_or(false);
            if !nft_ok {
                eprintln!("kikko-lan: failed to start nftables.service.");
                return 1;
            }
            let ttl_ms = ttl.as_ref().map(|(_, m)| *m);
            if let Err(e) = lan_open_spec(cfg, &spec, ttl_ms) {
                eprintln!("kikko-lan: {}", e);
                return 1;
            }
            let now = sys::monotonic_ms();
            let exp = match ttl_ms {
                Some(ms) => Expiry::MonoMs(now.saturating_add(ms)),
                None => Expiry::Unbounded,
            };
            update_airlock_state(cfg, |s| {
                for &p in &spec.tcp { s.lan_tcp.insert(p, exp.clone()); }
                for &p in &spec.udp { s.lan_udp.insert(p, exp.clone()); }
            });
            println!(
                "[KIKKO LAN AIRLOCK] OPEN — {} ({}).",
                spec.label,
                ttl.as_ref().map(|(d, _)| format!("TTL {}", d)).unwrap_or_else(|| "unbounded".into())
            );
            0
        }
        "window" => {
            let rest = &args[1..];
            if rest.len() > 2 {
                eprintln!("Usage: kikko-lan window [target] [duration]");
                return 2;
            }
            let (target, dur) = match rest.len() {
                0 => ("localsend", "15m"),
                1 => {
                    if resolve_lan_spec(&rest[0]).is_none() && duration_to_ms(&rest[0]).is_some() {
                        ("localsend", rest[0].as_str())
                    } else {
                        (rest[0].as_str(), "15m")
                    }
                }
                _ => (rest[0].as_str(), rest[1].as_str()),
            };
            handle_lan(cfg, &["up".into(), target.into(), "--ttl".into(), dur.into()])
        }
        "down" | "off" | "close" | "stop" => {
            let rest = &args[1..];
            if rest.len() > 1 {
                eprintln!("Usage: kikko-lan down [all|<target>]");
                return 2;
            }
            let target = rest.first().map(String::as_str).unwrap_or("all");
            if target != "all" && resolve_lan_spec(target).is_none() {
                eprintln!("kikko-lan: unknown target '{}'", target);
                return 2;
            }
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "lan", &["down".into(), target.into()]);
            }
            if target == "all" {
                let ops = vec![
                    NftBatchOp::Flush { set: "app_tcp_allowed_ports".into() },
                    NftBatchOp::Flush { set: "app_udp_allowed_ports".into() },
                ];
                let _ = nft_netlink_apply_ops(&ops, cfg.nft_family_id());
                update_airlock_state(cfg, |s| {
                    s.lan_tcp.clear();
                    s.lan_udp.clear();
                });
                println!("[KIKKO LAN AIRLOCK] CLOSED — flushed all LAN app ports.");
            } else {
                let sp = resolve_lan_spec(target).unwrap();
                let _ = lan_close_spec(cfg, &sp);
                update_airlock_state(cfg, |s| {
                    for &p in &sp.tcp { s.lan_tcp.remove(&p); }
                    for &p in &sp.udp { s.lan_udp.remove(&p); }
                });
                println!("[KIKKO LAN AIRLOCK] CLOSED — {}.", sp.label);
            }
            0
        }
        "toggle" => {
            let target = args.get(1).map(String::as_str).unwrap_or("localsend");
            let Some(sp) = resolve_lan_spec(target) else {
                eprintln!("kikko-lan: unknown target '{}'", target);
                return 2;
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "lan", &["toggle".into(), target.into()]);
            }
            let fam = cfg.nft_family_id();
            let cur_tcp: BTreeSet<u16> = nft_netlink_dump_set("app_tcp_allowed_ports", fam)
                .unwrap_or_default()
                .into_iter()
                .map(|e| e.port)
                .collect();
            let cur_udp: BTreeSet<u16> = nft_netlink_dump_set("app_udp_allowed_ports", fam)
                .unwrap_or_default()
                .into_iter()
                .map(|e| e.port)
                .collect();
            let all_open = sp.tcp.iter().all(|p| cur_tcp.contains(p))
                && sp.udp.iter().all(|p| cur_udp.contains(p));
            if all_open {
                handle_lan(cfg, &["down".into(), target.into()])
            } else {
                handle_lan(cfg, &["up".into(), target.into()])
            }
        }
        "-h" | "--help" | "help" => {
            crate::ctl::print_mode_help("lan");
            0
        }
        other => {
            eprintln!("kikko-lan: unknown subcommand '{}'", other);
            2
        }
    }
}

// =============================================================================
// Systemd `nft-sync` Hook (`--mode=nft-sync <action> [instance]`)
// =============================================================================

pub fn handle_nft_sync(cfg: &CtlConfig, args: &[String]) -> i32 {
    let action = args.first().map(String::as_str).unwrap_or("sync");
    let inst = args.get(1).map(String::as_str).unwrap_or("");
    let units = vec![
        "nftables.service".into(),
        "sshd.service".into(),
        "sshd-sftp.service".into(),
        "kikko-app-vm@app-localsend.service".into(),
    ];
    let st = batch_unit_states(cfg, &units);
    let nft_ready = unit_active_or_starting(st.get("nftables.service").map(String::as_str).unwrap_or(""));
    let ssh_up = unit_active_or_starting(st.get("sshd.service").map(String::as_str).unwrap_or(""))
        || unit_active_or_starting(st.get("sshd-sftp.service").map(String::as_str).unwrap_or(""));
    let localsend_up = unit_active_or_starting(
        st.get("kikko-app-vm@app-localsend.service").map(String::as_str).unwrap_or(""),
    );
    let fam = cfg.nft_family_id();

    if !nft_ready {
        return 0;
    }

    match action {
        "open" => {
            let _ = nft_netlink_open_ssh(cfg.ssh_port, None, false, fam);
        }
        "close" => {
            if !ssh_up {
                let _ = nft_netlink_flush_ssh(fam);
                update_airlock_state(cfg, |s| s.ssh = None);
            }
        }
        "app-open" => {
            if matches!(inst, "app-localsend" | "localsend") {
                if let Some(sp) = resolve_lan_spec("localsend") {
                    let _ = lan_open_spec(cfg, &sp, None);
                }
            }
        }
        "app-close" => {
            if matches!(inst, "app-localsend" | "localsend") && !localsend_up {
                if let Some(sp) = resolve_lan_spec("localsend") {
                    let _ = lan_close_spec(cfg, &sp);
                    update_airlock_state(cfg, |s| {
                        s.lan_tcp.remove(&53317);
                        s.lan_udp.remove(&53317);
                    });
                }
            }
        }
        _ => {
            let persisted = load_airlock_state(cfg);
            let plan = compute_airlock_restore_plan(&persisted, sys::monotonic_ms(), ssh_up, localsend_up);
            let cur_ssh_open = match nft_netlink_dump_set("ssh_allowed_ports", fam) {
                Ok(v) => v.iter().any(|e| e.port == cfg.ssh_port),
                // Fail closed when Netlink dump fails: treat port as open so !plan.ssh.open triggers Flush.
                Err(_) => !plan.ssh.open,
            };
            match plan_nft_sync_ssh_op(&plan.ssh, cur_ssh_open) {
                NftSyncSshOp::Flush => { let _ = nft_netlink_flush_ssh(fam); }
                NftSyncSshOp::Replace(ms) => { let _ = nft_netlink_open_ssh(cfg.ssh_port, Some(ms), true, fam); }
                NftSyncSshOp::Open => { let _ = nft_netlink_open_ssh(cfg.ssh_port, None, false, fam); }
                NftSyncSshOp::Noop => {}
            }
            let cur_tcp: BTreeSet<u16> = nft_netlink_dump_set("app_tcp_allowed_ports", fam)
                .unwrap_or_default()
                .into_iter()
                .map(|e| e.port)
                .collect();
            let cur_udp: BTreeSet<u16> = nft_netlink_dump_set("app_udp_allowed_ports", fam)
                .unwrap_or_default()
                .into_iter()
                .map(|e| e.port)
                .collect();
            let mut ops = Vec::new();
            for (&p, &ttl) in &plan.lan_tcp {
                if !cur_tcp.contains(&p) {
                    ops.push(NftBatchOp::Del { set: "app_tcp_allowed_ports".into(), ports: vec![p] });
                    ops.push(NftBatchOp::Add { set: "app_tcp_allowed_ports".into(), ports: vec![p], ttl_ms: ttl });
                }
            }
            for (&p, &ttl) in &plan.lan_udp {
                if !cur_udp.contains(&p) {
                    ops.push(NftBatchOp::Del { set: "app_udp_allowed_ports".into(), ports: vec![p] });
                    ops.push(NftBatchOp::Add { set: "app_udp_allowed_ports".into(), ports: vec![p], ttl_ms: ttl });
                }
            }
            if !ops.is_empty() {
                let _ = nft_netlink_apply_ops(&ops, fam);
            }
        }
    }
    0
}

// =============================================================================
// `/tmp` `noexec` <-> `exec` Airlock (`kikko-tmp`, `kikko-ctl tmp`)
// =============================================================================

pub fn print_tmp_status(cfg: &CtlConfig) {
    let noexec = match sys::mount_flags(Path::new("/tmp")) {
        Some(mf) => mf.noexec,
        None => fs::read_to_string("/proc/mounts")
            .map(|m| {
                m.lines().any(|ln| {
                    let cols: Vec<&str> = ln.split_whitespace().collect();
                    cols.len() >= 4 && cols[1] == "/tmp" && cols[3].split(',').any(|o| o == "noexec")
                })
            })
            .unwrap_or(true),
    };
    let timer_up = unit_state(cfg, "kikko-tmp-window-expiry.timer") == "active";
    if noexec {
        println!("  /tmp Exec Airlock         : LOCKED (nodev,nosuid,noexec)");
    } else if timer_up {
        println!("  /tmp Exec Airlock         : OPEN (nodev,nosuid,exec, timed window active)");
    } else {
        println!("  /tmp Exec Airlock         : OPEN (nodev,nosuid,exec, unbounded)");
    }
}

pub fn handle_tmp(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("status");
    match sub {
        "status" => {
            print_tmp_status(cfg);
            0
        }
        "up" | "exec" | "on" | "open" => {
            let ttl = match parse_ttl_args(&args[1..]) {
                Ok(t) => t,
                Err(e) => { eprintln!("kikko-tmp: {}", e); return 2; }
            };
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "tmp", args);
            }
            stop_expiry_timer(cfg, "kikko-tmp-window-expiry");
            if let Err(e) = remount_tmp_exec(true) {
                eprintln!("kikko-tmp: {}", e.message);
                return 1;
            }
            if let Some((dur, _)) = &ttl {
                let srun = bin_of(cfg, "systemdRun", "systemd-run");
                let ctl_bin = bin_of(cfg, "kikkoCtl", "/run/current-system/sw/bin/kikko-ctl");
                let ok = run_capture(
                    &[
                        srun,
                        "--quiet".into(),
                        "--collect".into(),
                        "--unit=kikko-tmp-window-expiry".into(),
                        format!("--on-active={}", dur),
                        ctl_bin,
                        "--mode=tmp".into(),
                        "down".into(),
                    ],
                    None,
                    None,
                )
                .map(|o| o.exit_code == 0)
                .unwrap_or(false);
                if !ok {
                    let _ = remount_tmp_exec(false);
                    eprintln!("kikko-tmp: failed to arm expiry timer; /tmp re-locked.");
                    return 1;
                }
            }
            println!(
                "[KIKKO /TMP AIRLOCK] OPEN — /tmp remounted nodev,nosuid,exec ({}).",
                ttl.as_ref().map(|(d, _)| format!("TTL {}", d)).unwrap_or_else(|| "unbounded".into())
            );
            0
        }
        "window" => {
            if args.len() > 2 {
                eprintln!("Usage: kikko-tmp window [duration]");
                return 2;
            }
            let dur = args.get(1).map(String::as_str).unwrap_or("15m");
            if duration_to_ms(dur).is_none() {
                eprintln!("kikko-tmp: invalid duration '{}'", dur);
                return 2;
            }
            handle_tmp(cfg, &["up".into(), "--ttl".into(), dur.into()])
        }
        "down" | "noexec" | "off" | "close" | "lock" => {
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "tmp", &["down".into()]);
            }
            stop_expiry_timer(cfg, "kikko-tmp-window-expiry");
            if let Err(e) = remount_tmp_exec(false) {
                eprintln!("kikko-tmp: {}", e.message);
                return 1;
            }
            println!("[KIKKO /TMP AIRLOCK] LOCKED — /tmp remounted nodev,nosuid,noexec.");
            0
        }
        "toggle" => {
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "tmp", &["toggle".into()]);
            }
            let locked = sys::mount_flags(Path::new("/tmp")).map(|m| m.noexec).unwrap_or(true);
            if locked {
                handle_tmp(cfg, &["up".into()])
            } else {
                handle_tmp(cfg, &["down".into()])
            }
        }
        "-h" | "--help" | "help" => {
            crate::ctl::print_mode_help("tmp");
            0
        }
        other => {
            eprintln!("kikko-tmp: unknown subcommand '{}'", other);
            2
        }
    }
}

// =============================================================================
// WireGuard Server Routing + TOML-Aware `dnscrypt-proxy` Rewriter (`kikko-ctl wg`)
// =============================================================================

const WG_INCLUDE_PAIRS: [(&str, &str); 4] = [
    ("/etc/nftables/wireguard/constants/wireguard.nft", "/etc/nftables/includes/constants/wireguard.nft"),
    ("/etc/nftables/wireguard/table/wireguard.nft", "/etc/nftables/includes/table/wireguard.nft"),
    ("/etc/nftables/wireguard/table/inet/filter/forward/wireguard.nft", "/etc/nftables/includes/table/inet/filter/forward/wireguard.nft"),
    ("/etc/nftables/wireguard/table/inet/filter/input/wireguard.nft", "/etc/nftables/includes/table/inet/filter/input/wireguard.nft"),
];

const WG_CLEANUP_LINKS: [&str; 6] = [
    "/etc/nftables/includes/constants/wireguard.nft",
    "/etc/nftables/includes/table/wireguard.nft",
    "/etc/nftables/includes/table/inet/filter/forward/wireguard.nft",
    "/etc/nftables/includes/table/inet/filter/input/wireguard.nft",
    "/etc/nftables/includes/table/ip/filter/forward/wireguard.nft",
    "/etc/nftables/includes/table/ip/filter/input/wireguard.nft",
];

const WG_DNS_DROPIN_PATH: &str = "/run/systemd/system/dnscrypt-proxy.service.d/kikko-wireguard.conf";
const WG_DNS_TOML_PATH: &str = "/run/kikko-wireguard/dnscrypt-proxy.toml";

pub fn valid_wg_dns_addr(addr: &str) -> bool {
    if addr.is_empty() || addr.len() > 64 {
        return false;
    }
    let parse_strict_port = |s: &str| -> bool {
        !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) && s.parse::<u16>().map(|p| p > 0).unwrap_or(false)
    };
    if let Some(rest) = addr.strip_prefix('[') {
        let Some((ip6, port_s)) = rest.split_once("]:") else { return false; };
        if !(2..=45).contains(&ip6.len())
            || !ip6.contains(':')
            || !ip6.bytes().all(|b| b.is_ascii_hexdigit() || b == b':' || b == b'.')
        {
            return false;
        }
        return parse_strict_port(port_s);
    }
    let Some((ip4, port_s)) = addr.rsplit_once(':') else { return false; };
    let octs: Vec<&str> = ip4.split('.').collect();
    if octs.len() != 4
        || !octs.iter().all(|o| !o.is_empty() && o.bytes().all(|b| b.is_ascii_digit()) && o.parse::<u8>().is_ok())
    {
        return false;
    }
    parse_strict_port(port_s)
}

/// Skip a TOML multiline string (`"""..."""` or `'''...'''`) starting right AFTER the opening
/// 3 quotes, handling TOML's 4- and 5-quote closing sequences (`""""`, `"""""`, `''''`, `'''''`).
fn skip_toml_multiline(bytes: &[u8], mut pos: usize, q: u8, escape_bs: bool) -> usize {
    let n = bytes.len();
    while pos < n {
        if escape_bs && bytes[pos] == b'\\' && pos + 1 < n {
            pos += 2;
            continue;
        }
        if bytes[pos] == q && pos + 2 < n && bytes[pos + 1] == q && bytes[pos + 2] == q {
            let mut run = 3usize;
            while pos + run < n && bytes[pos + run] == q && run < 5 {
                run += 1;
            }
            return pos + run;
        }
        pos += 1;
    }
    n
}

/// TOML-aware top-level `listen_addresses = [...]` rewriter: tracks `[table]` sections and skips
/// `#` comments and TOML strings (`"""..."""`, `'''...'''`, `"..."`, `'...'`) so table keys,
/// multiline strings, and `custom_listen_addresses` are never touched, idempotently appending `addr`.
pub fn rewrite_dnscrypt_toml(src: &str, addr: &str) -> String {
    let bytes = src.as_bytes();
    let n = bytes.len();
    let mut i = 0usize;
    let mut line_start = true;
    let mut in_root_table = true;
    let mut found_range: Option<(usize, usize, Vec<String>)> = None;

    while i < n {
        if line_start {
            let mut j = i;
            while j < n && (bytes[j] == b' ' || bytes[j] == b'\t') {
                j += 1;
            }
            if j < n && bytes[j] == b'[' {
                // Entering a TOML [table] or [[array_of_tables]] section; stop matching root keys.
                in_root_table = false;
            } else if in_root_table && bytes[j..].starts_with(b"listen_addresses") {
                let mut k = j + "listen_addresses".len();
                while k < n && (bytes[k] == b' ' || bytes[k] == b'\t') {
                    k += 1;
                }
                if k < n && bytes[k] == b'=' {
                    k += 1;
                    while k < n && (bytes[k] == b' ' || bytes[k] == b'\t') {
                        k += 1;
                    }
                    if k < n && bytes[k] == b'[' {
                        // Scan balanced array skipping strings (single & multiline) and comments
                        let arr_start = k;
                        k += 1;
                        let mut items: Vec<String> = Vec::new();
                        let mut closed = false;
                        while k < n {
                            match bytes[k] {
                                b']' => {
                                    k += 1;
                                    closed = true;
                                    break;
                                }
                                b'#' => {
                                    while k < n && bytes[k] != b'\n' { k += 1; }
                                }
                                b'\'' | b'"' => {
                                    let q = bytes[k];
                                    if k + 2 < n && bytes[k + 1] == q && bytes[k + 2] == q {
                                        let s0 = k + 3;
                                        let end = skip_toml_multiline(bytes, s0, q, q == b'"');
                                        if end >= s0 + 3 {
                                            if let Ok(s) = std::str::from_utf8(&bytes[s0..end - 3]) {
                                                let trimmed = s.strip_prefix('\n').or_else(|| s.strip_prefix("\r\n")).unwrap_or(s);
                                                items.push(trimmed.to_string());
                                            }
                                        }
                                        k = end;
                                    } else {
                                        k += 1;
                                        let s0 = k;
                                        while k < n && bytes[k] != q {
                                            if q == b'"' && bytes[k] == b'\\' && k + 1 < n {
                                                k += 2;
                                            } else {
                                                k += 1;
                                            }
                                        }
                                        if k < n {
                                            if let Ok(s) = std::str::from_utf8(&bytes[s0..k]) {
                                                items.push(s.to_string());
                                            }
                                            k += 1;
                                        }
                                    }
                                }
                                _ => { k += 1; }
                            }
                        }
                        if closed {
                            found_range = Some((arr_start, k, items));
                            break;
                        }
                    }
                }
            }
            line_start = false;
        }

        // Advance while properly skipping TOML strings (including 4/5-quote closings) and comments
        if bytes[i..].starts_with(b"\"\"\"") {
            i = skip_toml_multiline(bytes, i + 3, b'"', true);
        } else if bytes[i..].starts_with(b"'''") {
            i = skip_toml_multiline(bytes, i + 3, b'\'', false);
        } else if bytes[i] == b'"' {
            i += 1;
            while i < n && bytes[i] != b'"' {
                if bytes[i] == b'\\' && i + 1 < n { i += 2; } else { i += 1; }
            }
            if i < n { i += 1; }
        } else if bytes[i] == b'\'' {
            i += 1;
            while i < n && bytes[i] != b'\'' { i += 1; }
            if i < n { i += 1; }
        } else if bytes[i] == b'#' {
            while i < n && bytes[i] != b'\n' { i += 1; }
        } else if bytes[i] == b'\n' {
            i += 1;
            line_start = true;
        } else {
            i += 1;
        }
    }

    if let Some((start, end, mut items)) = found_range {
        if !items.iter().any(|x| x == addr) {
            items.push(addr.to_string());
        }
        let encoded: Vec<String> = items.iter().map(|s| kikko_json::encode_str(s)).collect();
        let replacement = format!("[{}]", encoded.join(", "));
        let mut out = String::with_capacity(src.len() + replacement.len());
        out.push_str(&src[..start]);
        out.push_str(&replacement);
        out.push_str(&src[end..]);
        out
    } else if addr == "127.0.0.1:53" {
        format!("listen_addresses = [\"127.0.0.1:53\"]\n{}", src)
    } else {
        format!("listen_addresses = [\"127.0.0.1:53\", {}]\n{}", kikko_json::encode_str(addr), src)
    }
}

fn disable_wg_forwarding_sysctls() {
    let _ = fs::write("/proc/sys/net/ipv4/ip_forward", "0");
    let _ = fs::write("/proc/sys/net/ipv4/conf/all/forwarding", "0");
    let _ = fs::write("/proc/sys/net/ipv4/ip_dynaddr", "0");
    if Path::new("/proc/sys/net/ipv6/conf/all/forwarding").exists() {
        let _ = fs::write("/proc/sys/net/ipv6/conf/all/forwarding", "0");
    }
}

fn atomic_write_0644(path: &Path, content: &str) -> Result<(), String> {
    let tmp = PathBuf::from(format!("{}.tmp-{}", path.display(), unsafe { sys::getpid() }));
    fs::write(&tmp, content).map_err(|e| e.to_string())?;
    let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o644));
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        e.to_string()
    })
}

pub fn handle_wg(cfg: &CtlConfig, args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("status");
    match sub {
        "status" => {
            let ip_fwd = fs::read_to_string("/proc/sys/net/ipv4/ip_forward").unwrap_or_else(|_| "?".into());
            let all_fwd = fs::read_to_string("/proc/sys/net/ipv4/conf/all/forwarding").unwrap_or_else(|_| "?".into());
            println!("  IPv4 ip_forward           : {}", ip_fwd.trim());
            println!("  IPv4 conf.all.forwarding  : {}", all_fwd.trim());
            if sys::current_euid() == 0 {
                let active_links = WG_INCLUDE_PAIRS
                    .iter()
                    .filter(|(_, dst)| fs::symlink_metadata(dst).map(|m| m.file_type().is_symlink()).unwrap_or(false))
                    .count();
                println!("  WireGuard nft includes    : {}/4 active", active_links);
            } else {
                println!("  WireGuard nft includes    : run '{}' as root to inspect", cfg.priv_cmd);
            }
            let dropin = Path::new(WG_DNS_DROPIN_PATH).exists();
            let dns_st = unit_state(cfg, "dnscrypt-proxy.service");
            println!("  dnscrypt-proxy WG drop-in : {} ({})", if dropin { "present" } else { "absent" }, dns_st);
            0
        }
        "up" => {
            let listen_addr = args.get(1).map(String::as_str).unwrap_or("10.192.122.1:53");
            if !valid_wg_dns_addr(listen_addr) {
                eprintln!("kikko-wg: invalid DNS listen address '{}'", listen_addr);
                return 2;
            }
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "wg", &["up".into(), listen_addr.into()]);
            }
            let nft_conf = fs::read_to_string("/etc/nftables.conf").unwrap_or_default();
            if !nft_conf.contains("/etc/nftables/includes/") {
                eprintln!("kikko-wg: /etc/nftables.conf does not include /etc/nftables/includes/ (enable system.enableNftIncludes = true).");
                return 1;
            }
            for (src, _) in &WG_INCLUDE_PAIRS {
                if !Path::new(src).is_file() {
                    eprintln!("kikko-wg: missing WireGuard nft include source {}", src);
                    return 1;
                }
            }
            let modprobe = bin_of(cfg, "modprobe", "modprobe");
            for m in ["wireguard", "nft_nat", "nft_masq", "nft_chain_nat"] {
                let _ = run_capture(&[modprobe.clone(), m.into()], None, None);
            }
            if fs::write("/proc/sys/net/ipv4/ip_forward", "1").is_err()
                || fs::write("/proc/sys/net/ipv4/conf/all/forwarding", "1").is_err()
                || fs::write("/proc/sys/net/ipv4/ip_dynaddr", "7").is_err()
            {
                disable_wg_forwarding_sysctls();
                eprintln!("kikko-wg: failed to enable IPv4 forwarding sysctls");
                return 1;
            }
            if Path::new("/proc/sys/net/ipv6/conf/all/forwarding").exists() {
                let _ = fs::write("/proc/sys/net/ipv6/conf/all/forwarding", "1");
            }
            for (src, dst) in &WG_INCLUDE_PAIRS {
                let dp = Path::new(dst);
                if let Some(parent) = dp.parent() {
                    let _ = fs::create_dir_all(parent);
                    let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o750));
                }
                let tmp = PathBuf::from(format!("{}.tmp-{}", dst, unsafe { sys::getpid() }));
                let _ = fs::remove_file(&tmp);
                if symlink(src, &tmp).is_err() || fs::rename(&tmp, dp).is_err() {
                    let _ = fs::remove_file(&tmp);
                    for l in &WG_CLEANUP_LINKS { let _ = fs::remove_file(l); }
                    disable_wg_forwarding_sysctls();
                    eprintln!("kikko-wg: failed to link {} -> {}", src, dst);
                    return 1;
                }
            }
            if let Err(e) = airlock_reload(cfg) {
                for l in &WG_CLEANUP_LINKS { let _ = fs::remove_file(l); }
                disable_wg_forwarding_sysctls();
                eprintln!("kikko-wg: nftables reload failed: {}", e);
                return 1;
            }

            let base_toml = if Path::new("/etc/dnscrypt-proxy/kikko-base.toml").is_file() {
                Some("/etc/dnscrypt-proxy/kikko-base.toml".to_string())
            } else if !cfg.dnscrypt_base_toml.is_empty() && Path::new(&cfg.dnscrypt_base_toml).is_file() {
                Some(cfg.dnscrypt_base_toml.clone())
            } else {
                None
            };
            if let Some(bt) = base_toml {
                let Ok(src_toml) = fs::read_to_string(&bt) else {
                    eprintln!("kikko-wg: failed to read {}", bt);
                    return 1;
                };
                let rewritten = rewrite_dnscrypt_toml(&src_toml, listen_addr);
                let _ = fs::create_dir_all("/run/kikko-wireguard");
                let _ = fs::set_permissions("/run/kikko-wireguard", fs::Permissions::from_mode(0o755));
                let _ = fs::create_dir_all("/run/systemd/system/dnscrypt-proxy.service.d");
                let _ = fs::set_permissions("/run/systemd/system/dnscrypt-proxy.service.d", fs::Permissions::from_mode(0o755));
                if let Err(e) = atomic_write_0644(Path::new(WG_DNS_TOML_PATH), &rewritten) {
                    eprintln!("kikko-wg: failed writing {}: {}", WG_DNS_TOML_PATH, e);
                    return 1;
                }
                let dns_bin = bin_of(cfg, "dnscryptProxy", "dnscrypt-proxy");
                let dropin = format!(
                    "[Service]\nBindReadOnlyPaths={}\nExecStart=\nExecStart={} -config {}\n",
                    WG_DNS_TOML_PATH, dns_bin, WG_DNS_TOML_PATH
                );
                if let Err(e) = atomic_write_0644(Path::new(WG_DNS_DROPIN_PATH), &dropin) {
                    eprintln!("kikko-wg: failed writing {}: {}", WG_DNS_DROPIN_PATH, e);
                    return 1;
                }
                let sc = bin_of(cfg, "systemctl", "systemctl");
                let r1 = run_capture(&[sc.clone(), "daemon-reload".into()], None, None);
                let r2 = run_capture(&[sc, "restart".into(), "dnscrypt-proxy.service".into()], None, None);
                if !r1.map(|o| o.exit_code == 0).unwrap_or(false) || !r2.map(|o| o.exit_code == 0).unwrap_or(false) {
                    eprintln!("kikko-wg: failed restarting dnscrypt-proxy.service");
                    return 1;
                }
            }
            println!("[KIKKO WG] WireGuard server routing, nftables includes, and dnscrypt-proxy ({}) enabled.", listen_addr);
            0
        }
        "down" => {
            if sys::current_euid() != 0 {
                return reexec_as_root(cfg, "wg", &["down".into()]);
            }
            for l in &WG_CLEANUP_LINKS {
                let _ = fs::remove_file(l);
            }
            let _ = airlock_reload(cfg);
            disable_wg_forwarding_sysctls();
            if Path::new(WG_DNS_DROPIN_PATH).exists() || Path::new("/run/kikko-wireguard").exists() {
                let _ = fs::remove_file(WG_DNS_DROPIN_PATH);
                let _ = fs::remove_file(WG_DNS_TOML_PATH);
                let _ = fs::remove_dir("/run/kikko-wireguard");
                let sc = bin_of(cfg, "systemctl", "systemctl");
                let _ = run_capture(&[sc.clone(), "daemon-reload".into()], None, None);
                let _ = run_capture(&[sc, "restart".into(), "dnscrypt-proxy.service".into()], None, None);
            }
            println!("[KIKKO WG] WireGuard server routing disabled; non-router sysctls and stock dnscrypt-proxy restored.");
            0
        }
        "-h" | "--help" | "help" => {
            crate::ctl::print_mode_help("wg");
            0
        }
        other => {
            eprintln!("kikko-wg: unknown subcommand '{}'", other);
            2
        }
    }
}

pub fn run_airlock_self_test() -> Result<(), String> {
    if resolve_lan_spec("localsend").is_none()
        || resolve_lan_spec("syncthing").is_none()
        || resolve_lan_spec("tcp/8080").is_none()
        || resolve_lan_spec("8080").is_some()
    {
        return Err("resolve_lan_spec failed".into());
    }
    if !valid_wg_dns_addr("10.192.122.1:53")
        || !valid_wg_dns_addr("[fd00::1]:53")
        || valid_wg_dns_addr("999.0.0.1:53")
        || valid_wg_dns_addr("+10.192.122.1:+53")
        || valid_wg_dns_addr("[::1]:+53")
    {
        return Err("valid_wg_dns_addr failed".into());
    }
    let toml_in = "# listen_addresses = ['fake']\ncustom_listen_addresses = ['1.2.3.4:53']\nmsg = \"\"\"quote\"\"\"\"\nlisten_addresses = ['127.0.0.1:53']\n[sources]\nlisten_addresses = ['9.9.9.9:53']\n";
    let toml_out = rewrite_dnscrypt_toml(toml_in, "10.192.122.1:53");
    if !toml_out.contains("listen_addresses = [\"127.0.0.1:53\", \"10.192.122.1:53\"]")
        || !toml_out.contains("custom_listen_addresses = ['1.2.3.4:53']")
        || !toml_out.contains("[sources]\nlisten_addresses = ['9.9.9.9:53']")
    {
        return Err(format!("rewrite_dnscrypt_toml mismatch:\n{}", toml_out));
    }
    // Fail-closed airlock-state.json decoding: wrong schemaVersion, 0, null, or negative must NEVER become Unbounded.
    let bad_ver = decode_airlock_state_json(r#"{"schemaVersion":1,"ssh":{"open":true,"expiresMonoMs":"unbounded"}}"#);
    let bad_zero = decode_airlock_state_json(r#"{"schemaVersion":2,"ssh":{"open":true,"expiresMonoMs":0},"lanTcp":{"8080":0,"+80":"unbounded"}}"#);
    let bad_null = decode_airlock_state_json(r#"{"schemaVersion":2,"ssh":{"open":true,"expiresMonoMs":null},"lanUdp":{"53317":null}}"#);
    if bad_ver.ssh.is_some() || bad_zero.ssh.is_some() || !bad_zero.lan_tcp.is_empty() || bad_null.ssh.is_some() || !bad_null.lan_udp.is_empty() {
        return Err("decode_airlock_state_json failed open on malformed/expired state".into());
    }
    let mut st = AirlockState::default();
    st.ssh = Some(Expiry::MonoMs(5000));
    st.lan_tcp.insert(8080, Expiry::MonoMs(9000));
    let enc = encode_airlock_state_json(&st);
    let dec = decode_airlock_state_json(&enc);
    if dec != st {
        return Err("airlock state JSON roundtrip mismatch".into());
    }
    let plan = compute_airlock_restore_plan(&st, 2000, true, true);
    if plan.ssh.ttl_ms != Some(3000) || plan.lan_tcp.get(&53317) != Some(&None) {
        return Err("compute_airlock_restore_plan mismatch".into());
    }
    if plan_nft_sync_ssh_op(&plan.ssh, true) != NftSyncSshOp::Replace(3000) {
        return Err("plan_nft_sync_ssh_op mismatch".into());
    }
    Ok(())
}
