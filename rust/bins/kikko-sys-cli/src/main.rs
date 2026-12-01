//! Kikko Host Static-PIE `musl` System Control, Doctor & Zellij Multicall Binary (`kikko-sys-cli`).
//!
//! Pure zero-crate Rust replacing the legacy C + embedded `libjanet.a` binary:
//!   - Control Center & Airlocks: `kikko-ctl`, `kikko-ssh`, `kikko-sftp`, `kikko-lan`,
//!     `kikko-tmp`, `ai-vm-ctl`, `kikko-wg-server-up`, `kikko-wg-server-down`, `--mode=nft-sync`
//!   - Health & 4K Storage Audit: `kikko-doctor`, `alignment-validator`
//!   - Zellij IPC: `zellij-send-keys`

mod airlock;
mod config;
mod ctl;
mod doctor;
mod netlink;
mod storage_ops;
mod zellij;

use std::fs;
use std::io::Write;
use std::process;

use kikko_sys as sys;

fn path_basename(s: &str) -> &str {
    s.rsplit('/').next().unwrap_or(s)
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum ToolKind {
    ZellijSendKeys,
    KikkoDoctor,
    KikkoCtl,
}

fn classify_tool(prog_base: &str) -> ToolKind {
    if prog_base == "zellij-send-keys" || prog_base.ends_with("-zellij-send-keys") {
        ToolKind::ZellijSendKeys
    } else if prog_base == "kikko-doctor"
        || prog_base.ends_with("-kikko-doctor")
        || prog_base == "alignment-validator"
        || prog_base.ends_with("-alignment-validator")
    {
        ToolKind::KikkoDoctor
    } else {
        ToolKind::KikkoCtl
    }
}

fn run_self_test_all(orig_argv0: &str) -> Result<(), String> {
    netlink::run_netlink_self_test()?;
    storage_ops::run_storage_ops_self_test()?;
    airlock::run_airlock_self_test()?;
    ctl::run_ctl_self_test()?;
    doctor::run_doctor_self_test()?;
    zellij::run_zellij_self_test()?;

    let self_bin = fs::read_link("/proc/self/exe")
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_else(|_| orig_argv0.to_string());
    let out = config::run_capture(&[self_bin, "--ping".into()], None, None)
        .ok_or("failed to spawn self --ping")?;
    if out.exit_code != 0 || out.stdout != "pong\n" {
        return Err(format!("self --ping failed (rc={}, out={:?})", out.exit_code, out.stdout));
    }
    Ok(())
}

fn main() {
    sys::ignore_sigpipe();
    let args: Vec<String> = std::env::args().collect();
    let orig_argv0 = args.first().map(String::as_str).unwrap_or("kikko-ctl");

    if args.len() == 2 && args[1] == "--ping" {
        if std::io::stdout().write_all(b"pong\n").is_ok() {
            process::exit(0);
        } else {
            process::exit(1);
        }
    }

    let orig_base = path_basename(orig_argv0);
    let is_generic = orig_base == "kikko-sys-cli" || orig_base.ends_with("-kikko-sys-cli");

    let (effective_argv0, arg_start) =
        if is_generic && args.len() >= 2 && args[1].starts_with("--multicall=") {
            (&args[1][12..], 2usize)
        } else {
            (orig_argv0, 1usize)
        };
    let prog_base = path_basename(effective_argv0);

    // Global `--self-test-all` or generic `--self-test`
    if args.len() >= 2
        && (args[1] == "--self-test-all"
            || (is_generic && prog_base == orig_base && args[1] == "--self-test"))
    {
        match run_self_test_all(orig_argv0) {
            Ok(()) => {
                println!("kikko-sys-cli --self-test-all ok");
                process::exit(0);
            }
            Err(e) => {
                eprintln!("kikko-sys-cli --self-test-all FAILED: {}", e);
                process::exit(1);
            }
        }
    }

    // Schema validator for `scripts/verify.janet`
    if is_generic && args.len() == 3 && (args[1] == "--validate-ctl" || args[1] == "--validate-json") {
        match config::validate_ctl_file(&args[2]) {
            Ok(()) => process::exit(0),
            Err(e) => {
                eprintln!("kikko-sys-cli {} FAILED: {}", args[1], e);
                process::exit(1);
            }
        }
    }

    let tool_args = &args[arg_start..];
    match classify_tool(prog_base) {
        ToolKind::ZellijSendKeys => {
            if tool_args.first().map(String::as_str) == Some("--self-test") {
                match zellij::run_zellij_self_test() {
                    Ok(()) => {
                        println!("zellij-send-keys self-test ok");
                        process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("zellij-send-keys self-test FAILED: {}", e);
                        process::exit(1);
                    }
                }
            }
            process::exit(zellij::handle_zellij(tool_args));
        }

        ToolKind::KikkoDoctor => {
            if tool_args.first().map(String::as_str) == Some("--self-test") {
                let res = storage_ops::run_storage_ops_self_test()
                    .and_then(|_| doctor::run_doctor_self_test());
                match res {
                    Ok(()) => {
                        println!("kikko-doctor self-test ok");
                        process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("kikko-doctor self-test FAILED: {}", e);
                        process::exit(1);
                    }
                }
            }
            let mut mode = if effective_argv0.ends_with("alignment-validator") {
                "alignment-validator".to_string()
            } else {
                "kikko-doctor".to_string()
            };
            let mut ctl_override: Option<String> = None;
            let mut clean: Vec<String> = Vec::new();
            let mut parsing_leading = true;
            for a in tool_args {
                if parsing_leading {
                    if a == "--" {
                        parsing_leading = false;
                        clean.push(a.clone());
                    } else if let Some(m) = a.strip_prefix("--mode=") {
                        mode = m.to_string();
                    } else if let Some(p) = a.strip_prefix("--ctl-json=").or_else(|| a.strip_prefix("--ctl-jdn=")) {
                        ctl_override = Some(p.to_string());
                    } else if a.starts_with('-') {
                        clean.push(a.clone());
                    } else {
                        parsing_leading = false;
                        clean.push(a.clone());
                    }
                } else {
                    clean.push(a.clone());
                }
            }
            process::exit(doctor::handle_doctor_entry(&mode, ctl_override.as_deref(), &clean));
        }

        ToolKind::KikkoCtl => {
            if tool_args.first().map(String::as_str) == Some("--self-test") {
                let res = netlink::run_netlink_self_test()
                    .and_then(|_| airlock::run_airlock_self_test())
                    .and_then(|_| ctl::run_ctl_self_test());
                match res {
                    Ok(()) => {
                        println!("kikko-ctl self-test ok");
                        process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("kikko-ctl self-test FAILED: {}", e);
                        process::exit(1);
                    }
                }
            }

            let mut mode: String = if effective_argv0.ends_with("kikko-ssh") {
                "ssh".into()
            } else if effective_argv0.ends_with("kikko-sftp") {
                "sftp".into()
            } else if effective_argv0.ends_with("kikko-lan") {
                "lan".into()
            } else if effective_argv0.ends_with("kikko-tmp") {
                "tmp".into()
            } else if effective_argv0.ends_with("kikko-wg-server-up") {
                "wg-up".into()
            } else if effective_argv0.ends_with("kikko-wg-server-down") {
                "wg-down".into()
            } else if effective_argv0.ends_with("ai-vm-ctl") {
                "ai-vm-ctl".into()
            } else {
                "ctl".into()
            };

            let allow_mode_override = mode == "ctl"
                || effective_argv0.ends_with("kikko-ctl")
                || effective_argv0.ends_with("kikko-sys-cli");

            let mut ctl_override: Option<String> = None;
            let mut clean: Vec<String> = Vec::new();
            let mut parsing_leading = true;
            for a in tool_args {
                if parsing_leading {
                    if a == "--" {
                        parsing_leading = false;
                        clean.push(a.clone());
                    } else if allow_mode_override && a.starts_with("--mode=") {
                        mode = a[7..].to_string();
                    } else if let Some(p) = a.strip_prefix("--ctl-json=").or_else(|| a.strip_prefix("--ctl-jdn=")) {
                        ctl_override = Some(p.to_string());
                    } else if a.starts_with('-') {
                        clean.push(a.clone());
                    } else {
                        parsing_leading = false;
                        clean.push(a.clone());
                    }
                } else {
                    clean.push(a.clone());
                }
            }

            // Pre-config help shortcut works even when /etc/kikko/ctl.json is absent
            if clean.len() == 1 && matches!(clean[0].as_str(), "-h" | "--help" | "help") {
                ctl::print_mode_help(&mode);
                process::exit(0);
            }

            let cfg = match config::load_ctl_config(ctl_override.as_deref(), false, None) {
                Ok(c) => c,
                Err(e) => {
                    eprintln!("kikko-ctl: {}", e);
                    process::exit(if e.contains("forbidden") { 2 } else { 1 });
                }
            };

            let rc = match mode.as_str() {
                "ssh" => airlock::handle_airlock(&cfg, "ssh", &clean),
                "sftp" => airlock::handle_airlock(&cfg, "sftp", &clean),
                "lan" => airlock::handle_lan(&cfg, &clean),
                "tmp" => airlock::handle_tmp(&cfg, &clean),
                "wg" => airlock::handle_wg(&cfg, &clean),
                "wg-up" => {
                    let mut v = vec!["up".to_string()];
                    v.extend(clean);
                    airlock::handle_wg(&cfg, &v)
                }
                "wg-down" => airlock::handle_wg(&cfg, &["down".into()]),
                "nft-sync" => airlock::handle_nft_sync(&cfg, &clean),
                "ai-vm-ctl" => ctl::handle_ai_vm_ctl(&cfg, &clean),
                "resolve-vm" => ctl::handle_resolve_vm(&cfg, &clean),
                _ => ctl::handle_ctl(&cfg, &clean),
            };
            process::exit(rc);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sys_cli_unit_self_tests() {
        netlink::run_netlink_self_test().expect("netlink self-test");
        storage_ops::run_storage_ops_self_test().expect("storage_ops self-test");
        airlock::run_airlock_self_test().expect("airlock self-test");
        ctl::run_ctl_self_test().expect("ctl self-test");
        doctor::run_doctor_self_test().expect("doctor self-test");
        zellij::run_zellij_self_test().expect("zellij self-test");
    }
}
