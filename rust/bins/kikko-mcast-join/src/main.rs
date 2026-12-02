//! Kikko Zero-Privilege IPv4 Multicast Group Membership Sidecar (`kikko-mcast-join`).
//!
//! Maintains kernel IGMPv2/v3 group membership (`IP_ADD_MEMBERSHIP`, e.g. LocalSend
//! `224.0.0.167`) across active multicast-capable Host IPv4 interfaces on behalf of
//! unprivileged `passt` Guest VMs, dropping memberships on vanished interfaces
//! before joining new ones so transient VPN/USB NICs never exhaust `igmp_max_memberships`.

use std::ffi::{c_int, c_void};
use std::mem::{size_of, zeroed};
use std::net::Ipv4Addr;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::process;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};

use kikko_sys::{
    self as sys, AF_INET, EADDRINUSE, ENOBUFS, IFF_LOOPBACK, IFF_MULTICAST, IFF_UP, INADDR_ANY,
    INADDR_LOOPBACK, IPPROTO_IP, IPPROTO_UDP, IP_ADD_MEMBERSHIP, IP_DROP_MEMBERSHIP,
    IP_MULTICAST_IF, IP_MULTICAST_LOOP, InAddr, IpMreq, IpMreqn, MSG_DONTWAIT, POLLIN, PollFd,
    SIGHUP, SIGINT, SIGTERM, SOCK_CLOEXEC, SOCK_DGRAM, SOL_SOCKET, SO_RCVBUF, SockaddrIn,
};

const MAX_TRACKED_IFS: usize = 64;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_stop_signal(_sig: c_int) {
    STOP.store(true, Ordering::Relaxed);
}

fn parse_ipv4_mcast(s: &str) -> Option<InAddr> {
    let ip: Ipv4Addr = s.parse().ok()?;
    let host_order = u32::from(ip);
    if (host_order & 0xF000_0000) != 0xE000_0000 {
        return None;
    }
    Some(InAddr { s_addr: host_order.to_be() })
}

fn join_on_ifindex(fd: RawFd, group: InAddr, ifindex: c_int, warned_enobufs: &mut bool) -> bool {
    let mreq = IpMreqn {
        imr_multiaddr: group,
        imr_address: InAddr { s_addr: INADDR_ANY.to_be() },
        imr_ifindex: ifindex,
    };
    let rc = unsafe {
        sys::setsockopt(
            fd,
            IPPROTO_IP,
            IP_ADD_MEMBERSHIP,
            &mreq as *const IpMreqn as *const c_void,
            size_of::<IpMreqn>() as u32,
        )
    };
    if rc == 0 {
        return true;
    }
    let err = sys::last_errno();
    if err == EADDRINUSE {
        return true;
    }
    if err == ENOBUFS && !*warned_enobufs {
        eprintln!(
            "kikko-mcast-join: IP_ADD_MEMBERSHIP hit ENOBUFS on ifindex {} (raise net.ipv4.igmp_max_memberships)",
            ifindex
        );
        *warned_enobufs = true;
    }
    false
}

fn drop_on_ifindex(fd: RawFd, group: InAddr, ifindex: c_int) {
    let mreq = IpMreqn {
        imr_multiaddr: group,
        imr_address: InAddr { s_addr: INADDR_ANY.to_be() },
        imr_ifindex: ifindex,
    };
    let _ = unsafe {
        sys::setsockopt(
            fd,
            IPPROTO_IP,
            IP_DROP_MEMBERSHIP,
            &mreq as *const IpMreqn as *const c_void,
            size_of::<IpMreqn>() as u32,
        )
    };
}

