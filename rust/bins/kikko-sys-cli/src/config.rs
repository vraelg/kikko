//! Root-verified `/etc/kikko/ctl.json` schema validation, binary resolution,
//! duration/label/path validators, and manifest pending-update inspection for `kikko-sys-cli`.

use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use kikko_json::JsonValue;
use kikko_sys as sys;

pub const DEFAULT_CTL_JSON: &str = "/etc/kikko/ctl.json";
pub const MAX_CTL_BYTES: u64 = 1024 * 1024;
pub const MAX_BOOTED_BYTES: usize = 262_144;
pub const MAX_DURATION_MS: u64 = 31_536_000_000; // 365 days

#[derive(Clone, Debug)]
pub struct VmEntry {
    pub id: String,
    pub name: String,
    pub description: String,
    pub profile_key: String,
}

#[derive(Clone, Debug)]
pub struct StorageSummary {
    pub filesystem: String,
    pub lvm: bool,
    pub thin_pool: bool,
    pub lvm_vg_name: String,
    pub lvm_thin_pool_name: String,
    pub detached_header: bool,
    pub expected_gpt_partitions: Vec<u32>,
    pub expected_boot_disk_gpt_partitions: Vec<u32>,
    pub checkpoint_backend: String,
    pub quota_backend: String,
    pub workspace_quota_mount: String,
    pub supports_root_snapshots: bool,
    pub encryption_mode: String,
    pub boot_encryption: String,
    pub boot_disk: String,
    pub luks_boot_part_index: u32,
    pub luks_root_part_index: u32,
    pub luks_root_sector_size: u32,
    pub zfs_root_dataset: String,
}

impl Default for StorageSummary {
    fn default() -> Self {
        Self {
            filesystem: "btrfs".into(),
            lvm: false,
            thin_pool: false,
            lvm_vg_name: "vg0".into(),
            lvm_thin_pool_name: "kikko_thinpool".into(),
            detached_header: false,
            expected_gpt_partitions: vec![1, 2, 3, 4],
            expected_boot_disk_gpt_partitions: Vec::new(),
            checkpoint_backend: "btrfs-subvol".into(),
            quota_backend: "btrfs-squota".into(),
            workspace_quota_mount: "/home".into(),
            supports_root_snapshots: true,
            encryption_mode: "luks".into(),
            boot_encryption: "grub-luks1".into(),
            boot_disk: String::new(),
            luks_boot_part_index: 3,
            luks_root_part_index: 4,
            luks_root_sector_size: 4096,
            zfs_root_dataset: String::new(),
        }
    }
}

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct CtlConfig {
    pub host_name: String,
    pub priv_cmd: String,
    pub ssh_port: u16,
    pub disable_ipv6: bool,
    pub isolate_vm_uids: bool,
    pub nft_family: String,
    pub tmp_noexec: bool,
    pub enable_workspace_quota: bool,
    pub target_disk: String,
    pub luks_root_sector_size: u32,
    pub vm_base_state_dir: String,
    pub dev_workspaces_dir: String,
    pub default_vm_id: String,
    pub vm_range_label: String,
    pub dnscrypt_base_toml: String,
    pub ssh_use_pam: bool,
    pub enable_wifi: bool,
    pub airgap: bool,
    pub minimal: bool,
    pub enable_polkit: bool,
    pub network_backend: String,
    pub inet_interface: String,
    pub has_vms: bool,
    pub expected_lockdown: String,
    pub sftp_upload_dir: String,
    pub etc_kikko_dir: String,
    pub run_dir: String,
    pub storage: StorageSummary,
    pub vms: Vec<VmEntry>,
    pub app_aliases: Vec<String>,
    pub bins: BTreeMap<String, String>,
    pub custom_cfg_override: bool,
}

impl CtlConfig {
    pub fn vm_ids(&self) -> Vec<String> {
        self.vms.iter().map(|v| v.id.clone()).collect()
    }

    pub fn nft_family_id(&self) -> u8 {
        if self.nft_family == "ip" { 2 } else { 1 }
    }

