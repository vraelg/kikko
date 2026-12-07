//! Read-only Host post-boot security audit (`kikko-doctor`) and 4-layer 4096-byte
//! storage stack alignment & LUKSv1/LUKSv2 header verifier (`alignment-validator`).

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::Path;

use kikko_json::JsonValue;
use kikko_sys as sys;

use crate::config::{CtlConfig, bin_of, is_executable_file, load_ctl_config, run_capture};
use crate::storage_ops::{blk_geometry, pread_bytes};

// =============================================================================
// On-Disk LUKSv1 & LUKSv2 Binary/JSON Header Parser
// =============================================================================

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct LuksHeaderInfo {
    pub version: u16,
    pub sector_size: u64,
    pub payload_offset: u64,
}

fn parse_json_u64_or_str(val: &JsonValue) -> Option<u64> {
    if let Some(n) = val.as_u64() {
        return Some(n);
    }
    if let Some(s) = val.as_str() {
        if !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) {
            return s.parse::<u64>().ok();
        }
    }
    None
}

pub fn inspect_luks_reader<F>(mut reader: F) -> Result<LuksHeaderInfo, String>
where
    F: FnMut(u64, usize) -> Result<Vec<u8>, String>,
{
    let hdr0 = reader(0, 4096)?;
    if hdr0.len() < 112 {
        return Err("LUKS header truncated (< 112 bytes)".into());
    }
    if &hdr0[0..6] != b"LUKS\xba\xbe" {
        return Err("missing LUKS magic bytes".into());
    }
    let ver = u16::from_be_bytes([hdr0[6], hdr0[7]]);
    match ver {
        1 => {
            let payload_sectors = u32::from_be_bytes([hdr0[104], hdr0[105], hdr0[106], hdr0[107]]) as u64;
            Ok(LuksHeaderInfo {
                version: 1,
                sector_size: 512,
                payload_offset: payload_sectors * 512,
            })
        }
        2 => {
            let hdr_size = u64::from_be_bytes(hdr0[8..16].try_into().unwrap());
            if !(8192..=4_194_304).contains(&hdr_size) {
                return Err(format!("LUKS2 hdr_size out of range ({})", hdr_size));
            }
            let json_len = ((hdr_size - 4096) as usize).min(262_144);
            let raw_json = reader(4096, json_len)?;
            let nul_pos = raw_json.iter().position(|&b| b == 0).unwrap_or(raw_json.len());
            let json_str = std::str::from_utf8(&raw_json[..nul_pos])
                .map_err(|_| "LUKS2 JSON metadata is not valid UTF-8".to_string())?;
            let root = kikko_json::parse(json_str).map_err(|e| format!("LUKS2 JSON: {}", e))?;
            let segs = root
                .get_object("segments")
                .ok_or_else(|| "LUKS2 JSON missing 'segments'".to_string())?;

            let seg = segs
                .values()
                .find(|v| v.get_str("type") == Some("crypt"))
                .or_else(|| segs.get("0"))
                .or_else(|| segs.values().next())
                .ok_or_else(|| "LUKS2 JSON has no crypt segment".to_string())?;

            let offset = seg
                .get("offset")
                .and_then(parse_json_u64_or_str)
                .ok_or_else(|| "LUKS2 segment missing 'offset'".to_string())?;
            let sector_size = seg
                .get("sector_size")
                .and_then(parse_json_u64_or_str)
                .ok_or_else(|| "LUKS2 segment missing 'sector_size'".to_string())?;
            if sector_size == 0 {
                return Err("LUKS2 segment sector_size is 0".into());
            }
            Ok(LuksHeaderInfo {
                version: 2,
                sector_size,
                payload_offset: offset,
            })
        }
        other => Err(format!("unsupported LUKS version {}", other)),
    }
}

pub fn disk_part_name(disk: &str, part_num: u32) -> String {
    let resolved = fs::canonicalize(disk)
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_else(|_| disk.to_string());
    let base = resolved.rsplit('/').next().unwrap_or(&resolved);
    if base.as_bytes().last().map(|b| b.is_ascii_digit()).unwrap_or(false) {
        format!("{}p{}", base, part_num)
    } else {
        format!("{}{}", base, part_num)
    }
}

fn is_block_device(path: &str) -> bool {
    fs::metadata(path)
        .map(|m| m.file_type().is_block_device())
        .unwrap_or(false)
}

