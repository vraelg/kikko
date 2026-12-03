//! Multi-hypervisor VM launcher (`start-ai-vm`, `start-app-vm`), closure staging
//! (`prepare-closure-store`, `gc-closure-stores`), and graceful ACPI stop (`acpi-stop`).

use std::collections::BTreeSet;
use std::ffi::c_ulong;
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{PermissionsExt, symlink as unix_symlink};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use kikko_sys::{self as sys, FICLONE, WaitPathKind};

use crate::config::{
    self, ETC_KIKKO_DIR, RuntimeConfig, VM_RUNTIME_JSON, VmManifest, bin_of,
    load_app_manifest, load_runtime_config, load_sandbox_manifest, valid_instance_name,
    valid_profile_key, write_booted_json,
};
use crate::proc_util::{
    SpawnOpts, ensure_dir, fd_read_bounded, fd_read_line, fd_write_all, flock_lock_file,
    flock_unlock_file, kill_pid, run_capture, socket_exists, spawn_detached, supervise,
    supervise_helpers_group, supervise_helpers_teardown,
};

const CLOSURES_ROOT: &str = "/nix/.kikko-vm-closures";
const CLOSURES_GC_LOCK: &str = "/nix/.kikko-vm-closures/.gc-lock";
const VMM_STORES_ROOT: &str = "/nix/.kikko-vmm-stores";
const VMM_STORES_GC_LOCK: &str = "/nix/.kikko-vmm-stores/.gc-lock";

pub fn compute_guest_vcpus(host_cpus: u64, max_cpu_pct: u64) -> u64 {
    let hc = host_cpus.max(1);
    let pct = max_cpu_pct.clamp(1, 100);
    let scaled = (hc.saturating_mul(pct).saturating_add(99)) / 100;
    scaled.max(2)
}

pub fn compute_guest_mem_mib(host_mem_kib: u64, max_ram_pct: u64, min_mib: u64) -> u64 {
    let pct = max_ram_pct.clamp(1, 100) as u128;
    let scaled = ((host_mem_kib as u128) * pct) / (100u128 * 1024u128);
    (scaled as u64).max(min_mib)
}

pub fn udp_forwards_port(fwd_udp: &str, port_str: &str) -> bool {
    if fwd_udp.is_empty() || port_str.is_empty() {
        return false;
    }
    fwd_udp.split(',').any(|tok| tok.trim() == port_str)
}

pub fn build_guest_cmdline(vm: &VmManifest, rt: &RuntimeConfig, is_app: bool) -> String {
    let kparams_path = Path::new(&vm.toplevel).join("kernel-params");
    let extra_kparams_raw = fs::read_to_string(&kparams_path)
        .ok()
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let extra_kparams = if extra_kparams_raw.is_empty() {
        String::new()
    } else {
        format!(" {}", extra_kparams_raw)
    };

    let serial_str = if vm.serial_console {
        "console=ttyS0,115200n8"
    } else {
        "quiet loglevel=0"
    };
    let ipv6_str = if rt.disable_ipv6 && !extra_kparams.contains("ipv6.disable=1") {
        " ipv6.disable=1"
    } else {
        ""
    };

    let vm_id = if is_app { vm.app_key.as_str() } else { vm.id.as_str() };
    let vm_role = if is_app { vm.app_key.as_str() } else { vm.role.as_str() };
    let audio_port = vm.audio_port.unwrap_or(if is_app { 6200 } else { 110_001 });
    let fido2_port = vm.fido2_port.unwrap_or(if is_app { 7200 } else { 210_001 });
    let clip_port = vm.clip_port;
    let dev_preview_arg = if !vm.dev_preview_ports.is_empty() {
        let dp = vm.dev_preview_port.unwrap_or(if is_app { 9200 } else { 410_001 });
        format!(" kikko.dev_preview_port={}", dp)
    } else {
        String::new()
    };
    let ephemeral_arg = if vm.ephemeral { " kikko.ephemeral=1" } else { "" };

    format!(
        "root=fstab init={}/init {}{}{} kikko.vm_id={} kikko.vm_role={} kikko.vsock_port={} kikko.audio_port={} kikko.fido2_port={} kikko.clip_port={}{}{} kikko.fwd_tcp={} kikko.fwd_udp={} regInfo=/nix/store/nix-path-registration",
        vm.toplevel,
        serial_str,
        ipv6_str,
        extra_kparams,
        vm_id,
        vm_role,
        vm.vsock_port,
        audio_port,
        fido2_port,
        clip_port,
        dev_preview_arg,
        ephemeral_arg,
        vm.fwd_tcp,
        vm.fwd_udp,
    )
}

fn is_hex_n(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn valid_hw_usb(s: &str) -> bool {
    let Some((vid, pid)) = s.split_once(':') else {
        return false;
    };
    is_hex_n(vid, 4) && is_hex_n(pid, 4)
}

pub fn valid_hw_serial(s: &str) -> bool {
    let suffix = s
        .strip_prefix("/dev/ttyUSB")
        .or_else(|| s.strip_prefix("/dev/ttyACM"));
    matches!(suffix, Some(d) if !d.is_empty() && d.len() <= 4 && d.bytes().all(|b| b.is_ascii_digit()))
}

pub fn valid_hw_vfio_pci(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.len() != 12 {
        return false;
    }
    bytes[4] == b':'
        && bytes[7] == b':'
        && bytes[10] == b'.'
        && is_hex_n(&s[0..4], 4)
        && is_hex_n(&s[5..7], 2)
        && is_hex_n(&s[8..10], 2)
        && matches!(bytes[11], b'0'..=b'7')
}

pub fn build_qemu_hardware_args(vm: &VmManifest) -> Result<Vec<String>, String> {
    let mut args = Vec::new();
    if !vm.hw_usb.is_empty() {
        args.push("-device".into());
        args.push("qemu-xhci,id=xhci".into());
        for pair in &vm.hw_usb {
            if !valid_hw_usb(pair) {
                return Err(format!("invalid hardware.usb spec '{}' (expected VVVV:PPPP hex)", pair));
            }
            let (vid, pid) = pair.split_once(':').unwrap();
            args.push("-device".into());
            args.push(format!("usb-host,bus=xhci.0,vendorid=0x{},productid=0x{}", vid, pid));
        }
    }
    for (idx, dev) in vm.hw_serial.iter().enumerate() {
        if !valid_hw_serial(dev) {
            return Err(format!("invalid hardware.serial path '{}' (expected /dev/ttyUSB* or /dev/ttyACM*)", dev));
        }
        let cid = format!("hwser{}", idx);
        args.push("-chardev".into());
        args.push(format!("serial,id={},path={}", cid, dev));
        args.push("-device".into());
        args.push(format!("virtserialport,chardev={},name=kikko.serial.{}", cid, idx));
    }
    for bdf in &vm.hw_vfio_pci {
        if !valid_hw_vfio_pci(bdf) {
            return Err(format!("invalid hardware.vfioPci BDF '{}' (expected DDDD:BB:DD.F)", bdf));
        }
        args.push("-device".into());
        args.push(format!("vfio-pci,host={}", bdf));
    }
    Ok(args)
}

fn ensure_ext4_root_disk(
    rt: &RuntimeConfig,
    disk_img: &Path,
    disk_gib: u64,
    label: &str,
) -> Result<(), String> {
    if disk_img.is_file() {
        return Ok(());
    }
    println!("Creating unencrypted {}G sparse ext4 image for {}...", disk_gib, label);
    let tmp = PathBuf::from(format!("{}.tmp", disk_img.display()));
    let _ = fs::remove_file(&tmp);

    let trunc_bin = bin_of(rt, "truncate", "truncate").to_string();
    let mkfs_bin = bin_of(rt, "mkfsExt4", "mkfs.ext4").to_string();
    let debugfs_bin = bin_of(rt, "debugfs", "debugfs").to_string();
    let tmp_str = tmp.to_string_lossy().to_string();

    let r1 = run_capture(&[trunc_bin, "-s".into(), format!("{}G", disk_gib), tmp_str.clone()], None)
        .ok_or_else(|| "failed to execute truncate".to_string())?;
    if r1.exit_code != 0 {
        let _ = fs::remove_file(&tmp);
        return Err(format!("truncate failed: {}", r1.stderr.trim()));
    }

    let r2 = run_capture(
        &[
            mkfs_bin,
            "-F".into(),
            "-L".into(),
            "nixos".into(),
            "-E".into(),
            "root_owner=0:0,root_perms=0755".into(),
            tmp_str.clone(),
        ],
        None,
    )
    .ok_or_else(|| "failed to execute mkfs.ext4".to_string())?;
    if r2.exit_code != 0 {
        let _ = fs::remove_file(&tmp);
        return Err(format!("mkfs.ext4 failed: {}", r2.stderr.trim()));
    }

    let script = b"mkdir /nix\nmkdir /nix/.ro-store\nmkdir /nix/.rw-store\nmkdir /nix/.rw-store/upper\nmkdir /nix/.rw-store/work\nmkdir /nix/store\n";
    let r3 = run_capture(&[debugfs_bin.clone(), "-w".into(), tmp_str.clone()], Some(script))
        .ok_or_else(|| "failed to execute debugfs -w".to_string())?;
    if r3.exit_code != 0 {
        let _ = fs::remove_file(&tmp);
        return Err(format!("debugfs -w failed: {}", r3.stderr.trim()));
    }

    let r4 = run_capture(
        &[debugfs_bin, "-R".into(), "stat /nix/.rw-store/work".into(), tmp_str],
        None,
    )
    .ok_or_else(|| "failed to verify ext4 layout with debugfs".to_string())?;
    if r4.exit_code != 0 || !r4.stdout.contains("Type: directory") {
        let _ = fs::remove_file(&tmp);
        return Err("ext4 overlay mountpoint verification failed (/nix/.rw-store/work missing)".into());
    }

    fs::rename(&tmp, disk_img).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("rename root.ext4.img failed: {}", e)
    })
}

fn spawn_helper_or_abort(helpers: &mut Vec<i32>, prog: &str, argv: &[String]) -> Result<(), String> {
    let opts = SpawnOpts {
        setsid: false,
        null_stdio: false,
        ..SpawnOpts::default()
    };
    match spawn_detached(prog, argv, &opts) {
        Some(pid) => {
            helpers.push(pid);
            Ok(())
        }
        None => {
            supervise_helpers_teardown(helpers);
            Err(format!("failed to spawn helper '{}'", prog))
        }
    }
}

fn helper_exited_early(helpers: &[i32]) -> Option<(i32, i32)> {
    for &h in helpers {
        if h <= 0 {
            continue;
        }
        let mut st: std::ffi::c_int = 0;
        let w = unsafe { sys::waitpid(h, &mut st, sys::WNOHANG) };
        if w == h {
            let code = if sys::w_if_exited(st) {
                sys::w_exit_status(st)
            } else if sys::w_if_signaled(st) {
                128 + sys::w_term_sig(st)
            } else {
                1
            };
            return Some((h, code));
        }
    }
    None
}

fn wait_sock_or_abort(helpers: &[i32], sock: &Path, label: &str) -> Result<(), String> {
    let deadline = std::time::Instant::now() + Duration::from_millis(6000);
    loop {
        if socket_exists(sock) {
            return Ok(());
        }
        if let Some((pid, code)) = helper_exited_early(helpers) {
            supervise_helpers_teardown(helpers);
            return Err(format!(
                "{} helper (pid {}) exited early (status {}) before creating socket {}",
                label,
                pid,
                code,
                sock.display()
            ));
        }
        let now = std::time::Instant::now();
        if now >= deadline {
            supervise_helpers_teardown(helpers);
            return Err(format!("timed out waiting for {} socket: {}", label, sock.display()));
        }
        let slice_ms = deadline.duration_since(now).as_millis().min(100).max(1) as i32;
        if sys::wait_path_inotify(sock, WaitPathKind::Socket, slice_ms, None) {
            return Ok(());
        }
    }
}

fn maybe_spawn_mcast_helper(rt: &RuntimeConfig, fwd_udp: &str, helpers: &mut Vec<i32>) {
    if udp_forwards_port(fwd_udp, "53317") {
        let mcast = bin_of(rt, "kikkoMcastJoin", "");
        if !mcast.is_empty() && Path::new(mcast).exists() {
            let opts = SpawnOpts {
                setsid: false,
                null_stdio: true,
                ..SpawnOpts::default()
            };
            if let Some(pid) = spawn_detached(
                mcast,
                &[mcast.to_string(), "224.0.0.167".to_string()],
                &opts,
            ) {
                helpers.push(pid);
            }
        }
    }
}

const GUEST_DEV_UID: u32 = 1001;
const GUEST_USERS_GID: u32 = 100;

