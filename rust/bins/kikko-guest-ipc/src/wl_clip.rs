//! Guest-side zero-crate Wayland clipboard virtualizer (`kikko-guest-ipc --mode=wayland-clip-proxy`).
//!
//! Sits strictly inside the untrusted Guest between Guest Wayland apps (`WAYLAND_DISPLAY=wayland-0`)
//! and Guest `waypipe server` (`wayland-upstream`), while Host `kikko-wayland-relay --no-clipboard`
//! enforces the hard Host↔Guest clipboard airgap.
//!
//! Security & protocol invariants:
//!   1. Explicit upstream global allowlist: strips all upstream clipboard, GPU/DMABUF, color-ICC,
//!      and server-`new_id` globals (e.g. `zwp_tablet_manager_v*`), guaranteeing mathematically exact
//!      FIFO `SCM_RIGHTS` FD accounting (`wl_shm.create_pool` C->S, `wl_keyboard.keymap` S->C).
//!   2. Synthesizes Guest-local `wl_data_device_manager` v3 (`0x7FFF_0001`),
//!      `ext_data_control_manager_v1` v1 (`0x7FFF_0002`), and `zwlr_data_control_manager_v1` v2
//!      (`0x7FFF_0003`) so intra-VM `Ctrl+C`/`Ctrl+V` (GTK3/Firefox/LibreOffice/Electron) and
//!      `wl-copy`/`wl-paste` (`kikko-gui-clip push/pull`) work without ever touching Host clipboard.
//!   3. Eliminates `libwayland` `wl_map_insert_at` client-ID forward gaps via 12-byte
//!      `wl_display.sync(X)` placeholder rewrites and race-free deferred `wl_display.delete_id(X)`.
//!   4. Exclusively owns sequential server-allocated IDs (`0xFF00_0000+`) with per-client freelists.
//!   5. Uses chunked `VecDeque<OutChunk>` queues so async cross-client `send(mime, pipe_fd)`
//!      injections never misalign FDs with queued upstream `wl_keyboard.keymap` events.
//!   6. Cancels `wl_data_device.start_drag` locally (`wl_data_source.cancelled`) so GTK3/Chromium
//!      never freeze and zero icon/surface state leaks upstream.

use std::collections::VecDeque;
use std::ffi::{c_int, c_void};
use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use kikko_sys::{
    self as sys, EAGAIN, EINTR, POLLERR, POLLHUP, POLLIN, POLLNVAL, POLLOUT, PollFd, SHUT_WR,
    SIGINT, SIGTERM, SOCK_CLOEXEC, SOCK_NONBLOCK,
};

const MAX_CLIENTS: usize = 64;
const MAX_SYNTH_OBJS: usize = 512;
const MAX_OFFERS: usize = 256;
const MAX_MIMES: usize = 64;
const MAX_MIME_LEN: usize = 256;
const MAX_OUT_CHUNKS: usize = 256;
const MAX_OUT_BYTES: usize = 2 * 1024 * 1024;
const MAX_OUT_FDS: usize = 64;
const MAX_PENDING_SYNCS: usize = 128;
const MAX_RECENT_SERIALS: usize = 32;
const MAX_ALLOWED_GLOBALS: usize = 128;
const DATA_BUF_LEN: usize = 65536;
const PARSE_BUF_CAP: usize = DATA_BUF_LEN * 2;
const MAX_MSGS_PER_TURN: usize = 16;

const SYNTH_GLOBAL_DATA_DEV_MGR: u32 = 0x7FFF_0001;
const SYNTH_GLOBAL_EXT_DATA_CTRL: u32 = 0x7FFF_0002;
const SYNTH_GLOBAL_WLR_DATA_CTRL: u32 = 0x7FFF_0003;
const SERVER_ID_BASE: u32 = 0xFF00_0000;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop_sig(_sig: c_int) {
    STOP.store(true, Ordering::Relaxed);
}