fn refresh_all_interfaces(
    fd: RawFd,
    group: InAddr,
    joined_ifs: &mut Vec<c_int>,
    warned_enobufs: &mut bool,
) -> usize {
    let mut joined = 0usize;
    let ifaces = sys::list_net_interfaces();
    if !ifaces.is_empty() {
        let mut active_ifs = Vec::with_capacity(ifaces.len().min(MAX_TRACKED_IFS));
        for (idx, name) in ifaces {
            if let Ok(flags) = sys::get_if_flags(fd, &name) {
                if (flags & IFF_UP) == 0 {
                    continue;
                }
                if (flags & IFF_LOOPBACK) != 0 {
                    continue;
                }
                if (flags & IFF_MULTICAST) == 0 {
                    continue;
                }
                if active_ifs.len() < MAX_TRACKED_IFS {
                    active_ifs.push(idx as c_int);
                }
            }
        }
        // Drop memberships for vanished/down NICs BEFORE joining new ones
        for &old_idx in joined_ifs.iter() {
            if !active_ifs.contains(&old_idx) {
                drop_on_ifindex(fd, group, old_idx);
            }
        }
        let mut succeeded_ifs = Vec::with_capacity(active_ifs.len());
        for &idx in &active_ifs {
            if join_on_ifindex(fd, group, idx, warned_enobufs) {
                succeeded_ifs.push(idx);
                joined += 1;
            }
        }
        *joined_ifs = succeeded_ifs;
    }
    joined
}

