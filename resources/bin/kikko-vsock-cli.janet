#!/usr/bin/env janet
# resources/bin/kikko-vsock-cli.janet
# =============================================================================
# Kikko Host AF_VSOCK Cross-Realm Brokers (`kikko-broker`, `kikko-clip`)
# & Cloud-Hypervisor AF_UNIX Stream Bridge (`--mode=unix-bridge`)
# =============================================================================
# Embedded inside static-PIE `kikko-vm-cli` (`resources/c/kikko-vm-cli-main.c`).
# Zero Bash, zero `socat`, zero `/tmp` clipboard tempfiles, zero shell quoting
# on untrusted Guest payloads. Uses direct `AF_VSOCK` `socket`/`bind`/`accept4`
# with kernel-verified `svm_cid` attribution and strict 4 MiB / 4 KiB caps.
# =============================================================================

(def- default-runtime-jdn "/etc/kikko/vm-runtime.jdn")
(def- max-clip-bytes (* 4 1024 1024))
(def- max-url-line-bytes 4096)

(defn- sys-fn
  [k]
  (when-let [t (dyn :kikko-vm-sys)]
    (get t k)))

(defn- sanitize-jdn-ast
  [node]
  (case (type node)
    :nil     nil
    :boolean node
    :number  node
    :string  node
    :keyword node
    :tuple   (tuple ;(map sanitize-jdn-ast node))
    :array   (tuple ;(map sanitize-jdn-ast node))
    :struct  (do
               (def tbl @{})
               (eachp [k v] node
                 (put tbl (sanitize-jdn-ast k) (sanitize-jdn-ast v)))
               (table/to-struct tbl))
    :table   (do
               (def tbl @{})
               (eachp [k v] node
                 (put tbl (sanitize-jdn-ast k) (sanitize-jdn-ast v)))
               (table/to-struct tbl))
    (error (string "disallowed non-JDN value of type " (type node)))))

(defn parse-jdn
  [src]
  (when (not (bytes? src)) (error "JDN input must be bytes"))
  (def p (parser/new))
  (parser/consume p src)
  (when-let [perr (parser/error p)] (error perr))
  (parser/eof p)
  (when-let [perr (parser/error p)] (error perr))
  (when (not (parser/has-more p)) (error "empty JDN input"))
  (def val (parser/produce p))
  (when (parser/has-more p) (error "trailing data after JDN root value"))
  (sanitize-jdn-ast val))

(defn- file-stat
  [path &opt lstat?]
  (if-let [f (sys-fn :file-stat)]
    (f path (truthy? lstat?))
    (try ((if lstat? os/lstat os/stat) path) ([_] nil))))

(defn- path-type [p &opt lstat?] (when-let [st (file-stat p lstat?)] (or (get st :type) (get st :mode))))
(defn- dir-exists? [p] (= (path-type p) :directory))
(defn- regular-file? [p] (let [t (path-type p)] (or (= t :regular) (= t :file))))
(defn- socket-exists? [p] (= (path-type p true) :socket))

(defn- read-trusted-root-jdn
  [path]
  (def raw-bytes
    (if-let [rf (sys-fn :read-root-file)]
      (do
        (when (string/has-prefix? "/etc/kikko/" path)
          (each d ["/etc" "/etc/kikko"]
            (def dst (file-stat d))
            (when (or (nil? dst)
                      (not= (get dst :type) :directory)
                      (not= (get dst :uid) 0)
                      (not= (band (get dst :mode 0) 8r022) 0))
              (eprint "Error: Refusing untrusted config " path)
              (os/exit 1))))
        (def s (rf path))
        (when (nil? s)
          (eprint "Error: Missing or non-root config " path)
          (os/exit 1))
        s)
      (slurp path)))
  (parse-jdn raw-bytes))

(defn- read-jdn-quiet
  [path require-root?]
  (try
    (if (and require-root? (sys-fn :read-root-file))
      (when-let [s ((sys-fn :read-root-file) path)]
        (parse-jdn s))
      (when (regular-file? path)
        (parse-jdn (slurp path))))
    ([_] nil)))

