//! Pure `NETLINK_NETFILTER` `nf_tables` set codec and kernel socket transport.
//!
//! Directly manages `@ssh_allowed_ports`, `@app_tcp_allowed_ports`, and `@app_udp_allowed_ports`
//! in `table inet filter` without spawning `nft(8)` or Bash.

use std::collections::BTreeSet;
use std::ffi::{c_int, c_void};
use std::io;
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

use kikko_sys::{
    self as sys, AF_NETLINK, EAGAIN, EINTR, EWOULDBLOCK, F_SETFD, FD_CLOEXEC, IoVec, MSG_DONTWAIT,
    MSG_TRUNC, MsgHdr, NETLINK_NETFILTER, POLLIN, PollFd, SOCK_CLOEXEC, SOCK_RAW, SockaddrNl,
};

pub const NLMSG_NOOP: u16 = 1;
pub const NLMSG_ERROR: u16 = 2;
pub const NLMSG_DONE: u16 = 3;

pub const NLM_F_REQUEST: u16 = 0x0001;
pub const NLM_F_MULTI: u16 = 0x0002;
pub const NLM_F_ACK: u16 = 0x0004;
pub const NLM_F_DUMP: u16 = 0x0300;
pub const NLM_F_CREATE: u16 = 0x0400;

pub const NLA_F_NESTED: u16 = 0x8000;
pub const NLA_TYPE_MASK: u16 = 0x3FFF;

pub const AF_UNSPEC: u8 = 0;
pub const NFPROTO_INET: u8 = 1;
pub const NFNL_SUBSYS_NFTABLES: u16 = 10;
pub const NFNL_MSG_BATCH_BEGIN: u16 = 16;
pub const NFNL_MSG_BATCH_END: u16 = 17;

pub const NFT_MSG_NEWSETELEM: u16 = 0x0a0c;
pub const NFT_MSG_GETSETELEM: u16 = 0x0a0d;
pub const NFT_MSG_DELSETELEM: u16 = 0x0a0e;
pub const NFT_MSG_DESTROYSETELEM: u16 = 0x0a1e;

pub const NFTA_LIST_ELEM: u16 = 1;
pub const NFTA_SET_ELEM_LIST_TABLE: u16 = 1;
pub const NFTA_SET_ELEM_LIST_SET: u16 = 2;
pub const NFTA_SET_ELEM_LIST_ELEMENTS: u16 = 3;
pub const NFTA_SET_ELEM_KEY: u16 = 1;
pub const NFTA_SET_ELEM_FLAGS: u16 = 3;
pub const NFTA_SET_ELEM_TIMEOUT: u16 = 4;
pub const NFTA_SET_ELEM_EXPIRATION: u16 = 5;
pub const NFT_SET_ELEM_INTERVAL_END: u8 = 1;
pub const NFTA_DATA_VALUE: u16 = 1;

use crate::config::MAX_DURATION_MS;

pub fn errno_string(code: i32) -> String {
    let abs = if code == i32::MIN { 0 } else { code.abs() };
    if (1..=4095).contains(&abs) {
        io::Error::from_raw_os_error(abs).to_string()
    } else {
        "unknown kernel Netlink error".into()
    }
}

fn nl_align4(n: usize) -> usize {
    (n + 3) & !3
}

fn valid_ident(s: &str) -> bool {
    !s.is_empty() && s.len() < 256 && !s.as_bytes().contains(&0)
}

fn push_nla(out: &mut Vec<u8>, nla_type: u16, payload: &[u8]) {
    assert!(payload.len() <= (u16::MAX as usize) - 4, "nlattr payload exceeds u16 limit");
    let nla_len = (4 + payload.len()) as u16;
    out.extend_from_slice(&nla_len.to_ne_bytes());
    out.extend_from_slice(&nla_type.to_ne_bytes());
    out.extend_from_slice(payload);
    let pad = nl_align4(payload.len()) - payload.len();
    for _ in 0..pad {
        out.push(0);
    }
}

