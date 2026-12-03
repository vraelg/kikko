//! Kikko Host Static-PIE `musl` VM Runtime & IPC Multicall Binary (`kikko-vm-cli`).
//!
//! Pure zero-crate Rust replacing the legacy C + embedded `libjanet.a` binary:
//!   - Launcher: `start-ai-vm-instance`, `start-kikko-app-vm-instance`,
//!     `kikko-prepare-vm-closure-store`, `kikko-gc-vm-closure-stores`, `kikko-acpi-stop`
//!   - Tools: `kikko-app`, `vmgui`, `vmshell`, `vmfind`, `vmf`, `kikko-vm-sidecar`
//!   - VSOCK/Broker/Clip: `kikko-broker`, `kikko-clip`, `--mode=unix-bridge`

mod config;
mod launch;
mod proc_util;
mod tools;
mod vsock;

use std::fs;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::process;
use std::thread;

use kikko_sys::{self as sys, SOCK_CLOEXEC, WaitPathKind};

fn path_basename(s: &str) -> &str {
    s.rsplit('/').next().unwrap_or(s)
}

fn run_sys_self_test() -> Result<(), String> {
    if sys::nproc() < 1 || sys::sysinfo_mem_kib().unwrap_or(0) == 0 {
        return Err("nproc / sysinfo failed".into());
    }
    let tmp = PathBuf::from(format!("/tmp/kikko-vm-sys-test-{}", unsafe { sys::getpid() }));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).map_err(|e| e.to_string())?;

    // 1. flock test
    let lock_p = tmp.join("lock");
    let lfd = proc_util::flock_lock_file(&lock_p).ok_or("flock_lock_file failed")?;
    proc_util::flock_unlock_file(lfd);

    // 2. inotify wait_path test (socket + writable dir + dev:ino negative test)
    let dir_ok = sys::wait_path_inotify(&tmp, WaitPathKind::WritableDir, 500, None);
    if !dir_ok {
        let _ = fs::remove_dir_all(&tmp);
        return Err("wait_path_inotify WritableDir failed".into());
    }
    let meta = fs::symlink_metadata(&tmp).map_err(|e| e.to_string())?;
    use std::os::unix::fs::MetadataExt;
    let same_dev_ino = sys::wait_path_inotify(&tmp, WaitPathKind::Directory, 40, Some((meta.dev(), meta.ino())));
    if same_dev_ino {
        let _ = fs::remove_dir_all(&tmp);
        return Err("wait_path_inotify dev:ino guard failed".into());
    }

    // 3. Exact 1-byte-at-a-time post-\n cursor preservation & overlong line rejection
    let (sa, sb) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("socketpair: {}", e))?;
    proc_util::fd_write_all(sa.as_raw_fd(), b"PUSH\nBINARY_PAYLOAD", true);
    let line = proc_util::fd_read_line(sb.as_raw_fd(), 64, 1000).ok_or("fd_read_line failed")?;
    if line != "PUSH" {
        let _ = fs::remove_dir_all(&tmp);
        return Err(format!("fd_read_line got '{}'", line));
    }
    let rest = proc_util::fd_read_bounded(sb.as_raw_fd(), 64, 1000).ok_or("fd_read_bounded failed")?;
    if rest != b"BINARY_PAYLOAD" {
        let _ = fs::remove_dir_all(&tmp);
        return Err("post-newline cursor corrupted".into());
    }
    let (oa, ob) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("socketpair2: {}", e))?;
    proc_util::fd_write_all(oa.as_raw_fd(), b"0123456789ABCDEF\n", true);
    if proc_util::fd_read_line(ob.as_raw_fd(), 8, 500).is_some() {
        let _ = fs::remove_dir_all(&tmp);
        return Err("overlong line must be rejected".into());
    }

    // 4. Cloud-Hypervisor CONNECT handshake test
    let ch_sock = tmp.join("ch-vsock.sock");
    let srv = sys::bind_unix_listener(&ch_sock.to_string_lossy(), 0o600, 4)
        .map_err(|e| format!("bind ch_sock: {}", e))?;
    let srv_handle = thread::spawn(move || {
        if let Some(cfd) = proc_util::accept_unix_with_timeout(srv.as_raw_fd(), 2000, None) {
            if let Some(req) = proc_util::fd_read_line(cfd.as_raw_fd(), 64, 1000) {
                if req == "CONNECT 8200" {
                    let _ = proc_util::fd_write_all(cfd.as_raw_fd(), b"OK 1000\nPONG\n", true);
                }
            }
        }
    });
    let cfd = proc_util::ch_vsock_connect(&ch_sock.to_string_lossy(), 8200, 2000)
        .map_err(|e| format!("ch_vsock_connect: {}", e))?;
    let pong = proc_util::fd_read_line(cfd.as_raw_fd(), 64, 1000).ok_or("ch PONG read failed")?;
    let _ = srv_handle.join();
    if pong != "PONG" {
        let _ = fs::remove_dir_all(&tmp);
        return Err(format!("ch handshake post-OK line expected PONG, got '{}'", pong));
    }

    // 5. bridge_two_fds full-duplex test
    let (a1, a2) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp a: {}", e))?;
    let (b1, b2) = sys::socketpair_unix(SOCK_CLOEXEC).map_err(|e| format!("sp b: {}", e))?;
    let bh = thread::spawn(move || {
        proc_util::bridge_two_fds(a2.as_raw_fd(), b1.as_raw_fd());
    });
    proc_util::fd_write_all(a1.as_raw_fd(), b"PING_A2B", true);
    let got_b = proc_util::fd_read_bounded(b2.as_raw_fd(), 64, 1000).ok_or("bridge a->b failed")?;
    proc_util::fd_write_all(b2.as_raw_fd(), b"PONG_B2A", true);
    let got_a = proc_util::fd_read_bounded(a1.as_raw_fd(), 64, 1000).ok_or("bridge b->a failed")?;
    let _ = bh.join();
    let _ = fs::remove_dir_all(&tmp);
    if got_b != b"PING_A2B" || got_a != b"PONG_B2A" {
        return Err("bridge_two_fds data mismatch".into());
    }
    Ok(())
}

