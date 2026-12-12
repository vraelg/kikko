//! XML-generated Wayland protocol constants, allowlists, and shared wire codecs
//! for Host `kikko-wayland-relay` and Guest `kikko-guest-ipc` (`wl_clip.rs`).

pub mod generated;
pub use generated::*;

pub mod wire {
    #[inline]
    pub fn read_u32_ne(b: &[u8], off: usize) -> u32 {
        u32::from_ne_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
    }

    #[inline]
    pub fn push_u32_ne(dst: &mut Vec<u8>, v: u32) {
        dst.extend_from_slice(&v.to_ne_bytes());
    }

    pub fn wl_decode_string(msg: &[u8], off: usize) -> Option<(&str, usize)> {
        if off + 4 > msg.len() {
            return None;
        }
        let slen = read_u32_ne(msg, off) as usize;
        let start = off + 4;
        if slen == 0 || slen > 4096 {
            return None;
        }
        let padded = (slen + 3) & !3;
        if start + padded > msg.len() {
            return None;
        }
        if msg[start + slen - 1] != 0 || msg[start..start + slen - 1].contains(&0) {
            return None;
        }
        let s = std::str::from_utf8(&msg[start..start + slen - 1]).ok()?;
        Some((s, start + padded))
    }

    pub fn wl_decode_string_lossy(msg: &[u8], off: usize) -> Option<(String, usize)> {
        if off + 4 > msg.len() {
            return None;
        }
        let slen = read_u32_ne(msg, off) as usize;
        let start = off + 4;
        if slen == 0 || slen > 4096 {
            return None;
        }
        let padded = (slen + 3) & !3;
        if start + padded > msg.len() {
            return None;
        }
        if msg[start + slen - 1] != 0 || msg[start..start + slen - 1].contains(&0) {
            return None;
        }
        Some((
            String::from_utf8_lossy(&msg[start..start + slen - 1]).into_owned(),
            start + padded,
        ))
    }

    pub fn wl_push_string(dst: &mut Vec<u8>, s: &str) {
        let bytes = s.as_bytes();
        let slen = bytes.len() + 1;
        let padded = (slen + 3) & !3;
        push_u32_ne(dst, slen as u32);
        dst.extend_from_slice(bytes);
        dst.resize(dst.len() + (padded - bytes.len()), 0);
    }

    pub fn enc_empty(obj: u32, op: u16) -> Vec<u8> {
        let mut b = Vec::with_capacity(8);
        push_u32_ne(&mut b, obj);
        push_u32_ne(&mut b, (8u32 << 16) | op as u32);
        b
    }

    pub fn enc_u32(obj: u32, op: u16, arg0: u32) -> Vec<u8> {
        let mut b = Vec::with_capacity(12);
        push_u32_ne(&mut b, obj);
        push_u32_ne(&mut b, (12u32 << 16) | op as u32);
        push_u32_ne(&mut b, arg0);
        b
    }

    pub fn enc_str(obj: u32, op: u16, s: &str) -> Vec<u8> {
        let mut b = Vec::with_capacity(16 + s.len());
        push_u32_ne(&mut b, obj);
        push_u32_ne(&mut b, 0);
        wl_push_string(&mut b, s);
        let total = b.len() as u32;
        b[4..8].copy_from_slice(&((total << 16) | op as u32).to_ne_bytes());
        b
    }

    pub fn enc_global(reg_id: u32, name: u32, iface: &str, ver: u32) -> Vec<u8> {
        let mut b = Vec::with_capacity(32 + iface.len());
        push_u32_ne(&mut b, reg_id);
        push_u32_ne(&mut b, 0);
        push_u32_ne(&mut b, name);
        wl_push_string(&mut b, iface);
        push_u32_ne(&mut b, ver);
        let total = b.len() as u32;
        b[4..8].copy_from_slice(&(total << 16).to_ne_bytes());
        b
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xml_allowlist_and_wire_invariants() {
        assert!(is_host_core_allowed("zxdg_output_manager_v1"));
        assert!(is_guest_upstream_allowed("zxdg_output_manager_v1"));
        assert!(!is_guest_upstream_allowed("xdg_output_manager_v1"));
        assert!(!is_host_core_allowed("wp_color_manager_v1"));
        assert!(!is_host_core_allowed("zwp_linux_dmabuf_v1"));
        assert!(is_clipboard_interface("zwlr_data_control_manager_v1"));
        assert!(is_clipboard_interface("ext_data_control_manager_v1"));
        assert!(is_gpu_interface("zwp_linux_dmabuf_v1"));
        assert_eq!(xdg_toplevel::REQ_SET_FULLSCREEN, 11);
        assert_eq!(xdg_toplevel::REQ_SET_FULLSCREEN_SIZE, 12);
        assert_eq!(wl_shm::REQ_CREATE_POOL, 0);
        assert_eq!(wl_shm::REQ_CREATE_POOL_SIZE, 16);
        assert_eq!(wl_shm::REQ_CREATE_POOL_FDS, 1);
        assert_eq!(wl_keyboard::EV_KEYMAP, 0);
        assert_eq!(wl_keyboard::EV_KEYMAP_FDS, 1);

        let mut buf = Vec::new();
        wire::wl_push_string(&mut buf, "hello");
        let (s, next) = wire::wl_decode_string(&buf, 0).unwrap();
        assert_eq!(s, "hello");
        assert_eq!(next, buf.len());
    }
}