fn run_self_test() -> Result<(), String> {
    let grp = parse_ipv4_mcast("224.0.0.167").ok_or("224.0.0.167 rejected")?;
    if parse_ipv4_mcast("239.255.255.250").is_none() {
        return Err("239.255.255.250 rejected".into());
    }
    for bad in ["192.168.1.1", "127.0.0.1", "240.0.0.1", ""] {
        if parse_ipv4_mcast(bad).is_some() {
            return Err(format!("non-multicast '{}' accepted", bad));
        }
    }

    let make_udp = || -> Result<OwnedFd, String> {
        let fd = unsafe { sys::socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP) };
        if fd < 0 {
            Err(format!("socket failed: {}", sys::last_errno()))
        } else {
            Ok(unsafe { OwnedFd::from_raw_fd(fd) })
        }
    };
    let rx_fd = make_udp()?;
    let join_fd = make_udp()?;
    let tx_fd = make_udp()?;

    let mut bind_addr: SockaddrIn = unsafe { zeroed() };
    bind_addr.sin_family = AF_INET as u16;
    bind_addr.sin_addr = InAddr { s_addr: INADDR_ANY.to_be() };
    bind_addr.sin_port = 0;
    let mut addr_len = size_of::<SockaddrIn>() as u32;
    if unsafe {
        sys::bind(
            rx_fd.as_raw_fd(),
            &bind_addr as *const SockaddrIn as *const c_void,
            size_of::<SockaddrIn>() as u32,
        )
    } < 0
        || unsafe {
            sys::getsockname(
                rx_fd.as_raw_fd(),
                &mut bind_addr as *mut SockaddrIn as *mut c_void,
                &mut addr_len,
            )
        } < 0
    {
        return Err("bind/getsockname failed".into());
    }

    let mreq = IpMreq {
        imr_multiaddr: grp,
        imr_interface: InAddr { s_addr: INADDR_LOOPBACK.to_be() },
    };
    if unsafe {
        sys::setsockopt(
            join_fd.as_raw_fd(),
            IPPROTO_IP,
            IP_ADD_MEMBERSHIP,
            &mreq as *const IpMreq as *const c_void,
            size_of::<IpMreq>() as u32,
        )
    } < 0
    {
        return Err("IP_ADD_MEMBERSHIP on loopback failed".into());
    }

    let lo_if = InAddr { s_addr: INADDR_LOOPBACK.to_be() };
    let loop_on: c_int = 1;
    if unsafe {
        sys::setsockopt(
            tx_fd.as_raw_fd(),
            IPPROTO_IP,
            IP_MULTICAST_IF,
            &lo_if as *const InAddr as *const c_void,
            size_of::<InAddr>() as u32,
        )
    } < 0
        || unsafe {
            sys::setsockopt(
                tx_fd.as_raw_fd(),
                IPPROTO_IP,
                IP_MULTICAST_LOOP,
                &loop_on as *const c_int as *const c_void,
                size_of::<c_int>() as u32,
            )
        } < 0
    {
        return Err("IP_MULTICAST_IF/LOOP failed".into());
    }

    let payload = b"KIKKO_LOCALSEND_MCAST_OK";
    let mut dst: SockaddrIn = unsafe { zeroed() };
    dst.sin_family = AF_INET as u16;
    dst.sin_addr = grp;
    dst.sin_port = bind_addr.sin_port;
    let sent = unsafe {
        sys::sendto(
            tx_fd.as_raw_fd(),
            payload.as_ptr() as *const c_void,
            payload.len(),
            0,
            &dst as *const SockaddrIn as *const c_void,
            size_of::<SockaddrIn>() as u32,
        )
    };
    if sent != payload.len() as isize {
        return Err("sendto multicast failed".into());
    }

    let mut pfd = PollFd { fd: rx_fd.as_raw_fd(), events: POLLIN, revents: 0 };
    let pr = unsafe { sys::poll(&mut pfd, 1, 1000) };
    let mut buf = [0u8; 64];
    let got = if pr > 0 {
        unsafe { sys::recv(rx_fd.as_raw_fd(), buf.as_mut_ptr() as *mut c_void, buf.len(), MSG_DONTWAIT) }
    } else {
        -1
    };
    if got != payload.len() as isize || &buf[..payload.len()] != payload {
        return Err("loopback multicast delivery check failed".into());
    }
    println!("kikko-mcast-join self-test ok");
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 2 && args[1] == "--self-test" {
        if let Err(e) = run_self_test() {
            eprintln!("kikko-mcast-join: {}", e);
            process::exit(1);
        }
        return;
    }
    if args.len() < 2 || args.len() > 3 || args[1] == "-h" || args[1] == "--help" {
        eprintln!("Usage: kikko-mcast-join <ipv4-multicast-group> [refresh-seconds]");
        eprintln!("       kikko-mcast-join --self-test");
        if args.len() >= 2 && (args[1] == "-h" || args[1] == "--help") {
            process::exit(0);
        }
        process::exit(2);
    }

    let group = match parse_ipv4_mcast(&args[1]) {
        Some(g) => g,
        None => {
            eprintln!(
                "kikko-mcast-join: invalid IPv4 multicast address '{}' (expected 224.0.0.0/4)",
                args[1]
            );
            process::exit(2);
        }
    };

    let refresh_ms: c_int = if args.len() == 3 {
        match args[2].parse::<i64>() {
            Ok(sec) if (1..=3600).contains(&sec) => (sec * 1000) as c_int,
            _ => {
                eprintln!(
                    "kikko-mcast-join: invalid refresh interval '{}' (expected 1..3600s)",
                    args[2]
                );
                process::exit(2);
            }
        }
    } else {
        15000
    };

    let _ = sys::install_signal_handler(SIGINT, handle_stop_signal, 0);
    let _ = sys::install_signal_handler(SIGTERM, handle_stop_signal, 0);
    let _ = sys::install_signal_handler(SIGHUP, handle_stop_signal, 0);
    sys::ignore_sigpipe();

    let raw_fd = unsafe { sys::socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP) };
    if raw_fd < 0 {
        eprintln!("kikko-mcast-join: socket(AF_INET, SOCK_DGRAM) failed: errno {}", sys::last_errno());
        process::exit(1);
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };
    let min_rcvbuf: c_int = 4096;
    let _ = unsafe {
        sys::setsockopt(
            fd.as_raw_fd(),
            SOL_SOCKET,
            SO_RCVBUF,
            &min_rcvbuf as *const c_int as *const c_void,
            size_of::<c_int>() as u32,
        )
    };

    let mut joined_ifs = Vec::new();
    let mut warned_enobufs = false;
    while !STOP.load(Ordering::Relaxed) {
        let _ = refresh_all_interfaces(fd.as_raw_fd(), group, &mut joined_ifs, &mut warned_enobufs);
        let _ = unsafe { sys::poll(ptr::null_mut(), 0, refresh_ms) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_test_passes() {
        run_self_test().expect("mcast-join self-test");
    }
}