fn read_sys_u64(path: &str) -> Option<u64> {
    fs::read_to_string(path).ok()?.trim().parse::<u64>().ok()
}

// =============================================================================
// 4-Layer Storage Alignment Validator (`alignment-validator`)
// =============================================================================

pub fn run_alignment_validator(cfg: &CtlConfig, disk: &str, mount_target: &str, quiet: bool) -> i32 {
    let mut failed = false;
    macro_rules! log {
        ($($t:tt)*) => { if !quiet { println!($($t)*); } };
    }
    macro_rules! fail {
        ($($t:tt)*) => {{
            failed = true;
            if !quiet { eprintln!($($t)*); }
        }};
    }

    log!("=== Kikko 4-Layer Storage Alignment Validator ({} -> {}) ===", disk, mount_target);

    // [1/4] Hardware Block & NVMe LBA Check
    log!("\n[1/4] Hardware Block & NVMe LBA Geometry:");
    if !is_block_device(disk) {
        if !quiet { eprintln!("  [FAIL] {} is not a block device", disk); }
        return 1;
    }
    let geo = match blk_geometry(disk) {
        Ok(g) => g,
        Err(e) => {
            if !quiet { eprintln!("  [FAIL] blk_geometry({}): {}", disk, e); }
            return 1;
        }
    };
    let boot_disk = if cfg.storage.boot_disk.is_empty() {
        disk.to_string()
    } else {
        cfg.storage.boot_disk.clone()
    };
    let grub_cryptodisk = cfg.storage.boot_encryption != "none";
    if grub_cryptodisk && boot_disk == disk {
        if geo.logical_sector != 512 {
            fail!("  [FAIL] GRUB cryptodisk requires 512B logical LBA on {}, got {}B", disk, geo.logical_sector);
        } else {
            log!("  [PASS] {} logical={}B physical={}B align_off={}", disk, geo.logical_sector, geo.physical_sector, geo.alignment_offset);
        }
    } else if geo.logical_sector != 512 && geo.logical_sector != 4096 {
        fail!("  [FAIL] unexpected logical sector size {}B on {}", geo.logical_sector, disk);
    } else {
        log!("  [PASS] {} logical={}B physical={}B align_off={}", disk, geo.logical_sector, geo.physical_sector, geo.alignment_offset);
    }
    if geo.alignment_offset != 0 {
        fail!("  [FAIL] non-zero alignment_offset ({}) on {}", geo.alignment_offset, disk);
    }

    if boot_disk != disk && is_block_device(&boot_disk) {
        match blk_geometry(&boot_disk) {
            Ok(bgeo) => {
                if grub_cryptodisk && bgeo.logical_sector != 512 {
                    fail!("  [FAIL] bootDisk {} logical sector must be 512B for GRUB cryptodisk, got {}", boot_disk, bgeo.logical_sector);
                }
                if bgeo.alignment_offset != 0 {
                    fail!("  [FAIL] bootDisk {} has non-zero alignment_offset {}", boot_disk, bgeo.alignment_offset);
                }
                for &bp in &cfg.storage.expected_boot_disk_gpt_partitions {
                    let bpart = disk_part_name(&boot_disk, bp);
                    if let Some(start) = read_sys_u64(&format!("/sys/class/block/{}/start", bpart)) {
                        if (start * 512) % 4096 != 0 {
                            fail!("  [FAIL] bootDisk partition {} not 4K-aligned (start={} sectors)", bpart, start);
                        }
                    } else {
                        fail!("  [FAIL] bootDisk partition {} missing in sysfs", bpart);
                    }
                }
            }
            Err(e) => fail!("  [FAIL] blk_geometry({}): {}", boot_disk, e),
        }
    }

    if !quiet && disk.starts_with("/dev/nvme") {
        let nvme = bin_of(cfg, "nvme", "nvme");
        if let Some(o) = run_capture(&[nvme, "id-ns".into(), "-H".into(), disk.to_string()], None, None) {
            for ln in o.stdout.lines() {
                if ln.contains("LBA Format") || ln.contains("in use") {
                    println!("  {}", ln.trim());
                }
            }
        }
    }

    // [2/4] GPT Partition Alignment Check
    log!("\n[2/4] GPT Partition Alignment:");
    if cfg.storage.expected_gpt_partitions.is_empty() {
        log!("  [PASS] Partitionless root disk topology (detached header / raw pool).");
    } else {
        let hard_align = 4096u64.max(geo.physical_sector as u64).max(geo.logical_sector as u64);
        for &p in &cfg.storage.expected_gpt_partitions {
            let part = disk_part_name(disk, p);
            let Some(start_sec) = read_sys_u64(&format!("/sys/class/block/{}/start", part)) else {
                fail!("  [FAIL] /sys/class/block/{}/start not readable", part);
                continue;
            };
            let part_ao = read_sys_u64(&format!("/sys/class/block/{}/alignment_offset", part)).unwrap_or(0);
            let start_bytes = start_sec * 512;
            let ao = geo.alignment_offset.max(0) as u64;
            if start_bytes % 4096 == 0 && (start_bytes + ao) % hard_align == 0 && part_ao == 0 {
                log!("  [PASS] /dev/{} start={} bytes (4K & {}-byte aligned)", part, start_bytes, hard_align);
            } else {
                fail!("  [FAIL] /dev/{} misaligned (start={}B, hard_align={}B, part_ao={})", part, start_bytes, hard_align, part_ao);
            }
            let opt_io = geo.optimal_io as u64;
            if opt_io > 0 && opt_io % 512 == 0 && (start_bytes + ao) % opt_io != 0 {
                log!("  [NOTE] /dev/{} start not aligned to advisory optimal_io_size ({}B)", part, opt_io);
            }
        }
    }

    // [3/4] Encryption Header & Sector/Payload Check
    log!("\n[3/4] LUKS Encryption Header & Sector/Payload Alignment:");
    let want_root_sec = cfg.storage.luks_root_sector_size as u64;
    if cfg.storage.luks_boot_part_index > 0 {
        let bpart = format!("/dev/{}", disk_part_name(&boot_disk, cfg.storage.luks_boot_part_index));
        if is_block_device(&bpart) {
            match inspect_luks_reader(|off, len| pread_bytes(&bpart, off, len)) {
                Ok(info) => {
                    if info.sector_size == 512 && info.payload_offset % 4096 == 0 {
                        log!("  [PASS] {} LUKS{} sector={}B payload_offset={}B", bpart, info.version, info.sector_size, info.payload_offset);
                    } else {
                        fail!("  [FAIL] {} LUKS{} sector={}B (want 512B) payload_offset={}B", bpart, info.version, info.sector_size, info.payload_offset);
                    }
                }
                Err(e) => fail!("  [FAIL] {} LUKS inspect failed: {}", bpart, e),
            }
        }
    }
    if cfg.storage.detached_header {
        let hdr_path = if mount_target == "/" {
            "/boot/kikko-root-luks.hdr".to_string()
        } else {
            format!("{}/boot/kikko-root-luks.hdr", mount_target.trim_end_matches('/'))
        };
        if !Path::new(&hdr_path).is_file() {
            log!("  [PASS] Detached LUKS header {} not currently mounted (offline key).", hdr_path);
        } else {
            match inspect_luks_reader(|off, len| pread_bytes(&hdr_path, off, len)) {
                Ok(info) => {
                    if info.sector_size == want_root_sec && info.payload_offset % 4096 == 0 {
                        log!("  [PASS] detached {} LUKS{} sector={}B payload_offset={}B", hdr_path, info.version, info.sector_size, info.payload_offset);
                    } else {
                        fail!("  [FAIL] detached {} LUKS{} sector={}B (want {}B) payload_offset={}B", hdr_path, info.version, info.sector_size, want_root_sec, info.payload_offset);
                    }
                }
                Err(e) => fail!("  [FAIL] detached {} inspect failed: {}", hdr_path, e),
            }
        }
    } else if cfg.storage.luks_root_part_index > 0 {
        let rpart = format!("/dev/{}", disk_part_name(disk, cfg.storage.luks_root_part_index));
        if !is_block_device(&rpart) {
            fail!("  [FAIL] root LUKS partition {} not found", rpart);
        } else {
            match inspect_luks_reader(|off, len| pread_bytes(&rpart, off, len)) {
                Ok(info) => {
                    if info.sector_size == want_root_sec && info.payload_offset % 4096 == 0 {
                        log!("  [PASS] {} LUKS{} sector={}B payload_offset={}B", rpart, info.version, info.sector_size, info.payload_offset);
                    } else {
                        fail!("  [FAIL] {} LUKS{} sector={}B (want {}B) payload_offset={}B", rpart, info.version, info.sector_size, want_root_sec, info.payload_offset);
                    }
                }
                Err(e) => fail!("  [FAIL] {} LUKS inspect failed: {}", rpart, e),
            }
        }
    } else if cfg.storage.luks_boot_part_index == 0 {
        log!("  [PASS] No LUKS container headers configured.");
    }

    // [4/4] Filesystem Block Size
    log!("\n[4/4] Filesystem Block Size:");
    match sys::statfs_bsize(Path::new(mount_target)) {
        Some(bs) => {
            if cfg.storage.filesystem == "zfs" {
                let pool = cfg.storage.zfs_root_dataset.split('/').next().filter(|s| !s.is_empty()).unwrap_or("rpool");
                let zpool = bin_of(cfg, "zpool", "zpool");
                let ashift = run_capture(&[zpool, "get".into(), "-Hp".into(), "-o".into(), "value".into(), "ashift".into(), pool.to_string()], None, None)
                    .filter(|o| o.exit_code == 0)
                    .and_then(|o| o.stdout.trim().parse::<u32>().ok());
                if bs >= 4096 && bs % 4096 == 0 && ashift.map(|a| a >= 12).unwrap_or(false) {
                    log!("  [PASS] ZFS {} bsize={}B ashift={}", mount_target, bs, ashift.unwrap_or(0));
                } else {
                    fail!("  [FAIL] ZFS {} bsize={}B ashift={:?} (require >=4K & ashift>=12)", mount_target, bs, ashift);
                }
            } else if bs == 4096 {
                log!("  [PASS] {} ({}) block size = 4096B", mount_target, cfg.storage.filesystem);
            } else {
                fail!("  [FAIL] {} ({}) block size = {}B (expected 4096B)", mount_target, cfg.storage.filesystem, bs);
            }
        }
        None => fail!("  [FAIL] statfs({}) failed", mount_target),
    }

    if failed { 1 } else { 0 }
}

