#!/usr/bin/env janet
# resources/bin/kikko-guest-ipc.janet
# =============================================================================
# Kikko Guest-Side Static-PIE AF_VSOCK IPC & Broker Suite:
#   `kikko-open`, `xdg-open`, `kikko-clip`, `kikko-guest-clip-daemon`
# =============================================================================
# Embedded exclusively inside Guest `kikko-guest-ipc` (`-DKIKKO_GUEST_IPC_ONLY`),
# reading `/etc/kikko/guest-broker.jdn`. Zero Host code, zero Bash, zero `socat`.
# =============================================================================

(def- default-guest-jdn "/etc/kikko/guest-broker.jdn")
(def- clip-file "/run/kikko-clip/buffer")
(def- wl-dir "/run/kikko-wayland")
(def- wl-sock "/run/kikko-wayland/wayland-0")
(def- max-clip-bytes (* 4 1024 1024))
(def- max-launch-bytes (* 64 1024))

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
(defn- regular-file? [p] (let [t (path-type p)] (or (= t :regular) (= t :file))))
(defn- socket-exists? [p] (= (path-type p true) :socket))
(defn- rm-quiet! [p] (try (os/rm p) ([_] nil)))

(defn- load-guest-jdn
  []
  (def raw
    (if-let [rf (sys-fn :read-root-file)]
      # Fail closed in static-PIE binary if /etc/kikko/guest-broker.jdn fails root-ownership check
      (rf default-guest-jdn)
      (when (regular-file? default-guest-jdn) (slurp default-guest-jdn))))
  (if raw
    (try (parse-jdn raw) ([_] {}))
    {}))

(defn parse-cmdline-param
  "Extract `key=VALUE` from a Linux `/proc/cmdline` string (empty/missing -> nil)."
  [cmdline key]
  (when (or (not (string? cmdline)) (not (string? key)) (= key "")) (break nil))
  (def prefix (string key "="))
  (var out nil)
  (each tok (string/split " " (string/trim cmdline))
    (when (string/has-prefix? prefix tok)
      (def v (string/slice tok (length prefix)))
      (when (not= v "") (set out v))))
  out)