    pub fn fallback_doctor() -> Self {
        Self {
            host_name: "kikko".into(),
            priv_cmd: "sudo".into(),
            ssh_port: 22,
            disable_ipv6: true,
            isolate_vm_uids: false,
            nft_family: "inet".into(),
            tmp_noexec: true,
            enable_workspace_quota: true,
            target_disk: "/dev/nvme0n1".into(),
            luks_root_sector_size: 4096,
            vm_base_state_dir: "/var/lib/ai-vms".into(),
            dev_workspaces_dir: "/home/dev/workspaces".into(),
            default_vm_id: "vm1".into(),
            vm_range_label: "vm1".into(),
            dnscrypt_base_toml: String::new(),
            ssh_use_pam: false,
            enable_wifi: true,
            airgap: false,
            minimal: false,
            enable_polkit: false,
            network_backend: "wpa_supplicant".into(),
            inet_interface: "wlan0".into(),
            has_vms: true,
            expected_lockdown: "confidentiality".into(),
            sftp_upload_dir: "/var/lib/sftp/upload".into(),
            etc_kikko_dir: "/etc/kikko".into(),
            run_dir: "/run".into(),
            storage: StorageSummary::default(),
            vms: vec![VmEntry {
                id: "vm1".into(),
                name: "sandbox".into(),
                description: String::new(),
                profile_key: "default".into(),
            }],
            app_aliases: Vec::new(),
            bins: BTreeMap::new(),
            custom_cfg_override: false,
        }
    }
}

fn parse_u32_list(val: &JsonValue, key: &str, default: Vec<u32>) -> Vec<u32> {
    let Some(arr) = val.get_array(key) else {
        return default;
    };
    arr.iter()
        .filter_map(|x| x.as_u64().and_then(|n| u32::try_from(n).ok()))
        .collect()
}

