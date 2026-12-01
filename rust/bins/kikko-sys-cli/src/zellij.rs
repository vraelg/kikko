//! Kikko Zellij target-pane selector and keystroke dispatcher (`zellij-send-keys`).
//!
//! Pure static-PIE Rust implementation replacing `resources/bin/zellij-send-keys.janet`.

use std::collections::BTreeMap;
use std::fs;
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

use kikko_json::JsonValue;
use kikko_sys::{self as sys, STDERR_FILENO, STDIN_FILENO};

use crate::config::{run_capture, run_capture_stdout_tty};

pub fn sanitize_session_key(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-') {
            out.push(b as char);
        } else {
            out.push('_');
        }
    }
    if out.is_empty() { "default".into() } else { out }
}

fn state_dir() -> PathBuf {
    let base = std::env::var("XDG_STATE_HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            let home = std::env::var("HOME").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/tmp".into());
            format!("{}/.local/state", home)
        });
    PathBuf::from(format!("{}/zellij-send-keys", base))
}

fn target_file(session: &str) -> PathBuf {
    state_dir().join(format!("target-{}", sanitize_session_key(session)))
}

fn read_sticky_target(session: &str) -> Option<String> {
    fs::read_to_string(target_file(session))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn write_sticky_target(session: &str, pane_id: &str) -> Result<(), String> {
    let dir = state_dir();
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    let f = target_file(session);
    fs::write(&f, format!("{}\n", pane_id)).map_err(|e| e.to_string())?;
    let _ = fs::set_permissions(&f, fs::Permissions::from_mode(0o600));
    Ok(())
}

fn strip_ansi(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == 0x1b && i + 1 < bytes.len() && bytes[i + 1] == b'[' {
            i += 2;
            while i < bytes.len() && !(0x40..=0x7e).contains(&bytes[i]) {
                i += 1;
            }
            if i < bytes.len() {
                i += 1;
            }
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn zellij_argv(session: &str, tail: &[&str]) -> Vec<String> {
    let mut argv = vec!["zellij".to_string()];
    let env_sess = std::env::var("ZELLIJ_SESSION_NAME").unwrap_or_default();
    if !session.is_empty() && session != env_sess {
        argv.push("--session".into());
        argv.push(session.to_string());
    }
    for &t in tail {
        argv.push(t.to_string());
    }
    argv
}

fn parse_first_live_session(output: &str) -> Option<String> {
    let clean = strip_ansi(output);
    for line in clean.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.contains("EXITED") {
            continue;
        }
        if let Some(tok) = trimmed.split_whitespace().next() {
            if !tok.is_empty() {
                return Some(tok.to_string());
            }
        }
    }
    None
}

fn resolve_session(explicit: Option<&str>) -> Result<String, String> {
    if let Some(s) = explicit.filter(|s| !s.is_empty()) {
        return Ok(s.to_string());
    }
    if let Ok(env_s) = std::env::var("ZELLIJ_SESSION_NAME") {
        if !env_s.is_empty() {
            return Ok(env_s);
        }
    }
    if let Some(o) = run_capture(&["zellij".into(), "list-sessions".into(), "--no-formatting".into()], None, None) {
        if o.exit_code == 0 {
            if let Some(s) = parse_first_live_session(&o.stdout) {
                return Ok(s);
            }
        }
    }
    if let Some(o) = run_capture(&["zellij".into(), "list-sessions".into()], None, None) {
        if o.exit_code == 0 {
            if let Some(s) = parse_first_live_session(&o.stdout) {
                return Ok(s);
            }
        }
    }
    Err("zellij-send-keys: no active Zellij session found (start zellij or pass --session <name>)".into())
}

#[derive(Clone, Debug)]
pub struct NormPane {
    pub id: i64,
    pub is_plugin: bool,
    pub is_focused: bool,
    pub title: String,
    pub pane_command: String,
    pub pane_id: String,
    pub tab_name: String,
    pub tab_position: i64,
    pub raw_obj: BTreeMap<String, JsonValue>,
}

pub fn normalize_panes(raw: &JsonValue, include_plugins: bool, include_picker: bool) -> Vec<NormPane> {
    let Some(arr) = raw.as_array() else { return Vec::new(); };
    let mut out = Vec::new();
    for item in arr {
        let Some(obj) = item.as_object() else { continue };
        if item.get_bool("exited").unwrap_or(false) || item.get_bool("is_suppressed").unwrap_or(false) {
            continue;
        }
        let is_plugin = item.get_bool("is_plugin").unwrap_or(false);
        if is_plugin && !include_plugins {
            continue;
        }
        let cmd = item
            .get_str("pane_command")
            .filter(|s| !s.is_empty())
            .or_else(|| item.get_str("terminal_command").filter(|s| !s.is_empty()))
            .unwrap_or("")
            .to_string();
        let raw_title = item.get_str("title").unwrap_or("");
        let is_floating = item.get_bool("is_floating").unwrap_or(false);
        if !include_picker && is_floating && (cmd.contains("zellij-send-keys") || raw_title == "Zellij Target Pane") {
            continue;
        }
        let disp_name = if !raw_title.is_empty() {
            raw_title.to_string()
        } else if !cmd.is_empty() {
            cmd.clone()
        } else {
            "(unnamed)".into()
        };
        let id = item.get_i64("id").unwrap_or(0);
        let pane_id = format!("{}{}", if is_plugin { "plugin_" } else { "terminal_" }, id);
        let is_focused = item.get_bool("is_focused").unwrap_or(false);
        let tab_name = item.get_str("tab_name").unwrap_or("").to_string();
        let tab_position = item.get_i64("tab_position").unwrap_or(0);

        let mut cloned = obj.clone();
        cloned.insert("id".into(), JsonValue::Int(id));
        cloned.insert("is_plugin".into(), JsonValue::Bool(is_plugin));
        cloned.insert("is_focused".into(), JsonValue::Bool(is_focused));
        cloned.insert("title".into(), JsonValue::Str(disp_name.clone()));
        cloned.insert("name".into(), JsonValue::Str(disp_name.clone()));
        cloned.insert("pane_command".into(), JsonValue::Str(cmd.clone()));
        cloned.insert("pane_id".into(), JsonValue::Str(pane_id.clone()));
        cloned.insert("tab_name".into(), JsonValue::Str(tab_name.clone()));
        cloned.insert("tab_position".into(), JsonValue::Int(tab_position));

        out.push(NormPane {
            id,
            is_plugin,
            is_focused,
            title: disp_name,
            pane_command: cmd,
            pane_id,
            tab_name,
            tab_position,
            raw_obj: cloned,
        });
    }
    out
}

pub fn match_pane_by_spec<'a>(
    panes: &'a [NormPane],
    spec: &str,
    want_type: Option<&str>,
) -> Option<&'a NormPane> {
    let q = spec.trim();
    if q.is_empty() {
        return None;
    }
    let filtered: Vec<&NormPane> = panes
        .iter()
        .filter(|p| match want_type {
            Some("plugin") => p.is_plugin,
            Some("terminal") => !p.is_plugin,
            _ => true,
        })
        .collect();

    // Tier 1: exact pane_id or numeric id
    for p in &filtered {
        if p.pane_id == q
            || (!p.is_plugin && p.id.to_string() == q)
            || (want_type == Some("plugin") && p.id.to_string() == q)
        {
            return Some(p);
        }
    }
    // Tier 2: exact title or pane_command
    for p in &filtered {
        if p.title == q || p.pane_command == q {
            return Some(p);
        }
    }
    // Tier 3: case-insensitive substring
    let ql = q.to_ascii_lowercase();
    for p in &filtered {
        if p.title.to_ascii_lowercase().contains(&ql)
            || p.pane_command.to_ascii_lowercase().contains(&ql)
        {
            return Some(p);
        }
    }
    None
}