(defn valid-http-url?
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

(defn parse-nul-args
  "Decode NUL-delimited `LAUNCH` extra arguments into a tuple of strings."
  [buf]
  (def out @[])
  (when (or (nil? buf) (= (length buf) 0)) (break []))
  (var start 0)
  (for i 0 (length buf)
    (when (= (get buf i) 0)
      (array/push out (string (buffer/slice buf start i)))
      (set start (+ i 1))))
  (when (< start (length buf))
    (array/push out (string (buffer/slice buf start))))
  (tuple ;out))

(defn split-simple-cmd
  "Split an `appCommand` string into argv tokens."
  [cmd]
  (if (or (not (string? cmd)) (= (string/trim cmd) ""))
    []
    (tuple ;(filter |(not= $ "") (string/split " " (string/trim cmd))))))

(defn- read-proc-cmdline
  []
  (try (slurp "/proc/cmdline") ([_] "")))

(defn- wl-env-map
  []
  {"XDG_RUNTIME_DIR" wl-dir "WAYLAND_DISPLAY" "wayland-0"})

# =============================================================================
# 1. `kikko-open` & `xdg-open` (DIRECT AF_VSOCK TO HOST CID 2)
# =============================================================================

(defn- handle-open
  [cfg args]
  (when (or (= (length args) 0) (= (get args 0) "-h") (= (get args 0) "--help"))
    (eprint "Usage: kikko-open <https://url>")
    (eprint "Sends an http(s) URL over AF_VSOCK to the Host kikko-url-broker for confirmation in app-firefox.")
    (break 0))
  (def url (get args 0))
  (when (> (length url) 2048)
    (eprint "kikko-open: URL exceeds 2048-byte safety limit.")
    (os/exit 1))
  (when (or (string/find "\n" url) (string/find "\r" url))
    (eprint "kikko-open: Refusing URL containing control newline characters.")
    (os/exit 1))
  (when (not (valid-http-url? url))
    (eprint "kikko-open: Refusing non-http(s) or malformed URI: " url)
    (os/exit 1))

  (def vm-id (or (parse-cmdline-param (read-proc-cmdline) "kikko.vm_id")
                 (get cfg :vmName "sandbox")))
  (def port (get cfg :brokerVsockPort 9900))
  (def vconn (sys-fn :vsock-connect))
  (def w-all (sys-fn :fd-write-all))
  (def rline (sys-fn :fd-read-line))
  (def fclose (sys-fn :fd-close))

  (def fd (when vconn (vconn 2 port 10000)))
  (when (nil? fd)
    (eprint "kikko-open: Host kikko-url-broker is unreachable on vsock 2:" port ".")
    (os/exit 1))

  (var reply nil)
  (defer (fclose fd)
    (when (w-all fd (string "OPEN_URL\t" vm-id "\t" url "\n") true)
      (set reply (rline fd 128 30000))))
  (cond
    (and reply (string/has-prefix? "OK" reply)) 0
    (and reply (string/has-prefix? "DENIED" reply))
    (do
      (eprint "kikko-open: URL open request denied on Host.")
      (os/exit 1))
    (do
      (eprint "kikko-open: Host kikko-url-broker is unreachable on vsock 2:" port ".")
      (os/exit 1))))

(defn- handle-xdg-open
  [cfg args]
  (def a0 (or (get args 0) ""))
  (if (or (string/has-prefix? "http://" a0) (string/has-prefix? "https://" a0))
    (handle-open cfg @[a0])
    (do
      (eprint "xdg-open: Only http(s) cross-realm URL forwarding (via kikko-open) is enabled in this headless/sandboxed VM.")
      (os/exit 1))))

# =============================================================================
# 2. GUEST `kikko-clip` CLI (`copy|paste|clear`) — ZERO-GC-HEAP `KikkoSecBuf`
# =============================================================================

(defn- handle-guest-clip-cli
  [cfg args]
  (when-let [hp (sys-fn :harden-process)] (hp))
  (def act (or (get args 0) "help"))
  (def wl-copy (get-in cfg [:bins :wlCopy] "wl-copy"))
  (def wl-paste (get-in cfg [:bins :wlPaste] "wl-paste"))
  (case act
    "copy"
    (do
      (def copy-argv (when (socket-exists? wl-sock) [wl-copy]))
      (def res ((sys-fn :sec-clip-stdin-to-dest) copy-argv (wl-env-map) clip-file max-clip-bytes 5000))
      (when (not (get res :ok)) (os/exit 1))
      0)
    "set" (handle-guest-clip-cli cfg @["copy"])
    "in"  (handle-guest-clip-cli cfg @["copy"])

    "paste"
    (do
      (def paste-argv (when (socket-exists? wl-sock) [wl-paste "-n"]))
      (def res ((sys-fn :sec-clip-src-to-stdout) paste-argv (wl-env-map) clip-file max-clip-bytes 5000))
      (when (not (get res :ok)) (os/exit 1))
      0)
    "get" (handle-guest-clip-cli cfg @["paste"])
    "out" (handle-guest-clip-cli cfg @["paste"])

    "clear"
    (do
      (def clear-argv (when (socket-exists? wl-sock) [wl-copy "--clear"]))
      (def res ((sys-fn :sec-clip-clear) clear-argv (wl-env-map) clip-file 5000))
      (when (not (get res :ok)) (os/exit 1))
      0)

    (do
      (eprint "Usage: kikko-clip <copy|paste|clear>")
      (eprint "  Pipe stdin to 'kikko-clip copy' inside a VM, then run 'kikko-clip pull <vm>' on the Host.")
      0)))

# =============================================================================
# 3. GUEST `kikko-guest-clip-daemon` (DIRECT AF_VSOCK, CID == 2 ENFORCED)
# =============================================================================

(defn- ensure-guest-waypipe-server!
  [cfg]
  (def lock-path (string wl-dir "/.waypipe.lock"))
  (def pid-path (string wl-dir "/.waypipe.pid"))
  (def lock-fn (sys-fn :flock-lock))
  (def unlock-fn (sys-fn :flock-unlock))
  (def kp (sys-fn :kill-pid))
  (def sd (sys-fn :spawn-detached))
  (def wp-wait (sys-fn :wait-path))

  (def lfd (when lock-fn (lock-fn lock-path)))
  (when (nil? lfd) (break false))
  (defer (unlock-fn lfd)
    (def wp-pid (when (regular-file? pid-path)
                  (scan-number (string/trim (try (slurp pid-path) ([_] ""))))))
    (def alive? (and (socket-exists? wl-sock)
                     (number? wp-pid) (> wp-pid 0)
                     kp (kp wp-pid 0)))
    (when (not alive?)
      (rm-quiet! wl-sock)
      (rm-quiet! pid-path)
      (def app-port
        (or (parse-cmdline-param (read-proc-cmdline) "kikko.vsock_port")
            (string (get cfg :defaultVsockPort 6000))))
      (def wp-bin (get-in cfg [:bins :waypipe] "waypipe"))
      (def sleep-bin (get-in cfg [:bins :sleep] "sleep"))
      (def new-pid
        (sd wp-bin
            [wp-bin "--vsock" "-s" (string "2:" app-port) "--display" "wayland-0"
             "server" "--" sleep-bin "infinity"]
            {:setsid true
             :null-stdio true
             :env {"XDG_RUNTIME_DIR" wl-dir}}))
      (when new-pid
        (spit pid-path (string new-pid "\n"))
        (when wp-wait (wp-wait wl-sock :socket 5000)))))
  (socket-exists? wl-sock))

(defn- spawn-guest-app!
  [cfg extra-args]
  (def dev-user (get cfg :devUser "dev"))
  (def home-dir (string "/home/" dev-user))
  (def app-argv (split-simple-cmd (get cfg :appCommand "")))
  (when (= (length app-argv) 0) (break false))

  (when (not (get cfg :isCrosvmGpu false))
    (ensure-guest-waypipe-server! cfg))

  (def sh-bin (get-in cfg [:bins :sh] "/bin/sh"))
  (def launch-argv
    (array/concat
      @[sh-bin "-c"
        "if [ -r /etc/set-environment ]; then set +u; . /etc/set-environment; set -u; fi; export HOME=\"$KIKKO_HOME\" USER=\"$KIKKO_USER\" PATH=\"/run/wrappers/bin:$KIKKO_HOME/.local/bin:/run/current-system/sw/bin\" XDG_RUNTIME_DIR=\"/run/kikko-wayland\" WAYLAND_DISPLAY=\"wayland-0\"; exec \"$@\""
        "_"]
      app-argv
      extra-args))
  (def sd (sys-fn :spawn-detached))
  (not (nil? (sd sh-bin launch-argv
                 {:setsid true
                  :null-stdio true
                  :cwd home-dir
                  :env {"HOME" home-dir
                        "USER" dev-user
                        "KIKKO_HOME" home-dir
                        "KIKKO_USER" dev-user
                        "XDG_RUNTIME_DIR" wl-dir
                        "WAYLAND_DISPLAY" "wayland-0"}}))))

(defn- handle-clip-daemon
  [cfg]
  (when-let [hp (sys-fn :harden-process)] (hp))
  (def port-s (or (parse-cmdline-param (read-proc-cmdline) "kikko.clip_port")
                  (string (get cfg :defaultClipPort 8200))))
  (def port (or (scan-number port-s) (get cfg :defaultClipPort 8200)))
  (def vlisten (sys-fn :vsock-listen))
  (def vaccept (sys-fn :vsock-accept))
  (def rline (sys-fn :fd-read-line))
  (def rbound (sys-fn :fd-read-bounded))
  (def w-all (sys-fn :fd-write-all))
  (def fclose (sys-fn :fd-close))
  (def sec-gpush (sys-fn :sec-clip-guest-push))
  (def sec-gpull (sys-fn :sec-clip-guest-pull))

  (def enable-clip? (truthy? (get cfg :enableClipboard false)))
  (def enable-launch? (and (truthy? (get cfg :isAppVm false))
                           (not= (string/trim (get cfg :appCommand "")) "")))
  (def wl-copy (get-in cfg [:bins :wlCopy] "wl-copy"))
  (def wl-paste (get-in cfg [:bins :wlPaste] "wl-paste"))

  (def lfd (vlisten port 32))
  (when (nil? lfd)
    (eprint "kikko-guest-clip-daemon: failed to bind AF_VSOCK port " port)
    (os/exit 1))

  (while true
    (def acc (vaccept lfd -1))
    (when (struct? acc)
      (def cfd (get acc :fd))
      (def peer-cid (get acc :cid))
      (defer (fclose cfd)
        # Kernel-enforced peer authentication: strictly accept Host CID 2 (`VMADDR_CID_HOST`)
        (when (= peer-cid 2)
          (when-let [cmd (rline cfd 128 5000)]
            (cond
              (= cmd "PING")
              (w-all cfd "PONG\n" true)

              # Zero-GC-heap clipboard PUSH/PULL via guard-paged, scrubbed KikkoSecBuf in C
              (and enable-clip? (= cmd "PUSH"))
              (sec-gpush cfd (when (socket-exists? wl-sock) [wl-copy]) (wl-env-map) clip-file max-clip-bytes 5000)

              (and enable-clip? (= cmd "PULL"))
              (sec-gpull cfd (when (socket-exists? wl-sock) [wl-paste "-n"]) (wl-env-map) clip-file max-clip-bytes 5000)

              (and enable-launch? (= cmd "LAUNCH"))
              (do
                (def raw-args (or (rbound cfd max-launch-bytes 2000) @""))
                (def extra-args (parse-nul-args raw-args))
                (if (spawn-guest-app! cfg extra-args)
                  (w-all cfd "OK\n" true)
                  (w-all cfd "ERR\n" true))))))))))

# =============================================================================
# 4. SELF-TEST & MAIN DISPATCH
# =============================================================================

(defn self-test
  []
  (assert (valid-http-url? "https://nixos.org/channels/") "valid https URL rejected")
  (assert (not (valid-http-url? "file:///etc/passwd")) "file URI must be rejected")
  (assert (not (valid-http-url? "javascript:alert(1)")) "javascript URI must be rejected")

  (def cl "init=/nix/store/x/init kikko.vm_id=dev.rust kikko.clip_port=310042 kikko.vsock_port=10042")
  (assert (= (parse-cmdline-param cl "kikko.vm_id") "dev.rust") "cmdline vm_id parse failed")
  (assert (= (parse-cmdline-param cl "kikko.clip_port") "310042") "cmdline clip_port parse failed")
  (assert (nil? (parse-cmdline-param cl "kikko.missing")) "missing cmdline param must be nil")

  (assert (= (parse-nul-args @"https://a.example\0--new-tab\0")
             ["https://a.example" "--new-tab"])
          "NUL-delimited LAUNCH arg parsing failed")
  (assert (= (parse-nul-args @"") []) "empty LAUNCH args must parse empty")
  (assert (= (split-simple-cmd "syncthingtray --windowed --wait")
             ["syncthingtray" "--windowed" "--wait"])
          "appCommand tokenization failed")

  (print "kikko-guest-ipc self-test ok")
  0)

(defn main
  [& raw-args]
  (when (= (get raw-args 1) "--self-test")
    (break (self-test)))
  (def argv0 (or (get raw-args 0) "kikko-open"))
  (def generic? (or (string/has-suffix? "kikko-guest-ipc" argv0)
                    (string/has-suffix? "kikko-guest-ipc.janet" argv0)))
  (var mode
    (cond
      (string/has-suffix? "xdg-open" argv0) "xdg-open"
      (string/has-suffix? "kikko-clip" argv0) "clip"
      (string/has-suffix? "kikko-guest-clip-daemon" argv0) "clip-daemon"
      "open"))
  (var start-idx 1)
  (when (and generic? (>= (length raw-args) 2) (string/has-prefix? "--mode=" (get raw-args 1)))
    (set mode (string/slice (get raw-args 1) 7))
    (set start-idx 2))
  (def clean (array/slice raw-args start-idx))
  (def cfg (load-guest-jdn))
  (case mode
    "open"        (handle-open cfg clean)
    "xdg-open"    (handle-xdg-open cfg clean)
    "clip"        (handle-guest-clip-cli cfg clean)
    "clip-daemon" (handle-clip-daemon cfg)
    (do
      (eprint "kikko-guest-ipc: unknown mode '" mode "'")
      (os/exit 2))))