(defn- read-pipe-bounded
  [stream max-bytes]
  (def buf @"")
  (when (nil? stream) (break buf))
  (var limit (or max-bytes (* 4 1024 1024)))
  (try
    (while (< (length buf) limit)
      (def want (min 16384 (- limit (length buf))))
      (def chunk (:read stream want))
      (when (or (nil? chunk) (= (length chunk) 0)) (break))
      (buffer/push buf chunk))
    ([_] nil))
  # Drain any remaining bytes if caller capped output so child doesn't hang on SIGPIPE/full pipe
  (try
    (while true
      (def junk (:read stream 16384))
      (when (or (nil? junk) (= (length junk) 0)) (break)))
    ([_] nil))
  buf)

(defn- run-capture
  [argv &opt stdin-bytes max-out-bytes keep-stderr?]
  (def opts (merge {:out :pipe}
                   (if keep-stderr? {} {:err :pipe})
                   (if stdin-bytes {:in :pipe} {})))
  (def proc (os/spawn argv :p opts))
  (var out @"")
  (var err @"")
  (ev/gather
    (when stdin-bytes
      (try
        (do
          (:write (get proc :in) stdin-bytes)
          (:close (get proc :in)))
        ([_] (try (:close (get proc :in)) ([_] nil)))))
    (do
      (set out (read-pipe-bounded (get proc :out) (or max-out-bytes max-clip-bytes)))
      (try (:close (get proc :out)) ([_] nil)))
    (when (not keep-stderr?)
      (set err (read-pipe-bounded (get proc :err) 65536))
      (try (:close (get proc :err)) ([_] nil))))
  (def rc (os/proc-wait proc))
  {:exit-code rc :stdout out :stderr (string err)})

(defn valid-http-url?
  "Strictly validate cross-realm `http(s)://` URLs (8..2048 bytes, RFC 3986 safe
   characters only, zero control characters, CR/LF, or whitespace)."
  [u]
  (and (string? u)
       (>= (length u) 8)
       (<= (length u) 2048)
       (not (nil? (peg/match
                    '(* (+ "http://" "https://")
                        (some (+ (range "az" "AZ" "09")
                                 (set "._~:/?#[]@!$&'()*+,;=%-")))
                        -1)
                    u)))))

(defn sanitize-vm-label
  [s]
  (when (not (string? s)) (break nil))
  (def buf @"")
  (for i 0 (min (length s) 64)
    (def b (get s i))
    (when (or (and (>= b 48) (<= b 57))
              (and (>= b 65) (<= b 90))
              (and (>= b 97) (<= b 122))
              (= b 46) (= b 95) (= b 45))
      (buffer/push-byte buf b)))
  (if (> (length buf) 0) (string buf) nil))

(defn resolve-vm-label-by-cid
  "Map a kernel-verified `svm_cid` to its declared VM ID or App Key by scanning
   `etc-root/{vms,app-vms}/*.jdn`."
  [etc-root peer-cid &opt require-root?]
  (when (or (not (number? peer-cid)) (<= peer-cid 2)) (break nil))
  (def req-root (if (nil? require-root?) true require-root?))
  (var found nil)
  (each [sub id-key] [["vms" :id] ["app-vms" :appKey]]
    (def d (string etc-root "/" sub))
    (when (and (nil? found) (dir-exists? d))
      (try
        (each ent (os/dir d)
          (when (string/has-suffix? ".jdn" ent)
            (when-let [cfg (read-jdn-quiet (string d "/" ent) req-root)]
              (when (= (get cfg :guestCid) peer-cid)
                (set found (sanitize-vm-label (get cfg id-key)))
                (break)))))
        ([_] nil))))
  found)

