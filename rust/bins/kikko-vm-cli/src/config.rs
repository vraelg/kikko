//! Root-verified JSON manifest loading, validation, and runtime snapshot helpers for `kikko-vm-cli`.

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use kikko_json::JsonValue;
use kikko_sys as sys;

pub const ETC_KIKKO_DIR: &str = "/etc/kikko";
pub const VM_RUNTIME_JSON: &str = "/etc/kikko/vm-runtime.json";
pub const MAX_MANIFEST_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_BOOTED_BYTES: usize = 262_144;

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct RuntimeConfig {
    pub admin_user: String,
    pub dev_user: String,
    pub priv_cmd: String,
    pub disable_ipv6: bool,
    pub isolate_vm_uids: bool,
    pub vm_base_state_dir: String,
    pub dev_workspaces_dir: String,
    pub default_vm_id: String,
    pub vm_range_label: String,
    pub vm_ids: Vec<String>,
    pub broker_vsock_port: u32,
    pub has_ch_app_vm: bool,
    pub filesystem: String,
    pub zfs_pool_name: String,
    pub workspace_quota_mount: String,
    pub app_keys: Vec<String>,
    pub app_alias_map: BTreeMap<String, String>,
    pub active_profile_keys: Vec<String>,
    pub bins: BTreeMap<String, String>,
}

#[derive(Clone, Debug)]
pub struct ChShare {
    pub tag: String,
    pub mode: String,
    pub host_path: String,
}

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct VmManifest {
    pub kind: String,
    pub id: String,
    pub role: String,
    pub app_key: String,
    pub short_alias: String,
    pub description: String,
    pub profile_key: String,
    pub vm_uid: Option<u32>,
    pub vm_user: String,
    pub guest_cid: u32,
    pub vsock_port: u32,
    pub audio_port: Option<u32>,
    pub fido2_port: Option<u32>,
    pub clip_port: u32,
    pub dev_preview_port: Option<u32>,
    pub dev_preview_ports: Vec<u16>,
    pub ephemeral: bool,
    pub tap_iface: String,
    pub tap_bridge: String,
    pub hw_usb: Vec<String>,
    pub hw_serial: Vec<String>,
    pub hw_vfio_pci: Vec<String>,
    pub hypervisor: String,
    pub store_backend: String,
    pub workspace_backend: String,
    pub gui_accel: String,
    pub clipboard_mode: String,
    pub audio_enable: bool,
    pub audio_mic: bool,
    pub fido2_enable: bool,
    pub fido2_confirm: bool,
    pub serial_console: bool,
    pub disk_size_gib: u64,
    pub workspace_quota_gib: u64,
    pub max_cpu_percent: u64,
    pub max_ram_percent: u64,
    pub toplevel: String,
    pub kernel: String,
    pub initrd: String,
    pub reg_info: String,
    pub closure_paths: String,
    pub vmm_closure_paths: String,
    pub vfs_closure_paths: String,
    pub store_img: String,
    pub net_mode: String,
    pub fwd_tcp: String,
    pub fwd_udp: String,
    pub net_args: Vec<String>,
    pub passt_fwd_args: Vec<String>,
    pub share_args: Vec<String>,
    pub ch_shares: Vec<ChShare>,
    pub kernel_tag: String,
    pub ports_str: String,
    pub ports_csv: String,
    pub gui_caps: String,
    pub gui_csv: String,
    pub cross_caps: String,
    pub cross_csv: String,
    pub langs_str: String,
    pub lang_csv: String,
    pub lsps_str: String,
    pub lsp_csv: String,
    pub raw_bytes: Vec<u8>,
}

pub fn valid_instance_name(s: &str) -> bool {
    if s.is_empty() || s.len() > 96 || s.contains("..") {
        return false;
    }
    let bytes = s.as_bytes();
    if !bytes[0].is_ascii_alphanumeric() {
        return false;
    }
    bytes.iter().all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub fn valid_profile_key(s: &str) -> bool {
    if s.is_empty() || s.len() > 64 || s.contains("..") {
        return false;
    }
    s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub fn sanitize_vm_label(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if out.len() >= 64 {
            break;
        }
        if b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-') {
            out.push(b as char);
        }
    }
    out
}

pub fn bin_of<'a>(rt: &'a RuntimeConfig, key: &str, fallback: &'a str) -> &'a str {
    match rt.bins.get(key) {
        Some(v) if !v.is_empty() => v.as_str(),
        _ => fallback,
    }
}

pub fn priv_bin_of(rt: &RuntimeConfig) -> String {
    if rt.priv_cmd.starts_with('/') {
        return rt.priv_cmd.clone();
    }
    let wrap = format!("/run/wrappers/bin/{}", rt.priv_cmd);
    if Path::new(&wrap).exists() {
        wrap
    } else {
        rt.priv_cmd.clone()
    }
}

