//! Kikko Static-PIE musl Guest CTAPHID / FIDO2 `/dev/uhid` Proxy (`USB = no`).
//!
//! Registers a virtual 64-byte FIDO Alliance (`0xF1D0`, usage `0x01`) CTAPHID
//! device on `/dev/uhid` using exact packed `<linux/uhid.h>` binary framing and
//! forwards raw 64-byte packets over `AF_VSOCK` (`VMADDR_CID_HOST = 2`) to Host
//! `kikko-fido2-broker`.

use std::ffi::{c_int, c_void};
use std::fs;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::process;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, EINTR, EIO, EWOULDBLOCK, O_CLOEXEC, O_NONBLOCK, O_RDWR, POLLERR, POLLHUP,
    POLLIN, POLLNVAL, POLLOUT, PollFd, SIGINT, SIGTERM, VMADDR_CID_HOST,
};

const CTAPHID_PACKET_LEN: usize = 64;
const CTAPHID_ERROR_CMD: u8 = 0x3F;
const CTAPHID_ERR_OTHER: u8 = 0x7F;
const IDLE_DISCONNECT: Duration = Duration::from_millis(900_000);
const RECONNECT_BACKOFF: Duration = Duration::from_millis(250);

// Exact <linux/uhid.h> packed wire constants (verified sizeof(struct uhid_event) == 4380)
const UHID_EVENT_SIZE: usize = 4380;
const UHID_DESTROY: u32 = 1;
const UHID_CLOSE: u32 = 5;
const UHID_OUTPUT: u32 = 6;
const UHID_GET_REPORT: u32 = 9;
const UHID_GET_REPORT_REPLY: u32 = 10;
const UHID_CREATE2: u32 = 11;
const UHID_INPUT2: u32 = 12;
const UHID_SET_REPORT: u32 = 13;
const UHID_SET_REPORT_REPLY: u32 = 14;
const UHID_OUTPUT_REPORT: u8 = 1;
const BUS_USB: u16 = 3;

/// Standard 34-byte FIDO Alliance 0xF1D0 64-byte CTAPHID Report Descriptor.
const FIDO_REPORT_DESC: [u8; 34] = [
    0x06, 0xD0, 0xF1, // Usage Page (FIDO Alliance 0xF1D0)
    0x09, 0x01,       // Usage (U2F HID Authenticator Device 0x01)
    0xA1, 0x01,       // Collection (Application)
    0x09, 0x20,       //   Usage (Input Report Data)
    0x15, 0x00,       //   Logical Minimum (0)
    0x26, 0xFF, 0x00, //   Logical Maximum (255)
    0x75, 0x08,       //   Report Size (8)
    0x95, 0x40,       //   Report Count (64)
    0x81, 0x02,       //   Input (Data, Var, Abs)
    0x09, 0x21,       //   Usage (Output Report Data)
    0x15, 0x00,       //   Logical Minimum (0)
    0x26, 0xFF, 0x00, //   Logical Maximum (255)
    0x75, 0x08,       //   Report Size (8)
    0x95, 0x40,       //   Report Count (64)
    0x91, 0x02,       //   Output (Data, Var, Abs)
    0xC0,             // End Collection
];

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop_sig(_sig: c_int) {
    STOP.store(true, Ordering::Relaxed);
}

fn write_u16_ne(buf: &mut [u8], off: usize, v: u16) {
    buf[off..off + 2].copy_from_slice(&v.to_ne_bytes());
}

fn write_u32_ne(buf: &mut [u8], off: usize, v: u32) {
    buf[off..off + 4].copy_from_slice(&v.to_ne_bytes());
}

fn read_u16_ne(buf: &[u8], off: usize) -> u16 {
    u16::from_ne_bytes([buf[off], buf[off + 1]])
}

fn read_u32_ne(buf: &[u8], off: usize) -> u32 {
    u32::from_ne_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]])
}

fn write_cstr_field(dst: &mut [u8], s: &[u8]) {
    let n = s.len().min(dst.len().saturating_sub(1));
    dst[..n].copy_from_slice(&s[..n]);
}