pub fn select_default_target_pane<'a>(
    panes: &'a [NormPane],
    sticky_spec: Option<&str>,
    self_pane_id: Option<&str>,
) -> Option<&'a NormPane> {
    let terms: Vec<&NormPane> = panes.iter().filter(|p| !p.is_plugin).collect();
    if terms.is_empty() {
        return None;
    }
    if let Some(st) = sticky_spec.filter(|s| !s.is_empty()) {
        if let Some(m) = match_pane_by_spec(panes, st, Some("terminal")) {
            return Some(m);
        }
    }
    let norm_self = self_pane_id.filter(|s| !s.is_empty()).map(|s| {
        if s.starts_with("terminal_") || s.starts_with("plugin_") {
            s.to_string()
        } else {
            format!("terminal_{}", s)
        }
    });
    let self_pane = norm_self
        .as_deref()
        .and_then(|sid| terms.iter().copied().find(|p| p.pane_id == sid))
        .or_else(|| terms.iter().copied().find(|p| p.is_focused));

    if let Some(sp) = self_pane {
        if let Some(sib) = terms
            .iter()
            .copied()
            .find(|p| p.pane_id != sp.pane_id && p.tab_position == sp.tab_position)
        {
            return Some(sib);
        }
        if let Some(other) = terms.iter().copied().find(|p| p.pane_id != sp.pane_id) {
            return Some(other);
        }
        return Some(sp);
    }
    terms.first().copied()
}

