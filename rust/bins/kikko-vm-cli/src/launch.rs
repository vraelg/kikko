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
    supervise_helpers_teardown,
};

const CLOSURES_ROOT: &str = "/nix/.kikko-vm-closures";
const CLOSURES_GC_LOCK: &str = "/nix/.kikko-vm-closures/.gc-lock";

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

fn wait_sock_or_abort(helpers: &[i32], sock: &Path, label: &str) -> Result<(), String> {
    if sys::wait_path_inotify(sock, WaitPathKind::Socket, 6000, None) {
        Ok(())
    } else {
        supervise_helpers_teardown(helpers);
        Err(format!("timed out waiting for {} socket: {}", label, sock.display()))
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

fn spawn_qemu_virtiofs_share(
    vfs_bin: &str,
    helpers: &mut Vec<i32>,
    run_dir: &Path,
    sock_name: &str,
    shared_dir: &Path,
    tag: &str,
    read_only: bool,
    chr_id: &str,
    cache_always: bool,
) -> Result<Vec<String>, String> {
    let sock = run_dir.join(sock_name);
    let _ = fs::remove_file(&sock);
    let mut vfs_argv = vec![
        vfs_bin.to_string(),
        format!("--socket-path={}", sock.display()),
        format!("--shared-dir={}", shared_dir.display()),
        "--sandbox=namespace".into(),
        "--seccomp=kill".into(),
        "--log-level=error".into(),
    ];
    if read_only {
        vfs_argv.push("--readonly".into());
    }
    if cache_always {
        vfs_argv.push("--cache=always".into());
    } else {
        vfs_argv.push("--cache=auto".into());
    }
    spawn_helper_or_abort(helpers, vfs_bin, &vfs_argv)?;
    wait_sock_or_abort(helpers, &sock, &format!("virtiofsd {}", tag))?;
    Ok(vec![
        "-chardev".into(),
        format!("socket,id={},path={}", chr_id, sock.display()),
        "-device".into(),
        format!("vhost-user-fs-pci,queue-size=1024,chardev={},tag={}", chr_id, tag),
    ])
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum StageMode {
    /// Prefer CoW reflink (`FICLONE` on `bcachefs`/`xfs`) so Guest store trees share ZERO
    /// Host `/nix/store` inode metadata (`st_nlink`), falling back to `hard_link` -> `copy`.
    FicloneFirst,
    HardlinkFallback,
    CopyFallback,
}

fn try_ficlone_file(src: &Path, dst: &Path) -> Result<bool, String> {
    let in_f = fs::File::open(src).map_err(|e| format!("open {}: {}", src.display(), e))?;
    let out_f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dst)
        .map_err(|e| format!("create {}: {}", dst.display(), e))?;
    let cloned = unsafe { sys::ioctl(out_f.as_raw_fd(), FICLONE, in_f.as_raw_fd() as c_ulong) } == 0;
    drop(in_f);
    drop(out_f);
    if cloned {
        if let Ok(meta) = fs::symlink_metadata(src) {
            let _ = fs::set_permissions(dst, meta.permissions());
        }
        Ok(true)
    } else {
        let _ = fs::remove_file(dst);
        Ok(false)
    }
}

/// Fast in-process recursive store-path stager (`FICLONE` CoW reflink -> `hard_link` -> `fs::copy`),
/// isolating Host `/nix/store` inode metadata on CoW filesystems (`bcachefs`/`xfs`) while eliminating
/// thousands of per-path `fork()+exec(cp)` subprocesses on cold VM start.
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
            if try_ficlone_file(src, dst)? {
                return Ok(());
            }
            *mode = StageMode::HardlinkFallback;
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
    let state_dir = PathBuf::from(format!("{}/{}", rt.vm_base_state_dir, id));
    let work_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, id));
    let disk_img = state_dir.join("root.ext4.img");
    let console_sock = run_dir.join("console.sock");
    let admin_sock = run_dir.join("admin-console.sock");
    let qmp_sock = run_dir.join("qmp.sock");

    for stale in [&console_sock, &admin_sock, &qmp_sock] {
        let _ = fs::remove_file(stale);
    }
    let _ = ensure_dir(&work_dir, None);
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

    let use_virtiofs_ws = vm.workspace_backend == "virtiofs";
    let needs_vfs = use_virtiofs_ws || vm.store_backend == "hardlink-virtiofs";
    let vfs_bin = bin_of(&rt, "virtiofsd", "");
    if needs_vfs && (vfs_bin.is_empty() || !Path::new(vfs_bin).exists()) {
        eprintln!("start-ai-vm-instance: virtiofsd binary unavailable (required for virtiofs workspace/store)");
        return 1;
    }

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
        if !valid_profile_key(&vm.profile_key) {
            eprintln!("start-ai-vm-instance: invalid profileKey '{}'", vm.profile_key);
            return 1;
        }
        let closure_dir = PathBuf::from(format!("{}/{}", CLOSURES_ROOT, vm.profile_key));
        if !closure_dir.join(".ready").is_file() {
            eprintln!(
                "start-ai-vm-instance: closure store not prepared ({}/.ready missing)",
                closure_dir.display()
            );
            return 1;
        }
        match spawn_qemu_virtiofs_share(
            vfs_bin,
            &mut helpers,
            &run_dir,
            "vfs-ro-store.sock",
            &closure_dir,
            "kikko_ro_store",
            true,
            "char_ro_store",
            true,
        ) {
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
        match spawn_qemu_virtiofs_share(
            vfs_bin,
            &mut helpers,
            &run_dir,
            "vfs-workspace.sock",
            &work_dir,
            "workspace",
            false,
            "char_workspace",
            false,
        ) {
            Ok(args) => store_args.extend(args),
            Err(e) => {
                eprintln!("start-ai-vm-instance: {}", e);
                return 1;
            }
        }

        for (idx, sh) in vm.ch_shares.iter().enumerate() {
            let chr_id = format!("char_share_{}", idx);
            let sock_name = format!("vfs-{}.sock", sh.tag);
            match spawn_qemu_virtiofs_share(
                vfs_bin,
                &mut helpers,
                &run_dir,
                &sock_name,
                Path::new(&sh.host_path),
                &sh.tag,
                sh.mode == "ro",
                &chr_id,
                false,
            ) {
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
    let state_dir = PathBuf::from(format!("{}/{}", rt.vm_base_state_dir, app_key));
    let work_dir = PathBuf::from(format!("{}/{}", rt.dev_workspaces_dir, app_key));
    let disk_img = state_dir.join("root.ext4.img");
    let console_sock = run_dir.join("console.sock");
    let qmp_sock = run_dir.join("qmp.sock");
    let ch_api_sock = run_dir.join("ch-api.sock");
    let crosvm_sock = run_dir.join("crosvm.sock");

    for stale in [&console_sock, &qmp_sock, &ch_api_sock, &crosvm_sock] {
        let _ = fs::remove_file(stale);
    }
    let _ = ensure_dir(&work_dir, None);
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
            let vfs_bin = bin_of(&rt, "virtiofsd", "");
            let use_virtiofs_ws = vm.workspace_backend == "virtiofs";
            let needs_vfs = use_virtiofs_ws || vm.store_backend == "hardlink-virtiofs";
            if qemu_bin.is_empty() || !Path::new(qemu_bin).exists() {
                eprintln!("start-kikko-app-vm-instance: QEMU binary unavailable");
                return 1;
            }
            if needs_vfs && (vfs_bin.is_empty() || !Path::new(vfs_bin).exists()) {
                eprintln!("start-kikko-app-vm-instance: virtiofsd binary unavailable");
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
                if !valid_profile_key(&vm.profile_key) {
                    eprintln!("start-kikko-app-vm-instance: invalid profileKey");
                    return 1;
                }
                let closure_dir = PathBuf::from(format!("{}/{}", CLOSURES_ROOT, vm.profile_key));
                if !closure_dir.join(".ready").is_file() {
                    eprintln!("start-kikko-app-vm-instance: closure store not prepared");
                    return 1;
                }
                match spawn_qemu_virtiofs_share(
                    vfs_bin,
                    &mut helpers,
                    &run_dir,
                    "vfs-ro-store.sock",
                    &closure_dir,
                    "kikko_ro_store",
                    true,
                    "chr_ro_store",
                    true,
                ) {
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
                match spawn_qemu_virtiofs_share(
                    vfs_bin,
                    &mut helpers,
                    &run_dir,
                    "vfs-workspace.sock",
                    &work_dir,
                    "workspace",
                    false,
                    "chr_workspace",
                    false,
                ) {
                    Ok(args) => store_args.extend(args),
                    Err(e) => {
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                }

                for (idx, sh) in vm.ch_shares.iter().enumerate() {
                    let chr_id = format!("chr_share_{}", idx);
                    let sock_name = format!("vfs-{}.sock", sh.tag);
                    match spawn_qemu_virtiofs_share(
                        vfs_bin,
                        &mut helpers,
                        &run_dir,
                        &sock_name,
                        Path::new(&sh.host_path),
                        &sh.tag,
                        sh.mode == "ro",
                        &chr_id,
                        false,
                    ) {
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
            let vfs_bin = bin_of(&rt, "virtiofsd", "");
            if ch_bin.is_empty() || !Path::new(ch_bin).exists() || vfs_bin.is_empty() || !Path::new(vfs_bin).exists() {
                eprintln!("start-kikko-app-vm-instance: cloud-hypervisor or virtiofsd unavailable");
                return 1;
            }
            let work_sock = run_dir.join("vfs-workspace.sock");
            let vsock_sock = run_dir.join("vsock.sock");
            let _ = fs::remove_file(&work_sock);
            let _ = fs::remove_file(&vsock_sock);

            let wargv = vec![
                vfs_bin.to_string(),
                format!("--socket-path={}", work_sock.display()),
                format!("--shared-dir={}", work_dir.display()),
                "--sandbox=namespace".into(),
            "--seccomp=kill".into(),
                "--cache=auto".into(),
            ];
            if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &wargv)
                .and_then(|_| wait_sock_or_abort(&helpers, &work_sock, "virtiofsd workspace"))
            {
                eprintln!("start-kikko-app-vm-instance: {}", e);
                return 1;
            }

            let mut ch_fs = vec![format!(
                "tag=workspace,socket={},num_queues=1,queue_size=512",
                work_sock.display()
            )];
            let mut ch_disk: Vec<String> = Vec::new();
            if !vm.ephemeral {
                ch_disk.push(format!("path={},sparse=on", disk_img.display()));
            }

            if vm.store_backend == "hardlink-virtiofs" {
                if !valid_profile_key(&vm.profile_key) {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: invalid profileKey");
                    return 1;
                }
                let closure_dir = PathBuf::from(format!("{}/{}", CLOSURES_ROOT, vm.profile_key));
                if !closure_dir.join(".ready").is_file() {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: closure store not prepared");
                    return 1;
                }
                let store_sock = run_dir.join("vfs-ro-store.sock");
                let _ = fs::remove_file(&store_sock);
                let sargv = vec![
                    vfs_bin.to_string(),
                    format!("--socket-path={}", store_sock.display()),
                    format!("--shared-dir={}", closure_dir.display()),
                    "--readonly".into(),
                    "--sandbox=namespace".into(),
            "--seccomp=kill".into(),
                    "--cache=always".into(),
                ];
                if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &sargv)
                    .and_then(|_| wait_sock_or_abort(&helpers, &store_sock, "virtiofsd ro-store"))
                {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
                ch_fs.push(format!(
                    "tag=kikko_ro_store,socket={},num_queues=1,queue_size=512",
                    store_sock.display()
                ));
            } else {
                ch_disk.push(format!("path={},readonly=on,serial=kikko-ro-store", vm.store_img));
            }

            for sh in &vm.ch_shares {
                let ssock = run_dir.join(format!("vfs-{}.sock", sh.tag));
                let _ = fs::remove_file(&ssock);
                let mut sargv = vec![
                    vfs_bin.to_string(),
                    format!("--socket-path={}", ssock.display()),
                    format!("--shared-dir={}", sh.host_path),
                    "--sandbox=namespace".into(),
            "--seccomp=kill".into(),
                    "--cache=auto".into(),
                    "--log-level=error".into(),
                ];
                if sh.mode == "ro" {
                    sargv.push("--readonly".into());
                }
                if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &sargv)
                    .and_then(|_| wait_sock_or_abort(&helpers, &ssock, &sh.tag))
                {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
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
            let vfs_bin = bin_of(&rt, "virtiofsd", "");
            if crosvm_bin.is_empty() || !Path::new(crosvm_bin).exists() || hub_bin.is_empty() || !Path::new(hub_bin).exists() {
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
                "--shared-dir".into(),
                format!("{}:workspace:type=fs:cache=auto", work_dir.display()),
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
                if vfs_bin.is_empty() || !Path::new(vfs_bin).exists() || !valid_profile_key(&vm.profile_key) {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: virtiofsd required for read-only crosvm store (refusing fail-open rw --shared-dir)");
                    return 1;
                }
                let closure_dir = PathBuf::from(format!("{}/{}", CLOSURES_ROOT, vm.profile_key));
                if !closure_dir.join(".ready").is_file() {
                    supervise_helpers_teardown(&helpers);
                    eprintln!("start-kikko-app-vm-instance: closure store not prepared");
                    return 1;
                }
                let store_vfs_sock = run_dir.join("vfs-store.sock");
                let _ = fs::remove_file(&store_vfs_sock);
                let sargv = vec![
                    vfs_bin.to_string(),
                    format!("--socket-path={}", store_vfs_sock.display()),
                    format!("--shared-dir={}", closure_dir.display()),
                    "--tag=kikko_ro_store".into(),
                    "--sandbox=namespace".into(),
            "--seccomp=kill".into(),
                    "--readonly".into(),
                    "--cache=always".into(),
                    "--log-level=error".into(),
                ];
                if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &sargv)
                    .and_then(|_| wait_sock_or_abort(&helpers, &store_vfs_sock, "virtiofsd crosvm store"))
                {
                    eprintln!("start-kikko-app-vm-instance: {}", e);
                    return 1;
                }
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
                if sh.mode == "ro" {
                    if vfs_bin.is_empty() || !Path::new(vfs_bin).exists() {
                        supervise_helpers_teardown(&helpers);
                        eprintln!("start-kikko-app-vm-instance: virtiofsd required for read-only crosvm share '{}'", sh.tag);
                        return 1;
                    }
                    let ssock = run_dir.join(format!("vfs-{}.sock", sh.tag));
                    let _ = fs::remove_file(&ssock);
                    let sargv = vec![
                        vfs_bin.to_string(),
                        format!("--socket-path={}", ssock.display()),
                        format!("--shared-dir={}", sh.host_path),
                        format!("--tag={}", sh.tag),
                        "--sandbox=namespace".into(),
            "--seccomp=kill".into(),
                        "--readonly".into(),
                        "--cache=auto".into(),
                        "--log-level=error".into(),
                    ];
                    if let Err(e) = spawn_helper_or_abort(&mut helpers, vfs_bin, &sargv)
                        .and_then(|_| wait_sock_or_abort(&helpers, &ssock, &sh.tag))
                    {
                        eprintln!("start-kikko-app-vm-instance: {}", e);
                        return 1;
                    }
                    cr_argv.extend(["--vhost-user".into(), format!("fs,socket={}", ssock.display())]);
                } else {
                    cr_argv.extend([
                        "--shared-dir".into(),
                        format!("{}:{}:type=fs:cache=auto", sh.host_path, sh.tag),
                    ]);
                }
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
// 3. `prepare-closure-store` & `gc-closure-stores`
// =============================================================================

pub fn handle_prepare_closure_store(args: &[String]) -> i32 {
    let Some(manifest_path) = args.first() else {
        return 0;
    };
    if manifest_path.is_empty() || !Path::new(manifest_path).exists() {
        return 0;
    }
    let _rt = match load_runtime_config() {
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
    if vm.store_backend != "hardlink-virtiofs" {
        return 0;
    }
    if !valid_profile_key(&vm.profile_key) {
        eprintln!("kikko-prepare-vm-closure-store: invalid profileKey '{}'", vm.profile_key);
        return 1;
    }
    if !Path::new(&vm.closure_paths).is_file() {
        eprintln!("kikko-prepare-vm-closure-store: missing closurePaths '{}'", vm.closure_paths);
        return 1;
    }

    let root = Path::new(CLOSURES_ROOT);
    if !ensure_dir(root, Some(0o755)) {
        eprintln!("kikko-prepare-vm-closure-store: failed to create {}", CLOSURES_ROOT);
        return 1;
    }
    let Some(lock_fd) = flock_lock_file(Path::new(CLOSURES_GC_LOCK)) else {
        eprintln!("kikko-prepare-vm-closure-store: failed to lock {}", CLOSURES_GC_LOCK);
        return 1;
    };

    let closure_dir = root.join(&vm.profile_key);
    if closure_dir.join(".ready").is_file() {
        flock_unlock_file(lock_fd);
        return 0;
    }

    let stage_dir = root.join(format!(".staging-{}-{}", vm.profile_key, unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&stage_dir);
    if !ensure_dir(&stage_dir, Some(0o755)) {
        flock_unlock_file(lock_fd);
        eprintln!("kikko-prepare-vm-closure-store: failed to create staging dir");
        return 1;
    }

    if Path::new(&vm.reg_info).is_file() {
        let reg_dst = stage_dir.join("nix-path-registration");
        if let Err(e) = fs::copy(&vm.reg_info, &reg_dst) {
            let _ = fs::remove_dir_all(&stage_dir);
            flock_unlock_file(lock_fd);
            eprintln!("kikko-prepare-vm-closure-store: failed to copy regInfo {}: {}", vm.reg_info, e);
            return 1;
        }
        let _ = fs::set_permissions(&reg_dst, fs::Permissions::from_mode(0o444));
    }

    let Ok(paths_raw) = fs::read_to_string(&vm.closure_paths) else {
        let _ = fs::remove_dir_all(&stage_dir);
        flock_unlock_file(lock_fd);
        eprintln!("kikko-prepare-vm-closure-store: failed to read {}", vm.closure_paths);
        return 1;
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
            eprintln!("kikko-prepare-vm-closure-store: failed to stage {}: {}", sp, e);
            return 1;
        }
    }

    let ready_path = stage_dir.join(".ready");
    if fs::write(&ready_path, b"").is_err() {
        let _ = fs::remove_dir_all(&stage_dir);
        flock_unlock_file(lock_fd);
        return 1;
    }
    let _ = fs::set_permissions(&ready_path, fs::Permissions::from_mode(0o444));
    let _ = fs::remove_dir_all(&closure_dir);
    let rc = if fs::rename(&stage_dir, &closure_dir).is_ok() {
        0
    } else {
        let _ = fs::remove_dir_all(&stage_dir);
        1
    };
    flock_unlock_file(lock_fd);
    rc
}

pub fn handle_gc_closure_stores() -> i32 {
    let root = Path::new(CLOSURES_ROOT);
    if !root.is_dir() {
        return 0;
    }
    let Some(lock_fd) = flock_lock_file(Path::new(CLOSURES_GC_LOCK)) else {
        return 0;
    };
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
        let main_pid = std::env::var("MAINPID")
            .ok()
            .and_then(|s| s.trim().parse::<i32>().ok())
            .filter(|&p| p > 0);
        for _ in 0..50 {
            if let Some(pid) = main_pid {
                if !kill_pid(pid, 0) {
                    break;
                }
            }
            if !socket_exists(&qmp_sock) && !socket_exists(&ch_sock) && !socket_exists(&crosvm_sock) {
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
    let _ = fs::remove_dir_all(&tmp);
    if staged_body != "kikko-stage" || staged_link != Path::new("sub/hello.txt") {
        return Err("stage_store_tree content/symlink mismatch".into());
    }
    Ok(())
}