/// Encode `UHID_CREATE2` matching packed `struct uhid_event` layout:
///   type@0(4), name@4(128), phys@132(64), uniq@196(64), rd_size@260(2),
///   bus@262(2), vendor@264(4), product@268(4), version@272(4), country@276(4), rd_data@280(4096)
fn build_uhid_create2() -> Box<[u8; UHID_EVENT_SIZE]> {
    let mut ev = Box::new([0u8; UHID_EVENT_SIZE]);
    write_u32_ne(&mut *ev, 0, UHID_CREATE2);
    write_cstr_field(&mut ev[4..132], b"Kikko Mediated FIDO2 Security Key");
    write_cstr_field(&mut ev[132..196], b"kikko-vsock/fido0");
    write_cstr_field(&mut ev[196..260], b"kikko-ctaphid-0");
    write_u16_ne(&mut *ev, 260, FIDO_REPORT_DESC.len() as u16);
    write_u16_ne(&mut *ev, 262, BUS_USB);
    write_u32_ne(&mut *ev, 264, 0x1209);
    write_u32_ne(&mut *ev, 268, 0xF1D0);
    write_u32_ne(&mut *ev, 272, 0x0100);
    write_u32_ne(&mut *ev, 276, 0);
    ev[280..280 + FIDO_REPORT_DESC.len()].copy_from_slice(&FIDO_REPORT_DESC);
    ev
}

/// Encode `UHID_INPUT2`: type@0(4), size@4(2), data@6(4096).
fn build_uhid_input2(pkt64: &[u8; CTAPHID_PACKET_LEN]) -> Box<[u8; UHID_EVENT_SIZE]> {
    let mut ev = Box::new([0u8; UHID_EVENT_SIZE]);
    write_u32_ne(&mut *ev, 0, UHID_INPUT2);
    write_u16_ne(&mut *ev, 4, CTAPHID_PACKET_LEN as u16);
    ev[6..6 + CTAPHID_PACKET_LEN].copy_from_slice(pkt64);
    ev
}

fn build_uhid_get_report_reply(id: u32, err: u16) -> Box<[u8; UHID_EVENT_SIZE]> {
    let mut ev = Box::new([0u8; UHID_EVENT_SIZE]);
    write_u32_ne(&mut *ev, 0, UHID_GET_REPORT_REPLY);
    write_u32_ne(&mut *ev, 4, id);
    write_u16_ne(&mut *ev, 8, err);
    write_u16_ne(&mut *ev, 10, 0);
    ev
}

fn build_uhid_set_report_reply(id: u32, err: u16) -> Box<[u8; UHID_EVENT_SIZE]> {
    let mut ev = Box::new([0u8; UHID_EVENT_SIZE]);
    write_u32_ne(&mut *ev, 0, UHID_SET_REPORT_REPLY);
    write_u32_ne(&mut *ev, 4, id);
    write_u16_ne(&mut *ev, 8, err);
    ev
}

fn build_uhid_destroy() -> Box<[u8; UHID_EVENT_SIZE]> {
    let mut ev = Box::new([0u8; UHID_EVENT_SIZE]);
    write_u32_ne(&mut *ev, 0, UHID_DESTROY);
    ev
}

fn normalize_uhid_output_to_64(raw: &[u8]) -> [u8; CTAPHID_PACKET_LEN] {
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    if raw.len() == 65 && raw[0] == 0x00 {
        out.copy_from_slice(&raw[1..65]);
    } else if raw.len() >= CTAPHID_PACKET_LEN {
        out.copy_from_slice(&raw[..CTAPHID_PACKET_LEN]);
    } else if !raw.is_empty() {
        out[..raw.len()].copy_from_slice(raw);
    }
    out
}

fn build_ctaphid_error_pkt(cid4: &[u8], err_code: u8) -> [u8; CTAPHID_PACKET_LEN] {
    let mut out = [0u8; CTAPHID_PACKET_LEN];
    out[..4].copy_from_slice(&cid4[..4]);
    out[4] = 0x80 | CTAPHID_ERROR_CMD;
    out[5] = 0x00;
    out[6] = 0x01;
    out[7] = err_code;
    out
}