fn run_self_test_all(orig_argv0: &str) -> Result<(), String> {
    run_sys_self_test()?;
    launch::run_launch_self_test()?;
    tools::run_tools_self_test()?;
    vsock::run_vsock_self_test()?;

    // Verify self-spawn `--ping`
    let self_bin = fs::read_link("/proc/self/exe")
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_else(|_| orig_argv0.to_string());
    let out = proc_util::run_capture(&[self_bin, "--ping".into()], None)
        .ok_or("failed to spawn self --ping")?;
    if out.exit_code != 0 || out.stdout != "pong\n" {
        return Err(format!("self --ping failed (rc={}, out={:?})", out.exit_code, out.stdout));
    }
    Ok(())
}

fn main() {
    sys::ignore_sigpipe();
    let args: Vec<String> = std::env::args().collect();
    let orig_argv0 = args.first().map(String::as_str).unwrap_or("kikko-vm-cli");

    // Fast `--ping` probe
    if args.len() == 2 && args[1] == "--ping" {
        if std::io::stdout().write_all(b"pong\n").is_ok() {
            process::exit(0);
        } else {
            process::exit(1);
        }
    }

    let orig_base = path_basename(orig_argv0);
    let is_generic = orig_base == "kikko-vm-cli" || orig_base.ends_with("kikko-vm-cli");

    // Optional `--multicall=<name>` override when invoked generically
    let (effective_argv0, mut arg_start) =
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
                println!("kikko-vm-cli --self-test-all ok");
                process::exit(0);
            }
            Err(e) => {
                eprintln!("kikko-vm-cli --self-test-all FAILED: {}", e);
                process::exit(1);
            }
        }
    }

    // Schema validation helpers for `scripts/verify.janet`
    if is_generic && args.len() == 3 {
        let vkind = match args[1].as_str() {
            "--validate-runtime-json" => Some("runtime"),
            "--validate-vm-json" => Some("vm"),
            "--validate-app-json" => Some("app"),
            _ => None,
        };
        if let Some(kind) = vkind {
            match config::validate_json_file(kind, &args[2]) {
                Ok(()) => process::exit(0),
                Err(e) => {
                    eprintln!("kikko-vm-cli {} FAILED: {}", args[1], e);
                    process::exit(1);
                }
            }
        }
    }

    // Resolve mode from suffix of basename(effective_argv0) or generic `--mode=`
    let mut mode: String = if prog_base.ends_with("start-ai-vm-instance") {
        "start-ai-vm".into()
    } else if prog_base.ends_with("start-kikko-app-vm-instance") {
        "start-app-vm".into()
    } else if prog_base.ends_with("kikko-prepare-vm-closure-store") {
        "prepare-closure-store".into()
    } else if prog_base.ends_with("kikko-prepare-vfs-store") {
        "prepare-vfs-store".into()
    } else if prog_base.ends_with("kikko-virtiofs-supervisor") {
        "virtiofs-supervisor".into()
    } else if prog_base.ends_with("kikko-teardown-vm-hw") {
        "teardown-hw".into()
    } else if prog_base.ends_with("kikko-gc-vm-closure-stores") {
        "gc-closure-stores".into()
    } else if prog_base.ends_with("kikko-acpi-stop") {
        "acpi-stop".into()
    } else if prog_base.ends_with("kikko-broker") {
        "broker".into()
    } else if prog_base.ends_with("kikko-clip") {
        "clip".into()
    } else if prog_base.ends_with("vmshell") {
        "vmshell".into()
    } else if prog_base.ends_with("vmgui") {
        "vmgui".into()
    } else if prog_base.ends_with("kikko-vm-sidecar") {
        "vm-sidecar".into()
    } else if prog_base.ends_with("vmfind") || prog_base == "vmf" || prog_base.ends_with("-vmf") {
        "vmfind".into()
    } else if prog_base.ends_with("kikko-app") {
        "kikko-app".into()
    } else if arg_start < args.len() && args[arg_start].starts_with("--mode=") {
        let m = args[arg_start][7..].to_string();
        arg_start += 1;
        m
    } else {
        "kikko-app".into()
    };

    let clean = &args[arg_start..];

    // Per-subsystem `--self-test`
    if clean.first().map(String::as_str) == Some("--self-test") {
        let res = match mode.as_str() {
            "start-ai-vm" | "start-app-vm" | "prepare-closure-store" | "gc-closure-stores" | "acpi-stop" => {
                launch::run_launch_self_test().map(|_| "kikko-vm-launch self-test ok")
            }
            "unix-bridge" | "broker" | "clip" => {
                vsock::run_vsock_self_test().map(|_| "kikko-vsock-cli self-test ok")
            }
            _ => tools::run_tools_self_test().map(|_| "kikko-vm-tools self-test ok"),
        };
        match res {
            Ok(msg) => {
                println!("{}", msg);
                process::exit(0);
            }
            Err(e) => {
                eprintln!("kikko-vm-cli ({}) self-test FAILED: {}", mode, e);
                process::exit(1);
            }
        }
    }

    let rc = match mode.as_str() {
        "start-ai-vm" => launch::handle_start_ai_vm(clean),
        "start-app-vm" => launch::handle_start_app_vm(clean),
        "prepare-closure-store" => launch::handle_prepare_closure_store(clean),
        "prepare-vfs-store" => launch::handle_prepare_vfs_store(clean),
        "virtiofs-supervisor" => launch::handle_virtiofs_supervisor(clean),
        "teardown-hw" => launch::handle_teardown_hw(clean),
        "prepare-win-vmm-store" => launch::handle_prepare_win_vmm_store(clean),
        "gc-closure-stores" => launch::handle_gc_closure_stores(),
        "acpi-stop" => launch::handle_acpi_stop(clean),
        "unix-bridge" => vsock::handle_unix_bridge(clean),
        "vnc-bridge" => vsock::handle_vnc_bridge(clean),
        "dev-preview-proxy" => vsock::handle_dev_preview_proxy(clean),
        "broker" => vsock::handle_broker(clean),
        "clip" => vsock::handle_clip(clean),
        "kikko-app" => tools::handle_kikko_app(clean),
        "vmgui" => tools::handle_vmgui(clean),
        "vmshell" => tools::handle_vmshell(clean),
        "vm-sidecar" => tools::handle_vm_sidecar(clean),
        "vmfind" => tools::handle_vmfind(clean),
        other => {
            eprintln!("kikko-vm-tools: unknown mode '{}'", other);
            2
        }
    };
    let _ = &mut mode;
    process::exit(rc);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vm_cli_unit_self_tests() {
        run_sys_self_test().expect("sys self-test");
        launch::run_launch_self_test().expect("launch self-test");
        tools::run_tools_self_test().expect("tools self-test");
        vsock::run_vsock_self_test().expect("vsock self-test");
    }
}