/// Strictly validate and decode `/etc/kikko/ctl.json`.
pub fn validate_ctl_config(val: &JsonValue, custom_override: bool) -> Result<CtlConfig, String> {
    if val.as_object().is_none() {
        return Err("ctl.json root must be a JSON object".into());
    }
    if val.get_i64("schemaVersion") != Some(1) {
        return Err("ctl.json schemaVersion must equal 1".into());
    }
    let req_non_empty = |k: &str| -> Result<String, String> {
        match val.get_str(k) {
            Some(s) if !s.is_empty() => Ok(s.to_string()),
            _ => Err(format!("ctl.json missing or empty string '{}'", k)),
        }
    };
    let req_abs = |k: &str| -> Result<String, String> {
        let s = req_non_empty(k)?;
        if !s.starts_with('/') {
            return Err(format!("ctl.json '{}' must be an absolute path", k));
        }
        Ok(s)
    };

    let host_name = req_non_empty("hostName")?;
    let priv_cmd = req_non_empty("privCmd")?;
    if !(priv_cmd == "sudo"
        || priv_cmd == "doas"
        || priv_cmd.starts_with("/run/wrappers/bin/")
        || priv_cmd.starts_with("/nix/store/"))
    {
        return Err(format!("ctl.json invalid privCmd '{}'", priv_cmd));
    }

    let ssh_port_u64 = val
        .get_u64("sshPort")
        .ok_or_else(|| "ctl.json missing integer sshPort".to_string())?;
    if !(1..=65535).contains(&ssh_port_u64) {
        return Err("ctl.json sshPort must be in 1..=65535".into());
    }
    let disable_ipv6 = val
        .get_bool("disableIpv6")
        .ok_or_else(|| "ctl.json missing bool disableIpv6".to_string())?;
    let target_disk = req_abs("targetDisk")?;
    let luks_root_sector_size = val
        .get_u64("luksRootSectorSize")
        .and_then(|v| u32::try_from(v).ok())
        .ok_or_else(|| "ctl.json missing integer luksRootSectorSize".to_string())?;
    if luks_root_sector_size != 512 && luks_root_sector_size != 4096 {
        return Err("ctl.json luksRootSectorSize must be 512 or 4096".into());
    }

    let vm_base_state_dir = match val.get("vmBaseStateDir") {
        Some(v) => match v.as_str() {
            Some(s) if s.starts_with('/') => s.to_string(),
            _ => return Err("ctl.json vmBaseStateDir must be an absolute path string".into()),
        },
        None => "/var/lib/ai-vms".into(),
    };
    let dev_workspaces_dir = req_abs("devWorkspacesDir")?;
    let default_vm_id = req_non_empty("defaultVmId")?;
    let vm_range_label = req_non_empty("vmRangeLabel")?;
    let sftp_upload_dir = req_abs("sftpUploadDir")?;
    let etc_kikko_dir = req_abs("etcKikkoDir")?;
    let run_dir = req_abs("runDir")?;

    let dnscrypt_base_toml = match val.get("dnscryptBaseToml") {
        None | Some(JsonValue::Null) => String::new(),
        Some(v) => match v.as_str() {
            Some("") => String::new(),
            Some(s) if s.starts_with('/') => s.to_string(),
            _ => return Err("ctl.json dnscryptBaseToml must be empty or an absolute path string".into()),
        },
    };

    let minimal = val.get_bool("minimal").unwrap_or(false);
    let has_vms = val.get_bool("hasVms").unwrap_or(!minimal);

    let vms_arr = val
        .get_array("vms")
        .ok_or_else(|| "ctl.json missing array 'vms'".to_string())?;
    let mut vms = Vec::with_capacity(vms_arr.len());
    for item in vms_arr {
        let id = item.get_str("id").filter(|s| !s.is_empty()).ok_or("ctl.json vm missing id")?;
        let name = item.get_str("name").filter(|s| !s.is_empty()).ok_or("ctl.json vm missing name")?;
        let pkey = item.get_str("profileKey").filter(|s| !s.is_empty()).ok_or("ctl.json vm missing profileKey")?;
        let desc = item.get_str("description").ok_or("ctl.json vm missing description")?;
        vms.push(VmEntry {
            id: id.to_string(),
            name: name.to_string(),
            description: desc.to_string(),
            profile_key: pkey.to_string(),
        });
    }
    if has_vms && !minimal && vms.is_empty() {
        // Note: a host can have only appVms or windowsKvm while vms is empty, so allow
        // empty vms when appAliases is non-empty or defaultVmId == "none".
        let app_aliases_len = val.get_array("appAliases").map(|a| a.len()).unwrap_or(0);
        if app_aliases_len == 0 && default_vm_id != "none" {
            return Err("ctl.json vms must be non-empty when hasVms is true".into());
        }
    }

    let app_arr = val
        .get_array("appAliases")
        .ok_or_else(|| "ctl.json missing array 'appAliases'".to_string())?;
    let mut app_aliases = Vec::with_capacity(app_arr.len());
    for item in app_arr {
        let s = item.as_str().filter(|s| !s.is_empty()).ok_or("ctl.json appAliases must contain non-empty strings")?;
        app_aliases.push(s.to_string());
    }

    let bins_obj = val
        .get_object("bins")
        .ok_or_else(|| "ctl.json missing object 'bins'".to_string())?;
    let mut bins = BTreeMap::new();
    for (k, v) in bins_obj {
        if k.is_empty() {
            return Err("ctl.json bins contains empty key".into());
        }
        let s = v
            .as_str()
            .filter(|s| s.starts_with('/'))
            .ok_or_else(|| format!("ctl.json bins.{} must be an absolute path", k))?;
        bins.insert(k.clone(), s.to_string());
    }

    let mut storage = StorageSummary::default();
    storage.luks_root_sector_size = luks_root_sector_size;
    if let Some(st) = val.get("storage") {
        if st.as_object().is_none() {
            return Err("ctl.json 'storage' must be an object".into());
        }
        if let Some(s) = st.get_str("filesystem") { storage.filesystem = s.to_string(); }
        if let Some(b) = st.get_bool("lvm") { storage.lvm = b; }
        if let Some(b) = st.get_bool("thinPool") { storage.thin_pool = b; }
        if let Some(s) = st.get_str("lvmVgName") { storage.lvm_vg_name = s.to_string(); }
        if let Some(s) = st.get_str("lvmThinPoolName") { storage.lvm_thin_pool_name = s.to_string(); }
        if let Some(b) = st.get_bool("detachedHeader") { storage.detached_header = b; }
        storage.expected_gpt_partitions = parse_u32_list(st, "expectedGptPartitions", storage.expected_gpt_partitions);
        storage.expected_boot_disk_gpt_partitions = parse_u32_list(st, "expectedBootDiskGptPartitions", Vec::new());
        if let Some(s) = st.get_str("checkpointBackend") { storage.checkpoint_backend = s.to_string(); }
        if let Some(s) = st.get_str("quotaBackend") { storage.quota_backend = s.to_string(); }
        if let Some(s) = st.get_str("workspaceQuotaMount") { storage.workspace_quota_mount = s.to_string(); }
        if let Some(b) = st.get_bool("supportsRootSnapshots") { storage.supports_root_snapshots = b; }
        if let Some(s) = st.get_str("encryptionMode") { storage.encryption_mode = s.to_string(); }
        if let Some(s) = st.get_str("bootEncryption") { storage.boot_encryption = s.to_string(); }
        if let Some(s) = st.get_str("bootDisk") { storage.boot_disk = s.to_string(); }
        if let Some(n) = st.get_u64("luksBootPartIndex").and_then(|v| u32::try_from(v).ok()) {
            storage.luks_boot_part_index = n;
        }
        if let Some(n) = st.get_u64("luksRootPartIndex").and_then(|v| u32::try_from(v).ok()) {
            storage.luks_root_part_index = n;
        }
        if let Some(v) = st.get("luksRootSectorSize") {
            let n = v.as_u64().and_then(|x| u32::try_from(x).ok())
                .ok_or_else(|| "ctl.json storage.luksRootSectorSize must be integer 512 or 4096".to_string())?;
            if n != 512 && n != 4096 {
                return Err("ctl.json storage.luksRootSectorSize must be 512 or 4096".into());
            }
            storage.luks_root_sector_size = n;
        }
        if let Some(s) = st.get_str("zfsRootDataset") { storage.zfs_root_dataset = s.to_string(); }
    }

    if let Some(btr) = bins.get("btrfs") {
        crate::storage_ops::set_btrfs_bin(btr);
    }
    if let Some(bch) = bins.get("bcachefs") {
        crate::storage_ops::set_bcachefs_bin(bch);
    }

    let expected_lockdown = match val.get_str("expectedLockdown") {
        Some("integrity") => "integrity".to_string(),
        _ => "confidentiality".to_string(),
    };

    Ok(CtlConfig {
        host_name,
        priv_cmd,
        ssh_port: ssh_port_u64 as u16,
        disable_ipv6,
        isolate_vm_uids: val.get_bool("isolateVmUids").unwrap_or(true),
        nft_family: val.get_str("nftFamily").unwrap_or("inet").to_string(),
        tmp_noexec: val.get_bool("tmpNoexec").unwrap_or(true),
        enable_workspace_quota: val.get_bool("enableWorkspaceQuota").unwrap_or(true),
        target_disk,
        luks_root_sector_size,
        vm_base_state_dir,
        dev_workspaces_dir,
        default_vm_id,
        vm_range_label,
        dnscrypt_base_toml,
        ssh_use_pam: val.get_bool("sshUsePam").unwrap_or(false),
        enable_wifi: val.get_bool("enableWifi").unwrap_or(true),
        airgap: val.get_bool("airgap").unwrap_or(false),
        minimal,
        enable_polkit: val.get_bool("enablePolkit").unwrap_or(false),
        network_backend: match val.get_str("networkBackend").unwrap_or("wpa_supplicant") {
            "iwd" => "iwd".into(),
            "networkmanager" => "networkmanager".into(),
            _ => "wpa_supplicant".into(),
        },
        inet_interface: val
            .get_str("inetInterface")
            .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
            .unwrap_or("wlan0")
            .into(),
        has_vms,
        expected_lockdown,
        sftp_upload_dir,
        etc_kikko_dir,
        run_dir,
        storage,
        vms,
        app_aliases,
        bins,
        custom_cfg_override: custom_override,
    })
}