fn parse_cmdline_fido2_port(cmdline: &str) -> u32 {
    let mut result = 0u32;
    for tok in cmdline.split_whitespace() {
        if let Some(val) = tok.strip_prefix("kikko.fido2_port=") {
            if !val.is_empty() && val.bytes().all(|b| b.is_ascii_digit()) {
                if let Ok(v) = val.parse::<u32>() {
                    if v > 0 {
                        result = v;
                    }
                }
            }
        }
    }
    result
}

fn read_proc_cmdline_fido2_port() -> u32 {
    fs::read_to_string("/proc/cmdline")
        .map(|s| parse_cmdline_fido2_port(&s))
        .unwrap_or(0)
}

fn write_full(fd: RawFd, buf: &[u8]) -> bool {
    let mut off = 0usize;
    while off < buf.len() {
        let w = unsafe { sys::write(fd, buf[off..].as_ptr() as *const c_void, buf.len() - off) };
        if w < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                let mut pfd = PollFd { fd, events: POLLOUT, revents: 0 };
                let pr = loop {
                    pfd.revents = 0;
                    let r = unsafe { sys::poll(&mut pfd, 1, 2000) };
                    if r < 0 && sys::last_errno() == EINTR {
                        continue;
                    }
                    break r;
                };
                if pr <= 0 || (pfd.revents & (POLLERR | POLLNVAL)) != 0 {
                    return false;
                }
                continue;
            }
            return false;
        }
        if w == 0 {
            return false;
        }
        off += w as usize;
    }
    true
}

enum ReadPkt {
    Packet([u8; CTAPHID_PACKET_LEN]),
    Again,
    Closed,
}

fn read_exact_64(fd: RawFd) -> ReadPkt {
    let mut buf = [0u8; CTAPHID_PACKET_LEN];
    let mut off = 0usize;
    while off < CTAPHID_PACKET_LEN {
        let r = unsafe { sys::read(fd, buf[off..].as_mut_ptr() as *mut c_void, CTAPHID_PACKET_LEN - off) };
        if r < 0 {
            let err = sys::last_errno();
            if err == EINTR {
                continue;
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                if off == 0 {
                    return ReadPkt::Again;
                }
                let mut pfd = PollFd { fd, events: POLLIN, revents: 0 };
                let pr = loop {
                    pfd.revents = 0;
                    let res = unsafe { sys::poll(&mut pfd, 1, 1000) };
                    if res < 0 && sys::last_errno() == EINTR {
                        continue;
                    }
                    break res;
                };
                if pr <= 0 {
                    return ReadPkt::Closed;
                }
                continue;
            }
            return ReadPkt::Closed;
        }
        if r == 0 {
            return ReadPkt::Closed;
        }
        off += r as usize;
    }
    ReadPkt::Packet(buf)
}