pub fn read_trusted_etc_file(path: &Path) -> Result<Vec<u8>, String> {
    if !sys::verify_etc_kikko_dir(Path::new(ETC_KIKKO_DIR)) {
        return Err(format!("refusing untrusted {} directory", ETC_KIKKO_DIR));
    }
    sys::read_root_file_bytes(path, MAX_MANIFEST_BYTES, true)
        .ok_or_else(|| format!("refusing missing or untrusted root manifest: {}", path.display()))
}

pub fn parse_runtime_json(val: &JsonValue) -> Result<RuntimeConfig, String> {
    if val.as_object().is_none() {
        return Err("vm-runtime.json root must be a JSON object".into());
    }
    for req in ["schemaVersion", "devUser", "vmBaseStateDir"] {
        if val.get(req).is_none() {
            return Err(format!("vm-runtime.json missing required key '{}'", req));
        }
    }
    if val.get_i64("schemaVersion") != Some(1) {
        return Err("vm-runtime.json unsupported schemaVersion".into());
    }
    let mut app_alias_map = BTreeMap::new();
    if let Some(m) = val.get_object("appAliasMap") {
        for (k, v) in m {
            if let Some(s) = v.as_str() {
                app_alias_map.insert(k.clone(), s.to_string());
            }
        }
    }
    let mut bins = BTreeMap::new();
    if let Some(m) = val.get_object("bins") {
        for (k, v) in m {
            if let Some(s) = v.as_str() {
                bins.insert(k.clone(), s.to_string());
            }
        }
    }
    Ok(RuntimeConfig {
        admin_user: val.get_str("adminUser").unwrap_or("admin").to_string(),
        dev_user: val.get_str("devUser").unwrap_or("dev").to_string(),
        priv_cmd: val.get_str("privCmd").unwrap_or("sudo").to_string(),
        disable_ipv6: val.get_bool("disableIpv6").unwrap_or(true),
        isolate_vm_uids: val.get_bool("isolateVmUids").unwrap_or(true),
        vm_base_state_dir: val.get_str("vmBaseStateDir").unwrap_or("/var/lib/ai-vms").to_string(),
        dev_workspaces_dir: val.get_str("devWorkspacesDir").unwrap_or("/home/dev/workspaces").to_string(),
        default_vm_id: val.get_str("defaultVmId").unwrap_or("").to_string(),
        vm_range_label: val.get_str("vmRangeLabel").unwrap_or("vm").to_string(),
        vm_ids: val.get_str_vec("vmIds").unwrap_or_default(),
        broker_vsock_port: val.get_u64("brokerVsockPort").and_then(|v| u32::try_from(v).ok()).unwrap_or(9900),
        has_ch_app_vm: val.get_bool("hasCloudHypervisorAppVm").unwrap_or(false),
        filesystem: val.get_str("filesystem").unwrap_or("btrfs").to_string(),
        zfs_pool_name: val.get_str("zfsPoolName").unwrap_or("rpool").to_string(),
        workspace_quota_mount: val.get_str("workspaceQuotaMount").unwrap_or("/home").to_string(),
        app_keys: val.get_str_vec("appKeys").unwrap_or_default(),
        app_alias_map,
        active_profile_keys: val.get_str_vec("activeProfileKeys").unwrap_or_default(),
        bins,
    })
}

pub fn load_runtime_config() -> Result<RuntimeConfig, String> {
    let bytes = read_trusted_etc_file(Path::new(VM_RUNTIME_JSON))?;
    let text = String::from_utf8(bytes).map_err(|_| "vm-runtime.json is not valid UTF-8".to_string())?;
    let val = kikko_json::parse(&text).map_err(|e| format!("vm-runtime.json: {}", e))?;
    parse_runtime_json(&val)
}