fn fetch_panes(session: &str, include_plugins: bool) -> Result<Vec<NormPane>, String> {
    let argv = zellij_argv(session, &["action", "list-panes", "--json"]);
    let out = run_capture(&argv, None, None)
        .ok_or_else(|| "zellij-send-keys: failed to invoke zellij".to_string())?;
    if out.exit_code != 0 {
        return Err(format!("zellij list-panes failed: {}", out.stderr.trim()));
    }
    let val = kikko_json::parse(&out.stdout).map_err(|e| format!("list-panes JSON: {}", e))?;
    Ok(normalize_panes(&val, include_plugins, false))
}

fn print_usage() {
    println!("Usage:");
    println!("  zellij-send-keys send [-t|--pane <spec>] [-s|--session <name>] [--enter|-n|--no-enter] [--type terminal|plugin] [--stdin] [-- <text...>]");
    println!("  zellij-send-keys list [-s|--session <name>] [--plain|--json|--compact] [-a|--all]");
    println!("  zellij-send-keys target [-s|--session <name>] [-c|--clear | <spec>]");
    println!("  zellij-send-keys pick|ui|grant [-s|--session <name>] [--floating]");
    println!("  zellij-send-keys <pane_id> <text> [true|false]");
}

fn dispatch_send(args: &[String]) -> i32 {
    let mut pane_spec: Option<String> = None;
    let mut session_opt: Option<String> = None;
    let mut send_enter = true;
    let mut pane_type = String::from("terminal");
    let mut read_stdin = false;
    let mut text_parts: Vec<String> = Vec::new();
    let mut after_dd = false;

    let mut i = 0usize;
    while i < args.len() {
        let a = args[i].as_str();
        if after_dd {
            text_parts.push(args[i].clone());
            i += 1;
            continue;
        }
        match a {
            "--" => { after_dd = true; i += 1; }
            "-t" | "--pane" => {
                if i + 1 >= args.len() { eprintln!("zellij-send-keys: {} requires a value", a); return 2; }
                pane_spec = Some(args[i + 1].clone());
                i += 2;
            }
            "-s" | "--session" => {
                if i + 1 >= args.len() { eprintln!("zellij-send-keys: {} requires a value", a); return 2; }
                session_opt = Some(args[i + 1].clone());
                i += 2;
            }
            "--enter" => { send_enter = true; i += 1; }
            "-n" | "--no-enter" => { send_enter = false; i += 1; }
            "--type" => {
                if i + 1 >= args.len() { eprintln!("zellij-send-keys: --type requires terminal|plugin"); return 2; }
                let t = args[i + 1].as_str();
                if t != "terminal" && t != "plugin" {
                    eprintln!("zellij-send-keys: invalid --type '{}'", t);
                    return 2;
                }
                pane_type = t.to_string();
                i += 2;
            }
            "--stdin" => { read_stdin = true; i += 1; }
            _ => {
                text_parts.push(args[i].clone());
                i += 1;
            }
        }
    }

    let payload = if read_stdin {
        let mut s = String::new();
        let _ = std::io::stdin().read_to_string(&mut s);
        if send_enter && s.ends_with('\n') {
            s.pop();
        }
        s
    } else {
        text_parts.join(" ")
    };

    if payload.is_empty() {
        eprintln!("zellij-send-keys send: empty payload (refusing bare Enter)");
        return 2;
    }

    let session = match resolve_session(session_opt.as_deref()) {
        Ok(s) => s,
        Err(e) => { eprintln!("{}", e); return 1; }
    };
    let panes = match fetch_panes(&session, pane_type == "plugin" || pane_spec.is_some()) {
        Ok(p) => p,
        Err(e) => { eprintln!("{}", e); return 1; }
    };
    let sticky = read_sticky_target(&session);
    let self_pid = std::env::var("ZELLIJ_PANE_ID").ok();
    let target = if let Some(ref spec) = pane_spec {
        match_pane_by_spec(&panes, spec, Some(&pane_type))
    } else {
        select_default_target_pane(&panes, sticky.as_deref(), self_pid.as_deref())
    };
    let Some(pane) = target else {
        eprintln!("zellij-send-keys: no matching target pane in session '{}'", session);
        return 1;
    };

    if !payload.is_empty() {
        let (primary, fallback) = if payload.contains('\n') {
            ("paste", "write-chars")
        } else {
            ("write-chars", "paste")
        };
        let a1 = zellij_argv(&session, &["action", primary, "--pane-id", &pane.pane_id, "--", &payload]);
        let r1 = run_capture(&a1, None, None);
        if !r1.as_ref().map(|o| o.exit_code == 0).unwrap_or(false) {
            let a2 = zellij_argv(&session, &["action", fallback, "--pane-id", &pane.pane_id, "--", &payload]);
            let r2 = run_capture(&a2, None, None);
            if !r2.as_ref().map(|o| o.exit_code == 0).unwrap_or(false) {
                if let Some(o) = r1 {
                    eprintln!("{}", o.stderr.trim());
                }
                return 1;
            }
        }
    }
    if send_enter {
        let ae = zellij_argv(&session, &["action", "send-keys", "--pane-id", &pane.pane_id, "Enter"]);
        let re = run_capture(&ae, None, None);
        if !re.as_ref().map(|o| o.exit_code == 0).unwrap_or(false) {
            if let Some(o) = re {
                eprintln!("{}", o.stderr.trim());
            }
            return 1;
        }
    }
    0
}