fn push_nla_str(out: &mut Vec<u8>, nla_type: u16, s: &str) {
    let mut b = Vec::with_capacity(s.len() + 1);
    b.extend_from_slice(s.as_bytes());
    b.push(0);
    push_nla(out, nla_type, &b);
}

fn push_nlmsg(out: &mut Vec<u8>, msg_type: u16, flags: u16, seq: u32, body: &[u8]) {
    let total = (16 + body.len()) as u32;
    out.extend_from_slice(&total.to_ne_bytes());
    out.extend_from_slice(&msg_type.to_ne_bytes());
    out.extend_from_slice(&flags.to_ne_bytes());
    out.extend_from_slice(&seq.to_ne_bytes());
    out.extend_from_slice(&0u32.to_ne_bytes()); // nlmsg_pid = 0
    out.extend_from_slice(body);
    let pad = nl_align4(body.len()) - body.len();
    for _ in 0..pad {
        out.push(0);
    }
}

fn build_nfgen_body(family: u8, res_id: u16, attrs: &[u8]) -> Vec<u8> {
    let mut body = Vec::with_capacity(4 + attrs.len());
    body.push(family);
    body.push(0); // NFNETLINK_V0
    body.extend_from_slice(&res_id.to_be_bytes());
    body.extend_from_slice(attrs);
    body
}

fn build_port_elem_nla(port: u16, ttl_ms: Option<u64>) -> Vec<u8> {
    let mut data_val = Vec::new();
    push_nla(&mut data_val, NFTA_DATA_VALUE, &port.to_be_bytes());
    let mut elem = Vec::new();
    push_nla(&mut elem, NFTA_SET_ELEM_KEY | NLA_F_NESTED, &data_val);
    if let Some(ms) = ttl_ms {
        push_nla(
            &mut elem,
            NFTA_SET_ELEM_TIMEOUT,
            &ms.to_be_bytes(),
        );
    }
    let mut list_elem = Vec::new();
    push_nla(&mut list_elem, NFTA_LIST_ELEM | NLA_F_NESTED, &elem);
    list_elem
}

pub fn nft_encode_getsetelem(table: &str, set: &str, seq: u32, family: u8) -> Result<Vec<u8>, String> {
    if !valid_ident(table) || !valid_ident(set) {
        return Err("invalid nft table/set identifier".into());
    }
    let mut attrs = Vec::new();
    push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_TABLE, table);
    push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_SET, set);
    let body = build_nfgen_body(family, 0, &attrs);
    let mut msg = Vec::new();
    push_nlmsg(&mut msg, NFT_MSG_GETSETELEM, NLM_F_REQUEST | NLM_F_DUMP, seq, &body);
    Ok(msg)
}

pub fn nft_encode_set_batch(
    table: &str,
    set: &str,
    do_flush: bool,
    do_add: bool,
    port: u16,
    ttl_ms: Option<u64>,
    family: u8,
) -> Result<Vec<u8>, String> {
    if !valid_ident(table) || !valid_ident(set) {
        return Err("invalid nft table/set identifier".into());
    }
    if do_add && port == 0 {
        return Err("port must be 1..=65535".into());
    }
    if let Some(ms) = ttl_ms {
        if !(1..=MAX_DURATION_MS).contains(&ms) {
            return Err("ttl_ms out of range".into());
        }
    }
    let mut out = Vec::new();
    let mut seq = 1u32;

    let begin_body = build_nfgen_body(AF_UNSPEC, NFNL_SUBSYS_NFTABLES, &[]);
    push_nlmsg(&mut out, NFNL_MSG_BATCH_BEGIN, NLM_F_REQUEST, seq, &begin_body);
    seq += 1;

    if do_flush {
        let mut attrs = Vec::new();
        push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_TABLE, table);
        push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_SET, set);
        let body = build_nfgen_body(family, 0, &attrs);
        let fl = if do_add { NLM_F_REQUEST } else { NLM_F_REQUEST | NLM_F_ACK };
        push_nlmsg(&mut out, NFT_MSG_DELSETELEM, fl, seq, &body);
        seq += 1;
    }

    if do_add {
        let mut attrs = Vec::new();
        push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_TABLE, table);
        push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_SET, set);
        let elems = build_port_elem_nla(port, ttl_ms);
        push_nla(&mut attrs, NFTA_SET_ELEM_LIST_ELEMENTS | NLA_F_NESTED, &elems);
        let body = build_nfgen_body(family, 0, &attrs);
        push_nlmsg(
            &mut out,
            NFT_MSG_NEWSETELEM,
            NLM_F_REQUEST | NLM_F_CREATE | NLM_F_ACK,
            seq,
            &body,
        );
        seq += 1;
    }

    let end_body = build_nfgen_body(AF_UNSPEC, NFNL_SUBSYS_NFTABLES, &[]);
    push_nlmsg(&mut out, NFNL_MSG_BATCH_END, NLM_F_REQUEST, seq, &end_body);
    Ok(out)
}