/// Build `virtiofsd` argv for the dedicated `kikko-virtiofs-{vm,app}@` systemd unit:
///
/// 1. Runs with `--sandbox=namespace --seccomp=kill` so every share gets its own isolated
///    `CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNS | CLONE_NEWNET` namespace, `pivot_root`s
///    into `shared_dir`, and lazily unmounts the entire old root (zero `/proc`, `/sys`,
///    `/dev`, `/nix/store`, `/run`, `root.ext4.img`, or sibling shares after startup).
/// 2. Maps unprivileged Host `euid:egid` -> `0:0` inside the user namespace via
///    `--uid-map=:0:<euid>:1:` / `--gid-map=:0:<egid>:1:` (zero `newuidmap` needed), then
///    uses `--translate-uid`/`--translate-gid` so Host files appear to the Guest as
///    `dev:users` (`1001:100`) — or `0:0` for read-only `hardlink-virtiofs` `/nix/store` —
///    and all Guest writes map to inner UID/GID `0` (outer `kikko-vm-<uid>`).
fn build_virtiofsd_argv(
    vfs_bin: &str,
    sock: &Path,
    shared_dir: &Path,
    tag_opt: Option<&str>,
    read_only: bool,
    cache_always: bool,
    is_nix_store: bool,
    host_euid: u32,
    host_egid: u32,
) -> Vec<String> {
    let mut vfs_argv = vec![
        vfs_bin.to_string(),
        format!("--socket-path={}", sock.display()),
        format!("--shared-dir={}", shared_dir.display()),
    ];
    if let Some(tag) = tag_opt {
        vfs_argv.push(format!("--tag={}", tag));
    }
    vfs_argv.extend([
        "--sandbox=namespace".into(),
        "--seccomp=kill".into(),
        "--log-level=error".into(),
    ]);
    if host_euid != 0 {
        vfs_argv.push(format!("--uid-map=:0:{}:1:", host_euid));
        vfs_argv.push(format!("--gid-map=:0:{}:1:", host_egid));
    }
    if read_only {
        vfs_argv.push("--readonly".into());
    }
    if cache_always {
        vfs_argv.push("--cache=always".into());
    } else {
        vfs_argv.push("--cache=auto".into());
    }
    if is_nix_store {
        vfs_argv.push("--translate-uid=squash-host:0:0:4294967295".into());
        vfs_argv.push("--translate-gid=squash-host:0:0:4294967295".into());
    } else {
        vfs_argv.push(format!("--translate-uid=squash-host:0:{}:4294967295", GUEST_DEV_UID));
        vfs_argv.push(format!("--translate-gid=squash-host:0:{}:4294967295", GUEST_USERS_GID));
        if !read_only {
            vfs_argv.push("--translate-uid=squash-guest:0:0:4294967295".into());
            vfs_argv.push("--translate-gid=squash-guest:0:0:4294967295".into());
        }
    }
    vfs_argv
}

fn require_virtiofs_sock(vfs_dir: &Path, sock_name: &str, unit_hint: &str) -> Result<PathBuf, String> {
    let sock = vfs_dir.join(sock_name);
    if !socket_exists(&sock) && !sys::wait_path_inotify(&sock, WaitPathKind::Socket, 5_000, None) {
        return Err(format!(
            "virtiofs socket '{}' missing (ensure {} is active)",
            sock.display(),
            unit_hint
        ));
    }
    Ok(sock)
}

fn qemu_virtiofs_share_args(
    vfs_dir: &Path,
    sock_name: &str,
    tag: &str,
    chr_id: &str,
    unit_hint: &str,
) -> Result<Vec<String>, String> {
    let sock = require_virtiofs_sock(vfs_dir, sock_name, unit_hint)?;
    Ok(vec![
        "-chardev".into(),
        format!("socket,id={},path={}", chr_id, sock.display()),
        "-device".into(),
        format!("vhost-user-fs-pci,queue-size=1024,chardev={},tag={}", chr_id, tag),
    ])
}

/// Dedicated systemd supervisor (`kikko-virtiofs-{vm,app}@%i.service`) spawning one
/// `--sandbox=namespace --seccomp=kill` `virtiofsd` process per share and sending
/// `sd_notify("READY=1\n")` once every socket is live and every child survived `pivot_root`.
pub fn handle_virtiofs_supervisor(args: &[String]) -> i32 {
    let _ = sys::harden_process();
    if args.len() < 2 {
        eprintln!("Usage: kikko-virtiofs-supervisor <sandbox|app> <instance>");
        return 2;
    }
    let kind = args[0].as_str();
    let instance = &args[1];
    let is_app = match kind {
        "sandbox" => false,
        "app" => true,
        _ => {
            eprintln!("kikko-virtiofs-supervisor: expected 'sandbox' or 'app', got '{}'", kind);
            return 2;
        }
    };
    if !valid_instance_name(instance) {
        eprintln!("kikko-virtiofs-supervisor: invalid instance '{}'", instance);
        return 2;
    }
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("kikko-virtiofs-supervisor: {}", e);
            return 1;
        }
    };
    let vm = match if is_app {
        load_app_manifest(instance)
    } else {
        load_sandbox_manifest(instance)
    } {
        Ok(v) => v,
        Err(e) => {
            eprintln!("kikko-virtiofs-supervisor: {}", e);
            return 1;
        }
    };
    let vfs_bin = bin_of(&rt, "virtiofsd", "");
    if vfs_bin.is_empty() || !Path::new(vfs_bin).exists() {
        eprintln!("kikko-virtiofs-supervisor: virtiofsd binary unavailable");
        return 1;
    }

    let slot = if is_app {
        if vm.app_key.is_empty() { instance.clone() } else { vm.app_key.clone() }
    } else {
        instance.clone()
    };
    let vfs_dir = if is_app {
        PathBuf::from(format!("/run/kikko-vfs-app-{}", slot))
    } else {
        PathBuf::from(format!("/run/kikko-vfs-vm-{}", slot))
    };
    let work_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, slot));
    let is_crosvm = is_app && vm.hypervisor == "crosvm";
    let use_virtiofs_ws = vm.workspace_backend == "virtiofs"
        || (is_app && matches!(vm.hypervisor.as_str(), "cloud-hypervisor" | "crosvm"));

    let host_euid = sys::current_euid();
    let host_egid = sys::current_egid();
    let mut helpers: Vec<i32> = Vec::new();
    let mut expected_socks: Vec<(PathBuf, String)> = Vec::new();

    if vm.store_backend == "hardlink-virtiofs" {
        if !valid_profile_key(&vm.profile_key) {
            eprintln!("kikko-virtiofs-supervisor: invalid profileKey '{}'", vm.profile_key);
            return 1;
        }
        let closure_dir = PathBuf::from(format!("{}/{}", CLOSURES_ROOT, vm.profile_key));
        if !closure_dir.join(".ready").is_file() {
            eprintln!(
                "kikko-virtiofs-supervisor: closure store not prepared ({}/.ready missing)",
                closure_dir.display()
            );
            return 1;
        }
        let sock = vfs_dir.join("vfs-ro-store.sock");
        let _ = fs::remove_file(&sock);
        let argv = build_virtiofsd_argv(
            vfs_bin,
            &sock,
            &closure_dir,
            if is_crosvm { Some("kikko_ro_store") } else { None },
            true,
            true,
            true,
            host_euid,
            host_egid,
        );
        if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &argv) {
            eprintln!("kikko-virtiofs-supervisor: {}", e);
            return 1;
        }
        expected_socks.push((sock, "kikko_ro_store".into()));
    }

    if use_virtiofs_ws {
        let _ = ensure_dir(&work_dir, None);
        let sock = vfs_dir.join("vfs-workspace.sock");
        let _ = fs::remove_file(&sock);
        let argv = build_virtiofsd_argv(
            vfs_bin,
            &sock,
            &work_dir,
            if is_crosvm { Some("workspace") } else { None },
            false,
            false,
            false,
            host_euid,
            host_egid,
        );
        if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &argv) {
            eprintln!("kikko-virtiofs-supervisor: {}", e);
            return 1;
        }
        expected_socks.push((sock, "workspace".into()));

        for sh in &vm.ch_shares {
            let sock = vfs_dir.join(format!("vfs-{}.sock", sh.tag));
            let _ = fs::remove_file(&sock);
            let argv = build_virtiofsd_argv(
                vfs_bin,
                &sock,
                Path::new(&sh.host_path),
                if is_crosvm { Some(sh.tag.as_str()) } else { None },
                sh.mode == "ro",
                false,
                false,
                host_euid,
                host_egid,
            );
            if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &argv) {
                eprintln!("kikko-virtiofs-supervisor: {}", e);
                return 1;
            }
            expected_socks.push((sock, sh.tag.clone()));
        }
    }

    if helpers.is_empty() {
        eprintln!("kikko-virtiofs-supervisor: no virtiofs shares configured for '{}'", slot);
        return 1;
    }
    for (sock, label) in &expected_socks {
        if let Err(e) = wait_sock_or_abort(&helpers, sock, &format!("virtiofsd {}", label)) {
            eprintln!("kikko-virtiofs-supervisor: {}", e);
            return 1;
        }
    }
    supervise_helpers_group(&helpers, 25, || {
        if let Err(e) = sys::sd_notify_ready() {
            eprintln!("kikko-virtiofs-supervisor: sd_notify(READY=1) failed (errno {})", e);
        }
    })
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum StageMode {
    /// Prefer CoW reflink (`FICLONE` on `bcachefs`/`xfs`) so Guest store trees share ZERO
    /// Host `/nix/store` inode metadata (`st_nlink`), falling back to `hard_link` -> `copy`.
    FicloneFirst,
    HardlinkFallback,
    CopyFallback,
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum CloneOutcome {
    Cloned,
    PerFileFallback,
    FsUnsupported,
}

fn try_ficlone_file(src: &Path, dst: &Path) -> Result<CloneOutcome, String> {
    let in_f = fs::File::open(src).map_err(|e| format!("open {}: {}", src.display(), e))?;
    let out_f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dst)
        .map_err(|e| format!("create {}: {}", dst.display(), e))?;
    let rc = unsafe { sys::ioctl(out_f.as_raw_fd(), FICLONE, in_f.as_raw_fd() as c_ulong) };
    let err = if rc == 0 { 0 } else { sys::last_errno() };
    if rc == 0 {
        if let Ok(meta) = fs::symlink_metadata(src) {
            let _ = unsafe { sys::fchmod(out_f.as_raw_fd(), meta.permissions().mode() & 0o7777) };
        }
        drop(out_f);
        drop(in_f);
        return Ok(CloneOutcome::Cloned);
    }
    drop(out_f);
    drop(in_f);
    let _ = fs::remove_file(dst);
    // Only downgrade globally when the filesystem itself lacks reflink support;
    // per-file `EINVAL` (e.g. ZFS embedded blocks < recordsize) falls back on that file only.
    if err == sys::EOPNOTSUPP || err == sys::EXDEV || err == sys::ENOSYS || err == sys::ENOTTY {
        Ok(CloneOutcome::FsUnsupported)
    } else {
        Ok(CloneOutcome::PerFileFallback)
    }
}

/// Fast in-process recursive store-path stager (`FICLONE` CoW reflink -> `hard_link` -> `fs::copy`),
/// isolating Host `/nix/store` inode metadata on CoW filesystems (`btrfs`/`bcachefs`/`xfs`/`zfs`)
/// while eliminating thousands of per-path `fork()+exec(cp)` subprocesses on cold VM start.
fn stage_store_tree(src: &Path, dst: &Path, mode: &mut StageMode) -> Result<(), String> {
    let meta = fs::symlink_metadata(src).map_err(|e| format!("lstat {}: {}", src.display(), e))?;
    let ft = meta.file_type();
    if ft.is_symlink() {
        let target = fs::read_link(src).map_err(|e| format!("readlink {}: {}", src.display(), e))?;
        unix_symlink(&target, dst)
            .map_err(|e| format!("symlink {} -> {}: {}", dst.display(), target.display(), e))?;
        return Ok(());
    }
    if ft.is_dir() {
        fs::create_dir(dst).map_err(|e| format!("mkdir {}: {}", dst.display(), e))?;
        let rd = fs::read_dir(src).map_err(|e| format!("readdir {}: {}", src.display(), e))?;
        for ent in rd {
            let ent = ent.map_err(|e| format!("dirent {}: {}", src.display(), e))?;
            let name = ent.file_name();
            stage_store_tree(&src.join(&name), &dst.join(&name), mode)?;
        }
        let _ = fs::set_permissions(dst, meta.permissions());
        return Ok(());
    }
    if ft.is_file() {
        if *mode == StageMode::FicloneFirst {
            match try_ficlone_file(src, dst)? {
                CloneOutcome::Cloned => return Ok(()),
                CloneOutcome::PerFileFallback => {
                    fs::copy(src, dst)
                        .map_err(|e| format!("copy {} -> {}: {}", src.display(), dst.display(), e))?;
                    let _ = fs::set_permissions(dst, meta.permissions());
                    return Ok(());
                }
                CloneOutcome::FsUnsupported => {
                    *mode = StageMode::HardlinkFallback;
                }
            }
        }
        if *mode == StageMode::HardlinkFallback {
            if fs::hard_link(src, dst).is_ok() {
                return Ok(());
            }
            *mode = StageMode::CopyFallback;
        }
        fs::copy(src, dst).map_err(|e| format!("copy {} -> {}: {}", src.display(), dst.display(), e))?;
        let _ = fs::set_permissions(dst, meta.permissions());
        return Ok(());
    }
    Ok(())
}