(defn parse-open-url-line
  "Parse an `OPEN_URL\\t<guest-claim>\\t<url>` line into `[op url]`."
  [line]
  (when (or (not (string? line)) (= line "")) (break nil))
  (def t1 (string/find "\t" line))
  (when (nil? t1) (break nil))
  (def t2 (string/find "\t" line (+ t1 1)))
  (when (nil? t2) (break nil))
  [(string/slice line 0 t1) (string/slice line (+ t2 1))])

# =============================================================================
# 1. `kikko-broker` — KERNEL-AUTHENTICATED AF_VSOCK URL BROKER
# =============================================================================

(defn- process-open-url-request
  [rt vm-label line]
  (def parsed (parse-open-url-line line))
  (when (or (nil? parsed) (nil? vm-label) (= vm-label ""))
    (break "DENIED\n"))
  (def [op url] parsed)
  (when (or (not= op "OPEN_URL") (not (valid-http-url? url)))
    (break "DENIED\n"))
  (when (= (or (os/getenv "WAYLAND_DISPLAY") "") "")
    (break "DENIED\n"))

  (def short-url (if (> (length url) 96) (string (string/slice url 0 93) "...") url))
  (def fuzzel-bin (get-in rt [:bins :fuzzel] "fuzzel"))
  (def notify-bin (get-in rt [:bins :notifySend] "notify-send"))
  (def wl-copy-bin (get-in rt [:bins :wlCopy] "wl-copy"))
  (def vm-cli (get-in rt [:bins :kikkoVmCli] ""))

  (def menu
    (string "Open in Firefox App VM  │ " short-url "\n"
            "Copy URL to Clipboard   │ " short-url "\n"
            "Deny                    │ Block cross-realm request from " vm-label "\n"))
  (def fr (run-capture [fuzzel-bin "--dmenu" "--width=84" "--lines=3"
                        (string "--prompt=URL [" vm-label "] // ")]
                       menu))
  (def choice (string/trim (string (get fr :stdout @""))))
  (cond
    (string/has-prefix? "Open in Firefox App VM" choice)
    (if (not= vm-cli "")
      (do
        (when-let [sd (sys-fn :spawn-detached)]
          (sd vm-cli [vm-cli "--multicall=kikko-app" "firefox" url] {:setsid true :null-stdio true}))
        (try (run-capture [notify-bin "URL Forwarded to app-firefox" (string "From " vm-label ": " short-url)]) ([_] nil))
        "OK\n")
      "DENIED\n")

    (string/has-prefix? "Copy URL to Clipboard" choice)
    (let [feed-bytes (sys-fn :sec-feed-bytes-cmd)
          res (when feed-bytes (feed-bytes url [wl-copy-bin] nil 5000))]
      (if (and res (get res :ok))
        (do
          (try (run-capture [notify-bin (string "URL Copied from " vm-label) short-url]) ([_] nil))
          "OK_COPIED\n")
        "DENIED\n"))

    "DENIED\n"))

(defn- handle-broker-conn!
  [rt cfd vm-label]
  (def rline (sys-fn :fd-read-line))
  (def w-all (sys-fn :fd-write-all))
  (def fclose (sys-fn :fd-close))
  (defer (fclose cfd)
    # Fail immediately on unauthorized peers before blocking in rline (prevents 5s stall DoS)
    (when (or (nil? vm-label) (= vm-label ""))
      (w-all cfd "DENIED\n" true)
      (break nil))
    (def line (rline cfd max-url-line-bytes 5000))
    (def resp (if line (process-open-url-request rt vm-label line) "DENIED\n"))
    (w-all cfd resp true)))