#[derive(Clone, Debug)]
pub enum NftBatchOp {
    Flush { set: String },
    Del { set: String, ports: Vec<u16> },
    Add { set: String, ports: Vec<u16>, ttl_ms: Option<u64> },
}

pub fn nft_encode_elems_batch(table: &str, ops: &[NftBatchOp], family: u8) -> Result<Vec<u8>, String> {
    if !valid_ident(table) || ops.is_empty() {
        return Err("invalid nft batch parameters".into());
    }
    let mut out = Vec::new();
    let mut seq = 1u32;
    let begin_body = build_nfgen_body(AF_UNSPEC, NFNL_SUBSYS_NFTABLES, &[]);
    push_nlmsg(&mut out, NFNL_MSG_BATCH_BEGIN, NLM_F_REQUEST, seq, &begin_body);
    seq += 1;

    for op in ops {
        match op {
            NftBatchOp::Flush { set } => {
                if !valid_ident(set) {
                    return Err("invalid set name".into());
                }
                let mut attrs = Vec::new();
                push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_TABLE, table);
                push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_SET, set);
                let body = build_nfgen_body(family, 0, &attrs);
                push_nlmsg(&mut out, NFT_MSG_DELSETELEM, NLM_F_REQUEST | NLM_F_ACK, seq, &body);
                seq += 1;
            }
            NftBatchOp::Del { set, ports } => {
                if !valid_ident(set) || ports.is_empty() || ports.contains(&0) {
                    return Err("invalid del op".into());
                }
                let mut elems = Vec::new();
                for &p in ports {
                    elems.extend_from_slice(&build_port_elem_nla(p, None));
                }
                let mut attrs = Vec::new();
                push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_TABLE, table);
                push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_SET, set);
                push_nla(&mut attrs, NFTA_SET_ELEM_LIST_ELEMENTS | NLA_F_NESTED, &elems);
                let body = build_nfgen_body(family, 0, &attrs);
                push_nlmsg(&mut out, NFT_MSG_DESTROYSETELEM, NLM_F_REQUEST | NLM_F_ACK, seq, &body);
                seq += 1;
            }
            NftBatchOp::Add { set, ports, ttl_ms } => {
                if !valid_ident(set) || ports.is_empty() || ports.contains(&0) {
                    return Err("invalid add op".into());
                }
                if let Some(ms) = ttl_ms {
                    if !(1..=MAX_DURATION_MS).contains(ms) {
                        return Err("ttl_ms out of range".into());
                    }
                }
                let mut elems = Vec::new();
                for &p in ports {
                    elems.extend_from_slice(&build_port_elem_nla(p, *ttl_ms));
                }
                let mut attrs = Vec::new();
                push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_TABLE, table);
                push_nla_str(&mut attrs, NFTA_SET_ELEM_LIST_SET, set);
                push_nla(&mut attrs, NFTA_SET_ELEM_LIST_ELEMENTS | NLA_F_NESTED, &elems);
                let body = build_nfgen_body(family, 0, &attrs);
                push_nlmsg(
                    &mut out,
                    NFT_MSG_NEWSETELEM,
                    NLM_F_REQUEST | NLM_F_CREATE | NLM_F_ACK,
                    seq,
                    &body,
                );
                seq += 1;
            }
        }
    }

    let end_body = build_nfgen_body(AF_UNSPEC, NFNL_SUBSYS_NFTABLES, &[]);
    push_nlmsg(&mut out, NFNL_MSG_BATCH_END, NLM_F_REQUEST, seq, &end_body);
    Ok(out)
}

