#!/usr/bin/env python3
"""Generate deterministic Wayland wire opcode, FD-accounting, and allowlist tables
from real upstream XML protocol definitions (`wayland.xml`, `wayland-protocols`,
and `wlr-protocols`) into `rust/crates/kikko-wl-proto/src/generated.rs`.

Zero third-party Python packages (stdlib only). Fails closed if any allowlisted
interface is missing from real XML or introduces an unexpected FD or server
`new_id` event inside the non-clipboard allowlist transitive closure.
"""

import argparse
import difflib
import glob
import hashlib
import os
import sys
import xml.etree.ElementTree as ET

# Core Host allowlist for `kikko-wayland-relay --allowlist` (25 audited globals).
# Excludes color-management (ICC -> lcms2), xdg_activation, idle/shortcuts inhibit,
# layer-shell, screencopy, virtual-input, foreign-toplevel, and all GPU/DMABUF globals.
HOST_CORE_ALLOWLIST = [
    "wl_compositor",
    "wl_subcompositor",
    "wl_shm",
    "wl_output",
    "wl_seat",
    "xdg_wm_base",
    "zxdg_decoration_manager_v1",
    "zxdg_output_manager_v1",
    "xdg_wm_dialog_v1",
    "xdg_toplevel_icon_manager_v1",
    "wp_viewporter",
    "wp_fractional_scale_manager_v1",
    "wp_presentation",
    "wp_single_pixel_buffer_manager_v1",
    "wp_alpha_modifier_v1",
    "wp_tearing_control_manager_v1",
    "wp_cursor_shape_manager_v1",
    "zwp_relative_pointer_manager_v1",
    "zwp_pointer_constraints_v1",
    "zwp_pointer_gestures_v1",
    "zwp_text_input_manager_v3",
    "zwp_text_input_manager_v1",
    "wp_content_type_manager_v1",
    "zwp_primary_selection_device_manager_v1",
    "wl_data_device_manager",
]

# Clipboard/selection globals stripped when Host `--no-clipboard` is active.
# Note: `gtk_primary_selection_device_manager` is a legacy out-of-tree GTK global
# blocked defensively even though it is absent from upstream `wayland-protocols`.
CLIPBOARD_BLOCKLIST = [
    "wl_data_device_manager",
    "zwp_primary_selection_device_manager_v1",
    "gtk_primary_selection_device_manager",
    "zwlr_data_control_manager_v1",
    "ext_data_control_manager_v1",
]

# GPU / DMABUF / DRM lease globals stripped when Host `--no-gpu` is active.
# `wl_drm` and `wl_drm_lease_device_v1` are legacy Mesa/out-of-tree globals blocked defensively.
GPU_BLOCKLIST = [
    "zwp_linux_dmabuf_v1",
    "wl_drm",
    "wp_linux_drm_syncobj_manager_v1",
    "zwp_linux_explicit_synchronization_v1",
    "wp_drm_lease_device_v1",
    "wl_drm_lease_device_v1",
]

# Guest `wl_clip.rs` upstream allowlist: exact Host non-clipboard core allowlist.
# Guaranteed by XML closure verification below to contain ONLY:
#   - Client->Server FD request: `wl_shm.create_pool` (op 0, 1 fd)
#   - Server->Client FD event:   `wl_keyboard.keymap` (op 0, 1 fd)
#   - Zero server-allocated `new_id` events
GUEST_UPSTREAM_ALLOWLIST = [
    i for i in HOST_CORE_ALLOWLIST if i not in CLIPBOARD_BLOCKLIST
]

# Tracked interfaces emitted as strongly-typed Rust opcode/length/FD modules.
TRACKED_INTERFACES = [
    "wl_display",
    "wl_registry",
    "wl_callback",
    "wl_shm",
    "wl_seat",
    "wl_keyboard",
    "wl_pointer",
    "wl_touch",
    "wl_data_device_manager",
    "wl_data_device",
    "wl_data_source",
    "wl_data_offer",
    "xdg_wm_base",
    "xdg_surface",
    "xdg_toplevel",
    "wp_security_context_manager_v1",
    "wp_security_context_v1",
    "ext_data_control_manager_v1",
    "ext_data_control_device_v1",
    "ext_data_control_source_v1",
    "ext_data_control_offer_v1",
    "zwlr_data_control_manager_v1",
    "zwlr_data_control_device_v1",
    "zwlr_data_control_source_v1",
    "zwlr_data_control_offer_v1",
]

EXPECTED_NON_CLIP_REQ_FDS = {("wl_shm", "create_pool"): 1}
EXPECTED_NON_CLIP_EV_FDS = {("wl_keyboard", "keymap"): 1}