(defn- handle-broker-daemon
  [rt]
  (when-let [hp (sys-fn :harden-process)] (hp))
  (def port (get rt :brokerVsockPort 9900))
  (def vlisten (sys-fn :vsock-listen))
  (def vaccept (sys-fn :vsock-accept))
  (def ulisten (sys-fn :unix-listen))
  (def uaccept (sys-fn :unix-accept))
  (def poll-fds (sys-fn :poll-fds))
  (def fclose (sys-fn :fd-close))
  (def has-ch? (truthy? (get rt :hasCloudHypervisorAppVm false)))

  (def vfd (vlisten port 32))
  (when (nil? vfd)
    (eprint "kikko-broker: failed to bind AF_VSOCK port " port)
    (os/exit 1))

  # Map of appKey -> {:fd lfd :path sock-path} for Cloud Hypervisor App VMs
  (def ch-listeners @{})

  (defn sync-ch-listeners! []
    (when (not has-ch?) (break nil))
    (def seen @{})
    (when (dir-exists? "/run")
      (try
        (each ent (os/dir "/run")
          (when (string/has-prefix? "kikko-app-" ent)
            (def ak (string/slice ent 10))
            (def base-sock (string "/run/" ent "/vsock.sock"))
            (def port-sock (string base-sock "_" port))
            (when (socket-exists? base-sock)
              (put seen ak true)
              (def existing (get ch-listeners ak))
              (when (or (nil? existing) (not (socket-exists? port-sock)))
                (when existing (fclose (get existing :fd)))
                (when-let [ufd (ulisten port-sock 8r660 16)]
                  (put ch-listeners ak {:fd ufd :path port-sock}))))))
        ([_] nil)))
    (each ak (keys ch-listeners)
      (when (not (get seen ak))
        (def rec (get ch-listeners ak))
        (fclose (get rec :fd))
        (put ch-listeners ak nil))))

  (sync-ch-listeners!)
  (while true
    (def watch-fds @[vfd])
    (def fd-to-ak @{})
    (eachp [ak rec] ch-listeners
      (def ufd (get rec :fd))
      (array/push watch-fds ufd)
      (put fd-to-ak ufd ak))

    (def ready (poll-fds watch-fds (if has-ch? 2000 5000)))
    (each rfd ready
      (if (= rfd vfd)
        (when-let [acc (vaccept vfd 100)]
          (when (struct? acc)
            (def cfd (get acc :fd))
            (def cid (get acc :cid))
            (def lbl (resolve-vm-label-by-cid "/etc/kikko" cid true))
            (handle-broker-conn! rt cfd lbl)))
        (when-let [ak (get fd-to-ak rfd)]
          (when-let [cfd (uaccept rfd 100)]
            (when (number? cfd)
              (def lbl (when (regular-file? (string "/etc/kikko/app-vms/" ak ".jdn"))
                         (sanitize-vm-label ak)))
              (handle-broker-conn! rt cfd lbl))))))
    (when has-ch? (sync-ch-listeners!))))

(defn- handle-broker
  [rt args]
  (def sub (or (get args 0) "daemon"))
  (case sub
    "--help" (do (print "Usage: kikko-broker {daemon|--self-test|--help}") (break 0))
    "-h"     (do (print "Usage: kikko-broker {daemon|--self-test|--help}") (break 0))
    "daemon" (handle-broker-daemon rt)
    (do
      (eprint "Usage: kikko-broker {daemon|--self-test|--help}")
      (os/exit 1))))

# =============================================================================
# 2. `kikko-clip` — ZERO-TEMPFILE IN-MEMORY AF_VSOCK CLIPBOARD BRIDGE
# =============================================================================

(defn- batch-unit-states
  [rt units]
  (def out @{})
  (when (= (length units) 0) (break out))
  (def sc (get-in rt [:bins :systemctl] "systemctl"))
  (def r (run-capture (array/concat @[sc "is-active"] units)))
  (def lines (string/split "\n" (string/trimr (string (get r :stdout @"")))))
  (for i 0 (length units)
    (def st (string/trim (or (get lines i) "")))
    (put out (get units i) (if (= st "") "inactive" st)))
  out)