// =============================================================================
// 1. `start-ai-vm` (`start-ai-vm-instance <id>`)
// =============================================================================

pub fn handle_start_ai_vm(args: &[String]) -> i32 {
    let _ = sys::harden_process();
    let Some(id) = args.first() else {
        eprintln!("Usage: start-ai-vm-instance <vm-id>");
        return 2;
    };
    if !valid_instance_name(id) {
        eprintln!("start-ai-vm-instance: invalid VM id '{}'", id);
        return 2;
    }
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("start-ai-vm-instance: {}", e);
            return 1;
        }
    };
    let vm = match load_sandbox_manifest(id) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("start-ai-vm-instance: {}", e);
            return 1;
        }
    };

    let qemu_bin = bin_of(&rt, "qemu", "");
    if qemu_bin.is_empty() || !Path::new(qemu_bin).exists() {
        eprintln!("start-ai-vm-instance: QEMU binary unavailable in vm-runtime.json");
        return 1;
    }

    let run_dir = PathBuf::from(format!("/run/ai-vm-{}", id));
    let vfs_dir = PathBuf::from(format!("/run/kikko-vfs-vm-{}", id));
    let vfs_unit = format!("kikko-virtiofs-vm@{}.service", id);
    let state_dir = PathBuf::from(format!("{}/{}", rt.vm_base_state_dir, id));
    let work_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, id));
    let disk_img = state_dir.join("root.ext4.img");
    let console_sock = run_dir.join("console.sock");
    let admin_sock = run_dir.join("admin-console.sock");
    let qmp_sock = run_dir.join("qmp.sock");

    let use_virtiofs_ws = vm.workspace_backend == "virtiofs";
    let needs_vfs = use_virtiofs_ws || vm.store_backend == "hardlink-virtiofs";

    for stale in [&console_sock, &admin_sock, &qmp_sock] {
        let _ = fs::remove_file(stale);
    }
    if !use_virtiofs_ws {
        let _ = ensure_dir(&work_dir, None);
    }
    if !vm.ephemeral {
        let _ = ensure_dir(&state_dir, None);
        if let Err(e) = ensure_ext4_root_disk(
            &rt,
            &disk_img,
            vm.disk_size_gib,
            &format!("VM {} [{}]", id, vm.role),
        ) {
            eprintln!("start-ai-vm-instance: {}", e);
            return 1;
        }
    }
    write_booted_json(&run_dir, &vm.raw_bytes);

    let host_cpus = sys::nproc();
    let host_mem_kib = sys::sysinfo_mem_kib().unwrap_or(8 * 1024 * 1024);
    let guest_vcpus = compute_guest_vcpus(host_cpus, vm.max_cpu_percent);
    let guest_mem_mib = compute_guest_mem_mib(host_mem_kib, vm.max_ram_percent, 4096);
    let cmdline = build_guest_cmdline(&vm, &rt, false);

    let mut helpers: Vec<i32> = Vec::new();
    let machine_spec = if needs_vfs {
        String::from("q35,accel=kvm,memory-backend=mem")
    } else {
        String::from("q35,accel=kvm")
    };
    let mut store_args: Vec<String> = if needs_vfs {
        vec![
            "-object".into(),
            format!("memory-backend-memfd,id=mem,size={}M,share=on", guest_mem_mib),
        ]
    } else {
        Vec::new()
    };

    if vm.store_backend == "hardlink-virtiofs" {
        match qemu_virtiofs_share_args(&vfs_dir, "vfs-ro-store.sock", "kikko_ro_store", "char_ro_store", &vfs_unit) {
            Ok(args) => store_args.extend(args),
            Err(e) => {
                eprintln!("start-ai-vm-instance: {}", e);
                return 1;
            }
        }
    } else {
        store_args.extend([
            "-drive".into(),
            format!("file={},if=none,id=drv_store,format=raw,readonly=on", vm.store_img),
            "-device".into(),
            "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store".into(),
        ]);
    }

    if use_virtiofs_ws {
        match qemu_virtiofs_share_args(&vfs_dir, "vfs-workspace.sock", "workspace", "char_workspace", &vfs_unit) {
            Ok(args) => store_args.extend(args),
            Err(e) => {
                eprintln!("start-ai-vm-instance: {}", e);
                return 1;
            }
        }

        for (idx, sh) in vm.ch_shares.iter().enumerate() {
            let chr_id = format!("char_share_{}", idx);
            let sock_name = format!("vfs-{}.sock", sh.tag);
            match qemu_virtiofs_share_args(&vfs_dir, &sock_name, &sh.tag, &chr_id, &vfs_unit) {
                Ok(args) => store_args.extend(args),
                Err(e) => {
                    eprintln!("start-ai-vm-instance: {}", e);
                    return 1;
                }
            }
        }
    } else {
        store_args.extend([
            "-fsdev".into(),
            format!("local,id=fsdev0,path={},security_model=mapped-xattr", work_dir.display()),
            "-device".into(),
            "virtio-9p-pci,fsdev=fsdev0,mount_tag=workspace".into(),
        ]);
        store_args.extend(vm.share_args.clone());
    }

    if vm.net_mode == "passt" {
        let passt_bin = bin_of(&rt, "passt", "");
        if passt_bin.is_empty() || !Path::new(passt_bin).exists() {
            supervise_helpers_teardown(&helpers);
            eprintln!("start-ai-vm-instance: passt binary unavailable");
            return 1;
        }
        let passt_sock = run_dir.join("passt.sock");
        let _ = fs::remove_file(&passt_sock);
        let mut pargv = vec![
            passt_bin.to_string(),
            "-f".into(),
            "-q".into(),
            "--no-map-gw".into(),
            "--map-host-loopback".into(),
            "none".into(),
            "--dns-forward".into(),
            "169.254.0.53".into(),
        ];
        if rt.disable_ipv6 {
            pargv.push("-4".into());
        }
        pargv.push("--socket".into());
        pargv.push(passt_sock.to_string_lossy().to_string());
        pargv.extend(vm.passt_fwd_args.clone());
        if let Err(e) = spawn_helper_or_abort(&mut helpers, passt_bin, &pargv) {
            eprintln!("start-ai-vm-instance: {}", e);
            return 1;
        }
        if let Err(e) = wait_sock_or_abort(&helpers, &passt_sock, "passt") {
            eprintln!("start-ai-vm-instance: {}", e);
            return 1;
        }
        maybe_spawn_mcast_helper(&rt, &vm.fwd_udp, &mut helpers);
    }

    let mut qargv = vec![
        qemu_bin.to_string(),
        "-name".into(),
        format!("ai-dev-vm-{}-{}", id, vm.role),
        "-machine".into(),
        machine_spec,
        "-cpu".into(),
        "host".into(),
        "-smp".into(),
        guest_vcpus.to_string(),
        "-m".into(),
        format!("{}M", guest_mem_mib),
        "-nographic".into(),
        "-nodefaults".into(),
        "-sandbox".into(),
        "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny".into(),
        "-kernel".into(),
        vm.kernel.clone(),
        "-initrd".into(),
        vm.initrd.clone(),
        "-append".into(),
        cmdline,
    ];
    if !vm.ephemeral {
        qargv.extend([
            "-drive".into(),
            format!("file={},if=virtio,format=raw,cache=writeback,discard=unmap", disk_img.display()),
        ]);
    }
    qargv.extend(store_args);
    qargv.extend([
        "-qmp".into(),
        format!("unix:{},server=on,wait=off", qmp_sock.display()),
        "-serial".into(),
        if vm.serial_console { "stdio".into() } else { "none".into() },
        "-device".into(),
        "virtio-serial-pci,id=virtio-serial0".into(),
        "-chardev".into(),
        format!("socket,id=charconsole0,path={},server=on,wait=off", console_sock.display()),
        "-device".into(),
        "virtconsole,chardev=charconsole0,nr=0,name=org.qemu.console.shell.0".into(),
        "-chardev".into(),
        format!("socket,id=charconsole1,path={},server=on,wait=off", admin_sock.display()),
        "-device".into(),
        "virtconsole,chardev=charconsole1,nr=1,name=org.qemu.console.admin.0".into(),
        "-device".into(),
        "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on".into(),
    ]);
    if Path::new("/dev/vhost-vsock").exists() {
        qargv.extend([
            "-device".into(),
            format!("vhost-vsock-pci,guest-cid={}", vm.guest_cid),
        ]);
    }
    match build_qemu_hardware_args(&vm) {
        Ok(hw_args) => qargv.extend(hw_args),
        Err(e) => {
            supervise_helpers_teardown(&helpers);
            eprintln!("start-ai-vm-instance: {}", e);
            return 1;
        }
    }
    qargv.extend(vm.net_args.clone());

    supervise(qemu_bin, &qargv, &helpers, None)
}

// =============================================================================
// 2. `start-app-vm` (`start-kikko-app-vm-instance <appKey>`)
// =============================================================================