pub fn load_ctl_config(
    override_path: Option<&str>,
    allow_missing: bool,
    mount_root: Option<&str>,
) -> Result<CtlConfig, String> {
    if let Some(ov) = override_path {
        if ov != DEFAULT_CTL_JSON {
            if sys::current_euid() == 0 {
                return Err("--ctl-json override is forbidden when running as root (euid 0)".into());
            }
            let raw = fs::read_to_string(ov).map_err(|e| format!("read {}: {}", ov, e))?;
            let val = kikko_json::parse(&raw).map_err(|e| format!("{}: {}", ov, e))?;
            return validate_ctl_config(&val, true);
        }
    }

    let default_path = Path::new(DEFAULT_CTL_JSON);
    let candidate = if default_path.exists() {
        default_path.to_path_buf()
    } else if let Some(mr) = mount_root {
        if mr != "/" {
            let p = PathBuf::from(format!("{}{}", mr.trim_end_matches('/'), DEFAULT_CTL_JSON));
            if p.exists() {
                p
            } else if allow_missing {
                return Ok(CtlConfig::fallback_doctor());
            } else {
                return Err(format!("missing {}", DEFAULT_CTL_JSON));
            }
        } else if allow_missing {
            return Ok(CtlConfig::fallback_doctor());
        } else {
            return Err(format!("missing {}", DEFAULT_CTL_JSON));
        }
    } else if allow_missing {
        return Ok(CtlConfig::fallback_doctor());
    } else {
        return Err(format!("missing {}", DEFAULT_CTL_JSON));
    };

    if candidate == default_path {
        if !sys::verify_etc_kikko_dir(Path::new("/etc/kikko")) {
            return Err("refusing untrusted /etc or /etc/kikko directory".into());
        }
    }
    let raw = if sys::current_euid() == 0 || candidate == default_path {
        sys::read_root_file_string(&candidate, MAX_CTL_BYTES, false)
            .ok_or_else(|| format!("refusing missing or untrusted root config: {}", candidate.display()))?
    } else {
        fs::read_to_string(&candidate).map_err(|e| format!("read {}: {}", candidate.display(), e))?
    };
    let val = kikko_json::parse(&raw).map_err(|e| format!("{}: {}", candidate.display(), e))?;
    validate_ctl_config(&val, false)
}