pub fn frame_has_terminal_nlmsg(frame: &[u8]) -> bool {
    if frame.len() < 16 {
        return true;
    }
    let mut off = 0usize;
    while off + 16 <= frame.len() {
        let len = u32::from_ne_bytes(frame[off..off + 4].try_into().unwrap()) as usize;
        let mtype = u16::from_ne_bytes(frame[off + 4..off + 6].try_into().unwrap());
        let flags = u16::from_ne_bytes(frame[off + 6..off + 8].try_into().unwrap());
        if len < 16 || off + len > frame.len() {
            return true;
        }
        if mtype == NLMSG_ERROR || mtype == NLMSG_DONE || (flags & NLM_F_MULTI) == 0 {
            return true;
        }
        let step = nl_align4(len);
        if step == 0 {
            return true;
        }
        off += step;
    }
    false
}

fn collect_expected_ack_seqs(tx: &[u8]) -> BTreeSet<u32> {
    let mut seqs = BTreeSet::new();
    let mut off = 0usize;
    while off + 16 <= tx.len() {
        let len = u32::from_ne_bytes(tx[off..off + 4].try_into().unwrap()) as usize;
        let flags = u16::from_ne_bytes(tx[off + 6..off + 8].try_into().unwrap());
        let seq = u32::from_ne_bytes(tx[off + 8..off + 12].try_into().unwrap());
        if len < 16 || off + len > tx.len() {
            break;
        }
        if (flags & NLM_F_ACK) != 0 {
            seqs.insert(seq);
        }
        let step = nl_align4(len);
        if step == 0 || off + step > tx.len() {
            break;
        }
        off += step;
    }
    seqs
}

fn frame_update_ack_state(frame: &[u8], pending_acks: &mut BTreeSet<u32>) -> bool {
    if frame.len() < 16 {
        return true;
    }
    let mut saw_done = false;
    let mut saw_err_code = false;
    let mut off = 0usize;
    while off + 16 <= frame.len() {
        let len = u32::from_ne_bytes(frame[off..off + 4].try_into().unwrap()) as usize;
        let mtype = u16::from_ne_bytes(frame[off + 4..off + 6].try_into().unwrap());
        let flags = u16::from_ne_bytes(frame[off + 6..off + 8].try_into().unwrap());
        let seq = u32::from_ne_bytes(frame[off + 8..off + 12].try_into().unwrap());
        if len < 16 || off + len > frame.len() {
            return true;
        }
        if mtype == NLMSG_ERROR {
            pending_acks.remove(&seq);
            if len >= 20 {
                let code = i32::from_ne_bytes(frame[off + 16..off + 20].try_into().unwrap());
                if code != 0 {
                    saw_err_code = true;
                }
            }
        } else if mtype == NLMSG_DONE || (flags & NLM_F_MULTI) == 0 {
            saw_done = true;
        }
        let step = nl_align4(len);
        if step == 0 {
            return true;
        }
        off += step;
    }
    saw_err_code || (pending_acks.is_empty() && (saw_done || frame_has_terminal_nlmsg(frame)))
}