fn run_self_test() -> Result<(), String> {
    let create_ev = build_uhid_create2();
    if read_u32_ne(&*create_ev, 0) != UHID_CREATE2 || read_u16_ne(&*create_ev, 260) != 34 {
        return Err("UHID_CREATE2 header mismatch".into());
    }
    if &create_ev[280..285] != b"\x06\xD0\xF1\x09\x01" {
        return Err("UHID_CREATE2 rd_data mismatch".into());
    }

    if parse_cmdline_fido2_port("console=ttyS0 kikko.fido2_port=7205 ipv6.disable=1") != 7205 {
        return Err("cmdline valid port failed".into());
    }
    if parse_cmdline_fido2_port("foo_kikko.fido2_port=9999 kikko.fido2_port=123x") != 0 {
        return Err("cmdline malformed port accepted".into());
    }
    if parse_cmdline_fido2_port("kikko.fido2_port=7200 kikko.fido2_port=7209\n") != 7209 {
        return Err("cmdline last-wins failed".into());
    }

    let mut raw65 = [0xABu8; 65];
    raw65[0] = 0x00;
    raw65[1] = 0x12;
    let norm64 = normalize_uhid_output_to_64(&raw65);
    if norm64[0] != 0x12 || norm64[63] != 0xAB {
        return Err("normalize_uhid_output_to_64 mismatch".into());
    }

    let cid = [0xDE, 0xAD, 0xBE, 0xEF];
    let err64 = build_ctaphid_error_pkt(&cid, CTAPHID_ERR_OTHER);
    if &err64[..4] != &cid || err64[4] != 0xBF || err64[6] != 0x01 || err64[7] != 0x7F {
        return Err("CTAPHID error packet mismatch".into());
    }

    let in_ev = build_uhid_input2(&err64);
    if read_u32_ne(&*in_ev, 0) != UHID_INPUT2 || read_u16_ne(&*in_ev, 4) != 64 || in_ev[6 + 4] != 0xBF {
        return Err("UHID_INPUT2 mismatch".into());
    }

    println!("kikko-fido2-guest self-test ok");
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 2 && args[1] == "--self-test" {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-fido2-guest: {}", e);
            process::exit(1);
        }
        return;
    }

    let port_str = if args.len() >= 2 {
        Some(args[1].clone())
    } else {
        std::env::var("KIKKO_FIDO2_PORT").ok().filter(|s| !s.is_empty())
    };
    let vsock_port: u32 = if let Some(ps) = port_str {
        match ps.parse::<u32>() {
            Ok(p) if p > 0 && ps.bytes().all(|b| b.is_ascii_digit()) => p,
            _ => {
                eprintln!("kikko-fido2-guest: invalid AF_VSOCK port '{}'", ps);
                process::exit(2);
            }
        }
    } else {
        let p = read_proc_cmdline_fido2_port();
        if p == 0 { 7200 } else { p }
    };

    sys::ignore_sigpipe();
    let _ = sys::install_signal_handler(SIGINT, on_stop_sig, 0);
    let _ = sys::install_signal_handler(SIGTERM, on_stop_sig, 0);

    let uhid_path = std::env::var("KIKKO_UHID_PATH")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/dev/uhid".to_string());

    let uhid_fd = match sys::open_fd(Path::new(&uhid_path), O_RDWR | O_NONBLOCK | O_CLOEXEC, 0) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-fido2-guest: open({}): errno {}", uhid_path, e);
            process::exit(1);
        }
    };

    let create_ev = build_uhid_create2();
    if !write_full(uhid_fd.as_raw_fd(), &*create_ev) {
        eprintln!("kikko-fido2-guest: write(UHID_CREATE2) failed");
        process::exit(1);
    }

    let mut vsock_fd: Option<OwnedFd> = None;
    let mut last_io = Instant::now();
    let mut next_connect = Instant::now();
    let mut uev_buf = Box::new([0u8; UHID_EVENT_SIZE]);

    while !STOP.load(Ordering::Relaxed) {
        let mut pfds = [PollFd { fd: -1, events: 0, revents: 0 }; 2];
        pfds[0] = PollFd { fd: uhid_fd.as_raw_fd(), events: POLLIN, revents: 0 };
        let nfds = if let Some(ref vfd) = vsock_fd {
            pfds[1] = PollFd { fd: vfd.as_raw_fd(), events: POLLIN, revents: 0 };
            2
        } else {
            1
        };

        let r = unsafe { sys::poll(pfds.as_mut_ptr(), nfds, 1000) };
        if r < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }

        let now = Instant::now();
        if vsock_fd.is_some() && now.duration_since(last_io) >= IDLE_DISCONNECT {
            vsock_fd = None;
            pfds[1].revents = 0;
        }
        if r == 0 {
            continue;
        }

        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
            loop {
                uev_buf.fill(0);
                let nr = unsafe {
                    sys::read(uhid_fd.as_raw_fd(), uev_buf.as_mut_ptr() as *mut c_void, UHID_EVENT_SIZE)
                };
                if nr < 0 {
                    let err = sys::last_errno();
                    if err == EINTR {
                        continue;
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        break;
                    }
                    STOP.store(true, Ordering::Relaxed);
                    break;
                }
                if nr == 0 {
                    STOP.store(true, Ordering::Relaxed);
                    break;
                }

                let ev_type = read_u32_ne(&*uev_buf, 0);
                if ev_type == UHID_OUTPUT {
                    // u.output: data@4(4096), size@4100(2), rtype@4102(1)
                    let sz = (read_u16_ne(&*uev_buf, 4100) as usize).min(4096);
                    let rtype = uev_buf[4102];
                    if rtype == UHID_OUTPUT_REPORT {
                        let pkt64 = normalize_uhid_output_to_64(&uev_buf[4..4 + sz]);
                        let now = Instant::now();
                        last_io = now;

                        let had_existing = vsock_fd.is_some();
                        if vsock_fd.is_none() && now >= next_connect {
                            match sys::vsock_connect(VMADDR_CID_HOST, vsock_port, 2000) {
                                Ok(fd) => {
                                    vsock_fd = Some(fd);
                                    pfds[1].revents = 0;
                                }
                                Err(_) => {
                                    next_connect = now + RECONNECT_BACKOFF;
                                }
                            }
                        }
                        let mut sent = vsock_fd
                            .as_ref()
                            .map(|f| write_full(f.as_raw_fd(), &pkt64))
                            .unwrap_or(false);
                        if !sent && had_existing {
                            vsock_fd = None;
                            pfds[1].revents = 0;
                            match sys::vsock_connect(VMADDR_CID_HOST, vsock_port, 2000) {
                                Ok(fd) => {
                                    sent = write_full(fd.as_raw_fd(), &pkt64);
                                    vsock_fd = Some(fd);
                                }
                                Err(_) => {
                                    next_connect = Instant::now() + RECONNECT_BACKOFF;
                                }
                            }
                        }
                        if !sent {
                            vsock_fd = None;
                            pfds[1].revents = 0;
                            if (pkt64[4] & 0x80) != 0 {
                                let err64 = build_ctaphid_error_pkt(&pkt64[..4], CTAPHID_ERR_OTHER);
                                let rep = build_uhid_input2(&err64);
                                let _ = write_full(uhid_fd.as_raw_fd(), &*rep);
                            }
                        }
                    }
                } else if ev_type == UHID_GET_REPORT {
                    let id = read_u32_ne(&*uev_buf, 4);
                    let rep = build_uhid_get_report_reply(id, EIO as u16);
                    let _ = write_full(uhid_fd.as_raw_fd(), &*rep);
                } else if ev_type == UHID_SET_REPORT {
                    let id = read_u32_ne(&*uev_buf, 4);
                    let rep = build_uhid_set_report_reply(id, EIO as u16);
                    let _ = write_full(uhid_fd.as_raw_fd(), &*rep);
                } else if ev_type == UHID_CLOSE {
                    // Keep the AF_VSOCK session alive across brief hidraw close/reopen
                    // sequences (browsers & libfido2 routinely reopen during ceremonies)
                    // so Host CidState remains intact; IDLE_DISCONNECT handles idle cleanup.
                }
            }
        }

        if nfds == 2 && vsock_fd.is_some() && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
            loop {
                let raw = vsock_fd.as_ref().unwrap().as_raw_fd();
                match read_exact_64(raw) {
                    ReadPkt::Packet(rx64) => {
                        last_io = Instant::now();
                        let in_ev = build_uhid_input2(&rx64);
                        let _ = write_full(uhid_fd.as_raw_fd(), &*in_ev);
                    }
                    ReadPkt::Again => break,
                    ReadPkt::Closed => {
                        vsock_fd = None;
                        break;
                    }
                }
            }
        }
    }

    drop(vsock_fd);
    let destroy_ev = build_uhid_destroy();
    let _ = write_full(uhid_fd.as_raw_fd(), &*destroy_ev);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test_passes() {
        run_self_test().expect("fido2-guest self-test");
    }
}