pub fn parse_vm_manifest(val: &JsonValue, raw_bytes: Vec<u8>, expect_app: bool) -> Result<VmManifest, String> {
    if val.as_object().is_none() {
        return Err("VM manifest root must be a JSON object".into());
    }
    let req_keys: &[&str] = if expect_app {
        &["schemaVersion", "kind", "appKey", "profileKey", "hypervisor", "guestCid", "storeBackend", "toplevel", "kernel", "initrd"]
    } else {
        &["schemaVersion", "kind", "id", "profileKey", "guestCid", "storeBackend", "toplevel", "kernel", "initrd"]
    };
    for &rk in req_keys {
        if val.get(rk).is_none() {
            return Err(format!("VM manifest missing required key '{}'", rk));
        }
    }
    if val.get_i64("schemaVersion") != Some(1) {
        return Err("VM manifest unsupported schemaVersion".into());
    }
    let kind = val.get_str("kind").unwrap_or(if expect_app { "app" } else { "sandbox" }).to_string();
    let mut ch_shares = Vec::new();
    if let Some(arr) = val.get_array("chShares") {
        for item in arr {
            if let (Some(tag), Some(host_path)) = (item.get_str("tag"), item.get_str("hostPath")) {
                let mode = item.get_str("mode").unwrap_or("ro").to_string();
                ch_shares.push(ChShare {
                    tag: tag.to_string(),
                    mode,
                    host_path: host_path.to_string(),
                });
            }
        }
    }
    let is_app = expect_app || kind == "app";
    let default_clip = if is_app { 8200 } else { 310_001 };
    let default_disk = if is_app { 16 } else { 32 };
    let default_ram = if is_app { 35 } else { 50 };

    Ok(VmManifest {
        kind,
        id: val.get_str("id").unwrap_or("").to_string(),
        role: val.get_str("role").unwrap_or("sandbox").to_string(),
        app_key: val.get_str("appKey").unwrap_or("").to_string(),
        short_alias: val.get_str("shortAlias").unwrap_or("").to_string(),
        description: val.get_str("description").unwrap_or("").to_string(),
        profile_key: val.get_str("profileKey").unwrap_or("").to_string(),
        vm_uid: val.get_u64("vmUid").and_then(|v| u32::try_from(v).ok()),
        vm_user: val.get_str("vmUser").unwrap_or("").to_string(),
        guest_cid: val.get_u64("guestCid").and_then(|v| u32::try_from(v).ok()).unwrap_or(0),
        vsock_port: val.get_u64("vsockPort").and_then(|v| u32::try_from(v).ok()).unwrap_or(0),
        audio_port: val.get_u64("audioPort").and_then(|v| u32::try_from(v).ok()),
        fido2_port: val.get_u64("fido2Port").and_then(|v| u32::try_from(v).ok()),
        clip_port: val.get_u64("clipPort").and_then(|v| u32::try_from(v).ok()).unwrap_or(default_clip),
        dev_preview_port: val.get_u64("devPreviewPort").and_then(|v| u32::try_from(v).ok()),
        dev_preview_ports: val
            .get_array("devPreviewPorts")
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_u64().and_then(|p| u16::try_from(p).ok()))
                    .filter(|&p| p >= 1024)
                    .collect()
            })
            .unwrap_or_default(),
        ephemeral: val.get_bool("ephemeral").unwrap_or(false),
        tap_iface: val.get_str("tapIface").unwrap_or("").to_string(),
        tap_bridge: val.get_str("tapBridge").unwrap_or("").to_string(),
        hw_usb: val.get_str_vec("hwUsb").unwrap_or_default(),
        hw_serial: val.get_str_vec("hwSerial").unwrap_or_default(),
        hw_vfio_pci: val.get_str_vec("hwVfioPci").unwrap_or_default(),
        hypervisor: val.get_str("hypervisor").unwrap_or("qemu-kvm").to_string(),
        store_backend: val.get_str("storeBackend").unwrap_or("squashfs").to_string(),
        workspace_backend: val.get_str("workspaceBackend").unwrap_or("virtiofs").to_string(),
        gui_accel: val.get_str("guiAccel").unwrap_or("waypipe").to_string(),
        clipboard_mode: val.get_str("clipboardMode").unwrap_or("shared").to_string(),
        audio_enable: val.get_bool("audioEnable").unwrap_or(false),
        audio_mic: val.get_bool("audioMic").unwrap_or(false),
        fido2_enable: val.get_bool("fido2Enable").unwrap_or(false),
        fido2_confirm: val.get_bool("fido2Confirm").unwrap_or(true),
        serial_console: val.get_bool("serialConsole").unwrap_or(true),
        disk_size_gib: val.get_u64("diskSizeGiB").unwrap_or(default_disk),
        workspace_quota_gib: val.get_u64("workspaceQuotaGiB").unwrap_or(64),
        max_cpu_percent: val.get_u64("maxCpuPercent").unwrap_or(50),
        max_ram_percent: val.get_u64("maxRamPercent").unwrap_or(default_ram),
        toplevel: val.get_str("toplevel").unwrap_or("").to_string(),
        kernel: val.get_str("kernel").unwrap_or("").to_string(),
        initrd: val.get_str("initrd").unwrap_or("").to_string(),
        reg_info: val.get_str("regInfo").unwrap_or("").to_string(),
        closure_paths: val.get_str("closurePaths").unwrap_or("").to_string(),
        vmm_closure_paths: val.get_str("vmmClosurePaths").unwrap_or("").to_string(),
        vfs_closure_paths: val.get_str("vfsClosurePaths").unwrap_or("").to_string(),
        store_img: val.get_str("storeImg").unwrap_or("").to_string(),
        net_mode: val.get_str("netMode").unwrap_or("slirp").to_string(),
        fwd_tcp: val.get_str("fwdTcp").unwrap_or("").to_string(),
        fwd_udp: val.get_str("fwdUdp").unwrap_or("").to_string(),
        net_args: val.get_str_vec("netArgs").unwrap_or_default(),
        passt_fwd_args: val.get_str_vec("passtFwdArgs").unwrap_or_default(),
        share_args: val.get_str_vec("shareArgs").unwrap_or_default(),
        ch_shares,
        kernel_tag: val.get_str("kernelTag").unwrap_or("hardened-lts").to_string(),
        ports_str: val.get_str("portsStr").unwrap_or("none").to_string(),
        ports_csv: val.get_str("portsCsv").unwrap_or("none").to_string(),
        gui_caps: val.get_str("guiCaps").unwrap_or("none").to_string(),
        gui_csv: val.get_str("guiCsv").unwrap_or("none").to_string(),
        cross_caps: val.get_str("crossCaps").unwrap_or("disabled").to_string(),
        cross_csv: val.get_str("crossCsv").unwrap_or("off").to_string(),
        langs_str: val.get_str("langsStr").unwrap_or("").to_string(),
        lang_csv: val.get_str("langCsv").unwrap_or("").to_string(),
        lsps_str: val.get_str("lspsStr").unwrap_or("disabled").to_string(),
        lsp_csv: val.get_str("lspCsv").unwrap_or("none").to_string(),
        raw_bytes,
    })
}