pub fn handle_start_app_vm(args: &[String]) -> i32 {
    let _ = sys::harden_process();
    let Some(instance) = args.first() else {
        eprintln!("Usage: start-kikko-app-vm-instance <app-key>");
        return 2;
    };
    if !valid_instance_name(instance) {
        eprintln!("start-kikko-app-vm-instance: invalid instance '{}'", instance);
        return 2;
    }
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("start-kikko-app-vm-instance: {}", e);
            return 1;
        }
    };
    let vm = match load_app_manifest(instance) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("start-kikko-app-vm-instance: {}", e);
            return 1;
        }
    };

    let app_key = if vm.app_key.is_empty() { instance.clone() } else { vm.app_key.clone() };
    let run_dir = PathBuf::from(format!("/run/kikko-app-{}", app_key));
    let vfs_dir = PathBuf::from(format!("/run/kikko-vfs-app-{}", app_key));
    let vfs_unit = format!("kikko-virtiofs-app@{}.service", app_key);
    let state_dir = PathBuf::from(format!("{}/{}", rt.vm_base_state_dir, app_key));
    let work_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, app_key));
    let disk_img = state_dir.join("root.ext4.img");
    let console_sock = run_dir.join("console.sock");
    let qmp_sock = run_dir.join("qmp.sock");
    let ch_api_sock = run_dir.join("ch-api.sock");
    let crosvm_sock = run_dir.join("crosvm.sock");

    let app_uses_virtiofs_ws = vm.workspace_backend == "virtiofs"
        || matches!(vm.hypervisor.as_str(), "cloud-hypervisor" | "crosvm");

    for stale in [&console_sock, &qmp_sock, &ch_api_sock, &crosvm_sock] {
        let _ = fs::remove_file(stale);
    }
    if !app_uses_virtiofs_ws {
        let _ = ensure_dir(&work_dir, None);
    }
    if !vm.ephemeral {
        let _ = ensure_dir(&state_dir, None);
        if let Err(e) = ensure_ext4_root_disk(
            &rt,
            &disk_img,
            vm.disk_size_gib,
            &format!("App VM [{}]", app_key),
        ) {
            eprintln!("start-kikko-app-vm-instance: {}", e);
            return 1;
        }
    }
    write_booted_json(&run_dir, &vm.raw_bytes);

    let host_cpus = sys::nproc();
    let host_mem_kib = sys::sysinfo_mem_kib().unwrap_or(8 * 1024 * 1024);
    let guest_vcpus = compute_guest_vcpus(host_cpus, vm.max_cpu_percent);
    let guest_mem_mib = compute_guest_mem_mib(host_mem_kib, vm.max_ram_percent, 2048);
    let cmdline = build_guest_cmdline(&vm, &rt, true);
    let mut helpers: Vec<i32> = Vec::new();

    match vm.hypervisor.as_str() {
        "qemu-kvm" | "microvm" => {
            let qemu_bin = bin_of(&rt, "qemu", "");
            let use_virtiofs_ws = vm.workspace_backend == "virtiofs";
            let needs_vfs = use_virtiofs_ws || vm.store_backend == "hardlink-virtiofs";
            if qemu_bin.is_empty() || !Path::new(qemu_bin).exists() {
                eprintln!("start-kikko-app-vm-instance: QEMU binary unavailable");
                return 1;
            }
            let machine_spec = match (vm.hypervisor == "microvm", needs_vfs) {
                (true, true) => String::from("microvm,accel=kvm,acpi=on,pcie=on,pit=off,pic=off,rtc=on,memory-backend=mem0"),
                (true, false) => String::from("microvm,accel=kvm,acpi=on,pcie=on,pit=off,pic=off,rtc=on"),
                (false, true) => String::from("q35,accel=kvm,memory-backend=mem0"),
                (false, false) => String::from("q35,accel=kvm"),
            };
            let mut store_args: Vec<String> = if needs_vfs {
                vec![
                    "-object".into(),
                    format!("memory-backend-memfd,id=mem0,size={}M,share=on", guest_mem_mib),
                ]
            } else {
                Vec::new()
            };
            if vm.store_backend == "hardlink-virtiofs" {
                match qemu_virtiofs_share_args(&vfs_dir, "vfs-ro-store.sock", "kikko_ro_store", "chr_ro_store", &vfs_unit) {
                    Ok(args) => store_args.extend(args),
                    Err(e) => {
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                }
            } else {
                store_args.extend([
                    "-drive".into(),
                    format!("file={},if=none,id=drv_store,format=raw,readonly=on", vm.store_img),
                    "-device".into(),
                    "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store".into(),
                ]);
            }

            if use_virtiofs_ws {
                match qemu_virtiofs_share_args(&vfs_dir, "vfs-workspace.sock", "workspace", "chr_workspace", &vfs_unit) {
                    Ok(args) => store_args.extend(args),
                    Err(e) => {
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                }

                for (idx, sh) in vm.ch_shares.iter().enumerate() {
                    let chr_id = format!("chr_share_{}", idx);
                    let sock_name = format!("vfs-{}.sock", sh.tag);
                    match qemu_virtiofs_share_args(&vfs_dir, &sock_name, &sh.tag, &chr_id, &vfs_unit) {
                        Ok(args) => store_args.extend(args),
                        Err(e) => {
                            eprintln!("start-kikko-app-vm-instance: {}", e);
                            return 1;
                        }
                    }
                }
            } else {
                store_args.extend([
                    "-fsdev".into(),
                    format!("local,id=fsdev0,path={},security_model=mapped-xattr", work_dir.display()),
                    "-device".into(),
                    "virtio-9p-pci,fsdev=fsdev0,mount_tag=workspace".into(),
                ]);
                store_args.extend(vm.share_args.clone());
            }

            if vm.net_mode == "passt" {
                let passt_bin = bin_of(&rt, "passt", "");
                if passt_bin.is_empty() || !Path::new(passt_bin).exists() {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: passt unavailable");
                    return 1;
                }
                let passt_sock = run_dir.join("passt.sock");
                let _ = fs::remove_file(&passt_sock);
                let mut pargv = vec![
            passt_bin.to_string(),
            "-f".into(),
            "-q".into(),
            "--no-map-gw".into(),
            "--map-host-loopback".into(),
            "none".into(),
            "--dns-forward".into(),
            "169.254.0.53".into(),
        ];
                if rt.disable_ipv6 {
                    pargv.push("-4".into());
                }
                pargv.push("--socket".into());
                pargv.push(passt_sock.to_string_lossy().to_string());
                pargv.extend(vm.passt_fwd_args.clone());
                if let Err(e) = spawn_helper_or_abort(&mut helpers, passt_bin, &pargv) {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
                if let Err(e) = wait_sock_or_abort(&helpers, &passt_sock, "passt") {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
                maybe_spawn_mcast_helper(&rt, &vm.fwd_udp, &mut helpers);
            }

            let mut qargv = vec![
                qemu_bin.to_string(),
                "-name".into(),
                format!("kikko-app-vm-{}", app_key),
                "-machine".into(),
                machine_spec,
                "-cpu".into(),
                "host".into(),
                "-smp".into(),
                guest_vcpus.to_string(),
                "-m".into(),
                format!("{}M", guest_mem_mib),
                "-nographic".into(),
                "-nodefaults".into(),
                "-sandbox".into(),
                "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny".into(),
                "-kernel".into(),
                vm.kernel.clone(),
                "-initrd".into(),
                vm.initrd.clone(),
                "-append".into(),
                cmdline,
            ];
            if !vm.ephemeral {
                qargv.extend([
                    "-drive".into(),
                    format!("file={},if=none,id=drv_root,format=raw,cache=writeback,discard=unmap", disk_img.display()),
                    "-device".into(),
                    "virtio-blk-pci,drive=drv_root".into(),
                ]);
            }
            qargv.extend(store_args);
            qargv.extend([
                "-qmp".into(),
                format!("unix:{},server=on,wait=off", qmp_sock.display()),
                "-serial".into(),
                if vm.serial_console { "stdio".into() } else { "none".into() },
                "-device".into(),
                "virtio-serial-pci,id=virtio-serial0".into(),
                "-chardev".into(),
                format!("socket,id=charconsole0,path={},server=on,wait=off", console_sock.display()),
                "-device".into(),
                "virtconsole,chardev=charconsole0,nr=0,name=org.qemu.console.shell.0".into(),
                "-device".into(),
                "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on".into(),
            ]);
            if Path::new("/dev/vhost-vsock").exists() {
                qargv.extend([
                    "-device".into(),
                    format!("vhost-vsock-pci,guest-cid={}", vm.guest_cid),
                ]);
            }
            match build_qemu_hardware_args(&vm) {
                Ok(hw_args) => qargv.extend(hw_args),
                Err(e) => {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
            }
            qargv.extend(vm.net_args.clone());
            supervise(qemu_bin, &qargv, &helpers, None)
        }

        "cloud-hypervisor" => {
            let ch_bin = bin_of(&rt, "cloudHypervisor", "");
            if ch_bin.is_empty() || !Path::new(ch_bin).exists() {
                eprintln!("start-kikko-app-vm-instance: cloud-hypervisor unavailable");
                return 1;
            }
            let vsock_sock = run_dir.join("vsock.sock");
            let _ = fs::remove_file(&vsock_sock);

            let work_sock = match require_virtiofs_sock(&vfs_dir, "vfs-workspace.sock", &vfs_unit) {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
            };

            let mut ch_fs = vec![format!(
                "tag=workspace,socket={},num_queues=1,queue_size=512",
                work_sock.display()
            )];
            let mut ch_disk: Vec<String> = Vec::new();
            if !vm.ephemeral {
                ch_disk.push(format!("path={},sparse=on", disk_img.display()));
            }

            if vm.store_backend == "hardlink-virtiofs" {
                let store_sock = match require_virtiofs_sock(&vfs_dir, "vfs-ro-store.sock", &vfs_unit) {
                    Ok(s) => s,
                    Err(e) => {
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                };
                ch_fs.push(format!(
                    "tag=kikko_ro_store,socket={},num_queues=1,queue_size=512",
                    store_sock.display()
                ));
            } else {
                ch_disk.push(format!("path={},readonly=on,serial=kikko-ro-store", vm.store_img));
            }

            for sh in &vm.ch_shares {
                let ssock = match require_virtiofs_sock(&vfs_dir, &format!("vfs-{}.sock", sh.tag), &vfs_unit) {
                    Ok(s) => s,
                    Err(e) => {
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                };
                ch_fs.push(format!(
                    "tag={},socket={},num_queues=1,queue_size=512",
                    sh.tag,
                    ssock.display()
                ));
            }

            let mut ch_net: Vec<String> = Vec::new();
            if !matches!(vm.net_mode.as_str(), "offline" | "airgap" | "none") {
                let passt_bin = bin_of(&rt, "passt", "");
                if passt_bin.is_empty() || !Path::new(passt_bin).exists() {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: passt unavailable");
                    return 1;
                }
                let passt_sock = run_dir.join("passt.sock");
                let _ = fs::remove_file(&passt_sock);
                let mut pargv = vec![
            passt_bin.to_string(),
            "-f".into(),
            "-q".into(),
            "--no-map-gw".into(),
            "--map-host-loopback".into(),
            "none".into(),
            "--dns-forward".into(),
            "169.254.0.53".into(),
        ];
                if rt.disable_ipv6 {
                    pargv.push("-4".into());
                }
                pargv.push("--vhost-user".into());
                pargv.push("--socket".into());
                pargv.push(passt_sock.to_string_lossy().to_string());
                pargv.extend(vm.passt_fwd_args.clone());
                if let Err(e) = spawn_helper_or_abort(&mut helpers, passt_bin, &pargv)
                    .and_then(|_| wait_sock_or_abort(&helpers, &passt_sock, "passt"))
                {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
                maybe_spawn_mcast_helper(&rt, &vm.fwd_udp, &mut helpers);
                ch_net.extend([
                    "--net".into(),
                    format!("vhost_user=true,socket={}", passt_sock.display()),
                ]);
            }

            let mut ch_argv = vec![
                ch_bin.to_string(),
                "--api-socket".into(),
                format!("path={}", ch_api_sock.display()),
                "--cpus".into(),
                format!("boot={}", guest_vcpus),
                "--memory".into(),
                format!("size={}M,shared=on", guest_mem_mib),
                "--kernel".into(),
                vm.kernel.clone(),
                "--initramfs".into(),
                vm.initrd.clone(),
                "--cmdline".into(),
                cmdline,
            ];
            if !ch_disk.is_empty() {
                ch_argv.push("--disk".into());
                ch_argv.extend(ch_disk);
            }
            ch_argv.push("--fs".into());
            ch_argv.extend(ch_fs);
            ch_argv.extend([
                "--console".into(),
                format!("socket={}", console_sock.display()),
                "--serial".into(),
                if vm.serial_console { "tty".into() } else { "off".into() },
                "--balloon".into(),
                "size=0M,deflate_on_oom=on,free-page-reporting=on".into(),
                "--vsock".into(),
                format!("cid={},socket={}", vm.guest_cid, vsock_sock.display()),
            ]);
            ch_argv.extend(ch_net);
            supervise(ch_bin, &ch_argv, &helpers, None)
        }

        "crosvm" => {
            let crosvm_bin = bin_of(&rt, "crosvm", "");
            let hub_bin = bin_of(&rt, "kikkoSerialHub", "");
            if crosvm_bin.is_empty()
                || !Path::new(crosvm_bin).exists()
                || hub_bin.is_empty()
                || !Path::new(hub_bin).exists()
            {
                eprintln!("start-kikko-app-vm-instance: crosvm or kikko-serial-hub unavailable");
                return 1;
            }
            let crosvm_serial_sock = run_dir.join("crosvm-serial.sock");
            let _ = fs::remove_file(&crosvm_serial_sock);
            let _ = fs::remove_file(&console_sock);
            let hargv = vec![
                hub_bin.to_string(),
                crosvm_serial_sock.to_string_lossy().to_string(),
                console_sock.to_string_lossy().to_string(),
            ];
            if let Err(e) = spawn_helper_or_abort(&mut helpers, hub_bin, &hargv)
                .and_then(|_| wait_sock_or_abort(&helpers, &crosvm_serial_sock, "crosvm-serial"))
                .and_then(|_| wait_sock_or_abort(&helpers, &console_sock, "console.sock"))
            {
                eprintln!("start-kikko-app-vm-instance: {}", e);
                return 1;
            }

            let work_vfs_sock = match require_virtiofs_sock(&vfs_dir, "vfs-workspace.sock", &vfs_unit) {
                Ok(s) => s,
                Err(e) => {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
            };

            let jail_root = run_dir.join("crosvm-empty");
            let _ = ensure_dir(&jail_root, Some(0o700));
            let mut cr_argv = vec![
                crosvm_bin.to_string(),
                "run".into(),
                "--jail".into(),
                format!("pivot-root={}", jail_root.display()),
                "--cpus".into(),
                guest_vcpus.to_string(),
                "--mem".into(),
                guest_mem_mib.to_string(),
                "--initrd".into(),
                vm.initrd.clone(),
                "--params".into(),
                cmdline,
                "--vhost-user".into(),
                format!("fs,socket={}", work_vfs_sock.display()),
                "--socket".into(),
                crosvm_sock.to_string_lossy().to_string(),
                "--vsock".into(),
                format!("cid={}", vm.guest_cid),
            ];
            if !vm.ephemeral {
                cr_argv.extend([
                    "--block".into(),
                    format!("path={},sparse=true", disk_img.display()),
                ]);
            }
            if vm.serial_console {
                cr_argv.extend([
                    "--serial".into(),
                    "type=stdout,hardware=serial,num=1,console=true,earlycon=true".into(),
                ]);
            }
            cr_argv.extend([
                "--serial".into(),
                format!(
                    "type=unix-stream,path={},input-unix-stream=true,hardware=virtio-console,num=1,console={}",
                    crosvm_serial_sock.display(),
                    if vm.serial_console { "false" } else { "true" }
                ),
            ]);

            if vm.store_backend == "hardlink-virtiofs" {
                let store_vfs_sock = match require_virtiofs_sock(&vfs_dir, "vfs-ro-store.sock", &vfs_unit) {
                    Ok(s) => s,
                    Err(e) => {
                        supervise_helpers_teardown(&helpers);
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                };
                cr_argv.extend([
                    "--vhost-user".into(),
                    format!("fs,socket={}", store_vfs_sock.display()),
                ]);
            } else {
                cr_argv.extend([
                    "--block".into(),
                    format!("path={},ro=true,id=kikko-ro-store", vm.store_img),
                ]);
            }

            for sh in &vm.ch_shares {
                let ssock = match require_virtiofs_sock(&vfs_dir, &format!("vfs-{}.sock", sh.tag), &vfs_unit) {
                    Ok(s) => s,
                    Err(e) => {
                        supervise_helpers_teardown(&helpers);
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                };
                cr_argv.extend(["--vhost-user".into(), format!("fs,socket={}", ssock.display())]);
            }

            if vm.gui_accel == "crosvm-gpu" {
                let host_wl_relay = PathBuf::from(format!("/run/kikko-host-app-{}/host-wayland.sock", app_key));
                if !sys::wait_path_inotify(&host_wl_relay, WaitPathKind::Socket, 15_000, None) {
                    supervise_helpers_teardown(&helpers);
                    eprintln!(
                        "start-kikko-app-vm-instance: timed out waiting for Host Wayland relay {} (refusing silent headless boot)",
                        host_wl_relay.display()
                    );
                    return 1;
                }
                cr_argv.extend([
                    "--gpu".into(),
                    "context-types=cross-domain:virgl2".into(),
                    "--wayland-sock".into(),
                    host_wl_relay.to_string_lossy().to_string(),
                ]);
            }

            if !matches!(vm.net_mode.as_str(), "offline" | "airgap" | "none") {
                let passt_bin = bin_of(&rt, "passt", "");
                if passt_bin.is_empty() || !Path::new(passt_bin).exists() {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: passt unavailable");
                    return 1;
                }
                let passt_sock = run_dir.join("passt.sock");
                let _ = fs::remove_file(&passt_sock);
                let mut pargv = vec![
            passt_bin.to_string(),
            "-f".into(),
            "-q".into(),
            "--no-map-gw".into(),
            "--map-host-loopback".into(),
            "none".into(),
            "--dns-forward".into(),
            "169.254.0.53".into(),
        ];
                if rt.disable_ipv6 {
                    pargv.push("-4".into());
                }
                pargv.push("--vhost-user".into());
                pargv.push("--socket".into());
                pargv.push(passt_sock.to_string_lossy().to_string());
                pargv.extend(vm.passt_fwd_args.clone());
                if let Err(e) = spawn_helper_or_abort(&mut helpers, passt_bin, &pargv)
                    .and_then(|_| wait_sock_or_abort(&helpers, &passt_sock, "passt"))
                {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
                maybe_spawn_mcast_helper(&rt, &vm.fwd_udp, &mut helpers);
                cr_argv.extend(["--vhost-user".into(), format!("net,socket={}", passt_sock.display())]);
            }

            cr_argv.push(vm.kernel.clone());
            supervise(crosvm_bin, &cr_argv, &helpers, None)
        }

        other => {
            eprintln!("start-kikko-app-vm-instance: unsupported hypervisor '{}'", other);
            1
        }
    }
}

// =============================================================================
// 3. `prepare-closure-store`, `prepare-win-vmm-store`, & `gc-closure-stores`
// =============================================================================

fn valid_net_ifname(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 15
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

fn ensure_parent_dirs_0755(dir: &Path) -> Result<(), String> {
    if dir.exists() {
        return Ok(());
    }
    fs::create_dir_all(dir).map_err(|e| format!("mkdir_all {}: {}", dir.display(), e))?;
    let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o755));
    Ok(())
}

/// Stage ONLY the exact single-file NixOS `/etc` symlink chain (e.g. `/etc/kikko/vms/<id>.json`
/// -> `/etc/static/...` -> `/nix/store/<etc-hash>/...` -> `/nix/store/<file-hash>`) into
/// `stage_dir`, creating minimal `0755` skeleton directories without exposing sibling `/etc` files.
fn stage_store_symlink_chain(host_path: &Path, stage_dir: &Path, mode: &mut StageMode) {
    stage_store_symlink_chain_under(host_path, Path::new("/nix/store"), stage_dir, mode);
}

fn stage_store_symlink_chain_under(
    host_path: &Path,
    store_root: &Path,
    stage_dir: &Path,
    mode: &mut StageMode,
) {
    use std::collections::VecDeque;
    use std::ffi::OsString;
    use std::path::Component;

    let mut remaining: VecDeque<OsString> = VecDeque::new();
    for c in host_path.components() {
        match c {
            Component::RootDir | Component::CurDir => {}
            Component::ParentDir => remaining.push_back(OsString::from("..")),
            Component::Normal(s) => remaining.push_back(s.to_os_string()),
            Component::Prefix(_) => return,
        }
    }

    let mut cur = PathBuf::from("/");
    let mut symlinks_followed = 0usize;
    while let Some(comp) = remaining.pop_front() {
        if comp == "." {
            continue;
        }
        if comp == ".." {
            cur.pop();
            continue;
        }
        cur.push(&comp);
        let Ok(meta) = fs::symlink_metadata(&cur) else {
            break;
        };
        let ft = meta.file_type();
        let in_store_rel = cur
            .strip_prefix(store_root)
            .ok()
            .filter(|r| !r.as_os_str().is_empty() && !r.to_string_lossy().contains(".."))
            .map(Path::to_path_buf);

        if ft.is_symlink() {
            symlinks_followed += 1;
            if symlinks_followed > 32 {
                break;
            }
            let Ok(tgt) = fs::read_link(&cur) else {
                break;
            };
            if let Some(rel) = in_store_rel {
                let dst = stage_dir.join(&rel);
                if let Some(p) = dst.parent() {
                    if ensure_parent_dirs_0755(p).is_err() {
                        break;
                    }
                }
                if fs::symlink_metadata(&dst).is_err() {
                    let _ = unix_symlink(&tgt, &dst);
                }
            }
            let mut tgt_comps: Vec<OsString> = Vec::new();
            let tgt_abs = tgt.is_absolute();
            for c in tgt.components() {
                match c {
                    Component::RootDir | Component::CurDir => {}
                    Component::ParentDir => tgt_comps.push(OsString::from("..")),
                    Component::Normal(s) => tgt_comps.push(s.to_os_string()),
                    Component::Prefix(_) => return,
                }
            }
            if tgt_abs {
                cur = PathBuf::from("/");
            } else {
                cur.pop();
            }
            for tc in tgt_comps.into_iter().rev() {
                remaining.push_front(tc);
            }
        } else if let Some(rel) = in_store_rel {
            let dst = stage_dir.join(&rel);
            if ft.is_dir() {
                let _ = ensure_parent_dirs_0755(&dst);
            } else if ft.is_file() && remaining.is_empty() {
                if let Some(p) = dst.parent() {
                    if ensure_parent_dirs_0755(p).is_err() {
                        break;
                    }
                }
                if fs::symlink_metadata(&dst).is_err() {
                    let _ = stage_store_tree(&cur, &dst, mode);
                }
            }
        }
    }
}

fn stage_store_path_list(closure_paths_file: &str, stage_dir: &Path, mode: &mut StageMode) -> Result<(), String> {
    let paths_raw = fs::read_to_string(closure_paths_file)
        .map_err(|e| format!("read {}: {}", closure_paths_file, e))?;
    for raw_line in paths_raw.lines() {
        let sp = raw_line.trim();
        if sp.is_empty() || !sp.starts_with("/nix/store/") || fs::symlink_metadata(sp).is_err() {
            continue;
        }
        let rel = &sp[11..];
        if rel.is_empty() || rel.contains('/') || rel == "." || rel == ".." {
            continue;
        }
        let dst = stage_dir.join(rel);
        if fs::symlink_metadata(&dst).is_ok() {
            continue;
        }
        stage_store_tree(Path::new(sp), &dst, mode)?;
    }
    Ok(())
}

fn canonical_sig(p: &str) -> String {
    fs::canonicalize(p)
        .map(|c| c.to_string_lossy().to_string())
        .unwrap_or_else(|_| p.to_string())
}

fn stage_vmm_store_atomic(
    slot_key: &str,
    signature: &str,
    closure_paths_file: &str,
    extra_etc_paths: &[&Path],
    vm_artifacts: Option<&VmManifest>,
) -> Result<(), String> {
    if !valid_profile_key(slot_key) {
        return Err(format!("invalid vmm store slot '{}'", slot_key));
    }
    if closure_paths_file.is_empty() || !Path::new(closure_paths_file).is_file() {
        return Err(format!("missing vmmClosurePaths '{}'", closure_paths_file));
    }
    let root = Path::new(VMM_STORES_ROOT);
    if !ensure_dir(root, Some(0o755)) {
        return Err(format!("failed to create {}", VMM_STORES_ROOT));
    }
    let Some(lock_fd) = flock_lock_file(Path::new(VMM_STORES_GC_LOCK)) else {
        return Err(format!("failed to lock {}", VMM_STORES_GC_LOCK));
    };

    let slot_dir = root.join(slot_key);
    let ready_file = slot_dir.join(".ready");
    if let Ok(existing_sig) = fs::read_to_string(&ready_file) {
        if existing_sig == signature {
            flock_unlock_file(lock_fd);
            return Ok(());
        }
    }

    let stage_dir = root.join(format!(".staging-{}-{}", slot_key, unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&stage_dir);
    if !ensure_dir(&stage_dir, Some(0o755)) {
        flock_unlock_file(lock_fd);
        return Err("failed to create vmm store staging dir".into());
    }

    let mut stage_mode = StageMode::FicloneFirst;
    let res: Result<(), String> = (|| {
        stage_store_path_list(closure_paths_file, &stage_dir, &mut stage_mode)?;

        if let Some(vm) = vm_artifacts {
            // Stage strictly `kernel`, `initrd`, and `kernel-params` under `<toplevel-rel>/`
            // without exposing the rest of `guestToplevel` or Guest packages.
            if let Some(top_rel) = vm.toplevel.strip_prefix("/nix/store/") {
                if !top_rel.is_empty() && !top_rel.contains('/') && top_rel != "." && top_rel != ".." {
                    let top_dst = stage_dir.join(top_rel);
                    ensure_parent_dirs_0755(&top_dst)?;
                    if let Ok(k_real) = fs::canonicalize(&vm.kernel) {
                        let k_dst = top_dst.join("kernel");
                        if fs::symlink_metadata(&k_dst).is_err() {
                            stage_store_tree(&k_real, &k_dst, &mut stage_mode)?;
                        }
                    }
                    if let Ok(i_real) = fs::canonicalize(&vm.initrd) {
                        let i_dst = top_dst.join("initrd");
                        if fs::symlink_metadata(&i_dst).is_err() {
                            stage_store_tree(&i_real, &i_dst, &mut stage_mode)?;
                        }
                    }
                    let kp_src = Path::new(&vm.toplevel).join("kernel-params");
                    if kp_src.is_file() {
                        let kp_dst = top_dst.join("kernel-params");
                        if fs::symlink_metadata(&kp_dst).is_err() {
                            stage_store_tree(&kp_src, &kp_dst, &mut stage_mode)?;
                        }
                    }
                }
            }
            // Stage strictly THIS VM's store image when using squashfs/erofs
            if vm.store_backend != "hardlink-virtiofs" {
                if let Some(img_rel) = vm.store_img.strip_prefix("/nix/store/") {
                    if !img_rel.is_empty() && !img_rel.contains('/') && img_rel != "." && img_rel != ".." {
                        let img_src = Path::new(&vm.store_img);
                        let img_dst = stage_dir.join(img_rel);
                        if img_src.exists() && fs::symlink_metadata(&img_dst).is_err() {
                            stage_store_tree(img_src, &img_dst, &mut stage_mode)?;
                        }
                    }
                }
            }
            // For crosvm-gpu, ensure `/run/opengl-driver` symlink target is reachable in `/nix/store`
            if vm.gui_accel == "crosvm-gpu" {
                for drv_link in ["/run/opengl-driver", "/run/opengl-driver-32"] {
                    if let Ok(real_drv) = fs::canonicalize(drv_link) {
                        if let Ok(rel) = real_drv.strip_prefix("/nix/store") {
                            if let Some(first) = rel.components().next() {
                                let name = first.as_os_str();
                                let src = Path::new("/nix/store").join(name);
                                let dst = stage_dir.join(name);
                                if src.exists() && fs::symlink_metadata(&dst).is_err() {
                                    let _ = stage_store_tree(&src, &dst, &mut stage_mode);
                                }
                            }
                        }
                    }
                }
            }
        }

        for etc_p in extra_etc_paths {
            stage_store_symlink_chain(etc_p, &stage_dir, &mut stage_mode);
        }

        let staged_ready = stage_dir.join(".ready");
        fs::write(&staged_ready, signature.as_bytes())
            .map_err(|e| format!("write .ready: {}", e))?;
        let _ = fs::set_permissions(&staged_ready, fs::Permissions::from_mode(0o444));
        let old_dir = root.join(format!(".old-{}-{}", slot_key, unsafe { sys::getpid() }));
        let _ = fs::remove_dir_all(&old_dir);
        let moved_old = slot_dir.exists() && fs::rename(&slot_dir, &old_dir).is_ok();
        if let Err(e) = fs::rename(&stage_dir, &slot_dir) {
            if moved_old {
                let _ = fs::rename(&old_dir, &slot_dir);
            }
            return Err(format!("rename {} -> {}: {}", stage_dir.display(), slot_dir.display(), e));
        }
        if moved_old {
            let _ = fs::remove_dir_all(&old_dir);
        }
        Ok(())
    })();

    if res.is_err() {
        let _ = fs::remove_dir_all(&stage_dir);
    }
    flock_unlock_file(lock_fd);
    res
}

fn resolve_user_uid(username: &str) -> Option<u32> {
    let raw = fs::read_to_string("/etc/passwd").ok()?;
    for line in raw.lines() {
        let mut parts = line.split(':');
        if parts.next()? == username {
            let _ = parts.next()?;
            return parts.next()?.parse::<u32>().ok();
        }
    }
    None
}

fn prepare_tap_interface(rt: &RuntimeConfig, vm: &VmManifest) -> Result<(), String> {
    if vm.net_mode != "tap" {
        return Ok(());
    }
    let iface = if vm.tap_iface.is_empty() { "ktap0" } else { vm.tap_iface.as_str() };
    if !valid_net_ifname(iface) {
        return Err(format!("invalid tap interface name '{}'", iface));
    }
    let ip_bin = bin_of(rt, "ip", "ip").to_string();
    let sys_link = PathBuf::from(format!("/sys/class/net/{}", iface));
    let want_uid: Option<u32> = if rt.isolate_vm_uids {
        vm.vm_uid
    } else {
        resolve_user_uid(&rt.dev_user)
    };
    if sys_link.exists() {
        let cur_owner = fs::read_to_string(sys_link.join("owner"))
            .ok()
            .and_then(|s| s.trim().parse::<i64>().ok());
        if want_uid.map(|u| cur_owner != Some(u as i64)).unwrap_or(false) {
            let _ = run_capture(&[ip_bin.clone(), "link".into(), "del".into(), "dev".into(), iface.to_string()], None);
        }
    }
    let mut argv = vec![
        ip_bin.clone(),
        "tuntap".into(),
        "add".into(),
        "dev".into(),
        iface.to_string(),
        "mode".into(),
        "tap".into(),
    ];
    if rt.isolate_vm_uids {
        if let Some(uid) = vm.vm_uid {
            argv.push("user".into());
            argv.push(uid.to_string());
            argv.push("group".into());
            argv.push(uid.to_string());
        }
    } else {
        argv.push("user".into());
        argv.push(rt.dev_user.clone());
    }
    let r = run_capture(&argv, None).ok_or_else(|| format!("failed to run {}", ip_bin))?;
    if r.exit_code != 0 && !sys_link.exists() {
        return Err(format!("ip tuntap add {} failed: {}", iface, r.stderr.trim()));
    }
    if !vm.tap_bridge.is_empty() {
        if !valid_net_ifname(&vm.tap_bridge) {
            return Err(format!("invalid tap bridge name '{}'", vm.tap_bridge));
        }
        let br = run_capture(
            &[
                ip_bin.clone(),
                "link".into(),
                "set".into(),
                "dev".into(),
                iface.to_string(),
                "master".into(),
                vm.tap_bridge.clone(),
            ],
            None,
        )
        .ok_or_else(|| format!("failed to run {} link set master", ip_bin))?;
        if br.exit_code != 0 {
            return Err(format!(
                "ip link set {} master {} failed: {}",
                iface,
                vm.tap_bridge,
                br.stderr.trim()
            ));
        }
    }
    let up = run_capture(
        &[ip_bin, "link".into(), "set".into(), "dev".into(), iface.to_string(), "up".into()],
        None,
    )
    .ok_or_else(|| "failed to run ip link set up".to_string())?;
    if up.exit_code != 0 {
        return Err(format!("ip link set {} up failed: {}", iface, up.stderr.trim()));
    }
    Ok(())
}

fn prepare_vfio_acls(rt: &RuntimeConfig, vm: &VmManifest) -> Result<(), String> {
    if vm.hw_vfio_pci.is_empty() {
        return Ok(());
    }
    let acl_principal = if rt.isolate_vm_uids {
        let Some(uid) = vm.vm_uid else {
            return Ok(());
        };
        uid.to_string()
    } else {
        rt.dev_user.clone()
    };
    let setfacl_bin = bin_of(rt, "setfacl", "setfacl").to_string();
    for bdf in &vm.hw_vfio_pci {
        if !valid_hw_vfio_pci(bdf) {
            return Err(format!("invalid hardware.vfioPci '{}'", bdf));
        }
        let grp_link = PathBuf::from(format!("/sys/bus/pci/devices/{}/iommu_group", bdf));
        let target = fs::read_link(&grp_link)
            .map_err(|e| format!("VFIO device {} missing IOMMU group ({}): {}", bdf, grp_link.display(), e))?;
        let grp_name = target
            .file_name()
            .and_then(|s| s.to_str())
            .filter(|g| !g.is_empty() && g.bytes().all(|b| b.is_ascii_digit()))
            .ok_or_else(|| format!("VFIO device {} resolved invalid IOMMU group", bdf))?;
        let vfio_dev = format!("/dev/vfio/{}", grp_name);
        if !Path::new(&vfio_dev).exists() {
            return Err(format!(
                "VFIO group device {} absent (ensure {} is bound to vfio-pci)",
                vfio_dev, bdf
            ));
        }
        let r = run_capture(
            &[setfacl_bin.clone(), "-m".into(), format!("u:{}:rw", acl_principal), vfio_dev.clone()],
            None,
        )
        .ok_or_else(|| format!("failed to run {}", setfacl_bin))?;
        if r.exit_code != 0 {
            return Err(format!("setfacl {} failed: {}", vfio_dev, r.stderr.trim()));
        }
    }
    Ok(())
}

/// Stop-time root cleanup (`ExecStopPost=-+`) revoking per-VM `/dev/vfio/<group>` ACLs
/// and deleting ephemeral Host L2 `tap` interfaces when a VM stops.
pub fn handle_teardown_hw(args: &[String]) -> i32 {
    let Some(manifest_path) = args.first() else {
        return 0;
    };
    if manifest_path.is_empty() || !Path::new(manifest_path).exists() {
        return 0;
    }
    let Ok(rt) = load_runtime_config() else {
        return 0;
    };
    let expect_app = manifest_path.contains("/app-vms/");
    let Ok(vm) = config::load_vm_manifest(Path::new(manifest_path), expect_app) else {
        return 0;
    };
    if vm.net_mode == "tap" {
        let iface = if vm.tap_iface.is_empty() { "ktap0" } else { vm.tap_iface.as_str() };
        if valid_net_ifname(iface) && Path::new(&format!("/sys/class/net/{}", iface)).exists() {
            let ip_bin = bin_of(&rt, "ip", "ip").to_string();
            let _ = run_capture(&[ip_bin, "link".into(), "del".into(), "dev".into(), iface.to_string()], None);
        }
    }
    if !vm.hw_vfio_pci.is_empty() {
        let acl_principal = if rt.isolate_vm_uids {
            vm.vm_uid.map(|u| u.to_string())
        } else {
            Some(rt.dev_user.clone())
        };
        if let Some(principal) = acl_principal {
            let setfacl_bin = bin_of(&rt, "setfacl", "setfacl").to_string();
            for bdf in &vm.hw_vfio_pci {
                if !valid_hw_vfio_pci(bdf) {
                    continue;
                }
                let grp_link = PathBuf::from(format!("/sys/bus/pci/devices/{}/iommu_group", bdf));
                if let Ok(target) = fs::read_link(&grp_link) {
                    if let Some(grp_name) = target.file_name().and_then(|s| s.to_str()) {
                        if !grp_name.is_empty() && grp_name.bytes().all(|b| b.is_ascii_digit()) {
                            let vfio_dev = format!("/dev/vfio/{}", grp_name);
                            if Path::new(&vfio_dev).exists() {
                                let _ = run_capture(
                                    &[setfacl_bin.clone(), "-x".into(), format!("u:{}", principal), vfio_dev],
                                    None,
                                );
                            }
                        }
                    }
                }
            }
        }
    }
    0
}

pub fn handle_prepare_win_vmm_store(args: &[String]) -> i32 {
    if args.len() < 2 {
        eprintln!("Usage: kikko-vm-cli --mode=prepare-win-vmm-store <name> <closure-paths>");
        return 2;
    }
    let name = args[0].as_str();
    let closure_paths = args[1].as_str();
    if !valid_instance_name(name) {
        eprintln!("prepare-win-vmm-store: invalid instance name '{}'", name);
        return 2;
    }
    let slot_key = format!("win-{}", name);
    let etc_list: [&Path; 7] = [
        Path::new("/etc/ld-nix.so.preload"),
        Path::new("/etc/nsswitch.conf"),
        Path::new("/etc/hosts"),
        Path::new("/etc/services"),
        Path::new("/etc/protocols"),
        Path::new("/etc/gai.conf"),
        Path::new("/etc/localtime"),
    ];
    let sig = format!(
        "win|{}|{}|{}|{}|{}",
        closure_paths,
        canonical_sig("/etc/static"),
        canonical_sig("/etc/ld-nix.so.preload"),
        canonical_sig("/etc/nsswitch.conf"),
        canonical_sig("/etc/localtime"),
    );
    match stage_vmm_store_atomic(&slot_key, &sig, closure_paths, &etc_list, None) {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("prepare-win-vmm-store: {}", e);
            1
        }
    }
}

fn prepare_hardlink_closure_store(vm: &VmManifest) -> Result<(), String> {
    if vm.store_backend != "hardlink-virtiofs" {
        return Ok(());
    }
    if !valid_profile_key(&vm.profile_key) {
        return Err(format!("invalid profileKey '{}'", vm.profile_key));
    }
    if !Path::new(&vm.closure_paths).is_file() {
        return Err(format!("missing closurePaths '{}'", vm.closure_paths));
    }

    let root = Path::new(CLOSURES_ROOT);
    if !ensure_dir(root, Some(0o755)) {
        return Err(format!("failed to create {}", CLOSURES_ROOT));
    }
    let Some(lock_fd) = flock_lock_file(Path::new(CLOSURES_GC_LOCK)) else {
        return Err(format!("failed to lock {}", CLOSURES_GC_LOCK));
    };

    let closure_dir = root.join(&vm.profile_key);
    if closure_dir.join(".ready").is_file() {
        flock_unlock_file(lock_fd);
        return Ok(());
    }

    let stage_dir = root.join(format!(".staging-{}-{}", vm.profile_key, unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&stage_dir);
    if !ensure_dir(&stage_dir, Some(0o755)) {
        flock_unlock_file(lock_fd);
        return Err("failed to create staging dir".into());
    }

    if Path::new(&vm.reg_info).is_file() {
        let reg_dst = stage_dir.join("nix-path-registration");
        if let Err(e) = fs::copy(&vm.reg_info, &reg_dst) {
            let _ = fs::remove_dir_all(&stage_dir);
            flock_unlock_file(lock_fd);
            return Err(format!("failed to copy regInfo {}: {}", vm.reg_info, e));
        }
        let _ = fs::set_permissions(&reg_dst, fs::Permissions::from_mode(0o444));
    }

    let Ok(paths_raw) = fs::read_to_string(&vm.closure_paths) else {
        let _ = fs::remove_dir_all(&stage_dir);
        flock_unlock_file(lock_fd);
        return Err(format!("failed to read {}", vm.closure_paths));
    };

    let mut stage_mode = StageMode::FicloneFirst;
    for raw_line in paths_raw.lines() {
        let sp = raw_line.trim();
        if sp.is_empty() || !sp.starts_with("/nix/store/") || fs::symlink_metadata(sp).is_err() {
            continue;
        }
        let rel = &sp[11..];
        if rel.is_empty() || rel.contains('/') || rel == "." || rel == ".." {
            continue;
        }
        let dst = stage_dir.join(rel);
        if let Err(e) = stage_store_tree(Path::new(sp), &dst, &mut stage_mode) {
            let _ = fs::remove_dir_all(&stage_dir);
            flock_unlock_file(lock_fd);
            return Err(format!("failed to stage {}: {}", sp, e));
        }
    }

    let ready_path = stage_dir.join(".ready");
    if fs::write(&ready_path, b"").is_err() {
        let _ = fs::remove_dir_all(&stage_dir);
        flock_unlock_file(lock_fd);
        return Err("failed to write .ready marker".into());
    }
    let _ = fs::set_permissions(&ready_path, fs::Permissions::from_mode(0o444));
    let old_dir = root.join(format!(".old-{}-{}", vm.profile_key, unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&old_dir);
    let moved_old = closure_dir.exists() && fs::rename(&closure_dir, &old_dir).is_ok();
    let res = if fs::rename(&stage_dir, &closure_dir).is_ok() {
        if moved_old {
            let _ = fs::remove_dir_all(&old_dir);
        }
        Ok(())
    } else {
        if moved_old {
            let _ = fs::rename(&old_dir, &closure_dir);
        }
        let _ = fs::remove_dir_all(&stage_dir);
        Err(format!("failed to rename {} -> {}", stage_dir.display(), closure_dir.display()))
    };
    flock_unlock_file(lock_fd);
    res
}

/// Stage the minimal `virtiofsd`-only `/nix/.kikko-vmm-stores/vfs-{sandbox,app}-<slot>` closure
/// (ONLY `kikko-vm-cli` + `virtiofsd`, zero QEMU/passt/Guest images) for `kikko-virtiofs-{vm,app}@`.
pub fn handle_prepare_vfs_store(args: &[String]) -> i32 {
    let Some(manifest_path) = args.first() else {
        return 0;
    };
    if manifest_path.is_empty() || !Path::new(manifest_path).exists() {
        return 0;
    }
    let expect_app = manifest_path.contains("/app-vms/");
    let vm = match config::load_vm_manifest(Path::new(manifest_path), expect_app) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("kikko-prepare-vfs-store: {}", e);
            return 1;
        }
    };
    if !vm.vfs_closure_paths.is_empty() {
        let slot_key = if expect_app {
            format!("vfs-app-{}", vm.app_key)
        } else {
            format!("vfs-sandbox-{}", vm.id)
        };
        let etc_list: [&Path; 4] = [
            Path::new("/etc/ld-nix.so.preload"),
            Path::new(VM_RUNTIME_JSON),
            Path::new(manifest_path),
            Path::new("/etc/nsswitch.conf"),
        ];
        let sig = format!(
            "vfs|{}|{}|{}|{}|{}",
            vm.vfs_closure_paths,
            canonical_sig("/etc/static"),
            canonical_sig("/etc/ld-nix.so.preload"),
            canonical_sig(VM_RUNTIME_JSON),
            canonical_sig(manifest_path),
        );
        if let Err(e) = stage_vmm_store_atomic(
            &slot_key,
            &sig,
            &vm.vfs_closure_paths,
            &etc_list,
            None,
        ) {
            eprintln!("kikko-prepare-vfs-store: {}", e);
            return 1;
        }
    }
    if let Err(e) = prepare_hardlink_closure_store(&vm) {
        eprintln!("kikko-prepare-vfs-store: {}", e);
        return 1;
    }
    0
}

pub fn handle_prepare_closure_store(args: &[String]) -> i32 {
    let Some(manifest_path) = args.first() else {
        return 0;
    };
    if manifest_path.is_empty() || !Path::new(manifest_path).exists() {
        return 0;
    }
    let rt = match load_runtime_config() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("kikko-prepare-vm-closure-store: {}", e);
            return 1;
        }
    };
    let expect_app = manifest_path.contains("/app-vms/");
    let vm = match config::load_vm_manifest(Path::new(manifest_path), expect_app) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("kikko-prepare-vm-closure-store: {}", e);
            return 1;
        }
    };

    // 1. Always stage a minimal per-VM `/nix/.kikko-vmm-stores/<slot>` so `ai-vm@` and
    //    `kikko-app-vm@` bind-mount strictly this VM's runtime closure onto `/nix/store`
    //    (zero exposure of unrelated Host `/nix/store` paths or other VMs' images).
    if !vm.vmm_closure_paths.is_empty() {
        let slot_key = if expect_app {
            format!("app-{}", vm.app_key)
        } else {
            format!("sandbox-{}", vm.id)
        };
        let etc_list: [&Path; 8] = [
            Path::new("/etc/ld-nix.so.preload"),
            Path::new(VM_RUNTIME_JSON),
            Path::new(manifest_path),
            Path::new("/etc/nsswitch.conf"),
            Path::new("/etc/hosts"),
            Path::new("/etc/services"),
            Path::new("/etc/protocols"),
            Path::new("/etc/gai.conf"),
        ];
        let sig = format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}",
            vm.vmm_closure_paths,
            vm.toplevel,
            vm.store_img,
            vm.store_backend,
            vm.gui_accel,
            canonical_sig("/etc/static"),
            canonical_sig("/etc/ld-nix.so.preload"),
            canonical_sig(VM_RUNTIME_JSON),
            canonical_sig(manifest_path),
        );
        if let Err(e) = stage_vmm_store_atomic(
            &slot_key,
            &sig,
            &vm.vmm_closure_paths,
            &etc_list,
            Some(&vm),
        ) {
            eprintln!("kikko-prepare-vm-closure-store: {}", e);
            return 1;
        }
    }

    // 2. Provision declarative Host L2 `tap` interface & VFIO IOMMU group ACLs as root
    //    before the unprivileged per-VM UID (`kikko-vm-<uid>`) launches the hypervisor.
    if let Err(e) = prepare_tap_interface(&rt, &vm) {
        eprintln!("kikko-prepare-vm-closure-store: {}", e);
        return 1;
    }
    if let Err(e) = prepare_vfio_acls(&rt, &vm) {
        eprintln!("kikko-prepare-vm-closure-store: {}", e);
        return 1;
    }

    if let Err(e) = prepare_hardlink_closure_store(&vm) {
        eprintln!("kikko-prepare-vm-closure-store: {}", e);
        return 1;
    }
    0
}

pub fn handle_gc_closure_stores() -> i32 {
    let root = Path::new(CLOSURES_ROOT);
    if root.is_dir() {
        if let Some(lock_fd) = flock_lock_file(Path::new(CLOSURES_GC_LOCK)) {
            let mut keep: BTreeSet<String> = BTreeSet::new();
            if Path::new(VM_RUNTIME_JSON).exists() {
                if let Ok(rt) = load_runtime_config() {
                    for pk in rt.active_profile_keys {
                        if valid_profile_key(&pk) {
                            keep.insert(pk);
                        }
                    }
                }
            }
            if let Ok(rd) = fs::read_dir("/run") {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().to_string();
                    if !(name.starts_with("ai-vm-") || name.starts_with("kikko-app-")) {
                        continue;
                    }
                    let booted = ent.path().join("booted.json");
                    if let Some(bytes) = sys::read_bounded_file(&booted, config::MAX_BOOTED_BYTES, true) {
                        if let Ok(text) = std::str::from_utf8(&bytes) {
                            if let Ok(val) = kikko_json::parse(text) {
                                if let Some(pk) = val.get_str("profileKey") {
                                    if valid_profile_key(pk) {
                                        keep.insert(pk.to_string());
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if let Ok(rd) = fs::read_dir(root) {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().to_string();
                    if name == ".gc-lock" {
                        continue;
                    }
                    let full = ent.path();
                    if name.starts_with(".staging-") {
                        let live = name
                            .rsplit('-')
                            .next()
                            .and_then(|p| p.parse::<i32>().ok())
                            .map(|pid| kill_pid(pid, 0))
                            .unwrap_or(false);
                        if !live {
                            let _ = fs::remove_dir_all(&full);
                        }
                    } else if let Some(k) = name.strip_prefix(".lock-") {
                        if !keep.contains(k) {
                            let _ = fs::remove_dir_all(root.join(k));
                            let _ = fs::remove_file(&full);
                        }
                    } else if !keep.contains(&name) {
                        let _ = fs::remove_dir_all(&full);
                        let _ = fs::remove_file(&full);
                    }
                }
            }
            flock_unlock_file(lock_fd);
        }
    }

    // Also garbage-collect obsolete per-VM `/nix/.kikko-vmm-stores/*` slots
    let vmm_root = Path::new(VMM_STORES_ROOT);
    if vmm_root.is_dir() {
        if let Some(vlock) = flock_lock_file(Path::new(VMM_STORES_GC_LOCK)) {
            let mut keep_slots: BTreeSet<String> = BTreeSet::new();
            if Path::new(VM_RUNTIME_JSON).exists() {
                if let Ok(rt) = load_runtime_config() {
                    for id in rt.vm_ids {
                        if valid_instance_name(&id) {
                            keep_slots.insert(format!("sandbox-{}", id));
                            keep_slots.insert(format!("vfs-sandbox-{}", id));
                        }
                    }
                    for ak in rt.app_keys {
                        if valid_instance_name(&ak) {
                            keep_slots.insert(format!("app-{}", ak));
                            keep_slots.insert(format!("vfs-app-{}", ak));
                        }
                    }
                }
            }
            if let Ok(rd) = fs::read_dir("/run") {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().to_string();
                    if let Some(id) = name.strip_prefix("ai-vm-") {
                        keep_slots.insert(format!("sandbox-{}", id));
                        keep_slots.insert(format!("vfs-sandbox-{}", id));
                    } else if let Some(id) = name.strip_prefix("kikko-vfs-vm-") {
                        keep_slots.insert(format!("vfs-sandbox-{}", id));
                    } else if let Some(ak) = name.strip_prefix("kikko-app-") {
                        keep_slots.insert(format!("app-{}", ak));
                        keep_slots.insert(format!("vfs-app-{}", ak));
                    } else if let Some(ak) = name.strip_prefix("kikko-vfs-app-") {
                        keep_slots.insert(format!("vfs-app-{}", ak));
                    } else if let Some(wn) = name.strip_prefix("kikko-win-") {
                        keep_slots.insert(format!("win-{}", wn));
                    }
                }
            }
            if let Ok(rd) = fs::read_dir(vmm_root) {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().to_string();
                    if name == ".gc-lock" {
                        continue;
                    }
                    let full = ent.path();
                    if name.starts_with(".staging-") {
                        let live = name
                            .rsplit('-')
                            .next()
                            .and_then(|p| p.parse::<i32>().ok())
                            .map(|pid| kill_pid(pid, 0))
                            .unwrap_or(false);
                        if !live {
                            let _ = fs::remove_dir_all(&full);
                        }
                    } else if !keep_slots.contains(&name) {
                        let _ = fs::remove_dir_all(&full);
                        let _ = fs::remove_file(&full);
                    }
                }
            }
            flock_unlock_file(vlock);
        }
    }
    0
}

// =============================================================================
// 4. `acpi-stop <sandbox|app|win> <id>`
// =============================================================================

pub fn handle_acpi_stop(args: &[String]) -> i32 {
    if args.len() < 2 {
        return 0;
    }
    let kind = args[0].as_str();
    let id = args[1].as_str();
    if !valid_instance_name(id) {
        return 0;
    }
    let run_dir = match kind {
        "app" => PathBuf::from(format!("/run/kikko-app-{}", id)),
        "win" => PathBuf::from(format!("/run/kikko-win-{}", id)),
        _ => PathBuf::from(format!("/run/ai-vm-{}", id)),
    };
    let qmp_sock = run_dir.join("qmp.sock");
    let ch_sock = run_dir.join("ch-api.sock");
    let crosvm_sock = run_dir.join("crosvm.sock");

    let mut sent = false;
    if socket_exists(&qmp_sock) {
        if let Ok(fd) = sys::connect_unix_timeout(&qmp_sock.to_string_lossy(), 2000) {
            let _ = fd_read_line(fd.as_raw_fd(), 4096, 1500);
            if fd_write_all(fd.as_raw_fd(), b"{\"execute\":\"qmp_capabilities\"}\n", false) {
                let _ = fd_read_line(fd.as_raw_fd(), 4096, 1500);
                if fd_write_all(fd.as_raw_fd(), b"{\"execute\":\"system_powerdown\"}\n", true) {
                    let _ = fd_read_line(fd.as_raw_fd(), 4096, 1500);
                    sent = true;
                }
            }
        }
    } else if socket_exists(&ch_sock) {
        if let Ok(fd) = sys::connect_unix_timeout(&ch_sock.to_string_lossy(), 2000) {
            let req = b"PUT /api/v1/vm.power-button HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            if fd_write_all(fd.as_raw_fd(), req, true) {
                let _ = fd_read_bounded(fd.as_raw_fd(), 4096, 2000);
                sent = true;
            }
        }
    } else if socket_exists(&crosvm_sock) {
        if let Ok(rt) = load_runtime_config() {
            let crosvm = bin_of(&rt, "crosvm", "").to_string();
            if !crosvm.is_empty() && Path::new(&crosvm).exists() {
                let cs = crosvm_sock.to_string_lossy().to_string();
                let r = run_capture(&[crosvm.clone(), "powerbtn".into(), cs.clone()], None);
                if !r.as_ref().map(|o| o.exit_code == 0).unwrap_or(false) {
                    let _ = run_capture(&[crosvm, "stop".into(), cs], None);
                }
                sent = true;
            }
        }
    }

    if sent {
        // Under `PrivatePIDs = true`, systemd exports Host `$MAINPID`, which is invisible
        // (`ESRCH`) inside the unit's private PID namespace. Only track `$MAINPID` when
        // `kill(pid, 0)` succeeds on entry; otherwise poll control-socket liveness cleanly.
        let main_pid = std::env::var("MAINPID")
            .ok()
            .and_then(|s| s.trim().parse::<i32>().ok())
            .filter(|&p| p > 0 && kill_pid(p, 0));
        let ctl_sock_alive = |p: &Path, sock_type: i32| -> bool {
            if !socket_exists(p) {
                return false;
            }
            match sys::connect_unix_type_timeout(&p.to_string_lossy(), sock_type, 150) {
                Ok(_) => true,
                // Active listener using a different AF_UNIX socket type still indicates
                // a live peer (dead/unlinked sockets return ECONNREFUSED/ENOENT).
                Err(e) if e == sys::EPROTOTYPE => true,
                Err(_) => false,
            }
        };
        for _ in 0..50 {
            if let Some(pid) = main_pid {
                if !kill_pid(pid, 0) {
                    break;
                }
            }
            if !socket_exists(&qmp_sock) && !socket_exists(&ch_sock) && !socket_exists(&crosvm_sock) {
                break;
            }
            if main_pid.is_none()
                && !ctl_sock_alive(&qmp_sock, sys::SOCK_STREAM)
                && !ctl_sock_alive(&ch_sock, sys::SOCK_STREAM)
                && !ctl_sock_alive(&crosvm_sock, sys::SOCK_SEQPACKET)
            {
                break;
            }
            thread::sleep(Duration::from_millis(500));
        }
    }
    let _ = ETC_KIKKO_DIR;
    0
}

pub fn run_launch_self_test() -> Result<(), String> {
    if !valid_instance_name("sandbox.alpha") || valid_instance_name("../evil") || valid_instance_name("-bad") {
        return Err("valid_instance_name failed".into());
    }
    if !valid_profile_key("abc123._-") || valid_profile_key("../bad") {
        return Err("valid_profile_key failed".into());
    }
    if compute_guest_vcpus(8, 50) != 4 || compute_guest_vcpus(2, 10) != 2 {
        return Err("compute_guest_vcpus mismatch".into());
    }
    if compute_guest_mem_mib(16 * 1024 * 1024, 50, 4096) != 8192
        || compute_guest_mem_mib(4 * 1024 * 1024, 25, 4096) != 4096
    {
        return Err("compute_guest_mem_mib mismatch".into());
    }
    if !udp_forwards_port("53317,8080", "53317") || udp_forwards_port("533170", "53317") {
        return Err("udp_forwards_port mismatch".into());
    }
    let rt_json = kikko_json::parse(r#"{"schemaVersion":1,"devUser":"dev","vmBaseStateDir":"/var/lib/ai-vms","disableIpv6":true}"#)
        .map_err(|e| e.to_string())?;
    let rt = config::parse_runtime_json(&rt_json)?;
    let vm_json = kikko_json::parse(r#"{"schemaVersion":1,"kind":"sandbox","id":"dev.rust","role":"rust","profileKey":"pk1","guestCid":1001,"vsockPort":10001,"storeBackend":"squashfs","toplevel":"/nix/store/x-sys","kernel":"/k","initrd":"/i","serialConsole":true}"#)
        .map_err(|e| e.to_string())?;
    let vm = config::parse_vm_manifest(&vm_json, Vec::new(), false)?;
    let cl = build_guest_cmdline(&vm, &rt, false);
    if !cl.contains("root=fstab init=/nix/store/x-sys/init")
        || !cl.contains("ipv6.disable=1")
        || !cl.contains("regInfo=/nix/store/nix-path-registration")
        || cl.contains("kikko.ephemeral=1")
    {
        return Err(format!("build_guest_cmdline unexpected: {}", cl));
    }
    let hw_json = kikko_json::parse(r#"{"schemaVersion":1,"kind":"sandbox","id":"pentest.hw","role":"pentest-hw","profileKey":"pk2","guestCid":1002,"vsockPort":10002,"storeBackend":"squashfs","toplevel":"/nix/store/x-sys","kernel":"/k","initrd":"/i","ephemeral":true,"hwUsb":["1d50:6089"],"hwSerial":["/dev/ttyUSB0"],"hwVfioPci":["0000:03:00.0"]}"#)
        .map_err(|e| e.to_string())?;
    let hw_vm = config::parse_vm_manifest(&hw_json, Vec::new(), false)?;
    let hw_cl = build_guest_cmdline(&hw_vm, &rt, false);
    if !hw_cl.contains("kikko.ephemeral=1") {
        return Err(format!("ephemeral cmdline missing kikko.ephemeral=1: {}", hw_cl));
    }
    let hw_args = build_qemu_hardware_args(&hw_vm)?;
    if !hw_args.iter().any(|a| a == "qemu-xhci,id=xhci")
        || !hw_args.iter().any(|a| a == "usb-host,bus=xhci.0,vendorid=0x1d50,productid=0x6089")
        || !hw_args.iter().any(|a| a == "serial,id=hwser0,path=/dev/ttyUSB0")
        || !hw_args.iter().any(|a| a == "vfio-pci,host=0000:03:00.0")
    {
        return Err(format!("build_qemu_hardware_args unexpected: {:?}", hw_args));
    }
    if valid_hw_usb("1d50:zzzz") || valid_hw_serial("/dev/mem") || valid_hw_vfio_pci("0000:03:00.9") {
        return Err("hardware validator accepted malformed input".into());
    }
    if !valid_net_ifname("ktap0") || !valid_net_ifname("tap-lab0") || valid_net_ifname("a/b") || valid_net_ifname("0123456789abcdef") {
        return Err("valid_net_ifname check failed".into());
    }

    // In-process stage_store_tree test (dir + regular file + symlink)
    let tmp = std::env::temp_dir().join(format!("kikko-stage-test-{}", unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&tmp);
    let src_dir = tmp.join("src");
    let dst_dir = tmp.join("dst");
    fs::create_dir_all(src_dir.join("sub")).map_err(|e| e.to_string())?;
    fs::write(src_dir.join("sub/hello.txt"), b"kikko-stage").map_err(|e| e.to_string())?;
    unix_symlink("sub/hello.txt", src_dir.join("link")).map_err(|e| e.to_string())?;
    let mut stage_mode = StageMode::FicloneFirst;
    stage_store_tree(&src_dir, &dst_dir, &mut stage_mode)?;
    let staged_body = fs::read_to_string(dst_dir.join("sub/hello.txt")).map_err(|e| e.to_string())?;
    let staged_link = fs::read_link(dst_dir.join("link")).map_err(|e| e.to_string())?;

    // NixOS `/etc/static` symlink-chain isolation test: must stage intermediate symlink + leaf
    // without leaking sibling files in `<etc-hash>/etc/kikko/`.
    let fake_store = tmp.join("store");
    let fake_etc = tmp.join("etc");
    let fake_stage = tmp.join("stage");
    fs::create_dir_all(fake_store.join("etc-hash/etc/kikko")).map_err(|e| e.to_string())?;
    fs::create_dir_all(fake_etc.join("kikko")).map_err(|e| e.to_string())?;
    fs::write(fake_store.join("leaf-vm.json"), b"{\"ok\":true}").map_err(|e| e.to_string())?;
    fs::write(fake_store.join("etc-hash/etc/kikko/secret-sibling.json"), b"secret")
        .map_err(|e| e.to_string())?;
    unix_symlink(fake_store.join("etc-hash/etc"), fake_etc.join("static"))
        .map_err(|e| e.to_string())?;
    unix_symlink(
        fake_store.join("leaf-vm.json"),
        fake_store.join("etc-hash/etc/kikko/vm.json"),
    )
    .map_err(|e| e.to_string())?;
    unix_symlink(
        fake_etc.join("static/kikko/vm.json"),
        fake_etc.join("kikko/vm.json"),
    )
    .map_err(|e| e.to_string())?;
    stage_store_symlink_chain_under(
        &fake_etc.join("kikko/vm.json"),
        &fake_store,
        &fake_stage,
        &mut stage_mode,
    );
    let mid_link_ok = fs::read_link(fake_stage.join("etc-hash/etc/kikko/vm.json"))
        .map(|t| t == fake_store.join("leaf-vm.json"))
        .unwrap_or(false);
    let leaf_ok = fs::read_to_string(fake_stage.join("leaf-vm.json"))
        .map(|s| s == "{\"ok\":true}")
        .unwrap_or(false);
    let sibling_absent = !fake_stage.join("etc-hash/etc/kikko/secret-sibling.json").exists();

    let _ = fs::remove_dir_all(&tmp);
    if staged_body != "kikko-stage" || staged_link != Path::new("sub/hello.txt") {
        return Err("stage_store_tree content/symlink mismatch".into());
    }
    if !mid_link_ok || !leaf_ok || !sibling_absent {
        return Err(format!(
            "stage_store_symlink_chain_under failed: mid={} leaf={} sibling_absent={}",
            mid_link_ok, leaf_ok, sibling_absent
        ));
    }

    // virtiofsd argv namespace-sandbox + uid/gid-map + translation checks
    let ws_vfs = build_virtiofsd_argv(
        "/bin/virtiofsd",
        Path::new("/run/kikko-vfs-vm-sandbox/vfs-workspace.sock"),
        Path::new("/home/dev/workspaces/sandbox"),
        None,
        false,
        false,
        false,
        10001,
        10001,
    );
    if !ws_vfs.iter().any(|a| a == "--sandbox=namespace")
        || !ws_vfs.iter().any(|a| a == "--seccomp=kill")
        || !ws_vfs.iter().any(|a| a == "--uid-map=:0:10001:1:")
        || !ws_vfs.iter().any(|a| a == "--gid-map=:0:10001:1:")
        || !ws_vfs.iter().any(|a| a == "--translate-uid=squash-host:0:1001:4294967295")
        || !ws_vfs.iter().any(|a| a == "--translate-gid=squash-host:0:100:4294967295")
        || !ws_vfs.iter().any(|a| a == "--translate-uid=squash-guest:0:0:4294967295")
        || !ws_vfs.iter().any(|a| a == "--translate-gid=squash-guest:0:0:4294967295")
    {
        return Err(format!("workspace virtiofsd argv mismatch: {:?}", ws_vfs));
    }
    let store_vfs = build_virtiofsd_argv(
        "/bin/virtiofsd",
        Path::new("/run/kikko-vfs-app-app-firefox/vfs-ro-store.sock"),
        Path::new("/nix/.kikko-vm-closures/pk1"),
        Some("kikko_ro_store"),
        true,
        true,
        true,
        10001,
        10001,
    );
    if !store_vfs.iter().any(|a| a == "--sandbox=namespace")
        || !store_vfs.iter().any(|a| a == "--readonly")
        || !store_vfs.iter().any(|a| a == "--tag=kikko_ro_store")
        || !store_vfs.iter().any(|a| a == "--uid-map=:0:10001:1:")
        || !store_vfs.iter().any(|a| a == "--translate-uid=squash-host:0:0:4294967295")
        || !store_vfs.iter().any(|a| a == "--translate-gid=squash-host:0:0:4294967295")
        || store_vfs.iter().any(|a| a.contains("squash-guest"))
    {
        return Err(format!("store virtiofsd argv mismatch: {:?}", store_vfs));
    }
    Ok(())
}