pub fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
        .unwrap_or(false)
}

/// Resolve an executable path: prefer `cfg.bins[key]`, else when root strictly search
/// root-owned system directories (never trusting caller `PATH`).
pub fn bin_of(cfg: &CtlConfig, key: &str, fallback: &str) -> String {
    if let Some(p) = cfg.bins.get(key) {
        if p.starts_with('/') && is_executable_file(Path::new(p)) {
            return p.clone();
        }
    }
    if sys::current_euid() == 0 {
        if fallback.starts_with('/') {
            return fallback.to_string();
        }
        for dir in [
            "/run/wrappers/bin",
            "/run/current-system/sw/bin",
            "/usr/bin",
            "/bin",
        ] {
            let cand = format!("{}/{}", dir, fallback);
            if is_executable_file(Path::new(&cand)) {
                return cand;
            }
        }
        format!("/run/current-system/sw/bin/{}", fallback)
    } else {
        fallback.to_string()
    }
}

pub fn priv_bin_of(cfg: &CtlConfig) -> String {
    if cfg.priv_cmd.starts_with('/') {
        return cfg.priv_cmd.clone();
    }
    let wrap = format!("/run/wrappers/bin/{}", cfg.priv_cmd);
    if is_executable_file(Path::new(&wrap)) {
        wrap
    } else {
        cfg.priv_cmd.clone()
    }
}

