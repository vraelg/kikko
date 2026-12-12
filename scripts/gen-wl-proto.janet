#!/usr/bin/env janet
# scripts/gen-wl-proto.janet
# Generate and verify deterministic Wayland wire opcode, FD-accounting, and
# allowlist tables from real upstream XML protocol definitions (`wayland.xml`,
# `wayland-protocols`, and `wlr-protocols`) into
# `rust/crates/kikko-wl-proto/src/generated.rs`.
#
# Zero external dependencies (pure Janet stdlib + `sha256sum`, standalone so it
# runs directly inside Nix `pkgs/ipc-helpers.nix` `checkPhase`). Fails closed on
# malformed XML, DTD/ENTITY/CDATA directives, duplicate attributes, missing
# allowlisted interfaces, unexpected FDs, server-allocated `new_id` events, or
# untyped `new_id` args inside the audited non-clipboard closure.

# Core Host allowlist for `kikko-wayland-relay --allowlist` (25 audited globals).
(def- host-core-allowlist
  ["wl_compositor"
   "wl_subcompositor"
   "wl_shm"
   "wl_output"
   "wl_seat"
   "xdg_wm_base"
   "zxdg_decoration_manager_v1"
   "zxdg_output_manager_v1"
   "xdg_wm_dialog_v1"
   "xdg_toplevel_icon_manager_v1"
   "wp_viewporter"
   "wp_fractional_scale_manager_v1"
   "wp_presentation"
   "wp_single_pixel_buffer_manager_v1"
   "wp_alpha_modifier_v1"
   "wp_tearing_control_manager_v1"
   "wp_cursor_shape_manager_v1"
   "zwp_relative_pointer_manager_v1"
   "zwp_pointer_constraints_v1"
   "zwp_pointer_gestures_v1"
   "zwp_text_input_manager_v3"
   "zwp_text_input_manager_v1"
   "wp_content_type_manager_v1"
   "zwp_primary_selection_device_manager_v1"
   "wl_data_device_manager"])

# Clipboard/selection globals stripped when Host `--no-clipboard` is active.
(def- clipboard-blocklist
  ["wl_data_device_manager"
   "zwp_primary_selection_device_manager_v1"
   "gtk_primary_selection_device_manager"
   "zwlr_data_control_manager_v1"
   "ext_data_control_manager_v1"])

# GPU / DMABUF / DRM lease globals stripped when Host `--no-gpu` is active.
(def- gpu-blocklist
  ["zwp_linux_dmabuf_v1"
   "wl_drm"
   "wp_linux_drm_syncobj_manager_v1"
   "zwp_linux_explicit_synchronization_v1"
   "wp_drm_lease_device_v1"
   "wl_drm_lease_device_v1"])

(def- clipboard-set
  (let [t @{}] (each x clipboard-blocklist (put t x true)) t))

# Guest `wl_clip.rs` upstream allowlist: exact Host non-clipboard core allowlist.
(def- guest-upstream-allowlist
  (filter |(not (get clipboard-set $)) host-core-allowlist))

# Tracked interfaces emitted as strongly-typed Rust opcode/length/FD modules.
(def- tracked-interfaces
  ["wl_display"
   "wl_registry"
   "wl_callback"
   "wl_shm"
   "wl_seat"
   "wl_keyboard"
   "wl_pointer"
   "wl_touch"
   "wl_data_device_manager"
   "wl_data_device"
   "wl_data_source"
   "wl_data_offer"
   "xdg_wm_base"
   "xdg_surface"
   "xdg_toplevel"
   "wp_security_context_manager_v1"
   "wp_security_context_v1"
   "ext_data_control_manager_v1"
   "ext_data_control_device_v1"
   "ext_data_control_source_v1"
   "ext_data_control_offer_v1"
   "zwlr_data_control_manager_v1"
   "zwlr_data_control_device_v1"
   "zwlr_data_control_source_v1"
   "zwlr_data_control_offer_v1"])

(def- expected-non-clip-req-fds {"wl_shm.create_pool" 1})
(def- expected-non-clip-ev-fds  {"wl_keyboard.keymap" 1})