// =============================================================================
// Host Health & Security Audit (`kikko-doctor`)
// =============================================================================

struct CheckRec {
    id: String,
    status: &'static str,
    message: String,
}

fn pkexec_installed() -> bool {
    let mut dirs: Vec<String> = vec![
        "/run/wrappers/bin".into(),
        "/run/current-system/sw/bin".into(),
    ];
    if let Ok(path) = std::env::var("PATH") {
        for p in path.split(':') {
            if !p.is_empty() {
                dirs.push(p.to_string());
            }
        }
    }
    dirs.iter().any(|d| is_executable_file(Path::new(&format!("{}/pkexec", d))))
}

pub fn handle_doctor_entry(mode: &str, ctl_override: Option<&str>, args: &[String]) -> i32 {
    if mode == "alignment-validator" {
        if args.len() == 1 && matches!(args[0].as_str(), "-h" | "--help" | "help") {
            println!("Usage: doas/sudo alignment-validator [/dev/nvme0n1] [/mnt|/]");
            return 0;
        }
        let mnt = args.get(1).map(String::as_str).unwrap_or("/");
        let cfg = match load_ctl_config(ctl_override, true, Some(mnt)) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("alignment-validator: {}", e);
                return if e.contains("forbidden") { 2 } else { 1 };
            }
        };
        let disk = args.first().map(String::as_str).unwrap_or(cfg.target_disk.as_str());
        return run_alignment_validator(&cfg, disk, mnt, false);
    }

    let mut quick = false;
    let mut as_json = false;
    for a in args {
        match a.as_str() {
            "-h" | "--help" | "help" => {
                println!("Usage: kikko-doctor [--quick|-q] [--json|-j]");
                return 0;
            }
            "--quick" | "-q" => quick = true,
            "--json" | "-j" => as_json = true,
            other => {
                eprintln!("Unknown option: {}", other);
                return 1;
            }
        }
    }

    let cfg = match load_ctl_config(ctl_override, false, None) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("kikko-doctor: {}", e);
            return if e.contains("forbidden") { 2 } else { 1 };
        }
    };

    let is_root = sys::current_euid() == 0;
    let sc = bin_of(&cfg, "systemctl", "systemctl");
    let mut checks: Vec<CheckRec> = Vec::new();
    let mut push = |id: &str, status: &'static str, msg: String| {
        checks.push(CheckRec { id: id.to_string(), status, message: msg });
    };

    // 1. lockdown (respects `expectedLockdown`: "integrity" for balanced tier, "confidentiality" default)
    let want_integrity = cfg.expected_lockdown == "integrity";
    match fs::read_to_string("/sys/kernel/security/lockdown") {
        Ok(s) if s.contains("[confidentiality]") => {
            push("lockdown", "pass", "Kernel lockdown active: [confidentiality]".into());
        }
        Ok(s) if want_integrity && s.contains("[integrity]") => {
            push("lockdown", "pass", "Kernel lockdown active: [integrity] (balanced tier)".into());
        }
        Ok(s) => {
            push(
                "lockdown",
                "fail",
                format!("Kernel lockdown not {}: {}", cfg.expected_lockdown, s.trim()),
            );
        }
        Err(_) => {
            push("lockdown", "warn", "/sys/kernel/security/lockdown unreadable".into());
        }
    }

    // 2. polkit
    let polkit_active = run_capture(&[sc.clone(), "is-active".into(), "--quiet".into(), "polkit.service".into()], None, None)
        .map(|o| o.exit_code == 0)
        .unwrap_or(false);
    if cfg.enable_polkit {
        push(
            "polkit",
            "pass",
            format!(
                "Polkit explicitly enabled via host.enablePolkit = true (polkit.service {})",
                if polkit_active { "active" } else { "inactive" }
            ),
        );
    } else if polkit_active || pkexec_installed() {
        push("polkit", "fail", "Polkit service or pkexec binary detected (forbidden when host.enablePolkit = false)".into());
    } else {
        push("polkit", "pass", "Polkit absent (polkit.service inactive, pkexec not installed)".into());
    }

    // 3. ipv6
    if cfg.disable_ipv6 {
        let val = fs::read_to_string("/proc/sys/net/ipv6/conf/all/disable_ipv6")
            .map(|s| s.trim().to_string())
            .unwrap_or_else(|_| "missing".into());
        if val == "1" || !Path::new("/proc/net/if_inet6").exists() {
            push("ipv6", "pass", "IPv6 disabled across kernel stack".into());
        } else {
            push("ipv6", "fail", format!("IPv6 unexpectedly enabled (disable_ipv6={})", val));
        }
    }

    // 4. nftables
    let nft_up = run_capture(&[sc.clone(), "is-active".into(), "--quiet".into(), "nftables.service".into()], None, None)
        .map(|o| o.exit_code == 0)
        .unwrap_or(false);
    if nft_up {
        push("nftables", "pass", "nftables.service active".into());
    } else {
        push("nftables", "fail", "nftables.service is not active".into());
    }

    // 5. vhost-vsock
    if !cfg.has_vms {
        push("vhost-vsock", "pass", "Zero-VM Voidvault Host (vhost-vsock not required)".into());
    } else if fs::metadata("/dev/vhost-vsock").map(|m| m.file_type().is_char_device()).unwrap_or(false) {
        push("vhost-vsock", "pass", "/dev/vhost-vsock character device present".into());
    } else {
        push("vhost-vsock", "fail", "/dev/vhost-vsock missing".into());
    }

    // 6. rootfs-blocksize
    match sys::statfs_bsize(Path::new("/")) {
        Some(bs) if (cfg.storage.filesystem == "zfs" && bs >= 4096 && bs % 4096 == 0) || bs == 4096 => {
            push("rootfs-blocksize", "pass", format!("Root filesystem ({}) block size = {}B", cfg.storage.filesystem, bs));
        }
        Some(bs) => {
            push("rootfs-blocksize", "fail", format!("Root filesystem block size = {}B (expected 4096B)", bs));
        }
        None => push("rootfs-blocksize", "fail", "Unable to query statfs(/)".into()),
    }

    // 7. alignment-4k
    if is_root {
        if run_alignment_validator(&cfg, &cfg.target_disk, "/", true) == 0 {
            push("alignment-4k", "pass", format!("4-layer 4K storage alignment verified on {}", cfg.target_disk));
        } else {
            push("alignment-4k", "fail", format!("4K alignment check failed on {} (run '{} alignment-validator')", cfg.target_disk, cfg.priv_cmd));
        }
    } else {
        push("alignment-4k", "warn", format!("Run '{} kikko-doctor' to inspect raw LUKS headers & 4K alignment", cfg.priv_cmd));
    }

    // 8. mount:/tmp
    match sys::mount_flags(Path::new("/tmp")) {
        Some(mf) => {
            if !mf.nodev || !mf.nosuid {
                push("mount:/tmp", "fail", "/tmp missing nodev/nosuid mount flags".into());
            } else if cfg.tmp_noexec && !mf.noexec {
                let timer_up = run_capture(&[sc.clone(), "is-active".into(), "--quiet".into(), "kikko-tmp-window-expiry.timer".into()], None, None)
                    .map(|o| o.exit_code == 0)
                    .unwrap_or(false);
                if timer_up {
                    push("mount:/tmp", "warn", "/tmp temporarily exec via kikko-tmp timed window".into());
                } else {
                    push("mount:/tmp", "fail", "/tmp mounted exec without active expiry timer".into());
                }
            } else {
                push("mount:/tmp", "pass", "/tmp hardened (nodev,nosuid,noexec)".into());
            }
        }
        None => push("mount:/tmp", "fail", "statvfs(/tmp) failed".into()),
    }

    // 9. mount:/dev/shm
    match sys::mount_flags(Path::new("/dev/shm")) {
        Some(mf) if mf.nodev && mf.nosuid && mf.noexec => {
            push("mount:/dev/shm", "pass", "/dev/shm hardened (nodev,nosuid,noexec)".into());
        }
        _ => push("mount:/dev/shm", "warn", "/dev/shm missing nodev,nosuid,noexec".into()),
    }

    // 10. perm directories (must be root-owned and mode 0700)
    for d in ["/.snapshots", "/var/backups", "/var/log/kikko-install"] {
        let id = format!("perm:{}", d);
        match fs::symlink_metadata(d) {
            Ok(m) if m.is_dir() && m.uid() == 0 && (m.mode() & 0o7777) == 0o700 => {
                push(&id, "pass", format!("{} root:0700", d));
            }
            Ok(m) if m.is_dir() => {
                push(
                    &id,
                    "fail",
                    format!("{} uid={} mode={:04o} (expected uid=0 mode=0700)", d, m.uid(), m.mode() & 0o7777),
                );
            }
            _ => push(&id, "warn", format!("{} absent", d)),
        }
    }

    // 11. recovery-doc (root only; must be root-owned regular file mode 0600)
    if is_root {
        match fs::symlink_metadata("/root/RECOVERY.md") {
            Ok(m) if m.is_file() && m.uid() == 0 && (m.mode() & 0o7777) == 0o600 => {
                push("recovery-doc", "pass", "/root/RECOVERY.md present (root:0600)".into());
            }
            _ => push("recovery-doc", "fail", "/root/RECOVERY.md missing, non-root, or mode != 0600".into()),
        }
        // 12. install-manifest (root only, if present)
        if fs::symlink_metadata("/var/log/kikko-install/install-manifest.json")
            .map(|m| m.is_file())
            .unwrap_or(false)
        {
            push("install-manifest", "pass", "/var/log/kikko-install/install-manifest.json present".into());
        }
    }

    // 13. handbook
    if Path::new("/usr/share/doc/kikko/index.md").is_file()
        && Path::new("/usr/share/doc/kikko/html/index.html").is_file()
    {
        push("handbook", "pass", "Offline handbook installed at /usr/share/doc/kikko".into());
    } else {
        push("handbook", "fail", "Offline handbook missing under /usr/share/doc/kikko".into());
    }

    // 13b. RLIMIT_MEMLOCK headroom for `kikko-secbuf` `mlock()` pinning
    match sys::get_rlimit(sys::RLIMIT_MEMLOCK) {
        Ok(rl) if rl.rlim_cur == u64::MAX => {
            push("memlock-rlimit", "pass", "RLIMIT_MEMLOCK is unlimited (SecBuf mlock headroom ok)".into());
        }
        Ok(rl) if rl.rlim_cur >= 64 * 1024 * 1024 => {
            push(
                "memlock-rlimit",
                "pass",
                format!("RLIMIT_MEMLOCK is {} MiB (>= 64 MiB for SecBuf mlock)", rl.rlim_cur / (1024 * 1024)),
            );
        }
        Ok(rl) => {
            push(
                "memlock-rlimit",
                "warn",
                format!(
                    "RLIMIT_MEMLOCK is {} KiB (< 64 MiB); large SecBuf clipboard/secret mlock() may fall back to unlocked RAM",
                    rl.rlim_cur / 1024
                ),
            );
        }
        Err(e) => {
            push("memlock-rlimit", "warn", format!("getrlimit(RLIMIT_MEMLOCK) failed (errno {})", e));
        }
    }

    // 14. workspaces
    if !is_root && !Path::new(&cfg.dev_workspaces_dir).is_dir() {
        push("workspaces", "warn", format!("{} not traversable as current user", cfg.dev_workspaces_dir));
    } else {
        let mut missing = Vec::new();
        for v in &cfg.vms {
            if !Path::new(&format!("{}/{}", cfg.dev_workspaces_dir, v.id)).is_dir() {
                missing.push(v.id.clone());
            }
        }
        if missing.is_empty() {
            push("workspaces", "pass", format!("All {} VM workspace directories present", cfg.vms.len()));
        } else {
            push("workspaces", "fail", format!("Missing VM workspace dirs: {}", missing.join(", ")));
        }
    }

    // 15. workspace quotas & thin-pool health
    if cfg.enable_workspace_quota {
        if cfg.storage.quota_backend == "btrfs-squota" {
            if is_root {
                let btrfs = bin_of(&cfg, "btrfs", "btrfs");
                let ok = run_capture(&[btrfs, "qgroup".into(), "show".into(), cfg.storage.workspace_quota_mount.clone()], None, None)
                    .map(|o| o.exit_code == 0)
                    .unwrap_or(false);
                if ok {
                    push("quota:btrfs-squota", "pass", format!("Btrfs simple quotas active on {}", cfg.storage.workspace_quota_mount));
                } else {
                    push("quota:btrfs-squota", "warn", format!("Btrfs simple quotas not yet enabled on {} (run 'btrfs quota enable --simple {}')", cfg.storage.workspace_quota_mount, cfg.storage.workspace_quota_mount));
                }
            } else {
                push("quota:btrfs-squota", "warn", format!("Run 'sudo kikko-doctor' to inspect Btrfs simple quotas on {}", cfg.storage.workspace_quota_mount));
            }
        } else if cfg.storage.quota_backend == "zfs-projectquota" {
            if Path::new("/etc/projid").is_file() {
                push("quota:zfs-projectquota", "pass", "ZFS project quota mapping (/etc/projid) present".into());
            } else {
                push("quota:zfs-projectquota", "fail", "/etc/projid missing".into());
            }
        } else if !Path::new("/etc/projid").is_file() || !Path::new("/etc/projects").is_file() {
            push("quota:vfs-prjquota", "fail", "/etc/projid or /etc/projects missing".into());
        } else if is_root && matches!(cfg.storage.filesystem.as_str(), "ext4" | "xfs") {
            let qo = bin_of(&cfg, "quotaon", "quotaon");
            let on = run_capture(&[qo, "-pP".into(), cfg.storage.workspace_quota_mount.clone()], None, None)
                .map(|o| o.stdout.contains(" is on"))
                .unwrap_or(false);
            if on {
                push("quota:vfs-prjquota", "pass", format!("Project quota active on {}", cfg.storage.workspace_quota_mount));
            } else {
                push("quota:vfs-prjquota", "warn", format!("Project quota not reporting 'is on' on {}", cfg.storage.workspace_quota_mount));
            }
        } else {
            push("quota:vfs-prjquota", "pass", "/etc/projid and /etc/projects present".into());
        }
    }
    if is_root && cfg.storage.lvm && cfg.storage.thin_pool {
        let lvs = bin_of(&cfg, "lvs", "lvs");
        let pool_spec = format!("{}/{}", cfg.storage.lvm_vg_name, cfg.storage.lvm_thin_pool_name);
        if let Some(o) = run_capture(&[lvs, "--noheadings".into(), "-o".into(), "data_percent,metadata_percent".into(), pool_spec.clone()], None, None) {
            if o.exit_code == 0 {
                let parts: Vec<&str> = o.stdout.split_whitespace().collect();
                let dp = parts.first().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
                let mp = parts.get(1).and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
                if dp >= 80.0 || mp >= 80.0 {
                    push("lvm:thin-pool", "warn", format!("{} usage high (data={:.1}%, meta={:.1}%)", pool_spec, dp, mp));
                } else {
                    push("lvm:thin-pool", "pass", format!("{} healthy (data={:.1}%, meta={:.1}%)", pool_spec, dp, mp));
                }
            }
        }
    }

    // 16. flake-nixdoc
    if !quick && Path::new("/etc/nixos/scripts/check-nixdoc.janet").is_file() {
        let trusted = if is_root {
            let ok_dir = |p: &str| {
                fs::symlink_metadata(p)
                    .map(|m| m.is_dir() && m.uid() == 0 && (m.mode() & 0o022) == 0)
                    .unwrap_or(false)
            };
            let ok_file = |p: &str| {
                fs::symlink_metadata(p)
                    .map(|m| m.is_file() && m.uid() == 0 && (m.mode() & 0o022) == 0)
                    .unwrap_or(false)
            };
            ok_dir("/etc/nixos") && ok_dir("/etc/nixos/scripts") && ok_file("/etc/nixos/scripts/check-nixdoc.janet")
        } else {
            true
        };
        if !trusted {
            push("flake-nixdoc", "fail", "/etc/nixos/scripts/check-nixdoc.janet is not strictly root-owned (refusing execution as root)".into());
        } else {
            let janet = bin_of(&cfg, "janet", "janet");
            if is_executable_file(Path::new(&janet)) {
                let ok = run_capture(&[janet, "/etc/nixos/scripts/check-nixdoc.janet".into()], None, Some("/etc/nixos"))
                    .map(|o| o.exit_code == 0)
                    .unwrap_or(false);
                if ok {
                    push("flake-nixdoc", "pass", "Live /etc/nixos RFC 145 nixdoc audit passed".into());
                } else {
                    push("flake-nixdoc", "fail", "Live /etc/nixos check-nixdoc.janet failed".into());
                }
            }
        }
    }

    let fail_count = checks.iter().filter(|c| c.status == "fail").count();
    let warn_count = checks.iter().filter(|c| c.status == "warn").count();

    if as_json {
        let mut root = BTreeMap::new();
        root.insert("hostName".into(), JsonValue::Str(cfg.host_name.clone()));
        root.insert("ok".into(), JsonValue::Bool(fail_count == 0));
        root.insert("failures".into(), JsonValue::Int(fail_count as i64));
        root.insert("warnings".into(), JsonValue::Int(warn_count as i64));
        let jchecks: Vec<JsonValue> = checks
            .iter()
            .map(|c| {
                let mut m = BTreeMap::new();
                m.insert("id".into(), JsonValue::Str(c.id.clone()));
                m.insert("status".into(), JsonValue::Str(c.status.into()));
                m.insert("message".into(), JsonValue::Str(c.message.clone()));
                JsonValue::Object(m)
            })
            .collect();
        root.insert("checks".into(), JsonValue::Array(jchecks));
        println!("{}", JsonValue::Object(root).encode());
    } else {
        println!("==> Kikko Workstation Health & Security Audit ({})", cfg.host_name);
        for c in &checks {
            match c.status {
                "pass" => println!("  [PASS] {}", c.message),
                "warn" => println!("  [WARN] {}", c.message),
                _ => eprintln!("  [FAIL] {}", c.message),
            }
        }
        println!("==> Summary: {} failure(s), {} warning(s)", fail_count, warn_count);
    }

    if fail_count == 0 { 0 } else { 1 }
}