#[inline]
fn read_u32_ne(b: &[u8], off: usize) -> u32 {
    u32::from_ne_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

#[inline]
fn push_u32_ne(dst: &mut Vec<u8>, v: u32) {
    dst.extend_from_slice(&v.to_ne_bytes());
}

fn wl_decode_string(msg: &[u8], off: usize) -> Option<(&str, usize)> {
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

fn wl_push_string(dst: &mut Vec<u8>, s: &str) {
    let bytes = s.as_bytes();
    let slen = bytes.len() + 1;
    let padded = (slen + 3) & !3;
    push_u32_ne(dst, slen as u32);
    dst.extend_from_slice(bytes);
    dst.resize(dst.len() + (padded - bytes.len()), 0);
}

fn enc_empty(obj: u32, op: u16) -> Vec<u8> {
    let mut b = Vec::with_capacity(8);
    push_u32_ne(&mut b, obj);
    push_u32_ne(&mut b, (8u32 << 16) | op as u32);
    b
}

fn enc_u32(obj: u32, op: u16, arg0: u32) -> Vec<u8> {
    let mut b = Vec::with_capacity(12);
    push_u32_ne(&mut b, obj);
    push_u32_ne(&mut b, (12u32 << 16) | op as u32);
    push_u32_ne(&mut b, arg0);
    b
}

fn enc_str(obj: u32, op: u16, s: &str) -> Vec<u8> {
    let mut b = Vec::with_capacity(16 + s.len());
    push_u32_ne(&mut b, obj);
    push_u32_ne(&mut b, 0);
    wl_push_string(&mut b, s);
    let total = b.len() as u32;
    b[4..8].copy_from_slice(&((total << 16) | op as u32).to_ne_bytes());
    b
}

fn enc_global(reg_id: u32, name: u32, iface: &str, ver: u32) -> Vec<u8> {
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

fn is_allowed_upstream_global(iface: &str) -> bool {
    matches!(
        iface,
        "wl_compositor"
            | "wl_subcompositor"
            | "wl_shm"
            | "wl_seat"
            | "wl_output"
            | "xdg_wm_base"
            | "zxdg_decoration_manager_v1"
            | "xdg_activation_v1"
            | "xdg_toplevel_icon_manager_v1"
            | "xdg_wm_dialog_v1"
            | "xdg_system_bell_v1"
            | "wp_viewporter"
            | "wp_fractional_scale_manager_v1"
            | "wp_single_pixel_buffer_manager_v1"
            | "wp_presentation"
            | "wp_content_type_manager_v1"
            | "wp_tearing_control_manager_v1"
            | "wp_alpha_modifier_v1"
            | "wp_fifo_manager_v1"
            | "wp_commit_timing_manager_v1"
            | "wp_cursor_shape_manager_v1"
            | "zwp_text_input_manager_v3"
            | "zwp_text_input_manager_v1"
            | "zwp_relative_pointer_manager_v1"
            | "zwp_pointer_constraints_v1"
            | "zwp_pointer_gestures_v1"
            | "zwp_idle_inhibit_manager_v1"
            | "zwp_keyboard_shortcuts_inhibit_manager_v1"
            | "xdg_output_manager_v1"
    )
}

fn is_synth_global(name: u32, iface: &str) -> Option<SynthGlobalKind> {
    match (name, iface) {
        (SYNTH_GLOBAL_DATA_DEV_MGR, "wl_data_device_manager") => Some(SynthGlobalKind::DataDevMgr),
        (SYNTH_GLOBAL_EXT_DATA_CTRL, "ext_data_control_manager_v1") => Some(SynthGlobalKind::ExtDataCtrl),
        (SYNTH_GLOBAL_WLR_DATA_CTRL, "zwlr_data_control_manager_v1") => Some(SynthGlobalKind::WlrDataCtrl),
        _ => None,
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum SynthGlobalKind {
    DataDevMgr,
    ExtDataCtrl,
    WlrDataCtrl,
}

// =============================================================================
// Bounded Chunked Output Queue (Preserves Exact Per-Frame SCM_RIGHTS Framing)
// =============================================================================

struct OutChunk {
    data: Vec<u8>,
    off: usize,
    fds: Vec<OwnedFd>,
}

struct ChunkedOutQueue {
    chunks: VecDeque<OutChunk>,
    total_bytes: usize,
    total_fds: usize,
}

impl ChunkedOutQueue {
    fn new() -> Self {
        Self { chunks: VecDeque::new(), total_bytes: 0, total_fds: 0 }
    }

    fn has_pending(&self) -> bool {
        !self.chunks.is_empty()
    }

    fn push_frame(&mut self, frame: Vec<u8>, fds: Vec<OwnedFd>) -> bool {
        if frame.is_empty() && fds.is_empty() {
            return true;
        }
        if self.total_bytes.saturating_add(frame.len()) > MAX_OUT_BYTES
            || self.total_fds.saturating_add(fds.len()) > MAX_OUT_FDS
        {
            return false;
        }
        if fds.is_empty() {
            if let Some(back) = self.chunks.back_mut() {
                if back.fds.is_empty() && back.off == 0 && back.data.len() + frame.len() <= 32768 {
                    self.total_bytes += frame.len();
                    back.data.extend_from_slice(&frame);
                    return true;
                }
            }
        }
        if self.chunks.len() >= MAX_OUT_CHUNKS {
            return false;
        }
        self.total_bytes += frame.len();
        self.total_fds += fds.len();
        self.chunks.push_back(OutChunk { data: frame, off: 0, fds });
        true
    }

    fn flush(&mut self, dst_fd: RawFd) -> FlushRes {
        while let Some(front) = self.chunks.front_mut() {
            let slice = if front.off < front.data.len() { &front.data[front.off..] } else { &[] };
            let raw_fds: Vec<RawFd> = front.fds.iter().map(|f| f.as_raw_fd()).collect();
            match sys::sendmsg_with_fds(dst_fd, slice, &raw_fds) {
                Ok(w) => {
                    if w == 0 && !slice.is_empty() {
                        self.clear();
                        return FlushRes::Error;
                    }
                    if !front.fds.is_empty() {
                        self.total_fds = self.total_fds.saturating_sub(front.fds.len());
                        front.fds.clear();
                    }
                    front.off += w;
                    self.total_bytes = self.total_bytes.saturating_sub(w);
                    if front.off >= front.data.len() && front.fds.is_empty() {
                        self.chunks.pop_front();
                    }
                }
                Err(EINTR) => continue,
                Err(EAGAIN) => return FlushRes::Again,
                Err(_) => {
                    self.clear();
                    return FlushRes::Error;
                }
            }
        }
        FlushRes::Done
    }

    fn clear(&mut self) {
        self.chunks.clear();
        self.total_bytes = 0;
        self.total_fds = 0;
    }
}

enum FlushRes {
    Done,
    Again,
    Error,
}

struct StreamBuf {
    data: Vec<u8>,
    fds: VecDeque<OwnedFd>,
}

impl StreamBuf {
    fn new() -> Self {
        Self { data: Vec::with_capacity(4096), fds: VecDeque::new() }
    }
}

// =============================================================================
// Per-Client & Global Clipboard State
// =============================================================================

struct PlaceholderSync {
    id: u32,
    upstream_done: bool,
    client_destroyed: bool,
}

struct SynthSource {
    obj_id: u32,
    is_ctrl: bool,
    mimes: Vec<String>,
}

struct SynthOffer {
    obj_id: u32,
    is_ctrl: bool,
    generation: u64,
}

struct SelectionOwner {
    client_id: u64,
    source_obj_id: u32,
    is_ctrl: bool,
    mimes: Vec<String>,
    generation: u64,
}

struct ClientConn {
    id: u64,
    cli: OwnedFd,
    up: OwnedFd,
    cli_eof: bool,
    up_eof: bool,
    cli_wr_closed: bool,
    up_wr_closed: bool,
    cli_rx: StreamBuf,
    up_rx: StreamBuf,
    to_up: ChunkedOutQueue,
    to_cli: ChunkedOutQueue,
    registries: Vec<u32>,
    allowed_globals: Vec<(u32, String)>,
    shm_ids: Vec<u32>,
    seat_ids: Vec<u32>,
    kbd_ids: Vec<u32>,
    dying_kbd_ids: Vec<u32>,
    ptr_ids: Vec<u32>,
    touch_ids: Vec<u32>,
    has_kbd_focus: bool,
    recent_serials: VecDeque<u32>,
    placeholder_syncs: Vec<PlaceholderSync>,
    data_dev_mgrs: Vec<u32>,
    data_ctrl_mgrs: Vec<u32>,
    data_devices: Vec<u32>,
    data_ctrl_devices: Vec<u32>,
    data_sources: Vec<SynthSource>,
    next_server_id: u32,
    free_server_ids: Vec<u32>,
    offers: Vec<SynthOffer>,
    evicted_offers: VecDeque<(u32, bool)>,
}

impl ClientConn {
    fn new(id: u64, cli: OwnedFd, up: OwnedFd) -> Self {
        Self {
            id,
            cli,
            up,
            cli_eof: false,
            up_eof: false,
            cli_wr_closed: false,
            up_wr_closed: false,
            cli_rx: StreamBuf::new(),
            up_rx: StreamBuf::new(),
            to_up: ChunkedOutQueue::new(),
            to_cli: ChunkedOutQueue::new(),
            registries: Vec::new(),
            allowed_globals: Vec::new(),
            shm_ids: Vec::new(),
            seat_ids: Vec::new(),
            kbd_ids: Vec::new(),
            dying_kbd_ids: Vec::new(),
            ptr_ids: Vec::new(),
            touch_ids: Vec::new(),
            has_kbd_focus: false,
            recent_serials: VecDeque::new(),
            placeholder_syncs: Vec::new(),
            data_dev_mgrs: Vec::new(),
            data_ctrl_mgrs: Vec::new(),
            data_devices: Vec::new(),
            data_ctrl_devices: Vec::new(),
            data_sources: Vec::new(),
            next_server_id: SERVER_ID_BASE,
            free_server_ids: Vec::new(),
            offers: Vec::new(),
            evicted_offers: VecDeque::new(),
        }
    }

    fn record_serial(&mut self, serial: u32) {
        if self.recent_serials.len() >= MAX_RECENT_SERIALS {
            self.recent_serials.pop_front();
        }
        self.recent_serials.push_back(serial);
    }

    fn synth_obj_count(&self) -> usize {
        self.data_dev_mgrs.len()
            + self.data_ctrl_mgrs.len()
            + self.data_devices.len()
            + self.data_ctrl_devices.len()
            + self.data_sources.len()
    }

    fn is_synth_client_id(&self, id: u32) -> bool {
        self.data_dev_mgrs.contains(&id)
            || self.data_ctrl_mgrs.contains(&id)
            || self.data_devices.contains(&id)
            || self.data_ctrl_devices.contains(&id)
            || self.data_sources.iter().any(|s| s.obj_id == id)
            || self.placeholder_syncs.iter().any(|p| p.id == id)
    }

    fn alloc_placeholder(&mut self, new_id: u32) -> bool {
        if new_id == 0
            || new_id >= SERVER_ID_BASE
            || self.synth_obj_count() >= MAX_SYNTH_OBJS
            || self.placeholder_syncs.len() >= MAX_PENDING_SYNCS
            || self.is_synth_client_id(new_id)
        {
            return false;
        }
        // Rewrite into 12-byte wl_display(1).sync(new_id) upstream so libwayland-server
        // advances client_entries.count past new_id with zero forward-gap EPROTO errors.
        if !self.to_up.push_frame(enc_u32(1, 0, new_id), Vec::new()) {
            return false;
        }
        self.placeholder_syncs.push(PlaceholderSync {
            id: new_id,
            upstream_done: false,
            client_destroyed: false,
        });
        true
    }

    fn destroy_placeholder(&mut self, id: u32) -> bool {
        if let Some(pos) = self.placeholder_syncs.iter().position(|p| p.id == id) {
            if self.placeholder_syncs[pos].upstream_done {
                self.placeholder_syncs.swap_remove(pos);
                return self.to_cli.push_frame(enc_u32(1, 1, id), Vec::new());
            }
            self.placeholder_syncs[pos].client_destroyed = true;
            return true;
        }
        true
    }

    fn alloc_server_id(&mut self) -> Option<u32> {
        if self.offers.len() >= MAX_OFFERS {
            // Evict the oldest stale offer into `evicted_offers` so late client
            // `destroy`/`accept`/`finish` frames absorb cleanly instead of killing the client.
            if let Some((oldest_idx, _)) = self
                .offers
                .iter()
                .enumerate()
                .min_by_key(|(_, o)| o.generation)
            {
                let ev = self.offers.swap_remove(oldest_idx);
                if self.evicted_offers.len() >= MAX_SYNTH_OBJS {
                    self.evicted_offers.pop_front();
                }
                self.evicted_offers.push_back((ev.obj_id, ev.is_ctrl));
            }
        }
        if let Some(id) = self.free_server_ids.pop() {
            return Some(id);
        }
        let id = self.next_server_id;
        self.next_server_id = self.next_server_id.checked_add(1)?;
        Some(id)
    }

    fn free_server_id(&mut self, id: u32) {
        if let Some(pos) = self.offers.iter().position(|o| o.obj_id == id) {
            self.offers.swap_remove(pos);
            self.free_server_ids.push(id);
        }
    }

    fn deliver_selection_to_dev(&mut self, dev_id: u32, is_ctrl: bool, owner: Option<&SelectionOwner>) -> bool {
        let sel_op: u16 = if is_ctrl { 1 } else { 5 };
        let Some(own) = owner else {
            return self.to_cli.push_frame(enc_u32(dev_id, sel_op, 0), Vec::new());
        };
        let Some(offer_id) = self.alloc_server_id() else {
            return false;
        };
        self.offers.push(SynthOffer { obj_id: offer_id, is_ctrl, generation: own.generation });
        // EV 0: data_offer(offer_id)
        if !self.to_cli.push_frame(enc_u32(dev_id, 0, offer_id), Vec::new()) {
            return false;
        }
        // EV 0 on offer: offer(mime)
        for m in &own.mimes {
            if !self.to_cli.push_frame(enc_str(offer_id, 0, m), Vec::new()) {
                return false;
            }
        }
        // EV 5 (wl_data_device) or EV 1 (*_data_control_device_v1): selection(offer_id)
        self.to_cli.push_frame(enc_u32(dev_id, sel_op, offer_id), Vec::new())
    }
}

enum BrokerAction {
    SetSelection { client_id: u64, source_obj_id: u32, is_ctrl: bool, mimes: Vec<String> },
    ClearSelection,
    ReceiveOffer { generation: u64, mime: String, fd: OwnedFd },
    SourceDestroyed { client_id: u64, source_obj_id: u32 },
}

struct BrokerState {
    clients: Vec<Option<ClientConn>>,
    next_client_id: u64,
    generation: u64,
    owner: Option<SelectionOwner>,
}

impl BrokerState {
    fn new() -> Self {
        Self {
            clients: (0..MAX_CLIENTS).map(|_| None).collect(),
            next_client_id: 1,
            generation: 0,
            owner: None,
        }
    }

    fn broadcast_selection(&mut self) {
        loop {
            let own_clone = self.owner.as_ref().map(|o| SelectionOwner {
                client_id: o.client_id,
                source_obj_id: o.source_obj_id,
                is_ctrl: o.is_ctrl,
                mimes: o.mimes.clone(),
                generation: o.generation,
            });
            let mut owner_dropped = false;
            for slot in &mut self.clients {
                if let Some(c) = slot.as_mut() {
                    let ctrl_devs = c.data_ctrl_devices.clone();
                    let mut ok = true;
                    for d in ctrl_devs {
                        if !c.deliver_selection_to_dev(d, true, own_clone.as_ref()) {
                            ok = false;
                            break;
                        }
                    }
                    if ok && c.has_kbd_focus {
                        let wl_devs = c.data_devices.clone();
                        for d in wl_devs {
                            if !c.deliver_selection_to_dev(d, false, own_clone.as_ref()) {
                                ok = false;
                                break;
                            }
                        }
                    }
                    if !ok {
                        let dropped_cid = c.id;
                        *slot = None;
                        if self.owner.as_ref().map(|o| o.client_id) == Some(dropped_cid) {
                            owner_dropped = true;
                        }
                    }
                }
            }
            if owner_dropped {
                self.owner = None;
                self.generation += 1;
                continue;
            }
            break;
        }
    }

    fn cancel_previous_owner(&mut self, keep: Option<(u64, u32)>) {
        if let Some(prev) = self.owner.take() {
            if keep == Some((prev.client_id, prev.source_obj_id)) {
                self.owner = Some(prev);
                return;
            }
            let cancel_op: u16 = if prev.is_ctrl { 1 } else { 2 };
            for slot in &mut self.clients {
                if let Some(c) = slot.as_mut() {
                    if c.id == prev.client_id {
                        // Guard against same-batch set_selection(new) + destroy(old_src)
                        // where destroy() already emitted delete_id(old_src).
                        if c.data_sources.iter().any(|s| s.obj_id == prev.source_obj_id) {
                            if !c.to_cli.push_frame(enc_empty(prev.source_obj_id, cancel_op), Vec::new()) {
                                *slot = None;
                            }
                        }
                        break;
                    }
                }
            }
        }
    }

    fn apply_action(&mut self, act: BrokerAction) {
        match act {
            BrokerAction::SetSelection { client_id, source_obj_id, is_ctrl, mimes } => {
                self.cancel_previous_owner(Some((client_id, source_obj_id)));
                self.generation += 1;
                self.owner = Some(SelectionOwner {
                    client_id,
                    source_obj_id,
                    is_ctrl,
                    mimes,
                    generation: self.generation,
                });
                self.broadcast_selection();
            }
            BrokerAction::ClearSelection => {
                self.cancel_previous_owner(None);
                self.generation += 1;
                self.broadcast_selection();
            }
            BrokerAction::SourceDestroyed { client_id, source_obj_id } => {
                let is_cur = self
                    .owner
                    .as_ref()
                    .map(|o| o.client_id == client_id && o.source_obj_id == source_obj_id)
                    .unwrap_or(false);
                if is_cur {
                    self.owner = None;
                    self.generation += 1;
                    self.broadcast_selection();
                }
            }
            BrokerAction::ReceiveOffer { generation, mime, fd } => {
                if let Some(ref own) = self.owner {
                    if own.generation == generation {
                        let send_op: u16 = if own.is_ctrl { 0 } else { 1 };
                        let target_cid = own.client_id;
                        let target_src = own.source_obj_id;
                        let mut owner_dropped = false;
                        for slot in &mut self.clients {
                            if let Some(c) = slot.as_mut() {
                                if c.id == target_cid {
                                    if !c.data_sources.iter().any(|s| s.obj_id == target_src) {
                                        drop(fd);
                                        return;
                                    }
                                    if !c.to_cli.push_frame(enc_str(target_src, send_op, &mime), vec![fd]) {
                                        *slot = None;
                                        owner_dropped = true;
                                    }
                                    break;
                                }
                            }
                        }
                        if owner_dropped {
                            self.owner = None;
                            self.generation += 1;
                            self.broadcast_selection();
                        }
                        return;
                    }
                }
                // Stale offer or dead owner: drop fd immediately so receiver sees clean EOF.
                drop(fd);
            }
        }
    }

    fn disconnect_slot(&mut self, idx: usize) {
        let removed_id = self.clients[idx].take().map(|c| c.id);
        if let Some(cid) = removed_id {
            if self.owner.as_ref().map(|o| o.client_id) == Some(cid) {
                self.owner = None;
                self.generation += 1;
                self.broadcast_selection();
            }
        }
    }
}

// =============================================================================
// Client -> Upstream & Upstream -> Client Frame Processors
// =============================================================================

fn process_client_frames(
    c: &mut ClientConn,
    cur_owner: Option<&SelectionOwner>,
    actions: &mut Vec<BrokerAction>,
) -> bool {
    let mut pos = 0usize;
    while pos + 8 <= c.cli_rx.data.len() {
        let obj = read_u32_ne(&c.cli_rx.data, pos);
        let sz_op = read_u32_ne(&c.cli_rx.data, pos + 4);
        let op = (sz_op & 0xFFFF) as u16;
        let sz = (sz_op >> 16) as usize;
        if sz < 8 || (sz & 3) != 0 {
            return false;
        }
        if pos + sz > c.cli_rx.data.len() {
            break;
        }
        let msg = c.cli_rx.data[pos..pos + sz].to_vec();
        pos += sz;

        // 1. wl_display.get_registry(new_id)
        if obj == 1 && op == 1 {
            if sz != 12 {
                return false;
            }
            let reg_id = read_u32_ne(&msg, 8);
            if reg_id == 0 || c.registries.len() >= 32 {
                return false;
            }
            if !c.registries.contains(&reg_id) {
                c.registries.push(reg_id);
            }
            if !c.to_up.push_frame(msg, Vec::new()) {
                return false;
            }
            // Inject Guest-local clipboard globals immediately so they arrive before wl_display.sync.
            if !c.to_cli.push_frame(enc_global(reg_id, SYNTH_GLOBAL_DATA_DEV_MGR, "wl_data_device_manager", 3), Vec::new())
                || !c.to_cli.push_frame(enc_global(reg_id, SYNTH_GLOBAL_EXT_DATA_CTRL, "ext_data_control_manager_v1", 1), Vec::new())
                || !c.to_cli.push_frame(enc_global(reg_id, SYNTH_GLOBAL_WLR_DATA_CTRL, "zwlr_data_control_manager_v1", 2), Vec::new())
            {
                return false;
            }
            continue;
        }

        // 2. wl_registry.bind(name, iface, ver, new_id)
        if c.registries.contains(&obj) && op == 0 {
            if sz < 24 {
                return false;
            }
            let gname = read_u32_ne(&msg, 8);
            let Some((giface, next_off)) = wl_decode_string(&msg, 12) else {
                return false;
            };
            if next_off + 8 != sz {
                return false;
            }
            let new_id = read_u32_ne(&msg, next_off + 4);
            if let Some(skind) = is_synth_global(gname, giface) {
                if !c.alloc_placeholder(new_id) {
                    return false;
                }
                match skind {
                    SynthGlobalKind::DataDevMgr => c.data_dev_mgrs.push(new_id),
                    SynthGlobalKind::ExtDataCtrl | SynthGlobalKind::WlrDataCtrl => c.data_ctrl_mgrs.push(new_id),
                }
                continue;
            }
            if !is_allowed_upstream_global(giface)
                || !c.allowed_globals.iter().any(|(n, i)| *n == gname && i == giface)
            {
                return false;
            }
            match giface {
                "wl_shm" => {
                    if c.shm_ids.len() >= 32 { return false; }
                    c.shm_ids.push(new_id);
                }
                "wl_seat" => {
                    if c.seat_ids.len() >= 32 { return false; }
                    c.seat_ids.push(new_id);
                }
                _ => {}
            }
            if !c.to_up.push_frame(msg, Vec::new()) {
                return false;
            }
            continue;
        }

        // 3. Synthetic wl_data_device_manager
        if c.data_dev_mgrs.contains(&obj) {
            match op {
                0 if sz == 12 => {
                    let src_id = read_u32_ne(&msg, 8);
                    if !c.alloc_placeholder(src_id) { return false; }
                    c.data_sources.push(SynthSource { obj_id: src_id, is_ctrl: false, mimes: Vec::new() });
                }
                1 if sz == 16 => {
                    let dev_id = read_u32_ne(&msg, 8);
                    if !c.alloc_placeholder(dev_id) { return false; }
                    c.data_devices.push(dev_id);
                    if c.has_kbd_focus && cur_owner.is_some() {
                        if !c.deliver_selection_to_dev(dev_id, false, cur_owner) {
                            return false;
                        }
                    }
                }
                // wayland.xml defines only op 0 (create_data_source) and op 1 (get_data_device)
                _ => return false,
            }
            continue;
        }

        // 4. Synthetic ext_data_control_manager_v1 / zwlr_data_control_manager_v1
        if c.data_ctrl_mgrs.contains(&obj) {
            match op {
                0 if sz == 12 => {
                    let src_id = read_u32_ne(&msg, 8);
                    if !c.alloc_placeholder(src_id) { return false; }
                    c.data_sources.push(SynthSource { obj_id: src_id, is_ctrl: true, mimes: Vec::new() });
                }
                1 if sz == 16 => {
                    let dev_id = read_u32_ne(&msg, 8);
                    if !c.alloc_placeholder(dev_id) { return false; }
                    c.data_ctrl_devices.push(dev_id);
                    if !c.deliver_selection_to_dev(dev_id, true, cur_owner) {
                        return false;
                    }
                }
                2 if sz == 8 => {
                    if let Some(p) = c.data_ctrl_mgrs.iter().position(|&x| x == obj) {
                        c.data_ctrl_mgrs.swap_remove(p);
                    }
                    if !c.destroy_placeholder(obj) { return false; }
                }
                _ => return false,
            }
            continue;
        }

        // 5. Synthetic wl_data_device
        if c.data_devices.contains(&obj) {
            match op {
                0 if sz == 24 => {
                    // start_drag(source, origin, icon, serial): never forward upstream; cancel source immediately
                    let src_id = read_u32_ne(&msg, 8);
                    if src_id != 0 {
                        if !c.to_cli.push_frame(enc_empty(src_id, 2), Vec::new()) {
                            return false;
                        }
                    }
                }
                1 if sz == 16 => {
                    let src_id = read_u32_ne(&msg, 8);
                    let serial = read_u32_ne(&msg, 12);
                    if c.has_kbd_focus || c.recent_serials.contains(&serial) {
                        if src_id == 0 {
                            actions.push(BrokerAction::ClearSelection);
                        } else if let Some(src) = c.data_sources.iter().find(|s| s.obj_id == src_id && !s.is_ctrl) {
                            actions.push(BrokerAction::SetSelection {
                                client_id: c.id,
                                source_obj_id: src_id,
                                is_ctrl: false,
                                mimes: src.mimes.clone(),
                            });
                        }
                    } else if src_id != 0 {
                        if !c.to_cli.push_frame(enc_empty(src_id, 2), Vec::new()) {
                            return false;
                        }
                    }
                }
                2 if sz == 8 => {
                    if let Some(p) = c.data_devices.iter().position(|&x| x == obj) {
                        c.data_devices.swap_remove(p);
                    }
                    if !c.destroy_placeholder(obj) { return false; }
                }
                _ => return false,
            }
            continue;
        }

        // 6. Synthetic ext_data_control_device_v1 / zwlr_data_control_device_v1
        if c.data_ctrl_devices.contains(&obj) {
            match op {
                0 if sz == 12 => {
                    let src_id = read_u32_ne(&msg, 8);
                    if src_id == 0 {
                        actions.push(BrokerAction::ClearSelection);
                    } else if let Some(src) = c.data_sources.iter().find(|s| s.obj_id == src_id && s.is_ctrl) {
                        actions.push(BrokerAction::SetSelection {
                            client_id: c.id,
                            source_obj_id: src_id,
                            is_ctrl: true,
                            mimes: src.mimes.clone(),
                        });
                    }
                }
                1 if sz == 8 => {
                    if let Some(p) = c.data_ctrl_devices.iter().position(|&x| x == obj) {
                        c.data_ctrl_devices.swap_remove(p);
                    }
                    if !c.destroy_placeholder(obj) { return false; }
                }
                2 if sz == 12 => {
                    // set_primary_selection: intentionally unsupported; cancel source so `wl-copy -p` exits cleanly
                    let src_id = read_u32_ne(&msg, 8);
                    if src_id != 0 {
                        if !c.to_cli.push_frame(enc_empty(src_id, 1), Vec::new()) {
                            return false;
                        }
                    }
                }
                _ => return false,
            }
            continue;
        }

        // 7. Synthetic wl_data_source / *_data_control_source_v1
        if let Some(spos) = c.data_sources.iter().position(|s| s.obj_id == obj) {
            let is_ctrl = c.data_sources[spos].is_ctrl;
            match op {
                0 => {
                    let Some((mime, next_off)) = wl_decode_string(&msg, 8) else {
                        return false;
                    };
                    if next_off != sz || mime.len() > MAX_MIME_LEN {
                        return false;
                    }
                    let src = &mut c.data_sources[spos];
                    if src.mimes.len() < MAX_MIMES && !src.mimes.iter().any(|m| m == mime) {
                        src.mimes.push(mime.to_string());
                    }
                }
                1 if sz == 8 => {
                    c.data_sources.swap_remove(spos);
                    actions.push(BrokerAction::SourceDestroyed { client_id: c.id, source_obj_id: obj });
                    if !c.destroy_placeholder(obj) { return false; }
                }
                2 if !is_ctrl && sz == 12 => {
                    // wl_data_source.set_actions: no-op
                }
                _ => return false,
            }
            continue;
        }

        // 8. Synthetic wl_data_offer / *_data_control_offer_v1 (server-allocated 0xFF00_0000+)
        if let Some(opos) = c.offers.iter().position(|o| o.obj_id == obj) {
            let is_ctrl = c.offers[opos].is_ctrl;
            let gen = c.offers[opos].generation;
            let rx_op: u16 = if is_ctrl { 0 } else { 1 };
            let dest_op: u16 = if is_ctrl { 1 } else { 2 };
            if op == rx_op {
                let Some((mime, next_off)) = wl_decode_string(&msg, 8) else {
                    return false;
                };
                if next_off != sz || mime.len() > MAX_MIME_LEN {
                    return false;
                }
                let Some(fd) = c.cli_rx.fds.pop_front() else {
                    // Wait for FD or protocol violation: FD always arrives with/before receive frame
                    return false;
                };
                actions.push(BrokerAction::ReceiveOffer {
                    generation: gen,
                    mime: mime.to_string(),
                    fd,
                });
            } else if op == dest_op && sz == 8 {
                c.free_server_id(obj);
            } else if !is_ctrl && matches!(op, 0 | 3 | 4) {
                // wl_data_offer.accept / finish / set_actions: no-op
            } else {
                return false;
            }
            continue;
        }
        // Absorb late teardown/no-op frames for previously evicted stale offers while
        // still failing closed on unknown/forged synthetic IDs (>= 0xFF00_0000).
        if let Some(epos) = c.evicted_offers.iter().position(|&(id, _)| id == obj) {
            let is_ctrl = c.evicted_offers[epos].1;
            let rx_op: u16 = if is_ctrl { 0 } else { 1 };
            let dest_op: u16 = if is_ctrl { 1 } else { 2 };
            if op == dest_op && sz == 8 {
                c.evicted_offers.remove(epos);
                c.free_server_ids.push(obj);
                continue;
            } else if !is_ctrl && matches!(op, 0 | 3 | 4) {
                continue;
            } else if op == rx_op {
                // Pop and close the receive pipe FD gracefully so client gets EOF without FD desync.
                let Some((mime, next_off)) = wl_decode_string(&msg, 8) else {
                    return false;
                };
                if next_off != sz || mime.len() > MAX_MIME_LEN {
                    return false;
                }
                let Some(_fd) = c.cli_rx.fds.pop_front() else {
                    return false;
                };
                continue;
            }
            return false;
        }
        // Fail closed on unknown/destroyed synthetic server-allocated offer IDs (>= 0xFF00_0000):
        // NEVER forward them upstream where they would desync SCM_RIGHTS FDs or trigger INVALID_OBJECT.
        if obj >= SERVER_ID_BASE {
            return false;
        }

        // 9. Track upstream wl_shm (exact 1-FD accounting for create_pool)
        if c.shm_ids.contains(&obj) {
            if op == 0 {
                if sz != 16 {
                    return false;
                }
                let Some(fd) = c.cli_rx.fds.pop_front() else {
                    return false;
                };
                if !c.to_up.push_frame(msg, vec![fd]) {
                    return false;
                }
                continue;
            } else if op == 1 && sz == 8 {
                if let Some(p) = c.shm_ids.iter().position(|&x| x == obj) {
                    c.shm_ids.swap_remove(p);
                }
            }
        }

        // 10. Track upstream wl_seat / wl_keyboard / wl_pointer / wl_touch
        if c.seat_ids.contains(&obj) {
            if op == 0 && sz == 12 {
                let pid = read_u32_ne(&msg, 8);
                if c.ptr_ids.len() < 32 { c.ptr_ids.push(pid); }
            } else if op == 1 && sz == 12 {
                let kid = read_u32_ne(&msg, 8);
                if c.kbd_ids.len() + c.dying_kbd_ids.len() >= 32 {
                    return false;
                }
                c.kbd_ids.push(kid);
            } else if op == 2 && sz == 12 {
                let tid = read_u32_ne(&msg, 8);
                if c.touch_ids.len() < 32 { c.touch_ids.push(tid); }
            } else if op == 3 && sz == 8 {
                if let Some(p) = c.seat_ids.iter().position(|&x| x == obj) { c.seat_ids.swap_remove(p); }
            }
        } else if c.kbd_ids.contains(&obj) && op == 0 && sz == 8 {
            // Keep released keyboard ID in `dying_kbd_ids` until upstream sends
            // `wl_display.delete_id` so an in-flight `wl_keyboard.keymap` SCM_RIGHTS
            // FD cannot be orphaned and shift subsequent FD alignment.
            if let Some(p) = c.kbd_ids.iter().position(|&x| x == obj) {
                c.kbd_ids.swap_remove(p);
                if !c.dying_kbd_ids.contains(&obj) {
                    c.dying_kbd_ids.push(obj);
                }
            }
        } else if c.ptr_ids.contains(&obj) && op == 1 && sz == 8 {
            if let Some(p) = c.ptr_ids.iter().position(|&x| x == obj) { c.ptr_ids.swap_remove(p); }
        } else if c.touch_ids.contains(&obj) && op == 0 && sz == 8 {
            if let Some(p) = c.touch_ids.iter().position(|&x| x == obj) { c.touch_ids.swap_remove(p); }
        }

        // Forward normal zero-FD upstream frame verbatim
        if !c.to_up.push_frame(msg, Vec::new()) {
            return false;
        }
    }
    if pos > 0 {
        c.cli_rx.data.drain(..pos);
    }
    true
}

fn process_upstream_frames(c: &mut ClientConn, cur_owner: Option<&SelectionOwner>) -> bool {
    let mut pos = 0usize;
    while pos + 8 <= c.up_rx.data.len() {
        let obj = read_u32_ne(&c.up_rx.data, pos);
        let sz_op = read_u32_ne(&c.up_rx.data, pos + 4);
        let op = (sz_op & 0xFFFF) as u16;
        let sz = (sz_op >> 16) as usize;
        if sz < 8 || (sz & 3) != 0 {
            return false;
        }
        if pos + sz > c.up_rx.data.len() {
            break;
        }
        let msg = c.up_rx.data[pos..pos + sz].to_vec();
        pos += sz;

        // 1. Swallow placeholder wl_callback.done
        if op == 0 && c.placeholder_syncs.iter().any(|p| p.id == obj) {
            continue;
        }

        // 2. Intercept wl_display.delete_id for placeholder syncs & retire dying keyboards only
        if obj == 1 && op == 1 && sz == 12 {
            let del_id = read_u32_ne(&msg, 8);
            if let Some(p) = c.dying_kbd_ids.iter().position(|&x| x == del_id) {
                c.dying_kbd_ids.swap_remove(p);
            }
            if let Some(p) = c.placeholder_syncs.iter().position(|ps| ps.id == del_id) {
                if c.placeholder_syncs[p].client_destroyed {
                    c.placeholder_syncs.swap_remove(p);
                    if !c.to_cli.push_frame(msg, Vec::new()) {
                        return false;
                    }
                } else {
                    c.placeholder_syncs[p].upstream_done = true;
                }
                continue;
            }
        }

        // 3. Enforce strict upstream global allowlist on wl_registry.global / global_remove
        if c.registries.contains(&obj) && op == 0 && sz >= 20 {
            let gname = read_u32_ne(&msg, 8);
            if let Some((giface, next_off)) = wl_decode_string(&msg, 12) {
                if next_off + 4 <= sz {
                    if !is_allowed_upstream_global(giface)
                        || matches!(gname, SYNTH_GLOBAL_DATA_DEV_MGR | SYNTH_GLOBAL_EXT_DATA_CTRL | SYNTH_GLOBAL_WLR_DATA_CTRL)
                    {
                        continue;
                    }
                    if !c.allowed_globals.iter().any(|(n, _)| *n == gname) {
                        if c.allowed_globals.len() >= MAX_ALLOWED_GLOBALS {
                            return false;
                        }
                        c.allowed_globals.push((gname, giface.to_string()));
                    }
                }
            }
        } else if c.registries.contains(&obj) && op == 1 && sz == 12 {
            let gname = read_u32_ne(&msg, 8);
            if let Some(pos) = c.allowed_globals.iter().position(|(n, _)| *n == gname) {
                c.allowed_globals.swap_remove(pos);
            } else {
                continue;
            }
        }

        // 4. wl_keyboard events (keymap 1 FD, enter focus+selection, leave, key, modifiers)
        let is_live_kbd = c.kbd_ids.contains(&obj);
        let is_dying_kbd = !is_live_kbd && c.dying_kbd_ids.contains(&obj);
        if is_live_kbd || is_dying_kbd {
            if op == 0 && sz == 16 {
                let Some(fd) = c.up_rx.fds.pop_front() else {
                    return false;
                };
                if !c.to_cli.push_frame(msg, vec![fd]) {
                    return false;
                }
                continue;
            } else if is_live_kbd && op == 1 && sz >= 16 {
                let serial = read_u32_ne(&msg, 8);
                c.has_kbd_focus = true;
                c.record_serial(serial);
                // Spec-mandated: deliver wl_data_device.selection BEFORE wl_keyboard.enter
                let wl_devs = c.data_devices.clone();
                for d in wl_devs {
                    if !c.deliver_selection_to_dev(d, false, cur_owner) {
                        return false;
                    }
                }
            } else if is_live_kbd && op == 2 && sz == 16 {
                c.has_kbd_focus = false;
            } else if is_live_kbd && ((op == 3 && sz == 24) || (op == 4 && sz == 28)) {
                c.record_serial(read_u32_ne(&msg, 8));
            }
        } else if c.ptr_ids.contains(&obj) {
            if (op == 0 && sz == 24) || (op == 3 && sz == 24) {
                c.record_serial(read_u32_ne(&msg, 8));
            }
        } else if c.touch_ids.contains(&obj) && op == 0 && sz == 32 {
            c.record_serial(read_u32_ne(&msg, 8));
        }

        if !c.to_cli.push_frame(msg, Vec::new()) {
            return false;
        }
    }
    if pos > 0 {
        c.up_rx.data.drain(..pos);
    }
    true
}

enum PumpOutcome {
    Ok,
    Eof,
    Error,
}

fn pump_client_read(
    c: &mut ClientConn,
    from_client: bool,
    cur_owner: Option<&SelectionOwner>,
    actions: &mut Vec<BrokerAction>,
    scratch: &mut [u8],
) -> PumpOutcome {
    let src_fd = if from_client { c.cli.as_raw_fd() } else { c.up.as_raw_fd() };
    for _ in 0..MAX_MSGS_PER_TURN {
        let cur_len = if from_client { c.cli_rx.data.len() } else { c.up_rx.data.len() };
        if cur_len >= PARSE_BUF_CAP {
            return PumpOutcome::Error;
        }
        let max_r = (PARSE_BUF_CAP - cur_len).min(scratch.len());
        match sys::recvmsg_with_fds(src_fd, &mut scratch[..max_r]) {
            Ok(res) => {
                if res.ctrunc {
                    return PumpOutcome::Error;
                }
                if res.nbytes == 0 && res.fds.is_empty() {
                    return PumpOutcome::Eof;
                }
                let sb = if from_client { &mut c.cli_rx } else { &mut c.up_rx };
                sb.data.extend_from_slice(&scratch[..res.nbytes]);
                for fd in res.fds {
                    if sb.fds.len() >= MAX_OUT_FDS {
                        return PumpOutcome::Error;
                    }
                    sb.fds.push_back(fd);
                }
                let ok = if from_client {
                    process_client_frames(c, cur_owner, actions)
                } else {
                    process_upstream_frames(c, cur_owner)
                };
                if !ok {
                    return PumpOutcome::Error;
                }
                if res.nbytes < max_r {
                    break;
                }
            }
            Err(EINTR) => continue,
            Err(EAGAIN) => break,
            Err(_) => return PumpOutcome::Error,
        }
    }
    PumpOutcome::Ok
}

// =============================================================================
// Event Loop Entry Point
// =============================================================================

pub fn run_wayland_clip_proxy(listen_path: &str, upstream_path: &str) -> i32 {
    sys::ignore_sigpipe();
    STOP.store(false, Ordering::Relaxed);
    let _ = sys::install_signal_handler(SIGINT, on_stop_sig, 0);
    let _ = sys::install_signal_handler(SIGTERM, on_stop_sig, 0);

    let listen_fd = match sys::bind_unix_listener(listen_path, 0o600, 32) {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("kikko-guest-ipc(wayland-clip-proxy): bind '{}': errno {}", listen_path, e);
            return 1;
        }
    };
    let bound_meta = match fs::symlink_metadata(listen_path) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("kikko-guest-ipc(wayland-clip-proxy): lstat '{}': {}", listen_path, e);
            let _ = fs::remove_file(listen_path);
            return 1;
        }
    };
    let (bound_dev, bound_ino) = (bound_meta.dev(), bound_meta.ino());

    let mut broker = BrokerState::new();
    let mut scratch = vec![0u8; DATA_BUF_LEN];
    let mut next_lstat = Instant::now() + Duration::from_secs(1);

    while !STOP.load(Ordering::Relaxed) {
        let now = Instant::now();
        if now >= next_lstat {
            match fs::symlink_metadata(listen_path) {
                Ok(cur) if cur.dev() == bound_dev && cur.ino() == bound_ino => {}
                _ => break,
            }
            next_lstat = now + Duration::from_secs(1);
        }

        let mut pfds = Vec::with_capacity(1 + MAX_CLIENTS * 2);
        let mut slot_map = Vec::with_capacity(1 + MAX_CLIENTS * 2);
        let mut side_map = Vec::with_capacity(1 + MAX_CLIENTS * 2);

        pfds.push(PollFd { fd: listen_fd.as_raw_fd(), events: POLLIN, revents: 0 });
        slot_map.push(usize::MAX);
        side_map.push(0u8);

        let mut to_disconnect = Vec::new();
        for (i, slot) in broker.clients.iter_mut().enumerate() {
            if let Some(c) = slot.as_mut() {
                if c.cli_eof && !c.to_up.has_pending() && !c.up_wr_closed {
                    unsafe { sys::shutdown(c.up.as_raw_fd(), SHUT_WR) };
                    c.up_wr_closed = true;
                }
                if c.up_eof && !c.to_cli.has_pending() && !c.cli_wr_closed {
                    unsafe { sys::shutdown(c.cli.as_raw_fd(), SHUT_WR) };
                    c.cli_wr_closed = true;
                }
                if c.cli_wr_closed && c.up_wr_closed {
                    to_disconnect.push(i);
                } else {
                    let mut ev_c = 0;
                    if !c.cli_eof && !c.to_up.has_pending() { ev_c |= POLLIN; }
                    if !c.cli_wr_closed && c.to_cli.has_pending() { ev_c |= POLLOUT; }
                    if ev_c != 0 {
                        pfds.push(PollFd { fd: c.cli.as_raw_fd(), events: ev_c, revents: 0 });
                        slot_map.push(i);
                        side_map.push(0);
                    }
                    let mut ev_u = 0;
                    if !c.up_eof && !c.to_cli.has_pending() { ev_u |= POLLIN; }
                    if !c.up_wr_closed && c.to_up.has_pending() { ev_u |= POLLOUT; }
                    if ev_u != 0 {
                        pfds.push(PollFd { fd: c.up.as_raw_fd(), events: ev_u, revents: 0 });
                        slot_map.push(i);
                        side_map.push(1);
                    }
                }
            }
        }
        for i in to_disconnect {
            broker.disconnect_slot(i);
        }

        let ready = unsafe { sys::poll(pfds.as_mut_ptr(), pfds.len() as _, 1000) };
        if ready < 0 {
            if sys::last_errno() == EINTR {
                continue;
            }
            break;
        }
        if ready == 0 {
            continue;
        }

        if (pfds[0].revents & POLLIN) != 0 {
            loop {
                let cfd_raw = unsafe {
                    sys::accept4(
                        listen_fd.as_raw_fd(),
                        ptr::null_mut(),
                        ptr::null_mut(),
                        SOCK_NONBLOCK | SOCK_CLOEXEC,
                    )
                };
                if cfd_raw < 0 {
                    break;
                }
                let cfd = unsafe { OwnedFd::from_raw_fd(cfd_raw) };
                let Some(idx) = broker.clients.iter().position(|s| s.is_none()) else {
                    continue;
                };
                let Ok(ufd) = sys::connect_unix_stream(upstream_path, true) else {
                    continue;
                };
                let cid = broker.next_client_id;
                broker.next_client_id += 1;
                broker.clients[idx] = Some(ClientConn::new(cid, cfd, ufd));
            }
        }

        for k in 1..pfds.len() {
            let rev = pfds[k].revents;
            if rev == 0 {
                continue;
            }
            let idx = slot_map[k];
            let is_cli = side_map[k] == 0;
            let mut close_it = false;
            let mut actions = Vec::new();

            let owner_snap = broker.owner.as_ref().map(|o| SelectionOwner {
                client_id: o.client_id,
                source_obj_id: o.source_obj_id,
                is_ctrl: o.is_ctrl,
                mimes: o.mimes.clone(),
                generation: o.generation,
            });

            if let Some(c) = broker.clients[idx].as_mut() {
                if (rev & POLLNVAL) != 0 {
                    close_it = true;
                } else {
                    if (rev & (POLLOUT | POLLHUP | POLLERR)) != 0 {
                        let dst_fd = if is_cli { c.cli.as_raw_fd() } else { c.up.as_raw_fd() };
                        let q = if is_cli { &mut c.to_cli } else { &mut c.to_up };
                        if q.has_pending() && matches!(q.flush(dst_fd), FlushRes::Error) {
                            close_it = true;
                        }
                    }
                    if !close_it && (rev & (POLLIN | POLLHUP | POLLERR)) != 0 {
                        let eof = if is_cli { c.cli_eof } else { c.up_eof };
                        if !eof {
                            match pump_client_read(c, is_cli, owner_snap.as_ref(), &mut actions, &mut scratch) {
                                PumpOutcome::Error => close_it = true,
                                PumpOutcome::Eof => {
                                    if is_cli { c.cli_eof = true; } else { c.up_eof = true; }
                                }
                                PumpOutcome::Ok => {}
                            }
                        }
                    }
                    if !close_it {
                        let dst_fd = if is_cli { c.up.as_raw_fd() } else { c.cli.as_raw_fd() };
                        let q = if is_cli { &mut c.to_up } else { &mut c.to_cli };
                        if q.has_pending() && matches!(q.flush(dst_fd), FlushRes::Error) {
                            close_it = true;
                        }
                    }
                    if (rev & POLLERR) != 0 {
                        close_it = true;
                    }
                }
            }
            for act in actions {
                broker.apply_action(act);
            }
            if close_it {
                broker.disconnect_slot(idx);
            }
        }
    }

    drop(broker);
    drop(listen_fd);
    if let Ok(end_meta) = fs::symlink_metadata(listen_path) {
        if end_meta.dev() == bound_dev && end_meta.ino() == bound_ino {
            let _ = fs::remove_file(listen_path);
        }
    }
    0
}

// =============================================================================
// Offline Self-Test Suite (All 8 Mandatory DefCon / Gentoo Hardened Invariants)
// =============================================================================

fn enc_bind(reg_id: u32, gname: u32, iface: &str, ver: u32, new_id: u32) -> Vec<u8> {
    let mut b = Vec::new();
    push_u32_ne(&mut b, reg_id);
    push_u32_ne(&mut b, 0);
    push_u32_ne(&mut b, gname);
    wl_push_string(&mut b, iface);
    push_u32_ne(&mut b, ver);
    push_u32_ne(&mut b, new_id);
    let total = b.len() as u32;
    b[4..8].copy_from_slice(&(total << 16).to_ne_bytes());
    b
}

fn enc_u32_u32(obj: u32, op: u16, a: u32, b_arg: u32) -> Vec<u8> {
    let mut b = Vec::with_capacity(16);
    push_u32_ne(&mut b, obj);
    push_u32_ne(&mut b, (16u32 << 16) | op as u32);
    push_u32_ne(&mut b, a);
    push_u32_ne(&mut b, b_arg);
    b
}

fn drain_chunks_bytes(q: &mut ChunkedOutQueue) -> (Vec<u8>, Vec<OwnedFd>) {
    let mut bytes = Vec::new();
    let mut fds = Vec::new();
    while let Some(mut ch) = q.chunks.pop_front() {
        bytes.extend_from_slice(&ch.data[ch.off..]);
        fds.append(&mut ch.fds);
    }
    q.total_bytes = 0;
    q.total_fds = 0;
    (bytes, fds)
}

fn parse_frames(buf: &[u8]) -> Vec<(u32, u16, Vec<u8>)> {
    let mut out = Vec::new();
    let mut p = 0;
    while p + 8 <= buf.len() {
        let obj = read_u32_ne(buf, p);
        let sz_op = read_u32_ne(buf, p + 4);
        let op = (sz_op & 0xFFFF) as u16;
        let sz = (sz_op >> 16) as usize;
        if sz < 8 || p + sz > buf.len() {
            break;
        }
        out.push((obj, op, buf[p..p + sz].to_vec()));
        p += sz;
    }
    out
}

fn mk_dummy_conn(id: u64) -> Result<ClientConn, String> {
    let (c0, _c1) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    let (u0, _u1) = sys::socketpair_unix(SOCK_CLOEXEC | SOCK_NONBLOCK).map_err(|e| format!("{}", e))?;
    Ok(ClientConn::new(id, c0, u0))
}

pub fn run_self_test() -> Result<(), String> {
    let mut broker = BrokerState::new();
    broker.clients[0] = Some(mk_dummy_conn(1)?);
    broker.clients[1] = Some(mk_dummy_conn(2)?);
    broker.clients[2] = Some(mk_dummy_conn(3)?); // wl-copy / wl-paste ext_data_control client

    // 1. Registry + global allowlist + synthetic injection + placeholder wl_display.sync
    let mut actions = Vec::new();
    {
        let c0 = broker.clients[0].as_mut().unwrap();
        c0.cli_rx.data.extend(enc_u32(1, 1, 2)); // get_registry(2)
        if !process_client_frames(c0, None, &mut actions) {
            return Err("c0 get_registry failed".into());
        }
        let (to_cli, _) = drain_chunks_bytes(&mut c0.to_cli);
        let fs = parse_frames(&to_cli);
        if fs.len() != 3 {
            return Err(format!("expected 3 synthetic globals, got {}", fs.len()));
        }
        let _ = drain_chunks_bytes(&mut c0.to_up);

        // Upstream advertises wl_shm(1), wl_seat(2), AND blocked wl_data_device_manager(3), wp_color_manager_v1(4), zwp_tablet_manager_v2(5)
        c0.up_rx.data.extend(enc_global(2, 1, "wl_shm", 1));
        c0.up_rx.data.extend(enc_global(2, 2, "wl_seat", 7));
        c0.up_rx.data.extend(enc_global(2, 3, "wl_data_device_manager", 3));
        c0.up_rx.data.extend(enc_global(2, 4, "wp_color_manager_v1", 1));
        c0.up_rx.data.extend(enc_global(2, 5, "zwp_tablet_manager_v2", 1));
        if !process_upstream_frames(c0, None) {
            return Err("c0 upstream global filter failed".into());
        }
        let (to_cli2, _) = drain_chunks_bytes(&mut c0.to_cli);
        let kept = parse_frames(&to_cli2);
        if kept.len() != 2 {
            return Err(format!("allowlist failed to strip blocked globals (kept={})", kept.len()));
        }

        // Bind wl_shm(3), wl_seat(4), synthetic wl_data_device_manager(5), data_device(6), data_source(7)
        c0.cli_rx.data.extend(enc_bind(2, 1, "wl_shm", 1, 3));
        c0.cli_rx.data.extend(enc_bind(2, 2, "wl_seat", 7, 4));
        c0.cli_rx.data.extend(enc_bind(2, SYNTH_GLOBAL_DATA_DEV_MGR, "wl_data_device_manager", 3, 5));
        c0.cli_rx.data.extend(enc_u32_u32(5, 1, 6, 4)); // get_data_device(6, seat=4)
        c0.cli_rx.data.extend(enc_u32(5, 0, 7));        // create_data_source(7)
        c0.cli_rx.data.extend(enc_u32(4, 1, 8));        // wl_seat(4).get_keyboard(8)
        c0.cli_rx.data.extend(enc_str(7, 0, "text/plain;charset=utf-8")); // offer mime
        if !process_client_frames(c0, None, &mut actions) {
            return Err("c0 bind/setup failed".into());
        }
        // Verify upstream saw placeholder wl_display.sync(5), sync(6), sync(7) with ZERO ID gaps!
        let (up_b, _) = drain_chunks_bytes(&mut c0.to_up);
        let up_fs = parse_frames(&up_b);
        let sync_ids: Vec<u32> = up_fs.iter().filter(|(o, op, _)| *o == 1 && *op == 0).map(|(_, _, m)| read_u32_ne(m, 8)).collect();
        if sync_ids != vec![5, 6, 7] {
            return Err(format!("placeholder sync IDs mismatch: {:?}", sync_ids));
        }

        // Test fast-destroy race on synthetic source (create 9, destroy 9 BEFORE upstream delete_id(9))
        c0.cli_rx.data.extend(enc_u32(5, 0, 9));
        c0.cli_rx.data.extend(enc_empty(9, 1)); // destroy(9)
        if !process_client_frames(c0, None, &mut actions) {
            return Err("fast destroy failed".into());
        }
        let (early_cli, _) = drain_chunks_bytes(&mut c0.to_cli);
        if !early_cli.is_empty() {
            return Err("premature delete_id emitted before upstream sync ack".into());
        }
        let (sync9_up, _) = drain_chunks_bytes(&mut c0.to_up);
        let sync9_fs = parse_frames(&sync9_up);
        if sync9_fs.len() != 1 || sync9_fs[0].0 != 1 || sync9_fs[0].1 != 0 || read_u32_ne(&sync9_fs[0].2, 8) != 9 {
            return Err("fast destroy did not emit placeholder sync(9)".into());
        }
        // Now upstream sends callback(9).done + delete_id(9) -> done swallowed, delete_id forwarded!
        c0.up_rx.data.extend(enc_u32(9, 0, 0));
        c0.up_rx.data.extend(enc_u32(1, 1, 9));
        // Also ack live placeholder 5 -> both done and delete_id MUST be swallowed!
        c0.up_rx.data.extend(enc_u32(5, 0, 0));
        c0.up_rx.data.extend(enc_u32(1, 1, 5));
        if !process_upstream_frames(c0, None) {
            return Err("upstream placeholder ack failed".into());
        }
        let (after_ack, _) = drain_chunks_bytes(&mut c0.to_cli);
        let ack_fs = parse_frames(&after_ack);
        if ack_fs.len() != 1 || ack_fs[0].0 != 1 || ack_fs[0].1 != 1 || read_u32_ne(&ack_fs[0].2, 8) != 9 {
            return Err(format!("deferred delete_id mismatch: {:?}", ack_fs.len()));
        }

        // Test start_drag cancellation (source=7)
        let mut drag = Vec::new();
        push_u32_ne(&mut drag, 6);
        push_u32_ne(&mut drag, (24u32 << 16) | 0);
        push_u32_ne(&mut drag, 7);
        push_u32_ne(&mut drag, 10);
        push_u32_ne(&mut drag, 0);
        push_u32_ne(&mut drag, 42);
        c0.cli_rx.data.extend(drag);
        if !process_client_frames(c0, None, &mut actions) {
            return Err("start_drag handling failed".into());
        }
        let (drag_up, _) = drain_chunks_bytes(&mut c0.to_up);
        if !drag_up.is_empty() {
            return Err("start_drag leaked upstream".into());
        }
        let (drag_cli, _) = drain_chunks_bytes(&mut c0.to_cli);
        let drag_fs = parse_frames(&drag_cli);
        if drag_fs.len() != 1 || drag_fs[0].0 != 7 || drag_fs[0].1 != 2 {
            return Err("start_drag did not emit wl_data_source.cancelled".into());
        }

        // Give c0 keyboard focus (enter serial=100) and set_selection(7, 100)
        let mut enter = Vec::new();
        push_u32_ne(&mut enter, 8);
        push_u32_ne(&mut enter, (20u32 << 16) | 1);
        push_u32_ne(&mut enter, 100);
        push_u32_ne(&mut enter, 50);
        push_u32_ne(&mut enter, 0);
        c0.up_rx.data.extend(enter);
        if !process_upstream_frames(c0, None) {
            return Err("c0 kbd enter failed".into());
        }
        let _ = drain_chunks_bytes(&mut c0.to_cli);
        c0.cli_rx.data.extend(enc_u32_u32(6, 1, 7, 100)); // set_selection(7, 100)
        if !process_client_frames(c0, None, &mut actions) {
            return Err("c0 set_selection failed".into());
        }
    }
    for act in actions.drain(..) {
        broker.apply_action(act);
    }
    // Drain c0's own focused selection broadcast before testing c1 -> c0 send()
    let _ = drain_chunks_bytes(&mut broker.clients[0].as_mut().unwrap().to_cli);

    // 2. Setup c1 (app B) and c2 (wl-paste via ext_data_control_manager_v1)
    {
        let c1 = broker.clients[1].as_mut().unwrap();
        c1.cli_rx.data.extend(enc_u32(1, 1, 2));
        process_client_frames(c1, broker.owner.as_ref(), &mut actions);
        let _ = drain_chunks_bytes(&mut c1.to_cli);
        c1.up_rx.data.extend(enc_global(2, 1, "wl_shm", 1));
        c1.up_rx.data.extend(enc_global(2, 2, "wl_seat", 7));
        process_upstream_frames(c1, broker.owner.as_ref());
        let _ = drain_chunks_bytes(&mut c1.to_cli);
        c1.cli_rx.data.extend(enc_bind(2, 1, "wl_shm", 1, 3));
        c1.cli_rx.data.extend(enc_bind(2, 2, "wl_seat", 7, 4));
        c1.cli_rx.data.extend(enc_bind(2, SYNTH_GLOBAL_DATA_DEV_MGR, "wl_data_device_manager", 3, 5));
        c1.cli_rx.data.extend(enc_u32_u32(5, 1, 6, 4)); // get_data_device(6, 4)
        c1.cli_rx.data.extend(enc_u32(4, 1, 7));        // get_keyboard(7)
        process_client_frames(c1, broker.owner.as_ref(), &mut actions);
        let _ = drain_chunks_bytes(&mut c1.to_up);
        let _ = drain_chunks_bytes(&mut c1.to_cli);

        // Upstream sends wl_keyboard.enter to c1 -> selection MUST precede enter & start at 0xFF00_0000!
        let mut enter = Vec::new();
        push_u32_ne(&mut enter, 7);
        push_u32_ne(&mut enter, (20u32 << 16) | 1);
        push_u32_ne(&mut enter, 200);
        push_u32_ne(&mut enter, 51);
        push_u32_ne(&mut enter, 0);
        c1.up_rx.data.extend(enter);
        if !process_upstream_frames(c1, broker.owner.as_ref()) {
            return Err("c1 kbd enter failed".into());
        }
        let (ev_b, _) = drain_chunks_bytes(&mut c1.to_cli);
        let evs = parse_frames(&ev_b);
        if evs.len() != 4 || evs[0].1 != 0 || evs[2].1 != 5 || evs[3].0 != 7 {
            return Err(format!("c1 selection-before-enter ordering mismatch (n={})", evs.len()));
        }
        let c1_offer_id = read_u32_ne(&evs[0].2, 8);
        if c1_offer_id != SERVER_ID_BASE {
            return Err(format!("expected sequential offer id 0xFF000000, got {:#x}", c1_offer_id));
        }

        // 3. Interleaved SCM_RIGHTS FD alignment test:
        //    [wl_shm.create_pool(fd0), wl_data_offer.receive(fd1), wl_shm.create_pool(fd2)]
        let (p0r, p0w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
        let (p1r, p1w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
        let (p2r, p2w) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
        unsafe {
            sys::write(p0w.as_raw_fd(), b"SHM0".as_ptr() as *const c_void, 4);
            sys::write(p2w.as_raw_fd(), b"SHM2".as_ptr() as *const c_void, 4);
        }
        drop((p0w, p2w));

        c1.cli_rx.data.extend(enc_u32_u32(3, 0, 20, 4096)); // wl_shm.create_pool(20, fd0, 4096)
        c1.cli_rx.data.extend(enc_str(c1_offer_id, 1, "text/plain;charset=utf-8")); // receive(mime, fd1)
        c1.cli_rx.data.extend(enc_u32_u32(3, 0, 21, 4096)); // wl_shm.create_pool(21, fd2, 4096)
        c1.cli_rx.fds.push_back(p0r);
        c1.cli_rx.fds.push_back(p1w);
        c1.cli_rx.fds.push_back(p2r);
        if !process_client_frames(c1, broker.owner.as_ref(), &mut actions) {
            return Err("interleaved SCM_RIGHTS processing failed".into());
        }
        let (_, up_fds) = drain_chunks_bytes(&mut c1.to_up);
        if up_fds.len() != 2 {
            return Err(format!("expected 2 shm FDs upstream, got {}", up_fds.len()));
        }
        let mut b0 = [0u8; 4];
        let mut b2 = [0u8; 4];
        unsafe {
            sys::read(up_fds[0].as_raw_fd(), b0.as_mut_ptr() as *mut c_void, 4);
            sys::read(up_fds[1].as_raw_fd(), b2.as_mut_ptr() as *mut c_void, 4);
        }
        if &b0 != b"SHM0" || &b2 != b"SHM2" {
            return Err("SCM_RIGHTS FD misalignment on interleaved shm/receive".into());
        }

        // Apply receive action -> owner c0 receives send(mime, p1w), writes "HELLO_CLIP", closes -> p1r reads it!
        drop(up_fds);
        for act in actions.drain(..) {
            broker.apply_action(act);
        }
        let c0 = broker.clients[0].as_mut().unwrap();
        let (send_b, send_fds) = drain_chunks_bytes(&mut c0.to_cli);
        if send_fds.len() != 1 || parse_frames(&send_b).first().map(|f| (f.0, f.1)) != Some((7, 1)) {
            return Err("owner did not receive wl_data_source.send with pipe FD".into());
        }
        unsafe { sys::write(send_fds[0].as_raw_fd(), b"HELLO_CLIP".as_ptr() as *const c_void, 10); }
        drop(send_fds);
        let mut clip_rx = [0u8; 16];
        let nr = unsafe { sys::read(p1r.as_raw_fd(), clip_rx.as_mut_ptr() as *mut c_void, 16) };
        if nr != 10 || &clip_rx[..10] != b"HELLO_CLIP" {
            return Err("interleaved clipboard pipe payload mismatch".into());
        }

        // 4. Server-ID recycling on offer.destroy (must NOT emit delete_id, next alloc reuses 0xFF00_0000)
        let c1 = broker.clients[1].as_mut().unwrap();
        c1.cli_rx.data.extend(enc_empty(c1_offer_id, 2)); // wl_data_offer.destroy
        process_client_frames(c1, broker.owner.as_ref(), &mut actions);
        let (no_del, _) = drain_chunks_bytes(&mut c1.to_cli);
        if !no_del.is_empty() || c1.alloc_server_id() != Some(SERVER_ID_BASE) {
            return Err("server-ID recycle check failed".into());
        }
    }

    // 5. Unfocused ext_data_control_manager_v1 (wl-paste) gets selection immediately + owner disconnect broadcasts selection(0)
    {
        let c2 = broker.clients[2].as_mut().unwrap();
        c2.cli_rx.data.extend(enc_u32(1, 1, 2));
        process_client_frames(c2, broker.owner.as_ref(), &mut actions);
        let _ = drain_chunks_bytes(&mut c2.to_cli);
        c2.cli_rx.data.extend(enc_bind(2, SYNTH_GLOBAL_EXT_DATA_CTRL, "ext_data_control_manager_v1", 1, 3));
        c2.cli_rx.data.extend(enc_u32_u32(3, 1, 4, 99)); // get_data_device(4, seat)
        if !process_client_frames(c2, broker.owner.as_ref(), &mut actions) {
            return Err("c2 ext_data_control setup failed".into());
        }
        let (c2_b, _) = drain_chunks_bytes(&mut c2.to_cli);
        let c2_fs = parse_frames(&c2_b);
        if c2_fs.len() != 3 || c2_fs[2].0 != 4 || c2_fs[2].1 != 1 || read_u32_ne(&c2_fs[2].2, 8) != SERVER_ID_BASE {
            return Err("unfocused ext_data_control client did not receive active selection".into());
        }
        let stale_offer = SERVER_ID_BASE;
        // Owner c0 disconnects -> c2 receives selection(0) and receive() on stale_offer yields immediate EOF
        broker.disconnect_slot(0);
        let c2 = broker.clients[2].as_mut().unwrap();
        let (clr_b, _) = drain_chunks_bytes(&mut c2.to_cli);
        let clr_fs = parse_frames(&clr_b);
        if clr_fs.len() != 1 || clr_fs[0].1 != 1 || read_u32_ne(&clr_fs[0].2, 8) != 0 {
            return Err("owner disconnect did not broadcast selection(0)".into());
        }
        let (sr, sw) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
        c2.cli_rx.data.extend(enc_str(stale_offer, 0, "text/plain;charset=utf-8"));
        c2.cli_rx.fds.push_back(sw);
        process_client_frames(c2, broker.owner.as_ref(), &mut actions);
        for act in actions.drain(..) {
            broker.apply_action(act);
        }
        let mut eof_buf = [0u8; 4];
        let eof_n = unsafe { sys::read(sr.as_raw_fd(), eof_buf.as_mut_ptr() as *mut c_void, 4) };
        if eof_n != 0 {
            return Err("stale offer receive did not yield immediate EOF".into());
        }
    }

    // 6. Direct bind on blocked upstream global (wl_data_device_manager name=3) must fail closed
    {
        let c1 = broker.clients[1].as_mut().unwrap();
        c1.cli_rx.data.extend(enc_bind(2, 3, "wl_data_device_manager", 3, 99));
        if process_client_frames(c1, broker.owner.as_ref(), &mut actions) {
            return Err("direct bind of blocked upstream global was not rejected".into());
        }
    }

    // 7. Same-batch create_data_source(new) + set_selection(new) + destroy(old) must NOT emit
    //    wl_data_source.cancelled AFTER wl_display.delete_id(old).
    {
        let mut b2 = BrokerState::new();
        b2.clients[0] = Some(mk_dummy_conn(10)?);
        let mut acts = Vec::new();
        {
            let c = b2.clients[0].as_mut().unwrap();
            c.cli_rx.data.extend(enc_u32(1, 1, 2)); // get_registry(2)
            c.cli_rx.data.extend(enc_bind(2, SYNTH_GLOBAL_DATA_DEV_MGR, "wl_data_device_manager", 3, 3));
            c.cli_rx.data.extend(enc_u32_u32(3, 1, 4, 99)); // get_data_device(4, seat=99)
            c.cli_rx.data.extend(enc_u32(3, 0, 7));         // create_data_source(7)
            c.cli_rx.data.extend(enc_str(7, 0, "text/plain"));
            c.has_kbd_focus = true;
            c.record_serial(1);
            c.cli_rx.data.extend(enc_u32_u32(4, 1, 7, 1));  // set_selection(7, serial=1)
            process_client_frames(c, b2.owner.as_ref(), &mut acts);
            // Upstream finishes placeholder sync for source 7
            c.up_rx.data.extend(enc_u32(1, 1, 7));
            process_upstream_frames(c, b2.owner.as_ref());
            let _ = drain_chunks_bytes(&mut c.to_cli);
        }
        for act in acts.drain(..) { b2.apply_action(act); }
        {
            let c = b2.clients[0].as_mut().unwrap();
            let _ = drain_chunks_bytes(&mut c.to_cli);
            // Same-batch replace + destroy(7)
            c.record_serial(2);
            c.cli_rx.data.extend(enc_u32(3, 0, 11));        // create_data_source(11)
            c.cli_rx.data.extend(enc_str(11, 0, "text/plain"));
            c.cli_rx.data.extend(enc_u32_u32(4, 1, 11, 2)); // set_selection(11, serial=2)
            c.cli_rx.data.extend(enc_empty(7, 1));          // wl_data_source(7).destroy()
            if !process_client_frames(c, b2.owner.as_ref(), &mut acts) {
                return Err("same-batch replace+destroy processing failed".into());
            }
        }
        for act in acts.drain(..) { b2.apply_action(act); }
        let c = b2.clients[0].as_mut().unwrap();
        let (out_b, _) = drain_chunks_bytes(&mut c.to_cli);
        let frames = parse_frames(&out_b);
        if !frames.iter().any(|f| f.0 == 1 && f.1 == 1 && read_u32_ne(&f.2, 8) == 7) {
            return Err("expected delete_id(7) on destroy".into());
        }
        if frames.iter().any(|f| f.0 == 7 && f.1 == 2) {
            return Err("emitted wl_data_source(7).cancelled AFTER delete_id(7)".into());
        }
    }

    // 8. wl_keyboard.release followed by in-flight upstream wl_keyboard.keymap (1 FD) must pop
    //    and forward the FD cleanly, then retire dying_kbd_ids on upstream delete_id.
    {
        let mut c = mk_dummy_conn(11)?;
        let mut acts = Vec::new();
        c.seat_ids.push(5);
        c.cli_rx.data.extend(enc_u32(5, 1, 6)); // wl_seat.get_keyboard(6)
        c.cli_rx.data.extend(enc_empty(6, 0));  // wl_keyboard(6).release()
        if !process_client_frames(&mut c, None, &mut acts) {
            return Err("keyboard get+release failed".into());
        }
        if !c.kbd_ids.is_empty() || c.dying_kbd_ids != vec![6] {
            return Err("released keyboard was not moved to dying_kbd_ids".into());
        }
        let (kr, _kw) = sys::pipe2_cloexec().map_err(|e| format!("{}", e))?;
        let mut km = Vec::new();
        km.extend_from_slice(&6u32.to_ne_bytes());
        km.extend_from_slice(&((16u32 << 16) | 0u32).to_ne_bytes());
        km.extend_from_slice(&1u32.to_ne_bytes());    // format
        km.extend_from_slice(&4096u32.to_ne_bytes()); // size
        c.up_rx.data.extend(km);
        c.up_rx.fds.push_back(kr);
        c.up_rx.data.extend(enc_u32(1, 1, 6));        // wl_display.delete_id(6)
        if !process_upstream_frames(&mut c, None) {
            return Err("in-flight keymap after keyboard.release failed".into());
        }
        if !c.up_rx.fds.is_empty() || !c.dying_kbd_ids.is_empty() {
            return Err("in-flight keymap FD was orphaned or dying_kbd_ids not retired".into());
        }
        let (_, kfds) = drain_chunks_bytes(&mut c.to_cli);
        if kfds.len() != 1 {
            return Err(format!("expected 1 forwarded keymap FD, got {}", kfds.len()));
        }
    }

    Ok(())
}