pub fn load_vm_manifest(path: &Path, expect_app: bool) -> Result<VmManifest, String> {
    let bytes = read_trusted_etc_file(path)?;
    let text = String::from_utf8(bytes.clone()).map_err(|_| format!("{} is not valid UTF-8", path.display()))?;
    let val = kikko_json::parse(&text).map_err(|e| format!("{}: {}", path.display(), e))?;
    parse_vm_manifest(&val, bytes, expect_app)
}

pub fn load_sandbox_manifest(id: &str) -> Result<VmManifest, String> {
    if !valid_instance_name(id) {
        return Err(format!("invalid VM instance name '{}'", id));
    }
    let p = PathBuf::from(format!("{}/vms/{}.json", ETC_KIKKO_DIR, id));
    load_vm_manifest(&p, false)
}

pub fn load_app_manifest(app_key: &str) -> Result<VmManifest, String> {
    if !valid_instance_name(app_key) {
        return Err(format!("invalid App VM instance name '{}'", app_key));
    }
    let p = PathBuf::from(format!("{}/app-vms/{}.json", ETC_KIKKO_DIR, app_key));
    load_vm_manifest(&p, true)
}

/// Atomically snapshot the exact launch manifest bytes to `<run_dir>/booted.json` (`0640`).
pub fn write_booted_json(run_dir: &Path, raw_bytes: &[u8]) {
    let tmp = run_dir.join(format!(".booted.json.tmp.{}", unsafe { sys::getpid() }));
    let dst = run_dir.join("booted.json");
    if fs::write(&tmp, raw_bytes).is_ok() {
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o640));
        if fs::rename(&tmp, &dst).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
}

/// Compare raw bytes of declarative manifest vs `/run/.../booted.json` (symlink-safe bounded read).
pub fn manifest_pending_update(etc_path: &Path, run_dir: &Path) -> bool {
    let Ok(etc_bytes) = read_trusted_etc_file(etc_path) else {
        return false;
    };
    let booted_path = run_dir.join("booted.json");
    let Some(boot_bytes) = sys::read_bounded_file(&booted_path, MAX_BOOTED_BYTES, true) else {
        return false;
    };
    etc_bytes != boot_bytes
}

pub fn resolve_app_key_pure(alias_map: &BTreeMap<String, String>, raw: &str) -> Option<String> {
    if raw.is_empty() {
        return None;
    }
    if let Some(v) = alias_map.get(raw) {
        return Some(v.clone());
    }
    let stripped = raw.strip_prefix("app-").unwrap_or(raw);
    if let Some(v) = alias_map.get(stripped) {
        return Some(v.clone());
    }
    let prefixed = format!("app-{}", stripped);
    alias_map.get(&prefixed).cloned()
}

pub fn validate_json_file(kind: &str, path: &str) -> Result<(), String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("read {}: {}", path, e))?;
    let val = kikko_json::parse(&raw).map_err(|e| format!("{}: {}", path, e))?;
    match kind {
        "runtime" => {
            let _ = parse_runtime_json(&val)?;
            Ok(())
        }
        "vm" => {
            let _ = parse_vm_manifest(&val, raw.into_bytes(), false)?;
            Ok(())
        }
        "app" => {
            let _ = parse_vm_manifest(&val, raw.into_bytes(), true)?;
            Ok(())
        }
        _ => Err(format!("unknown validation kind '{}'", kind)),
    }
}