pub fn netlink_netfilter_txrx(tx: &[u8]) -> Result<(u32, Vec<Vec<u8>>), String> {
    if tx.len() < 16 || tx.len() > 16384 {
        return Err("netlink message length out of bounds (16..=16384)".into());
    }
    let mut pending_acks = collect_expected_ack_seqs(tx);
    let raw_fd = unsafe { sys::socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_NETFILTER) };
    let fd = if raw_fd >= 0 {
        unsafe { OwnedFd::from_raw_fd(raw_fd) }
    } else {
        let r2 = unsafe { sys::socket(AF_NETLINK, SOCK_RAW, NETLINK_NETFILTER) };
        if r2 < 0 {
            return Err(format!("socket(NETLINK_NETFILTER): {}", errno_string(sys::last_errno())));
        }
        let owned = unsafe { OwnedFd::from_raw_fd(r2) };
        let _ = unsafe { sys::fcntl(owned.as_raw_fd(), F_SETFD, FD_CLOEXEC as u64) };
        owned
    };

    let mut local_nl = SockaddrNl {
        nl_family: AF_NETLINK as u16,
        nl_pad: 0,
        nl_pid: 0,
        nl_groups: 0,
    };
    if unsafe {
        sys::bind(
            fd.as_raw_fd(),
            &local_nl as *const SockaddrNl as *const c_void,
            size_of::<SockaddrNl>() as u32,
        )
    } < 0
    {
        return Err(format!("bind(AF_NETLINK): {}", errno_string(sys::last_errno())));
    }
    let mut nlen = size_of::<SockaddrNl>() as u32;
    if unsafe {
        sys::getsockname(
            fd.as_raw_fd(),
            &mut local_nl as *mut SockaddrNl as *mut c_void,
            &mut nlen,
        )
    } < 0
    {
        return Err(format!("getsockname(AF_NETLINK): {}", errno_string(sys::last_errno())));
    }
    let portid = local_nl.nl_pid;

    let kernel_nl = SockaddrNl {
        nl_family: AF_NETLINK as u16,
        nl_pad: 0,
        nl_pid: 0,
        nl_groups: 0,
    };
    let sent = loop {
        let r = unsafe {
            sys::sendto(
                fd.as_raw_fd(),
                tx.as_ptr() as *const c_void,
                tx.len(),
                0,
                &kernel_nl as *const SockaddrNl as *const c_void,
                size_of::<SockaddrNl>() as u32,
            )
        };
        if r < 0 && sys::last_errno() == EINTR {
            continue;
        }
        break r;
    };
    if sent < 0 || sent as usize != tx.len() {
        return Err(format!("sendto(AF_NETLINK): {}", errno_string(sys::last_errno())));
    }

    let mut frames: Vec<Vec<u8>> = Vec::new();
    let mut aligned_buf = vec![0u64; 4096]; // 32 KiB 8-byte aligned
    let mut draining = false;

    for _ in 0..256 {
        if !draining {
            let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLIN, revents: 0 };
            let pr = loop {
                pfd.revents = 0;
                let r = unsafe { sys::poll(&mut pfd, 1, 3000) };
                if r < 0 && sys::last_errno() == EINTR {
                    continue;
                }
                break r;
            };
            if pr <= 0 {
                return Err("timed out waiting for kernel Netlink reply".into());
            }
        }

        let mut peer: SockaddrNl = unsafe { zeroed() };
        let mut iov = IoVec {
            iov_base: aligned_buf.as_mut_ptr() as *mut c_void,
            iov_len: aligned_buf.len() * size_of::<u64>(),
        };
        let mut msg: MsgHdr = unsafe { zeroed() };
        msg.msg_name = &mut peer as *mut SockaddrNl as *mut c_void;
        msg.msg_namelen = size_of::<SockaddrNl>() as u32;
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;

        let rflags = if draining { MSG_DONTWAIT } else { 0 };
        let nr = loop {
            let r = unsafe { sys::recvmsg(fd.as_raw_fd(), &mut msg, rflags) };
            if r < 0 && sys::last_errno() == EINTR {
                continue;
            }
            break r;
        };
        if nr < 0 {
            let err = sys::last_errno();
            if draining && (err == EAGAIN || err == EWOULDBLOCK) {
                return Ok((portid, frames));
            }
            return Err(format!("recvmsg(AF_NETLINK): {}", errno_string(err)));
        }
        if nr == 0 {
            if draining {
                return Ok((portid, frames));
            }
            return Err("unexpected EOF on AF_NETLINK socket".into());
        }
        if (msg.msg_flags & MSG_TRUNC) != 0 {
            return Err("Netlink datagram truncated (MSG_TRUNC)".into());
        }
        if (msg.msg_namelen as usize) < size_of::<SockaddrNl>()
            || peer.nl_family != AF_NETLINK as u16
            || peer.nl_pid != 0
        {
            return Err("refusing non-kernel Netlink datagram".into());
        }
        let byte_slice = unsafe {
            std::slice::from_raw_parts(aligned_buf.as_ptr() as *const u8, nr as usize)
        };
        let frame = byte_slice.to_vec();
        let term = frame_update_ack_state(&frame, &mut pending_acks);
        frames.push(frame);
        if term {
            draining = true;
        }
    }
    Err("Netlink reply exceeded maximum 256 frames (refusing incomplete batch/dump)".into())
}