pub fn run_doctor_self_test() -> Result<(), String> {
    if disk_part_name("/dev/nvme0n1", 4) != "nvme0n1p4" || disk_part_name("/dev/vda", 3) != "vda3" {
        return Err("disk_part_name failed".into());
    }
    // Synthetic LUKS1 header check
    let mut l1 = vec![0u8; 4096];
    l1[0..6].copy_from_slice(b"LUKS\xba\xbe");
    l1[6..8].copy_from_slice(&1u16.to_be_bytes());
    l1[104..108].copy_from_slice(&4096u32.to_be_bytes());
    let i1 = inspect_luks_reader(|off, len| Ok(l1[off as usize..(off as usize + len).min(l1.len())].to_vec()))?;
    if i1.version != 1 || i1.sector_size != 512 || i1.payload_offset != 2_097_152 {
        return Err("LUKS1 parse mismatch".into());
    }
    // Synthetic LUKS2 header check
    let mut l2 = vec![0u8; 16384];
    l2[0..6].copy_from_slice(b"LUKS\xba\xbe");
    l2[6..8].copy_from_slice(&2u16.to_be_bytes());
    l2[8..16].copy_from_slice(&16384u64.to_be_bytes());
    let j = br#"{"segments":{"0":{"type":"crypt","offset":"16777216","sector_size":4096}}}"#;
    l2[4096..4096 + j.len()].copy_from_slice(j);
    let i2 = inspect_luks_reader(|off, len| Ok(l2[off as usize..(off as usize + len).min(l2.len())].to_vec()))?;
    if i2.version != 2 || i2.sector_size != 4096 || i2.payload_offset != 16_777_216 {
        return Err("LUKS2 parse mismatch".into());
    }
    Ok(())
}