// =============================================================================
// Validators & Pure Utilities
// =============================================================================

pub fn duration_to_ms(raw: &str) -> Option<u64> {
    if raw.is_empty() || raw.len() > 12 {
        return None;
    }
    let bytes = raw.as_bytes();
    let (digits, mult): (&[u8], u64) = match *bytes.last()? {
        b's' => (&bytes[..bytes.len() - 1], 1_000),
        b'm' => (&bytes[..bytes.len() - 1], 60_000),
        b'h' => (&bytes[..bytes.len() - 1], 3_600_000),
        b'd' => (&bytes[..bytes.len() - 1], 86_400_000),
        b'0'..=b'9' => (bytes, 1_000),
        _ => return None,
    };
    if digits.is_empty() || digits[0] < b'1' || digits[0] > b'9' {
        return None;
    }
    if !digits.iter().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let n: u64 = std::str::from_utf8(digits).ok()?.parse().ok()?;
    let ms = n.checked_mul(mult)?;
    if (1..=MAX_DURATION_MS).contains(&ms) {
        Some(ms)
    } else {
        None
    }
}

pub fn format_seconds_human(total_secs: u64) -> String {
    if total_secs == 0 {
        return "0s".into();
    }
    let h = total_secs / 3600;
    let m = (total_secs % 3600) / 60;
    let s = total_secs % 60;
    let mut out = String::new();
    if h > 0 {
        out.push_str(&format!("{}h", h));
    }
    if m > 0 {
        out.push_str(&format!("{}m", m));
    }
    if s > 0 || out.is_empty() {
        out.push_str(&format!("{}s", s));
    }
    out
}