def load_xml_interfaces(wayland_xml, protocols_dir, wlr_dir):
    ifaces = {}
    source_files = {}

    def ingest(path, logical_name):
        with open(path, "rb") as f:
            raw = f.read()
        digest = hashlib.sha256(raw).hexdigest()
        tree = ET.fromstring(raw)
        for iface in tree.findall("interface"):
            name = iface.attrib["name"]
            ver = int(iface.attrib.get("version", "1"))
            if name in ifaces:
                prev_name, _, prev_el = ifaces[name]
                prev_ver = int(prev_el.attrib.get("version", "1"))
                # Prefer stable > staging > unstable (or higher version when graduated).
                if prev_name.startswith("wayland-protocols/stable/") or prev_ver >= ver:
                    continue
            ifaces[name] = (logical_name, digest, iface)
            source_files[logical_name] = digest

    if not os.path.isfile(wayland_xml):
        raise RuntimeError(f"missing wayland.xml: {wayland_xml}")
    ingest(wayland_xml, "wayland/wayland.xml")

    for prefix, root in [("wayland-protocols", protocols_dir), ("wlr-protocols", wlr_dir)]:
        if not os.path.isdir(root):
            raise RuntimeError(f"missing protocol directory: {root}")
        for p in sorted(glob.glob(os.path.join(root, "**", "*.xml"), recursive=True)):
            rel = f"{prefix}/{os.path.relpath(p, root)}"
            ingest(p, rel)

    return ifaces, source_files


def fixed_wire_size(msg_el):
    """Return exact wire frame byte size if message has only fixed-size args, else None.
    Note: `fd` consumes 0 wire bytes (transferred via SCM_RIGHTS); `new_id` without
    an `interface` attribute carries dynamic string+u32+u32 (variable length).
    """
    total = 8  # object_id (4) + (size << 16 | opcode) (4)
    for arg in msg_el.findall("arg"):
        t = arg.attrib["type"]
        if t in ("int", "uint", "fixed", "object"):
            total += 4
        elif t == "new_id":
            if "interface" not in arg.attrib:
                return None
            total += 4
        elif t == "fd":
            pass
        elif t in ("string", "array"):
            return None
        else:
            raise RuntimeError(f"unknown Wayland XML arg type: {t}")
    return total


def verify_allowlist_invariants(ifaces):
    # 1. Every allowlisted global must exist in upstream XML (prevents typos like xdg_output_manager_v1).
    for name in HOST_CORE_ALLOWLIST:
        if name not in ifaces:
            raise RuntimeError(f"HOST_CORE_ALLOWLIST interface '{name}' not found in upstream Wayland XML!")
    for name in TRACKED_INTERFACES:
        if name not in ifaces:
            raise RuntimeError(f"TRACKED_INTERFACES entry '{name}' not found in upstream Wayland XML!")

    # 2. Prove transitive closure of non-clipboard allowlist has ONLY audited FD messages
    #    and ZERO server-allocated `new_id` events.
    seen = set()
    queue = list(GUEST_UPSTREAM_ALLOWLIST)
    while queue:
        cur = queue.pop(0)
        if cur in seen:
            continue
        if cur not in ifaces:
            raise RuntimeError(f"transitive interface '{cur}' missing from XMLs")
        seen.add(cur)
        _, _, el = ifaces[cur]
        for tag in ("request", "event"):
            for m in el.findall(tag):
                for a in m.findall("arg"):
                    if "interface" in a.attrib:
                        queue.append(a.attrib["interface"])

    found_req_fds = {}
    found_ev_fds = {}
    for name in sorted(seen):
        _, _, el = ifaces[name]
        for tag in ("request", "event"):
            for m in el.findall(tag):
                mname = m.attrib["name"]
                fd_cnt = sum(1 for a in m.findall("arg") if a.attrib["type"] == "fd")
                if fd_cnt > 0:
                    if tag == "request":
                        found_req_fds[(name, mname)] = fd_cnt
                    else:
                        found_ev_fds[(name, mname)] = fd_cnt
                if tag == "event" and any(a.attrib["type"] == "new_id" for a in m.findall("arg")):
                    raise RuntimeError(
                        f"unexpected server-allocated new_id event in non-clipboard allowlist: {name}.{mname}"
                    )

    if found_req_fds != EXPECTED_NON_CLIP_REQ_FDS:
        raise RuntimeError(
            f"non-clipboard allowlist C->S FD closure drifted! expected={EXPECTED_NON_CLIP_REQ_FDS}, got={found_req_fds}"
        )
    if found_ev_fds != EXPECTED_NON_CLIP_EV_FDS:
        raise RuntimeError(
            f"non-clipboard allowlist S->C FD closure drifted! expected={EXPECTED_NON_CLIP_EV_FDS}, got={found_ev_fds}"
        )
    return len(seen)