(defn- handle-clip
  [rt args]
  (when-let [hp (sys-fn :harden-process)] (hp))
  (def act (or (get args 0) "--help"))
  (when (or (= act "--help") (= act "-h") (= act "help"))
    (print ```
Usage:
  kikko-clip push [vm-or-app] [--gui]   Push Host Wayland clipboard into a VM over AF_VSOCK
  kikko-clip pull [vm-or-app] [--gui]   Pull a VM clipboard into the Host Wayland clipboard over AF_VSOCK
```)
    (break 0))
  (when (and (not= act "push") (not= act "pull"))
    (eprint "Usage: kikko-clip {push|pull} [vm-or-app] [--gui]")
    (os/exit 1))

  (var use-gui false)
  (var raw-target "")
  (for i 1 (length args)
    (def a (get args i))
    (if (or (= a "--gui") (= a "-g"))
      (set use-gui true)
      (set raw-target a)))

  (def bins (get rt :bins {}))
  (def notify-bin (get bins :notifySend "notify-send"))

  (when (and use-gui (= raw-target ""))
    (def vm-ids (get rt :vmIds []))
    (def app-keys (get rt :appKeys []))
    (def units (array/concat @[]
                             (map |(string "ai-vm@" $ ".service") vm-ids)
                             (map |(string "kikko-app-vm@" $ ".service") app-keys)))
    (def states (batch-unit-states rt units))
    (def cands @[])
    (each id vm-ids
      (when (= (get states (string "ai-vm@" id ".service")) "active")
        (array/push cands (string id "  [sandbox active]"))))
    (each ak app-keys
      (when (= (get states (string "kikko-app-vm@" ak ".service")) "active")
        (array/push cands (string ak "  [app-vm active]"))))
    (when (= (length cands) 0)
      (try (run-capture [notify-bin "kikko-clip" "No active Sandbox or App VMs running"]) ([_] nil))
      (break 0))
    (def fr (run-capture [(get bins :fuzzel "fuzzel") "--dmenu"
                          (string "--prompt=CLIP " (string/ascii-upper act) " // ")]
                         (string (string/join cands "\n") "\n")))
    (def picked (string/trim (string (get fr :stdout @""))))
    (when (= picked "") (break 0))
    (set raw-target (first (string/split " " picked))))

  # Resolve target Sandbox VM or App VM JDN manifest
  (def alias-map (get rt :appAliasMap {}))
  (def stripped (if (string/has-prefix? "app-" raw-target) (string/slice raw-target 4) raw-target))
  (def app-key (when (not= raw-target "")
                 (or (get alias-map raw-target)
                     (get alias-map stripped)
                     (get alias-map (string "app-" stripped)))))

  (var target-label "")
  (var target-cid 0)
  (var target-port 0)
  (var ch-sock nil)

  (if (and app-key (regular-file? (string "/etc/kikko/app-vms/" app-key ".jdn")))
    (do
      (def vm (read-trusted-root-jdn (string "/etc/kikko/app-vms/" app-key ".jdn")))
      (set target-label (get vm :appKey app-key))
      (set target-cid (get vm :guestCid))
      (set target-port (or (get vm :clipPort) 8200))
      (when (= (get vm :hypervisor "qemu-kvm") "cloud-hypervisor")
        (set ch-sock (string "/run/kikko-app-" target-label "/vsock.sock"))))
    (do
      (def sys-cli (get bins :kikkoSysCli "kikko-ctl"))
      # Leave stderr attached to the TTY so `kikko-ctl resolve-vm` can launch its interactive fzf picker
      (def rr (run-capture [sys-cli "--multicall=kikko-ctl" "resolve-vm" raw-target ""] nil 4096 true))
      (when (not= (get rr :exit-code) 0)
        (os/exit 1))
      (def id (string/trim (string (get rr :stdout @""))))
      (def vm (read-trusted-root-jdn (string "/etc/kikko/vms/" id ".jdn")))
      (set target-label id)
      (set target-cid (get vm :guestCid))
      (set target-port (or (get vm :clipPort) 310001))))

  (defn open-clip-stream []
    (if ch-sock
      (when-let [ch (sys-fn :ch-vsock-connect)]
        (ch ch-sock target-port 5000))
      (when-let [vc (sys-fn :vsock-connect)]
        (vc target-cid target-port 5000))))

  (def fclose (sys-fn :fd-close))
  (def sec-push (sys-fn :sec-clip-push))
  (def sec-pull (sys-fn :sec-clip-pull-fd))

  (if (= act "push")
    (do
      # Zero-GC-heap transfer: capture wl-paste into locked guard-paged KikkoSecBuf FIRST,
      # THEN lazily connect AF_VSOCK, write PUSH+payload, scrub+munmap before awaiting Guest OK.
      (def res
        (sec-push (if ch-sock :ch-vsock :vsock)
                  (if ch-sock ch-sock target-cid)
                  target-port
                  [(get bins :wlPaste "wl-paste") "--no-newline"]
                  nil max-clip-bytes 5000))
      (if (and res (get res :ok))
        (try (run-capture [notify-bin (string "Clipboard Pushed -> " target-label)
                           (string (get res :bytes 0) " bytes sent over AF_VSOCK")]) ([_] nil))
        (do
          (case (when res (get res :reason))
            :empty
            (eprint "kikko-clip: Host clipboard is empty or wl-paste failed.")
            :too-large
            (eprint "kikko-clip: Host clipboard exceeds 4 MiB safety limit; refusing truncation.")
            :connect
            (eprint "kikko-clip: Failed to connect to " target-label " (vsock " target-cid ":" target-port ").")
            (eprint "kikko-clip: Failed to push clipboard to " target-label " (vsock " target-cid ":" target-port ")."))
          (os/exit 1))))
    (do
      (def fd (open-clip-stream))
      (when (nil? fd)
        (eprint "kikko-clip: Failed to connect to " target-label " (vsock " target-cid ":" target-port ").")
        (os/exit 1))
      (var res nil)
      (defer (fclose fd)
        # Zero-GC-heap transfer: AF_VSOCK -> locked guard-paged KikkoSecBuf -> wl-copy -> scrub+munmap
        (set res (sec-pull fd [(get bins :wlCopy "wl-copy")] nil max-clip-bytes 5000)))
      (when (not (and res (get res :ok)))
        (case (when res (get res :reason))
          :empty
          (eprint "kikko-clip: Guest clipboard is empty or disabled for " target-label "; Host clipboard left unchanged.")
          :too-large
          (eprint "kikko-clip: Guest clipboard exceeds 4 MiB safety limit; Host clipboard left unchanged.")
          :copy-failed
          (eprint "kikko-clip: wl-copy failed (exit " (get res :exit-code 1) "); Host clipboard not updated.")
          (eprint "kikko-clip: Timed out or failed pulling clipboard from " target-label " (vsock " target-cid ":" target-port ")."))
        (os/exit 1))
      (try (run-capture [notify-bin (string "Clipboard Pulled <- " target-label)
                         (string (get res :bytes 0) " bytes copied to Host clipboard")]) ([_] nil))))
  0)