# =============================================================================
# Strict Fail-Closed Wayland XML Parser (Zero External Dependencies)
# =============================================================================

(defn- xml-ws?
  [b]
  (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\n")) (= b (chr "\r"))))

(defn- xml-name-char?
  [b]
  (or (and (>= b (chr "a")) (<= b (chr "z")))
      (and (>= b (chr "A")) (<= b (chr "Z")))
      (and (>= b (chr "0")) (<= b (chr "9")))
      (= b (chr "_")) (= b (chr "-")) (= b (chr ".")) (= b (chr ":"))))

(defn- xml-unescape
  [s label]
  (if (not (string/find "&" s))
    s
    (do
      (def out @"")
      (def n (length s))
      (var i 0)
      (while (< i n)
        (if (= (get s i) (chr "&"))
          (do
            (def semi (string/find ";" s i))
            (when (nil? semi) (error (string label ": unterminated XML entity reference")))
            (def ent (string/slice s (+ i 1) semi))
            (case ent
              "amp"  (buffer/push-byte out (chr "&"))
              "lt"   (buffer/push-byte out (chr "<"))
              "gt"   (buffer/push-byte out (chr ">"))
              "quot" (buffer/push-byte out (chr "\""))
              "apos" (buffer/push-byte out (chr "'"))
              (error (string label ": unsupported XML entity '&" ent ";'")))
            (set i (+ semi 1)))
          (do
            (buffer/push-byte out (get s i))
            (++ i))))
      (string out))))

(defn parse-xml
  "Strictly parse a Wayland XML document into {:tag string :attrs table :children array}.
   Fails closed on DTD/ENTITY/CDATA directives, duplicate attributes, unclosed/mismatched tags,
   or trailing garbage."
  [raw label]
  (def n (length raw))
  (var i 0)

  (defn skip-ws []
    (while (and (< i n) (xml-ws? (get raw i))) (++ i)))

  (defn starts-at? [pat]
    (and (<= (+ i (length pat)) n)
         (= (string/slice raw i (+ i (length pat))) pat)))

  (defn skip-misc []
    (var progressed true)
    (while progressed
      (set progressed false)
      (skip-ws)
      (cond
        (starts-at? "<!--")
        (do
          (def end-idx (string/find "-->" raw (+ i 4)))
          (when (nil? end-idx) (error (string label ": unterminated XML comment")))
          (set i (+ end-idx 3))
          (set progressed true))

        (starts-at? "<?")
        (do
          (def end-idx (string/find "?>" raw (+ i 2)))
          (when (nil? end-idx) (error (string label ": unterminated XML processing instruction")))
          (set i (+ end-idx 2))
          (set progressed true))

        (or (starts-at? "<!DOCTYPE") (starts-at? "<!ENTITY") (starts-at? "<![CDATA[") (starts-at? "<!"))
        (error (string label ": disallowed XML declaration/DTD/CDATA directive at byte " i)))))

  (defn read-name []
    (def start i)
    (while (and (< i n) (xml-name-char? (get raw i))) (++ i))
    (when (= i start) (error (string label ": expected XML name at byte " i)))
    (string/slice raw start i))

  (defn parse-elem []
    (when (or (>= i n) (not= (get raw i) (chr "<")))
      (error (string label ": expected '<' at byte " i)))
    (++ i)
    (def tag (read-name))
    (def attrs @{})
    (var self-close false)
    (while true
      (skip-ws)
      (when (>= i n) (error (string label ": unexpected EOF inside <" tag ">")))
      (cond
        (starts-at? "/>")
        (do (+= i 2) (set self-close true) (break))

        (= (get raw i) (chr ">"))
        (do (++ i) (break))

        (do
          (def k (read-name))
          (when (has-key? attrs k)
            (error (string label ": duplicate XML attribute '" k "' on <" tag ">")))
          (skip-ws)
          (when (or (>= i n) (not= (get raw i) (chr "=")))
            (error (string label ": expected '=' after attribute '" k "' on <" tag ">")))
          (++ i)
          (skip-ws)
          (when (>= i n) (error (string label ": unexpected EOF reading attribute '" k "'")))
          (def q (get raw i))
          (when (and (not= q (chr "\"")) (not= q (chr "'")))
            (error (string label ": expected quoted value for attribute '" k "' on <" tag ">")))
          (++ i)
          (def vstart i)
          (while (and (< i n) (not= (get raw i) q))
            (when (= (get raw i) (chr "<"))
              (error (string label ": raw '<' inside attribute '" k "' on <" tag ">")))
            (++ i))
          (when (>= i n) (error (string label ": unterminated attribute '" k "' on <" tag ">")))
          (def val (xml-unescape (string/slice raw vstart i) label))
          (++ i)
          (put attrs k val))))

    (def children @[])
    (when (not self-close)
      (while true
        (when (>= i n) (error (string label ": unclosed XML tag <" tag ">")))
        (cond
          (starts-at? "</")
          (do
            (+= i 2)
            (def close-tag (read-name))
            (skip-ws)
            (when (or (>= i n) (not= (get raw i) (chr ">")))
              (error (string label ": expected '>' closing </" close-tag ">")))
            (++ i)
            (when (not= close-tag tag)
              (error (string label ": mismatched XML close tag </" close-tag "> for <" tag ">")))
            (break))

          (starts-at? "<!--")
          (do
            (def end-idx (string/find "-->" raw (+ i 4)))
            (when (nil? end-idx) (error (string label ": unterminated XML comment")))
            (set i (+ end-idx 3)))

          (or (starts-at? "<!") (starts-at? "<?"))
          (error (string label ": disallowed directive inside <" tag "> at byte " i))

          (= (get raw i) (chr "<"))
          (array/push children (parse-elem))

          (do
            # Text node (e.g. inside <description>/<copyright>)
            (while (and (< i n) (not= (get raw i) (chr "<"))) (++ i))))))
    {:tag tag :attrs attrs :children children})

  (skip-misc)
  (def root (parse-elem))
  (skip-misc)
  (when (< i n)
    (error (string label ": unexpected trailing content after root XML element at byte " i)))
  root)

# =============================================================================
# Filesystem, SHA-256 & Protocol Loader
# =============================================================================

(defn- file-exists? [p]
  (when-let [st (os/stat p)] (= (get st :mode) :file)))

(defn- dir-exists? [p]
  (when-let [st (os/stat p)] (= (get st :mode) :directory)))

(defn- path-join [a b]
  (cond
    (= a "") b
    (string/has-suffix? "/" a) (string a b)
    (string a "/" b)))

(defn- walk-xml-files
  [root &opt rel-prefix]
  (def pref (or rel-prefix ""))
  (def out @[])
  (each entry (sort (os/dir root))
    (def full (path-join root entry))
    (def rel  (if (= pref "") entry (string pref "/" entry)))
    (def st   (os/stat full))
    (when st
      (case (get st :mode)
        :directory (array/concat out (walk-xml-files full rel))
        :file      (when (string/has-suffix? ".xml" entry)
                     (array/push out [rel full])))))
  out)

(defn- sha256-file
  [path]
  (def p (os/spawn ["sha256sum" path] :p {:out :pipe}))
  (def out (ev/read (get p :out) :all))
  (def rc  (os/proc-wait p))
  (when (not= rc 0)
    (error (string "sha256sum failed for " path " (exit " rc ")")))
  (def tok (first (string/split " " (string/trim (string (or out ""))))))
  (when (not= (length tok) 64)
    (error (string "unexpected sha256sum output for " path ": " (or out ""))))
  tok)

(defn- child-elems
  [el tag-name]
  (filter |(= (get $ :tag) tag-name) (get el :children)))

(defn- load-xml-interfaces
  [wayland-xml protocols-dir wlr-dir]
  (def ifaces @{})

  (defn ingest [path logical-name]
    (def raw (slurp path))
    (def digest (sha256-file path))
    (def tree (parse-xml raw logical-name))
    (when (not= (get tree :tag) "protocol")
      (error (string logical-name ": expected root <protocol>, got <" (get tree :tag) ">")))
    (each iface (child-elems tree "interface")
      (def attrs (get iface :attrs))
      (def name  (or (get attrs "name") (error (string logical-name ": <interface> missing name"))))
      (def ver   (or (scan-number (or (get attrs "version") "1"))
                     (error (string logical-name ": invalid version on " name))))
      (var keep true)
      (when-let [prev (get ifaces name)]
        (def prev-name (get prev :src))
        (def prev-ver  (get prev :version))
        # Prefer stable > staging > unstable (or higher version when graduated).
        (when (or (string/has-prefix? "wayland-protocols/stable/" prev-name)
                  (>= prev-ver ver))
          (set keep false)))
      (when keep
        (put ifaces name {:src logical-name :sha256 digest :version ver :el iface}))))

  (when (not (file-exists? wayland-xml))
    (error (string "missing wayland.xml: " wayland-xml)))
  (ingest wayland-xml "wayland/wayland.xml")

  (each [prefix root] [["wayland-protocols" protocols-dir] ["wlr-protocols" wlr-dir]]
    (when (not (dir-exists? root))
      (error (string "missing protocol directory: " root)))
    (each [rel full] (walk-xml-files root)
      (ingest full (string prefix "/" rel))))
  ifaces)

(defn- fixed-wire-size
  [msg-el]
  (var total 8) # object_id (4) + (size << 16 | opcode) (4)
  (var fixed true)
  (each arg (child-elems msg-el "arg")
    (def attrs (get arg :attrs))
    (def t (or (get attrs "type") (error "Wayland XML <arg> missing type")))
    (case t
      "int"    (+= total 4)
      "uint"   (+= total 4)
      "fixed"  (+= total 4)
      "object" (+= total 4)
      "new_id" (if (has-key? attrs "interface") (+= total 4) (set fixed false))
      "fd"     nil
      "string" (set fixed false)
      "array"  (set fixed false)
      (error (string "unknown Wayland XML arg type: " t))))
  (if fixed total nil))

(defn- verify-allowlist-invariants
  [ifaces]
  (each name host-core-allowlist
    (when (nil? (get ifaces name))
      (error (string "HOST_CORE_ALLOWLIST interface '" name "' not found in upstream Wayland XML!"))))
  (each name tracked-interfaces
    (when (nil? (get ifaces name))
      (error (string "TRACKED_INTERFACES entry '" name "' not found in upstream Wayland XML!"))))

  # Prove transitive closure of non-clipboard allowlist has ONLY audited FD messages,
  # ZERO server-allocated `new_id` events, and ZERO untyped `new_id` arguments.
  (def seen @{})
  (def queue (array/slice guest-upstream-allowlist))
  (var qidx 0)
  (while (< qidx (length queue))
    (def cur (get queue qidx))
    (++ qidx)
    (when (not (get seen cur))
      (def entry (or (get ifaces cur) (error (string "transitive interface '" cur "' missing from XMLs"))))
      (put seen cur true)
      (def el (get entry :el))
      (each tag ["request" "event"]
        (each m (child-elems el tag)
          (each a (child-elems m "arg")
            (when-let [dep (get-in a [:attrs "interface"])]
              (array/push queue dep)))))))

  (def found-req-fds @{})
  (def found-ev-fds  @{})
  (each name (sort (keys seen))
    (def el (get-in ifaces [name :el]))
    (each tag ["request" "event"]
      (each m (child-elems el tag)
        (def mname (get-in m [:attrs "name"]))
        (var fd-cnt 0)
        (each a (child-elems m "arg")
          (def atype (get-in a [:attrs "type"]))
          (when (= atype "fd") (++ fd-cnt))
          (when (and (= tag "event") (= atype "new_id"))
            (error (string "unexpected server-allocated new_id event in non-clipboard allowlist: " name "." mname)))
          (when (and (= atype "new_id") (not (has-key? (get a :attrs) "interface")))
            (error (string "unexpected untyped new_id arg in non-clipboard allowlist: " name "." mname))))
        (when (> fd-cnt 0)
          (put (if (= tag "request") found-req-fds found-ev-fds) (string name "." mname) fd-cnt)))))

  (defn map-eq? [a b]
    (and (= (length a) (length b))
         (all (fn [[k v]] (= (get b k) v)) (pairs a))))

  (when (not (map-eq? found-req-fds expected-non-clip-req-fds))
    (error (string "non-clipboard allowlist C->S FD closure drifted! got=" (string/format "%j" found-req-fds))))
  (when (not (map-eq? found-ev-fds expected-non-clip-ev-fds))
    (error (string "non-clipboard allowlist S->C FD closure drifted! got=" (string/format "%j" found-ev-fds))))
  (length seen))

(defn- render-rust
  [ifaces transitive-count]
  (def used-sources @{})
  (each name [;host-core-allowlist ;tracked-interfaces]
    (def entry (get ifaces name))
    (put used-sources (get entry :src) (get entry :sha256)))

  (def lines
    @["// @generated by scripts/gen-wl-proto.janet from upstream Wayland XML specifications."
      "// DO NOT EDIT BY HAND — regenerate via `scripts/gen-wl-proto.janet`."
      "//"
      (string "// Audited non-clipboard transitive interface closure: " transitive-count " interfaces")
      "// Proven C->S non-clipboard FD requests: wl_shm.create_pool (1 fd)"
      "// Proven S->C non-clipboard FD events:   wl_keyboard.keymap (1 fd)"
      "// Proven server-allocated new_id events in non-clipboard closure: 0"
      "// Proven untyped new_id args in non-clipboard closure: 0"
      "//"
      "// Upstream XML SHA-256 provenance:"])
  (each src (sort (keys used-sources))
    (array/push lines (string "//   " (get used-sources src) "  " src)))
  (array/push lines "" "#![allow(dead_code)]" "")

  (defn emit-list [const-name doc items]
    (array/push lines (string "/// " doc))
    (array/push lines (string "pub const " const-name ": &[&str] = &["))
    (each it items (array/push lines (string "    \"" it "\",")))
    (array/push lines "];" ""))

  (emit-list "HOST_CORE_ALLOWLIST"
             "XML-verified Host Wayland core global allowlist (`kikko-wayland-relay --allowlist`)."
             host-core-allowlist)
  (emit-list "GUEST_UPSTREAM_ALLOWLIST"
             "XML-verified Guest upstream global allowlist (`wl_clip.rs`; exact Host non-clipboard core)."
             guest-upstream-allowlist)
  (emit-list "CLIPBOARD_BLOCKLIST"
             "Clipboard and primary-selection globals stripped by Host `--no-clipboard`."
             clipboard-blocklist)
  (emit-list "GPU_BLOCKLIST"
             "GPU, DMABUF, explicit-sync, and DRM-lease globals stripped by Host `--no-gpu`."
             gpu-blocklist)

  (array/concat lines
    ["#[inline]"
     "pub fn is_host_core_allowed(iface: &str) -> bool {"
     "    HOST_CORE_ALLOWLIST.contains(&iface)"
     "}"
     ""
     "#[inline]"
     "pub fn is_guest_upstream_allowed(iface: &str) -> bool {"
     "    GUEST_UPSTREAM_ALLOWLIST.contains(&iface)"
     "}"
     ""
     "#[inline]"
     "pub fn is_clipboard_interface(iface: &str) -> bool {"
     "    CLIPBOARD_BLOCKLIST.contains(&iface)"
     "}"
     ""
     "#[inline]"
     "pub fn is_gpu_interface(iface: &str) -> bool {"
     "    GPU_BLOCKLIST.contains(&iface)"
     "}"
     ""])

  (each name tracked-interfaces
    (def entry (get ifaces name))
    (def src (get entry :src))
    (def ver (get entry :version))
    (def el  (get entry :el))
    (array/push lines (string "/// Generated from `" src "` (`" name "` v" ver ")."))
    (array/push lines (string "pub mod " name " {"))
    (array/push lines (string "    pub const INTERFACE: &str = \"" name "\";"))
    (array/push lines (string "    pub const MAX_VERSION: u32 = " ver ";"))
    (var ridx 0)
    (each req (child-elems el "request")
      (def rname (string/ascii-upper (get-in req [:attrs "name"])))
      (def fds (length (filter |(= (get-in $ [:attrs "type"]) "fd") (child-elems req "arg"))))
      (def fsz (fixed-wire-size req))
      (array/push lines (string "    pub const REQ_" rname ": u16 = " ridx ";"))
      (when fsz     (array/push lines (string "    pub const REQ_" rname "_SIZE: usize = " fsz ";")))
      (when (> fds 0) (array/push lines (string "    pub const REQ_" rname "_FDS: usize = " fds ";")))
      (++ ridx))
    (var eidx 0)
    (each ev (child-elems el "event")
      (def ename (string/ascii-upper (get-in ev [:attrs "name"])))
      (def fds (length (filter |(= (get-in $ [:attrs "type"]) "fd") (child-elems ev "arg"))))
      (def fsz (fixed-wire-size ev))
      (array/push lines (string "    pub const EV_" ename ": u16 = " eidx ";"))
      (when fsz     (array/push lines (string "    pub const EV_" ename "_SIZE: usize = " fsz ";")))
      (when (> fds 0) (array/push lines (string "    pub const EV_" ename "_FDS: usize = " fds ";")))
      (++ eidx))
    (array/push lines "}" ""))

  (array/concat lines
    ["// Compile-time wire-equality proof between ext_data_control_v1 and zwlr_data_control_v1."
     "const _: () = {"
     "    assert!(ext_data_control_manager_v1::REQ_CREATE_DATA_SOURCE == zwlr_data_control_manager_v1::REQ_CREATE_DATA_SOURCE);"
     "    assert!(ext_data_control_manager_v1::REQ_GET_DATA_DEVICE == zwlr_data_control_manager_v1::REQ_GET_DATA_DEVICE);"
     "    assert!(ext_data_control_manager_v1::REQ_DESTROY == zwlr_data_control_manager_v1::REQ_DESTROY);"
     "    assert!(ext_data_control_device_v1::REQ_SET_SELECTION == zwlr_data_control_device_v1::REQ_SET_SELECTION);"
     "    assert!(ext_data_control_device_v1::REQ_DESTROY == zwlr_data_control_device_v1::REQ_DESTROY);"
     "    assert!(ext_data_control_device_v1::REQ_SET_PRIMARY_SELECTION == zwlr_data_control_device_v1::REQ_SET_PRIMARY_SELECTION);"
     "    assert!(ext_data_control_device_v1::EV_DATA_OFFER == zwlr_data_control_device_v1::EV_DATA_OFFER);"
     "    assert!(ext_data_control_device_v1::EV_SELECTION == zwlr_data_control_device_v1::EV_SELECTION);"
     "    assert!(ext_data_control_device_v1::EV_FINISHED == zwlr_data_control_device_v1::EV_FINISHED);"
     "    assert!(ext_data_control_device_v1::EV_PRIMARY_SELECTION == zwlr_data_control_device_v1::EV_PRIMARY_SELECTION);"
     "    assert!(ext_data_control_source_v1::REQ_OFFER == zwlr_data_control_source_v1::REQ_OFFER);"
     "    assert!(ext_data_control_source_v1::REQ_DESTROY == zwlr_data_control_source_v1::REQ_DESTROY);"
     "    assert!(ext_data_control_source_v1::EV_SEND == zwlr_data_control_source_v1::EV_SEND);"
     "    assert!(ext_data_control_source_v1::EV_CANCELLED == zwlr_data_control_source_v1::EV_CANCELLED);"
     "    assert!(ext_data_control_offer_v1::REQ_RECEIVE == zwlr_data_control_offer_v1::REQ_RECEIVE);"
     "    assert!(ext_data_control_offer_v1::REQ_DESTROY == zwlr_data_control_offer_v1::REQ_DESTROY);"
     "    assert!(ext_data_control_offer_v1::EV_OFFER == zwlr_data_control_offer_v1::EV_OFFER);"
     "};"
     ""])
  (string/join lines "\n"))

(defn- run-self-test
  []
  (defn expect-err [label f]
    (var failed false)
    (try (f) ([_] (set failed true)))
    (when (not failed) (error (string "gen-wl-proto self-test expected error for: " label))))

  # Positive XML parse check
  (def sample "<?xml version=\"1.0\"?>\n<!-- cmt -->\n<protocol name=\"t\"><interface name=\"wl_shm\" version=\"1\"><request name=\"create_pool\"><arg name=\"id\" type=\"new_id\" interface=\"wl_shm_pool\"/><arg name=\"fd\" type=\"fd\"/><arg name=\"size\" type=\"int\"/></request></interface></protocol>\n")
  (def tree (parse-xml sample "sample.xml"))
  (when (not= (get tree :tag) "protocol") (error "root tag mismatch"))
  (def req (first (child-elems (first (child-elems tree "interface")) "request")))
  (when (not= (fixed-wire-size req) 16) (error "wl_shm.create_pool fixed size mismatch"))

  # Fail-closed XML negative cases
  (expect-err "doctype"     |(parse-xml "<!DOCTYPE foo><protocol/>" "t"))
  (expect-err "cdata"       |(parse-xml "<protocol><![CDATA[x]]></protocol>" "t"))
  (expect-err "dup-attr"    |(parse-xml "<protocol a=\"1\" a=\"2\"/>" "t"))
  (expect-err "mismatch"    |(parse-xml "<protocol><interface></protocol>" "t"))
  (expect-err "unclosed"    |(parse-xml "<protocol><interface>" "t"))
  (expect-err "trailing"    |(parse-xml "<protocol/>garbage" "t"))
  (expect-err "bad-entity"  |(parse-xml "<protocol a=\"&xxe;\"/>" "t"))
  (print "[PASS] gen-wl-proto.janet --self-test (strict fail-closed XML parser checks passed)."))

(defn main
  [& argv]
  (def args (array/slice argv 1))
  (when (and (= (length args) 1) (= (first args) "--self-test"))
    (run-self-test)
    (os/exit 0))

  (var wayland-xml nil)
  (var protocols-dir nil)
  (var wlr-dir nil)
  (var out-path nil)
  (var check-only false)
  (var i 0)
  (while (< i (length args))
    (case (get args i)
      "--wayland-xml"   (do (++ i) (set wayland-xml (get args i)))
      "--protocols-dir" (do (++ i) (set protocols-dir (get args i)))
      "--wlr-dir"       (do (++ i) (set wlr-dir (get args i)))
      "--out"           (do (++ i) (set out-path (get args i)))
      "--check"         (set check-only true)
      (error (string "unknown gen-wl-proto.janet flag: " (get args i))))
    (++ i))

  (when (or (nil? wayland-xml) (nil? protocols-dir) (nil? wlr-dir) (nil? out-path))
    (eprint "Usage: gen-wl-proto.janet --wayland-xml <path> --protocols-dir <dir> --wlr-dir <dir> --out <file> [--check] | --self-test")
    (os/exit 2))

  (def ifaces (load-xml-interfaces wayland-xml protocols-dir wlr-dir))
  (def transitive-count (verify-allowlist-invariants ifaces))
  (def rendered (render-rust ifaces transitive-count))

  (if check-only
    (do
      (when (not (file-exists? out-path))
        (eprint (string "FAIL: missing generated file: " out-path))
        (os/exit 1))
      (def existing (string (slurp out-path)))
      (when (not= existing rendered)
        (eprint (string "FAIL: " out-path " drifted from upstream Wayland XMLs (run scripts/gen-wl-proto.janet to regenerate)."))
        (os/exit 1))
      (print (string "[PASS] kikko-wl-proto: " out-path " matches upstream Wayland XMLs byte-for-byte (" transitive-count " transitive non-clip interfaces audited).")))
    (do
      (spit out-path rendered)
      (print (string "[OK] Generated " out-path " (" transitive-count " transitive non-clip interfaces audited).")))))