pub fn handle_zellij(args: &[String]) -> i32 {
    if args.is_empty() {
        print_usage();
        return 0;
    }
    match args[0].as_str() {
        "-h" | "--help" | "help" => {
            print_usage();
            0
        }
        "send" => dispatch_send(&args[1..]),
        "list" => {
            let mut session_opt: Option<String> = None;
            let mut fmt = "plain";
            let mut all = false;
            let mut i = 1usize;
            while i < args.len() {
                match args[i].as_str() {
                    "-s" | "--session" => {
                        if i + 1 >= args.len() { eprintln!("zellij-send-keys: -s requires a session"); return 2; }
                        session_opt = Some(args[i + 1].clone());
                        i += 2;
                    }
                    "--plain" => { fmt = "plain"; i += 1; }
                    "--json" => { fmt = "json"; i += 1; }
                    "--compact" => { fmt = "compact"; i += 1; }
                    "-a" | "--all" => { all = true; i += 1; }
                    other => {
                        eprintln!("zellij-send-keys list: unknown option '{}'", other);
                        return 2;
                    }
                }
            }
            let session = match resolve_session(session_opt.as_deref()) {
                Ok(s) => s,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            let panes = match fetch_panes(&session, all) {
                Ok(p) => p,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            let sticky = read_sticky_target(&session);
            match fmt {
                "json" => {
                    let arr: Vec<JsonValue> = panes.into_iter().map(|p| JsonValue::Object(p.raw_obj)).collect();
                    println!("{}", JsonValue::Array(arr).encode());
                }
                "compact" => {
                    if panes.is_empty() {
                        println!("(no panes)");
                    } else {
                        let parts: Vec<String> = panes
                            .iter()
                            .map(|p| {
                                let st = if sticky.as_deref() == Some(p.pane_id.as_str()) { "*" } else { "" };
                                let fc = if p.is_focused { "@" } else { "" };
                                format!("[{}{}{}] {}", p.id, st, fc, p.title)
                            })
                            .collect();
                        println!("{}", parts.join("  "));
                    }
                }
                _ => {
                    println!("{:<12} {:<8} {:<8} {:<14} {}", "PANE_ID", "FOCUS", "TARGET", "TAB", "TITLE");
                    for p in &panes {
                        let fc = if p.is_focused { "yes" } else { "-" };
                        let tg = if sticky.as_deref() == Some(p.pane_id.as_str()) { "sticky" } else { "-" };
                        let tab = if p.tab_name.is_empty() { "-" } else { p.tab_name.as_str() };
                        println!("{:<12} {:<8} {:<8} {:<14} {}", p.pane_id, fc, tg, tab, p.title);
                    }
                }
            }
            0
        }
        "target" => {
            let mut session_opt: Option<String> = None;
            let mut clear = false;
            let mut spec: Option<String> = None;
            let mut i = 1usize;
            while i < args.len() {
                match args[i].as_str() {
                    "-s" | "--session" => {
                        if i + 1 >= args.len() { return 2; }
                        session_opt = Some(args[i + 1].clone());
                        i += 2;
                    }
                    "-c" | "--clear" => { clear = true; i += 1; }
                    other => {
                        if spec.is_none() { spec = Some(other.to_string()); }
                        i += 1;
                    }
                }
            }
            let session = match resolve_session(session_opt.as_deref()) {
                Ok(s) => s,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            if clear {
                let _ = fs::remove_file(target_file(&session));
                println!("cleared sticky target pane for session '{}'", session);
                return 0;
            }
            if let Some(sp) = spec {
                let panes = match fetch_panes(&session, true) {
                    Ok(p) => p,
                    Err(e) => { eprintln!("{}", e); return 1; }
                };
                let Some(p) = match_pane_by_spec(&panes, &sp, None) else {
                    eprintln!("zellij-send-keys: pane '{}' not found in session '{}'", sp, session);
                    return 1;
                };
                if let Err(e) = write_sticky_target(&session, &p.pane_id) {
                    eprintln!("zellij-send-keys: {}", e);
                    return 1;
                }
                println!("target set to {} ({}) in session '{}'", p.pane_id, p.title, session);
                return 0;
            }
            if let Some(cur) = read_sticky_target(&session) {
                println!("sticky target for session '{}': {}", session, cur);
            } else {
                println!("no sticky target set for session '{}' (auto-selects sibling terminal pane)", session);
            }
            0
        }
        "pick" | "ui" | "grant" => {
            let mut session_opt: Option<String> = None;
            let mut floating = false;
            let mut i = 1usize;
            while i < args.len() {
                match args[i].as_str() {
                    "-s" | "--session" => {
                        if i + 1 >= args.len() { return 2; }
                        session_opt = Some(args[i + 1].clone());
                        i += 2;
                    }
                    "--floating" => { floating = true; i += 1; }
                    _ => { i += 1; }
                }
            }
            let session = match resolve_session(session_opt.as_deref()) {
                Ok(s) => s,
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            if floating || !(sys::is_tty(STDIN_FILENO) && sys::is_tty(STDERR_FILENO)) {
                let self_bin = std::env::var("ZELLIJ_SEND_KEYS_BIN")
                    .ok()
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| "zellij-send-keys".into());
                let argv = zellij_argv(
                    &session,
                    &[
                        "run",
                        "--floating",
                        "--close-on-exit",
                        "--name",
                        "Zellij Target Pane",
                        "--",
                        &self_bin,
                        "pick",
                        "--session",
                        &session,
                    ],
                );
                return match run_capture(&argv, None, None) {
                    Some(o) if o.exit_code == 0 => 0,
                    _ => 1,
                };
            }
            let panes = match fetch_panes(&session, false) {
                Ok(p) if !p.is_empty() => p,
                Ok(_) => {
                    eprintln!("zellij-send-keys: no terminal panes in session '{}'", session);
                    return 1;
                }
                Err(e) => { eprintln!("{}", e); return 1; }
            };
            let sticky = read_sticky_target(&session);
            let mut rows = String::new();
            for p in &panes {
                let mut tags = String::new();
                if sticky.as_deref() == Some(p.pane_id.as_str()) {
                    tags.push_str(" [TARGET]");
                }
                if p.is_focused {
                    tags.push_str(" [focused]");
                }
                let tab = if p.tab_name.is_empty() { "-" } else { p.tab_name.as_str() };
                rows.push_str(&format!(
                    "{}\t[{:<10}] {:<28} │ tab: {:<12}{}\n",
                    p.pane_id, p.pane_id, p.title, tab, tags
                ));
            }
            let fargv = vec![
                "fzf".into(),
                "--delimiter=\t".into(),
                "--with-nth=2".into(),
                "--layout=reverse".into(),
                "--border=sharp".into(),
                "--color=bw".into(),
                "--prompt=ZELLIJ TARGET PANE // ".into(),
                "--header=Enter: set sticky target | Esc: cancel".into(),
            ];
            if let Some((0, out)) = run_capture_stdout_tty(&fargv, Some(rows.as_bytes())) {
                let chosen = out.trim().split('\t').next().unwrap_or("");
                if !chosen.is_empty() {
                    if write_sticky_target(&session, chosen).is_ok() {
                        println!("target set to {}", chosen);
                    }
                }
            }
            0
        }
        other => {
            if args.len() >= 2 {
                let enter_flag = match args.get(2).map(String::as_str) {
                    Some("false" | "0") => "--no-enter",
                    _ => "--enter",
                };
                dispatch_send(&[
                    "-t".into(),
                    args[0].clone(),
                    enter_flag.into(),
                    "--".into(),
                    args[1].clone(),
                ])
            } else {
                eprintln!("zellij-send-keys: unknown subcommand '{}'", other);
                print_usage();
                2
            }
        }
    }
}

pub fn run_zellij_self_test() -> Result<(), String> {
    if sanitize_session_key("dev/main:1") != "dev_main_1" || sanitize_session_key("") != "default" {
        return Err("sanitize_session_key failed".into());
    }
    if parse_first_live_session("\x1b[32mwork\x1b[0m [Created]\nold (EXITED)\n").as_deref() != Some("work") {
        return Err("parse_first_live_session failed".into());
    }
    let sample = kikko_json::parse(
        r#"[
            {"id":1,"is_plugin":false,"is_focused":true,"title":"editor","pane_command":"nvim","tab_position":0,"tab_name":"code","exited":false,"is_suppressed":false,"is_floating":false},
            {"id":2,"is_plugin":false,"is_focused":false,"title":"repl","pane_command":"janet","tab_position":0,"tab_name":"code","exited":false,"is_suppressed":false,"is_floating":false},
            {"id":9,"is_plugin":false,"is_focused":false,"title":"Zellij Target Pane","pane_command":"zellij-send-keys","tab_position":0,"exited":false,"is_suppressed":false,"is_floating":true}
        ]"#,
    )
    .map_err(|e| e.to_string())?;
    let norm = normalize_panes(&sample, false, false);
    if norm.len() != 2 {
        return Err(format!("expected 2 normalized panes, got {}", norm.len()));
    }
    let def = select_default_target_pane(&norm, None, Some("1")).ok_or("no default target")?;
    if def.pane_id != "terminal_2" {
        return Err(format!("expected sibling terminal_2, got {}", def.pane_id));
    }
    let m = match_pane_by_spec(&norm, "REP", Some("terminal")).ok_or("substring match failed")?;
    if m.pane_id != "terminal_2" {
        return Err("substring match wrong pane".into());
    }
    Ok(())
}