const NLM_F_DUMP_INTR: u16 = 0x10;

#[derive(Debug)]
struct ParsedNlMsg<'a> {
    mtype: u16,
    flags: u16,
    seq: u32,
    body: &'a [u8],
}

fn parse_nlmsg_frames<'a>(frames: &'a [Vec<u8>], portid: u32) -> Result<Vec<ParsedNlMsg<'a>>, String> {
    let mut out = Vec::new();
    for frame in frames {
        let mut off = 0usize;
        while off < frame.len() {
            if off + 16 > frame.len() {
                return Err("truncated nlmsghdr".into());
            }
            let len = u32::from_ne_bytes(frame[off..off + 4].try_into().unwrap()) as usize;
            let mtype = u16::from_ne_bytes(frame[off + 4..off + 6].try_into().unwrap());
            let flags = u16::from_ne_bytes(frame[off + 6..off + 8].try_into().unwrap());
            let seq = u32::from_ne_bytes(frame[off + 8..off + 12].try_into().unwrap());
            let pid = u32::from_ne_bytes(frame[off + 12..off + 16].try_into().unwrap());
            if len < 16 || off + len > frame.len() {
                return Err("malformed nlmsg_len".into());
            }
            if portid > 0 && pid > 0 && pid != portid {
                return Err("nlmsg_pid mismatch".into());
            }
            out.push(ParsedNlMsg {
                mtype,
                flags,
                seq,
                body: &frame[off + 16..off + len],
            });
            let step = nl_align4(len);
            let rem = frame.len() - off;
            if step == 0 || (step > rem && len != rem) {
                return Err("unaligned trailing bytes after nlmsg".into());
            }
            off += step.min(rem);
        }
    }
    Ok(out)
}

fn iter_nlas<'a>(mut buf: &'a [u8]) -> Result<Vec<(u16, &'a [u8])>, String> {
    let mut out = Vec::new();
    while !buf.is_empty() {
        if buf.len() < 4 {
            return Err("truncated nlattr".into());
        }
        let nlen = u16::from_ne_bytes(buf[0..2].try_into().unwrap()) as usize;
        let ntype = u16::from_ne_bytes(buf[2..4].try_into().unwrap()) & NLA_TYPE_MASK;
        if nlen < 4 || nlen > buf.len() {
            return Err("malformed nla_len".into());
        }
        out.push((ntype, &buf[4..nlen]));
        let step = nl_align4(nlen);
        if step > buf.len() {
            if nlen == buf.len() {
                break;
            }
            return Err("unaligned trailing bytes after nlattr".into());
        }
        buf = &buf[step..];
    }
    Ok(out)
}