def render_rust(ifaces, transitive_count):
    used_sources = {}
    for name in set(HOST_CORE_ALLOWLIST) | set(TRACKED_INTERFACES):
        src, dig, _ = ifaces[name]
        used_sources[src] = dig

    lines = [
        "// @generated by scripts/gen-wl-proto.py from upstream Wayland XML specifications.",
        "// DO NOT EDIT BY HAND — regenerate via `scripts/gen-wl-proto.py`.",
        "//",
        f"// Audited non-clipboard transitive interface closure: {transitive_count} interfaces",
        "// Proven C->S non-clipboard FD requests: wl_shm.create_pool (1 fd)",
        "// Proven S->C non-clipboard FD events:   wl_keyboard.keymap (1 fd)",
        "// Proven server-allocated new_id events in non-clipboard closure: 0",
        "//",
        "// Upstream XML SHA-256 provenance:",
    ]
    for src in sorted(used_sources):
        lines.append(f"//   {used_sources[src]}  {src}")
    lines.append("")
    lines.append("#![allow(dead_code)]")
    lines.append("")

    def emit_list(const_name, doc, items):
        lines.append(f"/// {doc}")
        lines.append(f"pub const {const_name}: &[&str] = &[")
        for it in items:
            lines.append(f'    "{it}",')
        lines.append("];")
        lines.append("")

    emit_list(
        "HOST_CORE_ALLOWLIST",
        "XML-verified Host Wayland core global allowlist (`kikko-wayland-relay --allowlist`).",
        HOST_CORE_ALLOWLIST,
    )
    emit_list(
        "GUEST_UPSTREAM_ALLOWLIST",
        "XML-verified Guest upstream global allowlist (`wl_clip.rs`; exact Host non-clipboard core).",
        GUEST_UPSTREAM_ALLOWLIST,
    )
    emit_list(
        "CLIPBOARD_BLOCKLIST",
        "Clipboard and primary-selection globals stripped by Host `--no-clipboard`.",
        CLIPBOARD_BLOCKLIST,
    )
    emit_list(
        "GPU_BLOCKLIST",
        "GPU, DMABUF, explicit-sync, and DRM-lease globals stripped by Host `--no-gpu`.",
        GPU_BLOCKLIST,
    )

    lines.extend([
        "#[inline]",
        "pub fn is_host_core_allowed(iface: &str) -> bool {",
        "    HOST_CORE_ALLOWLIST.contains(&iface)",
        "}",
        "",
        "#[inline]",
        "pub fn is_guest_upstream_allowed(iface: &str) -> bool {",
        "    GUEST_UPSTREAM_ALLOWLIST.contains(&iface)",
        "}",
        "",
        "#[inline]",
        "pub fn is_clipboard_interface(iface: &str) -> bool {",
        "    CLIPBOARD_BLOCKLIST.contains(&iface)",
        "}",
        "",
        "#[inline]",
        "pub fn is_gpu_interface(iface: &str) -> bool {",
        "    GPU_BLOCKLIST.contains(&iface)",
        "}",
        "",
    ])

    for name in TRACKED_INTERFACES:
        src, _, el = ifaces[name]
        ver = int(el.attrib["version"])
        lines.append(f"/// Generated from `{src}` (`{name}` v{ver}).")
        lines.append(f"pub mod {name} {{")
        lines.append(f'    pub const INTERFACE: &str = "{name}";')
        lines.append(f"    pub const MAX_VERSION: u32 = {ver};")
        for idx, req in enumerate(el.findall("request")):
            rname = req.attrib["name"].upper()
            fds = sum(1 for a in req.findall("arg") if a.attrib["type"] == "fd")
            fsz = fixed_wire_size(req)
            lines.append(f"    pub const REQ_{rname}: u16 = {idx};")
            if fsz is not None:
                lines.append(f"    pub const REQ_{rname}_SIZE: usize = {fsz};")
            if fds > 0:
                lines.append(f"    pub const REQ_{rname}_FDS: usize = {fds};")
        for idx, ev in enumerate(el.findall("event")):
            ename = ev.attrib["name"].upper()
            fds = sum(1 for a in ev.findall("arg") if a.attrib["type"] == "fd")
            fsz = fixed_wire_size(ev)
            lines.append(f"    pub const EV_{ename}: u16 = {idx};")
            if fsz is not None:
                lines.append(f"    pub const EV_{ename}_SIZE: usize = {fsz};")
            if fds > 0:
                lines.append(f"    pub const EV_{ename}_FDS: usize = {fds};")
        lines.append("}")
        lines.append("")

    # Compile-time proof that ext_data_control_v1 and zwlr_data_control_v1 are wire-identical.
    lines.extend([
        "// Compile-time wire-equality proof between ext_data_control_v1 and zwlr_data_control_v1.",
        "const _: () = {",
        "    assert!(ext_data_control_manager_v1::REQ_CREATE_DATA_SOURCE == zwlr_data_control_manager_v1::REQ_CREATE_DATA_SOURCE);",
        "    assert!(ext_data_control_manager_v1::REQ_GET_DATA_DEVICE == zwlr_data_control_manager_v1::REQ_GET_DATA_DEVICE);",
        "    assert!(ext_data_control_manager_v1::REQ_DESTROY == zwlr_data_control_manager_v1::REQ_DESTROY);",
        "    assert!(ext_data_control_device_v1::REQ_SET_SELECTION == zwlr_data_control_device_v1::REQ_SET_SELECTION);",
        "    assert!(ext_data_control_device_v1::REQ_DESTROY == zwlr_data_control_device_v1::REQ_DESTROY);",
        "    assert!(ext_data_control_device_v1::REQ_SET_PRIMARY_SELECTION == zwlr_data_control_device_v1::REQ_SET_PRIMARY_SELECTION);",
        "    assert!(ext_data_control_device_v1::EV_DATA_OFFER == zwlr_data_control_device_v1::EV_DATA_OFFER);",
        "    assert!(ext_data_control_device_v1::EV_SELECTION == zwlr_data_control_device_v1::EV_SELECTION);",
        "    assert!(ext_data_control_device_v1::EV_FINISHED == zwlr_data_control_device_v1::EV_FINISHED);",
        "    assert!(ext_data_control_device_v1::EV_PRIMARY_SELECTION == zwlr_data_control_device_v1::EV_PRIMARY_SELECTION);",
        "    assert!(ext_data_control_source_v1::REQ_OFFER == zwlr_data_control_source_v1::REQ_OFFER);",
        "    assert!(ext_data_control_source_v1::REQ_DESTROY == zwlr_data_control_source_v1::REQ_DESTROY);",
        "    assert!(ext_data_control_source_v1::EV_SEND == zwlr_data_control_source_v1::EV_SEND);",
        "    assert!(ext_data_control_source_v1::EV_CANCELLED == zwlr_data_control_source_v1::EV_CANCELLED);",
        "    assert!(ext_data_control_offer_v1::REQ_RECEIVE == zwlr_data_control_offer_v1::REQ_RECEIVE);",
        "    assert!(ext_data_control_offer_v1::REQ_DESTROY == zwlr_data_control_offer_v1::REQ_DESTROY);",
        "    assert!(ext_data_control_offer_v1::EV_OFFER == zwlr_data_control_offer_v1::EV_OFFER);",
        "};",
        "",
    ])
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description="Generate or verify kikko-wl-proto tables from Wayland XMLs.")
    ap.add_argument("--wayland-xml", required=True, help="Path to wayland.xml (from wayland-scanner)")
    ap.add_argument("--protocols-dir", required=True, help="Path to wayland-protocols share/wayland-protocols dir")
    ap.add_argument("--wlr-dir", required=True, help="Path to wlr-protocols share/wlr-protocols dir")
    ap.add_argument("--out", required=True, help="Target Rust file (rust/crates/kikko-wl-proto/src/generated.rs)")
    ap.add_argument("--check", action="store_true", help="Fail non-zero if --out differs by even 1 byte")
    args = ap.parse_args()

    ifaces, _ = load_xml_interfaces(args.wayland_xml, args.protocols_dir, args.wlr_dir)
    transitive_count = verify_allowlist_invariants(ifaces)
    rendered = render_rust(ifaces, transitive_count)

    if args.check:
        if not os.path.isfile(args.out):
            sys.stderr.write(f"FAIL: missing generated file: {args.out}\n")
            return 1
        with open(args.out, "r", encoding="utf-8") as f:
            existing = f.read()
        if existing != rendered:
            diff = "".join(difflib.unified_diff(
                existing.splitlines(keepends=True),
                rendered.splitlines(keepends=True),
                fromfile=args.out,
                tofile="<generated>",
            ))
            sys.stderr.write(f"FAIL: {args.out} drifted from upstream Wayland XMLs:\n{diff}\n")
            return 1
        print(f"[PASS] kikko-wl-proto: {args.out} matches upstream Wayland XMLs byte-for-byte ({transitive_count} transitive non-clip interfaces audited).")
        return 0

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", encoding="utf-8") as f:
        f.write(rendered)
    print(f"[OK] Generated {args.out} ({transitive_count} transitive non-clip interfaces audited).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