pub fn valid_snap_label(s: &str) -> bool {
    if s.is_empty() || s.len() > 128 || s.contains("..") {
        return false;
    }
    let bytes = s.as_bytes();
    if !bytes[0].is_ascii_alphanumeric() {
        return false;
    }
    bytes.iter().all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub fn split_parent_and_leaf(path: &str) -> Option<(String, String)> {
    if !path.starts_with('/') || path.len() <= 1 || path.ends_with('/') {
        return None;
    }
    let slash = path.rfind('/')?;
    let parent = if slash == 0 { "/".to_string() } else { path[..slash].to_string() };
    let leaf = &path[slash + 1..];
    if leaf.is_empty() || leaf == "." || leaf == ".." || leaf.len() >= 255 || leaf.contains('/') {
        return None;
    }
    Some((parent, leaf.to_string()))
}

pub fn vm_pending_update(etc_dir: &str, run_dir: &str, vm_id: &str) -> bool {
    let etc_p = PathBuf::from(format!("{}/vms/{}.json", etc_dir, vm_id));
    let boot_p = PathBuf::from(format!("{}/ai-vm-{}/booted.json", run_dir, vm_id));
    let Some(etc_raw) = sys::read_root_file_bytes(&etc_p, MAX_CTL_BYTES, false) else {
        return false;
    };
    let Some(boot_raw) = sys::read_bounded_file(&boot_p, MAX_BOOTED_BYTES, true) else {
        return false;
    };
    etc_raw != boot_raw
}

pub fn app_vm_pending_update(etc_dir: &str, run_dir: &str, app_key: &str) -> bool {
    let etc_p = PathBuf::from(format!("{}/app-vms/{}.json", etc_dir, app_key));
    let boot_p = PathBuf::from(format!("{}/kikko-app-{}/booted.json", run_dir, app_key));
    let Some(etc_raw) = sys::read_root_file_bytes(&etc_p, MAX_CTL_BYTES, false) else {
        return false;
    };
    let Some(boot_raw) = sys::read_bounded_file(&boot_p, MAX_BOOTED_BYTES, true) else {
        return false;
    };
    etc_raw != boot_raw
}

pub fn parse_app_conf_hypervisor(text: &str) -> String {
    let allowed = ["qemu-kvm", "microvm", "cloud-hypervisor", "crosvm"];
    let trimmed = text.trim();
    if trimmed.starts_with('{') {
        if let Ok(val) = kikko_json::parse(trimmed) {
            if let Some(hv) = val.get_str("hypervisor") {
                if allowed.contains(&hv) {
                    return hv.to_string();
                }
            }
        }
    }
    for line in text.lines() {
        if let Some(rest) = line.trim().strip_prefix("VM_HYPERVISOR=") {
            let v = rest.trim().trim_matches('"').trim_matches('\'');
            if allowed.contains(&v) {
                return v.to_string();
            }
        }
    }
    "qemu-kvm".to_string()
}

pub struct CmdOut {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}

pub fn run_capture(argv: &[String], stdin_bytes: Option<&[u8]>, cwd: Option<&str>) -> Option<CmdOut> {
    if argv.is_empty() {
        return None;
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if let Some(d) = cwd {
        cmd.current_dir(d);
    }
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    let mut child = cmd.spawn().ok()?;
    if let Some(input) = stdin_bytes {
        if let Some(mut sin) = child.stdin.take() {
            let _ = sin.write_all(input);
        }
    }
    let out = child.wait_with_output().ok()?;
    Some(CmdOut {
        exit_code: out.status.code().unwrap_or(1),
        stdout: String::from_utf8_lossy(&out.stdout).to_string(),
        stderr: String::from_utf8_lossy(&out.stderr).to_string(),
    })
}

pub fn run_capture_stdout_tty(argv: &[String], stdin_bytes: Option<&[u8]>) -> Option<(i32, String)> {
    if argv.is_empty() {
        return None;
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::inherit());
    }
    let mut child = cmd.spawn().ok()?;
    if let Some(input) = stdin_bytes {
        if let Some(mut sin) = child.stdin.take() {
            let _ = sin.write_all(input);
        }
    }
    let out = child.wait_with_output().ok()?;
    Some((
        out.status.code().unwrap_or(1),
        String::from_utf8_lossy(&out.stdout).to_string(),
    ))
}

pub fn run_interactive(argv: &[String]) -> i32 {
    if argv.is_empty() {
        return 1;
    }
    match Command::new(&argv[0]).args(&argv[1..]).status() {
        Ok(st) => st.code().unwrap_or(1),
        Err(_) => 127,
    }
}

pub fn batch_unit_states(cfg: &CtlConfig, units: &[String]) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    if units.is_empty() {
        return map;
    }
    let sc = bin_of(cfg, "systemctl", "systemctl");
    let mut argv = vec![sc, "is-active".into()];
    argv.extend(units.iter().cloned());
    if let Some(out) = run_capture(&argv, None, None) {
        let lines: Vec<&str> = out.stdout.lines().collect();
        for (i, u) in units.iter().enumerate() {
            let st = lines.get(i).map(|s| s.trim()).unwrap_or("");
            map.insert(
                u.clone(),
                if st.is_empty() { "unknown".to_string() } else { st.to_string() },
            );
        }
    } else {
        for u in units {
            map.insert(u.clone(), "unknown".to_string());
        }
    }
    map
}

pub fn unit_state(cfg: &CtlConfig, unit: &str) -> String {
    let m = batch_unit_states(cfg, &[unit.to_string()]);
    m.get(unit).cloned().unwrap_or_else(|| "unknown".into())
}

pub fn unit_active_or_starting(st: &str) -> bool {
    matches!(st, "active" | "activating" | "reloading")
}

pub fn rollback_state_allowed(st: &str) -> bool {
    matches!(st, "inactive" | "failed")
}

pub fn validate_ctl_file(path: &str) -> Result<(), String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("read {}: {}", path, e))?;
    let val = kikko_json::parse(&raw).map_err(|e| format!("{}: {}", path, e))?;
    let _ = validate_ctl_config(&val, false)?;
    Ok(())
}