# =============================================================================
# 3. `--mode=unix-bridge` (CLOUD HYPERVISOR AF_UNIX AUDIO / FIDO2 RELAY)
# =============================================================================

(defn- handle-unix-bridge
  [args]
  (var listen-path nil)
  (var mode-num 8r660)
  (var peer-uid nil)
  (var target-kind nil)
  (var target-val nil)
  (var i 0)
  (while (< i (length args))
    (def a (get args i))
    (cond
      (= a "--listen") (do (++ i) (set listen-path (get args i)))
      (= a "--mode")
      (do
        (++ i)
        (def ms (get args i))
        (def parsed (case ms "0600" 8r600 "0660" 8r660 "0640" 8r640 nil))
        (when (nil? parsed)
          (eprint "kikko-vm-cli: invalid --mode value (expected 0600, 0640, or 0660): " (or ms "<missing>"))
          (os/exit 2))
        (set mode-num parsed))
      (= a "--peer-uid")
      (do
        (++ i)
        (def raw-u (get args i))
        (def u (when (and (string? raw-u) (peg/match '(* (some (range "09")) -1) raw-u))
                 (scan-number raw-u)))
        (when (or (nil? u) (not (int? u)) (< u 0))
          (eprint "kikko-vm-cli: invalid --peer-uid value (refusing fail-open bridge): " (or raw-u "<missing>"))
          (os/exit 2))
        (set peer-uid u))
      (= a "--unix") (do (++ i) (set target-kind :unix) (set target-val (get args i)))
      (= a "--exec")
      (do
        (set target-kind :exec)
        (set target-val (array/slice args (+ i 1)))
        (break)))
    (++ i))
  (when (or (nil? listen-path) (nil? target-kind) (nil? target-val))
    (eprint "Usage: kikko-vm-cli --mode=unix-bridge --listen <sock> [--mode 0660] [--peer-uid <uid>] {--unix <sock> | --exec <prog> [args...]}")
    (os/exit 2))
  (def serve (sys-fn :unix-bridge-serve))
  (os/exit (serve listen-path mode-num target-kind target-val peer-uid)))

# =============================================================================
# 4. SELF-TEST & MAIN DISPATCH
# =============================================================================

(defn self-test
  []
  (assert (valid-http-url? "https://nixos.org/manual/nixos/stable/") "valid https URL rejected")
  (assert (valid-http-url? "http://example.com:8080/a?b=1&c=2#frag") "valid http URL rejected")
  (assert (not (valid-http-url? "javascript:alert(1)")) "javascript URI must be rejected")
  (assert (not (valid-http-url? "file:///etc/shadow")) "file URI must be rejected")
  (assert (not (valid-http-url? "https://bad.example/space here")) "whitespace URL must be rejected")
  (assert (not (valid-http-url? "https://good.example/\njavascript:alert(1)")) "newline URL must be rejected")
  (assert (not (valid-http-url? (string "https://example.com/" (string/repeat "a" 2050)))) ">2048B URL must be rejected")

  (assert (= (parse-open-url-line "OPEN_URL\tvm1\thttps://nixos.org")
             ["OPEN_URL" "https://nixos.org"])
          "OPEN_URL tab framing parse failed")
  (assert (nil? (parse-open-url-line "OPEN_URL only-one-field")) "malformed line must return nil")

  # Peer-CID JDN attribution test in an exclusive unpredictable temp directory
  (def rand-tag (string/format "%08x" (math/floor (* (math/random) 0x7fffffff))))
  (def tdir (string "/tmp/kikko-broker-st-" (os/getpid) "-" rand-tag "-" (math/floor (* (os/clock :monotonic) 1000000))))
  (os/mkdir tdir)
  (try (os/chmod tdir 8r700) ([_] nil))
  (os/mkdir (string tdir "/vms"))
  (os/mkdir (string tdir "/app-vms"))
  (defer (do
           (try (os/rm (string tdir "/vms/dev.rust.jdn")) ([_] nil))
           (try (os/rm (string tdir "/app-vms/app-libreoffice.jdn")) ([_] nil))
           (try (os/rmdir (string tdir "/vms")) ([_] nil))
           (try (os/rmdir (string tdir "/app-vms")) ([_] nil))
           (try (os/rmdir tdir) ([_] nil)))
    (spit (string tdir "/vms/dev.rust.jdn") "{:id \"dev.rust\" :guestCid 4123}\n")
    (spit (string tdir "/app-vms/app-libreoffice.jdn") "{:appKey \"app-libreoffice\" :guestCid 206}\n")
    (assert (= (resolve-vm-label-by-cid tdir 4123 false) "dev.rust") "sandbox CID lookup failed")
    (assert (= (resolve-vm-label-by-cid tdir 206 false) "app-libreoffice") "app CID lookup failed")
    (assert (nil? (resolve-vm-label-by-cid tdir 9999 false)) "unknown CID must return nil")
    (assert (nil? (resolve-vm-label-by-cid tdir 2 false)) "host CID 2 must return nil")
    # When running inside static-PIE kikko-vm-cli, exercise KikkoSecBuf bootstrap secret-feed modes
    (when-let [feed-fn (sys-fn :sec-feed-secret-cmd)]
      (def sec-f (string tdir "/vms/boot-pass"))
      (def empty-f (string tdir "/vms/empty-pass"))
      (spit sec-f "super-secret-luks-pass\n")
      (spit empty-f "\n")
      (defer (do (try (os/rm sec-f) ([_] nil)) (try (os/rm empty-f) ([_] nil)))
        # 1. GRUB2 superuser PBKDF2 double-prompt (repeat-lines = 2)
        (def f-grub (feed-fn sec-f 4096 ["/bin/sh" "-c" "cat"] nil
                             {:repeat-lines 2 :capture-stdout true :timeout-ms 5000}))
        (assert (and (get f-grub :ok)
                     (= (get f-grub :stdout) "super-secret-luks-pass\nsuper-secret-luks-pass\n"))
                "sec-feed-secret-cmd repeat-lines=2 failed")
        # 2. LUKS2 cryptsetup --key-file=- text passphrase (strip-eol = true, no trailing \n)
        (def f-luks (feed-fn sec-f 4096 ["/bin/sh" "-c" "cat"] nil
                             {:strip-eol true :capture-stdout true :timeout-ms 5000}))
        (assert (and (get f-luks :ok) (= (get f-luks :stdout) "super-secret-luks-pass"))
                "sec-feed-secret-cmd strip-eol failed")
        # 3. Account password chpasswd format (line-prefix + repeat-lines = 1)
        (def f-chp (feed-fn sec-f 4096 ["/bin/sh" "-c" "cat"] nil
                            {:repeat-lines 1 :line-prefix "admin:" :capture-stdout true :timeout-ms 5000}))
        (assert (and (get f-chp :ok) (= (get f-chp :stdout) "admin:super-secret-luks-pass\n"))
                "sec-feed-secret-cmd chpasswd line-prefix failed")
        # 4. Empty / newline-only secret must fail closed with nil :stdout
        (def f-bad (feed-fn empty-f 4096 ["/bin/sh" "-c" "cat"] nil
                            {:repeat-lines 2 :capture-stdout true :timeout-ms 5000}))
        (assert (and (not (get f-bad :ok)) (nil? (get f-bad :stdout)))
                "sec-feed-secret-cmd must reject newline-only empty secret"))))

  (print "kikko-vsock-cli self-test ok")
  0)

(defn main
  [& raw-args]
  (when (= (get raw-args 1) "--self-test")
    (break (self-test)))
  (def argv0 (or (get raw-args 0) "kikko-broker"))
  (def generic? (or (string/has-suffix? "kikko-vm-cli" argv0)
                    (string/has-suffix? "kikko-vsock-cli.janet" argv0)))
  (var mode
    (cond
      (string/has-suffix? "kikko-clip" argv0) "clip"
      "broker"))
  (var start-idx 1)
  (when (and generic? (>= (length raw-args) 2) (string/has-prefix? "--mode=" (get raw-args 1)))
    (set mode (string/slice (get raw-args 1) 7))
    (set start-idx 2))
  (def clean (array/slice raw-args start-idx))

  (when (= mode "unix-bridge")
    (break (handle-unix-bridge clean)))

  (when (and (= (length clean) 1) (or (= (get clean 0) "-h") (= (get clean 0) "--help") (= (get clean 0) "--self-test")))
    (when (= (get clean 0) "--self-test") (break (self-test)))
    (if (= mode "clip")
      (print "Usage: kikko-clip {push|pull} [vm-or-app] [--gui]")
      (print "Usage: kikko-broker {daemon|--self-test|--help}"))
    (break 0))

  (def rt (read-trusted-root-jdn default-runtime-jdn))
  (case mode
    "broker" (handle-broker rt clean)
    "clip"   (handle-clip rt clean)
    (do
      (eprint "kikko-vsock-cli: unknown mode '" mode "'")
      (os/exit 2))))