pub fn nft_decode_batch_reply(frames: &[Vec<u8>], portid: u32) -> Result<(), (c_int, String)> {
    let msgs = parse_nlmsg_frames(frames, portid).map_err(|e| (sys::EINVAL, e))?;
    let mut saw_ack = false;
    for m in msgs {
        if m.mtype == NLMSG_ERROR {
            if m.body.len() < 20 {
                return Err((sys::EPROTO, "truncated NLMSG_ERROR".into()));
            }
            let code = i32::from_ne_bytes(m.body[0..4].try_into().unwrap());
            if code == 0 {
                saw_ack = true;
            } else {
                let err_abs = if code == i32::MIN { sys::EPROTO } else { code.abs() };
                return Err((err_abs, errno_string(code)));
            }
        }
    }
    if saw_ack {
        Ok(())
    } else {
        Err((sys::EPROTO, "missing Netlink ACK in batch reply".into()))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NftSetElem {
    pub port: u16,
    pub timeout_ms: Option<u64>,
    pub expires_ms: Option<u64>,
}

pub fn nft_decode_set_dump_all(
    frames: &[Vec<u8>],
    portid: u32,
    expect_seq: u32,
) -> Result<Vec<NftSetElem>, String> {
    let msgs = parse_nlmsg_frames(frames, portid)?;
    let mut elems = Vec::new();
    let mut saw_done = false;
    for m in msgs {
        if (m.flags & NLM_F_DUMP_INTR) != 0 {
            return Err("Netlink dump interrupted (NLM_F_DUMP_INTR)".into());
        }
        if m.mtype == NLMSG_NOOP {
            continue;
        }
        if m.mtype == NLMSG_ERROR {
            if m.body.len() >= 4 {
                let code = i32::from_ne_bytes(m.body[0..4].try_into().unwrap());
                return Err(format!("Netlink dump error: {}", errno_string(code)));
            }
            return Err("Netlink dump error".into());
        }
        if m.seq != expect_seq {
            return Err("Netlink dump seq mismatch".into());
        }
        if m.mtype == NLMSG_DONE {
            if m.body.len() >= 4 {
                let code = i32::from_ne_bytes(m.body[0..4].try_into().unwrap());
                if code < 0 {
                    return Err(format!("Netlink DONE error: {}", errno_string(code)));
                }
            }
            saw_done = true;
            continue;
        }
        if m.mtype == NFT_MSG_NEWSETELEM || m.mtype == NFT_MSG_GETSETELEM {
            if m.body.len() < 4 {
                return Err("truncated nfgenmsg in set dump".into());
            }
            for (t, v) in iter_nlas(&m.body[4..])? {
                if t == NFTA_SET_ELEM_LIST_ELEMENTS {
                    for (lt, lv) in iter_nlas(v)? {
                        if lt != NFTA_LIST_ELEM {
                            continue;
                        }
                        let mut port: Option<u16> = None;
                        let mut interval_end = false;
                        let mut timeout_ms: Option<u64> = None;
                        let mut expires_ms: Option<u64> = None;
                        for (et, ev) in iter_nlas(lv)? {
                            match et {
                                NFTA_SET_ELEM_KEY => {
                                    for (dt, dv) in iter_nlas(ev)? {
                                        if dt == NFTA_DATA_VALUE {
                                            if dv.len() != 2 {
                                                return Err("malformed NFTA_DATA_VALUE length".into());
                                            }
                                            port = Some(u16::from_be_bytes([dv[0], dv[1]]));
                                        }
                                    }
                                }
                                NFTA_SET_ELEM_FLAGS => {
                                    if ev.len() != 4 {
                                        return Err("malformed NFTA_SET_ELEM_FLAGS length".into());
                                    }
                                    if (ev[3] & NFT_SET_ELEM_INTERVAL_END) != 0 {
                                        interval_end = true;
                                    }
                                }
                                NFTA_SET_ELEM_TIMEOUT => {
                                    if ev.len() != 8 {
                                        return Err("malformed NFTA_SET_ELEM_TIMEOUT length".into());
                                    }
                                    timeout_ms = Some(u64::from_be_bytes(ev.try_into().unwrap()));
                                }
                                NFTA_SET_ELEM_EXPIRATION => {
                                    if ev.len() != 8 {
                                        return Err("malformed NFTA_SET_ELEM_EXPIRATION length".into());
                                    }
                                    expires_ms = Some(u64::from_be_bytes(ev.try_into().unwrap()));
                                }
                                _ => {}
                            }
                        }
                        if !interval_end {
                            if let Some(p) = port {
                                if p > 0 {
                                    elems.push(NftSetElem { port: p, timeout_ms, expires_ms });
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if !saw_done {
        return Err("Netlink dump incomplete (missing NLMSG_DONE)".into());
    }
    Ok(elems)
}

pub fn nft_netlink_dump_set(set: &str, family: u8) -> Result<Vec<NftSetElem>, String> {
    let mut last_err = String::new();
    for attempt in 0u32..5 {
        let seq = 42u32.wrapping_add(attempt);
        let tx = nft_encode_getsetelem("filter", set, seq, family)?;
        let (portid, frames) = netlink_netfilter_txrx(&tx)?;
        match nft_decode_set_dump_all(&frames, portid, seq) {
            Ok(elems) => return Ok(elems),
            Err(e) if e.contains("NLM_F_DUMP_INTR") => {
                last_err = e;
                continue;
            }
            Err(e) => return Err(e),
        }
    }
    Err(last_err)
}

pub fn nft_netlink_open_ssh(port: u16, ttl_ms: Option<u64>, replace_flush: bool, family: u8) -> Result<(), String> {
    let tx = nft_encode_set_batch("filter", "ssh_allowed_ports", replace_flush, true, port, ttl_ms, family)?;
    let (portid, frames) = netlink_netfilter_txrx(&tx)?;
    nft_decode_batch_reply(&frames, portid).map_err(|(_, e)| e)
}

pub fn nft_netlink_flush_ssh(family: u8) -> Result<(), String> {
    let tx = nft_encode_set_batch("filter", "ssh_allowed_ports", true, false, 0, None, family)?;
    let (portid, frames) = netlink_netfilter_txrx(&tx)?;
    nft_decode_batch_reply(&frames, portid).map_err(|(_, e)| e)
}

pub fn nft_netlink_apply_ops(ops: &[NftBatchOp], family: u8) -> Result<(), String> {
    if ops.is_empty() {
        return Ok(());
    }
    let tx = nft_encode_elems_batch("filter", ops, family)?;
    let (portid, frames) = netlink_netfilter_txrx(&tx)?;
    nft_decode_batch_reply(&frames, portid).map_err(|(_, e)| e)
}

pub fn run_netlink_self_test() -> Result<(), String> {
    let get = nft_encode_getsetelem("filter", "ssh_allowed_ports", 42, NFPROTO_INET)?;
    if get.len() != 56 {
        return Err(format!("expected GETSETELEM 56 bytes, got {}", get.len()));
    }
    let open_ttl = nft_encode_set_batch("filter", "ssh_allowed_ports", true, true, 22, Some(60_000), NFPROTO_INET)?;
    if open_ttl.len() != 184 {
        return Err(format!("expected open+flush+ttl batch 184 bytes, got {}", open_ttl.len()));
    }
    let flush_only = nft_encode_set_batch("filter", "ssh_allowed_ports", true, false, 0, None, NFPROTO_INET)?;
    if flush_only.len() != 96 {
        return Err(format!("expected flush-only batch 96 bytes, got {}", flush_only.len()));
    }
    if netlink_netfilter_txrx(&[0u8; 8]).is_ok() {
        return Err("short netlink tx must fail".into());
    }
    if !frame_has_terminal_nlmsg(&[0u8; 4]) {
        return Err("short frame must be terminal".into());
    }
    let _ = errno_string(sys::EPERM);
    let _ = errno_string(i32::MIN);
    Ok(())
}
