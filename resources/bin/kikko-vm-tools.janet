#!/usr/bin/env janet
# resources/bin/kikko-vm-tools.janet
# =============================================================================
# Kikko Unprivileged Host VM Interaction CLIs:
#   `kikko-app`, `vmgui`, `vmshell`, `vmfind` (`vmf`)
# =============================================================================
# Embedded inside static-PIE `kikko-vm-cli` (`resources/c/kikko-vm-cli-main.c`).
# Zero Bash, zero `socat`, zero `pgrep`/`pkill -f`, zero `read_kv_field`.
# Uses PID/cmdline-verified sidecar state files, `inotify(7)` path waits,
# raw-TTY `AF_UNIX` console attach (`Ctrl+]`), and direct `AF_VSOCK` `PING`/`LAUNCH`.
# =============================================================================

(def- default-runtime-jdn "/etc/kikko/vm-runtime.jdn")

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
    (try
      (when-let [st ((if lstat? os/lstat os/stat) path)]
        {:type (get st :mode)
         :uid  (get st :uid 0)
         :gid  (get st :gid 0)
         :mode (get st :int-permissions 8r644)
         :size (get st :size 0)})
      ([_] nil))))

(defn- path-type [p &opt lstat?] (when-let [st (file-stat p lstat?)] (or (get st :type) (get st :mode))))
(defn- dir-exists? [p] (= (path-type p) :directory))
(defn- file-exists? [p] (not (nil? (file-stat p))))
(defn- regular-file? [p] (let [t (path-type p)] (or (= t :regular) (= t :file))))
(defn- socket-exists? [p] (= (path-type p true) :socket))

(defn- ensure-dir!
  [dir &opt mode]
  (def segs (filter |(not= $ "") (string/split "/" dir)))
  (var cur "")
  (each seg segs
    (set cur (string cur "/" seg))
    (when (not (dir-exists? cur))
      (try (os/mkdir cur) ([_] nil))))
  (when mode (try (os/chmod dir mode) ([_] nil))))

(defn- rm-quiet! [p] (try (os/rm p) ([_] nil)))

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
              (eprint "Error: Refusing untrusted VM config " path)
              (os/exit 1))))
        (def s (rf path))
        (when (nil? s)
          (eprint "Error: Missing or non-root VM config " path)
          (os/exit 1))
        s)
      (do
        (def st (file-stat path))
        (when (or (nil? st) (not= (get st :uid 0) 0) (not= (band (get st :mode 0) 8r022) 0))
          (eprint "Error: Missing or non-root VM config " path)
          (os/exit 1))
        (slurp path))))
  (try
    [raw-bytes (parse-jdn raw-bytes)]
    ([err]
      (eprint "Error: Failed to parse JDN config " path ": " err)
      (os/exit 1))))

(defn- run-capture
  [argv &opt stdin-str keep-stderr?]
  (def opts (merge {:out :pipe}
                   (if keep-stderr? {} {:err :pipe})
                   (if stdin-str {:in :pipe} {})))
  (def proc (os/spawn argv :p opts))
  (var out "")
  (var err "")
  (ev/gather
    (when stdin-str
      (try
        (do
          (:write (get proc :in) stdin-str)
          (:close (get proc :in)))
        ([_] (try (:close (get proc :in)) ([_] nil)))))
    (do
      (set out (string (or (:read (get proc :out) :all) "")))
      (try (:close (get proc :out)) ([_] nil)))
    (when (not keep-stderr?)
      (set err (string (or (:read (get proc :err) :all) "")))
      (try (:close (get proc :err)) ([_] nil))))
  (def rc (os/proc-wait proc))
  {:exit-code rc :stdout out :stderr err})

(defn- run-interactive
  [argv]
  (def proc (os/spawn argv :p))
  (os/proc-wait proc))

(defn- batch-unit-states
  [rt units]
  (def out @{})
  (when (= (length units) 0) (break out))
  (def sc (get-in rt [:bins :systemctl] "systemctl"))
  (def r (run-capture (array/concat @[sc "is-active"] units)))
  (def lines (string/split "\n" (string/trimr (get r :stdout ""))))
  (for i 0 (length units)
    (def st (string/trim (or (get lines i) "")))
    (put out (get units i) (if (= st "") "inactive" st)))
  out)

(defn- unit-active?
  [rt unit]
  (= (get (batch-unit-states rt @[unit]) unit "inactive") "active"))

(defn- read-bounded-snapshot
  [path]
  (if-let [rbf (sys-fn :read-bounded-file)]
    (rbf path 262144 true)
    (when (= (path-type path true) :file)
      (let [st (file-stat path true)]
        (when (and st (<= (get st :size 0) 262144)) (slurp path))))))

(defn- jdn-pending-update?
  [etc-jdn booted-jdn]
  (def etc-raw (if-let [rf (sys-fn :read-root-file)] (rf etc-jdn) (when (regular-file? etc-jdn) (slurp etc-jdn))))
  (def boot-raw (read-bounded-snapshot booted-jdn))
  (if (and etc-raw boot-raw)
    (not= etc-raw boot-raw)
    false))

(defn- resolve-vm-id
  [rt raw-id &opt nth]
  (def sys-cli (get-in rt [:bins :kikkoSysCli] "kikko-ctl"))
  (def argv @[sys-cli "--multicall=kikko-ctl" "resolve-vm" (or raw-id "") (or nth "")])
  # Leave stderr attached to the TTY so `kikko-ctl resolve-vm` can open its interactive fzf picker
  (def r (run-capture argv nil true))
  (when (not= (get r :exit-code) 0)
    (os/exit 1))
  (string/trim (get r :stdout "")))

(defn resolve-pulse-target
  "Fail-closed PipeWire-Pulse socket resolver: returns `pulse/native` only when
   `allow-mic?` is true, or strictly `pulse/kikko-vm-playback` (never failing open)."
  [caller label allow-mic? xdg-runtime &opt sock-check-fn]
  (def is-sock? (or sock-check-fn socket-exists?))
  (when (or (nil? xdg-runtime) (= xdg-runtime "")) (break nil))
  (if allow-mic?
    (let [p (string xdg-runtime "/pulse/native")]
      (if (is-sock? p) p nil))
    (let [p (string xdg-runtime "/pulse/kikko-vm-playback")]
      (if (is-sock? p)
        p
        (do
          (eprint caller ": playback-only audio requested for " label
                  ", but " p " is missing; refusing fail-open fallback to native microphone socket.")
          nil)))))

(defn resolve-app-key-pure
  "Resolve an App VM alias or `app-<alias>` key against `appAliasMap`."
  [alias-map raw]
  (when (or (not (string? raw)) (= raw "")) (break nil))
  (def stripped (if (string/has-prefix? "app-" raw) (string/slice raw 4) raw))
  (or (get alias-map raw)
      (get alias-map stripped)
      (get alias-map (string "app-" stripped))))

(defn encode-launch-frame
  "Build the exact `LAUNCH\\n<arg0>\\0<arg1>\\0` payload sent over AF_VSOCK."
  [extra-args]
  (def buf @"LAUNCH\n")
  (each a extra-args
    (buffer/push-string buf a)
    (buffer/push-byte buf 0))
  (string buf))

# =============================================================================
# PID/CMDLINE-VERIFIED SIDECAR TRACKING (ZERO `pgrep` / `pkill -f`)
# =============================================================================

(defn- sidecar-dir
  [vm-key]
  (def xdg (os/getenv "XDG_RUNTIME_DIR"))
  (when (or (nil? xdg) (= xdg "")) (break nil))
  (string xdg "/kikko-sidecars/" vm-key))

(defn- sidecar-path
  [vm-key role]
  (when-let [d (sidecar-dir vm-key)]
    (string d "/" role ".jdn")))

(defn cmdline-matches-token?
  "Return true when `/proc/<pid>/cmdline` tuple contains a token matching `needle`."
  [cmdline needle]
  (and (indexed? cmdline)
       (> (length cmdline) 0)
       (truthy? (some |(truthy? (string/find needle $)) cmdline))))

(defn- sidecar-read
  [vm-key role]
  (when-let [p (sidecar-path vm-key role)]
    (when (regular-file? p)
      (try (parse-jdn (slurp p)) ([_] nil)))))

(defn- sidecar-write!
  [vm-key role pid match-token &opt sock-path]
  (when-let [d (sidecar-dir vm-key)]
    (ensure-dir! d 8r700)
    (def p (string d "/" role ".jdn"))
    (def content (string/format "{:pid %d :match %q :sock %q}\n" pid match-token (or sock-path "")))
    (def tmp (string p ".tmp." (os/getpid)))
    (spit tmp content)
    (try (os/chmod tmp 8r600) ([_] nil))
    (os/rename tmp p)))

(defn- sidecar-alive?
  [vm-key role &opt expected-sock]
  (def rec (sidecar-read vm-key role))
  (when (nil? rec) (break false))
  (def pid (get rec :pid))
  (def needle (get rec :match ""))
  (def kp (sys-fn :kill-pid))
  (def pc (sys-fn :proc-cmdline))
  (when (or (not (number? pid)) (not kp) (not (kp pid 0)))
    (break false))
  (when (and pc (not= needle ""))
    (def cl (pc pid))
    (when (not (cmdline-matches-token? cl needle))
      (break false)))
  (when (and expected-sock (not= expected-sock "") (not (socket-exists? expected-sock)))
    (break false))
  true)

(defn- sidecar-stop!
  [vm-key role]
  (def rec (sidecar-read vm-key role))
  (when rec
    (def pid (get rec :pid))
    (def needle (get rec :match ""))
    (def sock (get rec :sock ""))
    (def kp (sys-fn :kill-pid))
    (def pc (sys-fn :proc-cmdline))
    (when (and (number? pid) kp (kp pid 0))
      (def cl (when pc (pc pid)))
      # Fail closed: when a match needle is recorded, require readable /proc/<pid>/cmdline matching it
      (when (or (= needle "") (and (not (nil? cl)) (cmdline-matches-token? cl needle)))
        (kp pid 15)))
    (when (and (string? sock) (not= sock "") (string/has-prefix? (or (os/getenv "XDG_RUNTIME_DIR") "/nonexistent") sock))
      (rm-quiet! sock)))
  (when-let [p (sidecar-path vm-key role)]
    (rm-quiet! p)))

(defn- cleanup-app-sidecars!
  [ak]
  (each role ["wayland-relay" "clip-proxy" "audio" "fido2" "waypipe"]
    (sidecar-stop! ak role))
  (when-let [xdg (os/getenv "XDG_RUNTIME_DIR")]
    (rm-quiet! (string xdg "/.kikko-clip-proxy-" ak ".sock"))))

# =============================================================================
# 1. `vmshell` — RAW-TTY `AF_UNIX` GUEST CONSOLE (ZERO `socat`)
# =============================================================================

(defn- handle-vmshell
  [rt args]
  (var raw-id "")
  (var nth "")
  (var as-admin false)
  (var do-resize false)
  (var auto-start false)
  (var i 0)
  (while (< i (length args))
    (def a (get args i))
    (cond
      (or (= a "-a") (= a "--admin")) (set as-admin true)
      (or (= a "-r") (= a "--resize")) (set do-resize true)
      (or (= a "-s") (= a "--auto-start") (= a "--start")) (set auto-start true)
      (or (= a "-n") (= a "--nth"))
      (do
        (++ i)
        (set nth (or (get args i) "")))
      (or (= a "-h") (= a "--help"))
      (do
        (print "Usage: vmshell [" (get rt :vmRangeLabel "vm") "] [-a|--admin] [-r|--resize] [-s|--auto-start] [--nth <1..N>]")
        (os/exit 0))
      (= raw-id "") (set raw-id a))
    (++ i))

  (def id (resolve-vm-id rt raw-id nth))
  (def [_ vm] (read-trusted-root-jdn (string "/etc/kikko/vms/" id ".jdn")))
  (def role (get vm :role "sandbox"))
  (def sock (if as-admin
              (string "/run/ai-vm-" id "/admin-console.sock")
              (string "/run/ai-vm-" id "/console.sock")))
  (def target-user (if as-admin (get rt :adminUser "admin") (get rt :devUser "dev")))

  (when (and (not (socket-exists? sock)) auto-start)
    (print "Starting VM " id " [" role "]...")
    (def sys-cli (get-in rt [:bins :kikkoSysCli] "ai-vm-ctl"))
    (def sr (run-interactive [sys-cli "--multicall=ai-vm-ctl" "start" id]))
    (when (not= sr 0) (os/exit sr))
    (when-let [wp (sys-fn :wait-path)]
      (wp sock :socket 15000)))

  (when (not (socket-exists? sock))
    (eprint "Error: VM " id " [" role "] is not running (" sock " missing). Run: vmshell " id " --auto-start  or  ai-vm-ctl start " id)
    (os/exit 1))

  (def sz (when-let [tf (sys-fn :tty-size)] (tf)))
  (def rows (if sz (get sz 0) 40))
  (def cols (if sz (get sz 1) 120))
  (def init-bytes
    (when do-resize
      (string/format "stty rows %d cols %d; export TERM=xterm-256color\n" rows cols)))
  (print "Attached to VM " id " [" role "] as " target-user " (" cols "x" rows
         ") -- Workspace: " (get rt :devWorkspacesDir "/home/dev/workspaces") "/" id " (Ctrl+] to detach)")
  (def attach (sys-fn :unix-tty-attach))
  (os/exit (attach sock init-bytes 0x1d)))

# =============================================================================
# 2. `vmgui` — HOST WAYLAND `waypipe --vsock` + SIDECAR SUPERVISOR
# =============================================================================

(defn- handle-vmgui
  [rt args]
  (when (and (> (length args) 0) (or (= (get args 0) "-h") (= (get args 0) "--help")))
    (print "Usage: vmgui [" (get rt :vmRangeLabel "vm") "]")
    (print "Starts the Host Hyprland waypipe vsock listener (and mediated audio/FIDO2 sidecars if enabled) for a Guest VM.")
    (break 0))

  (def id (resolve-vm-id rt (or (get args 0) "") ""))
  (def [_ vm] (read-trusted-root-jdn (string "/etc/kikko/vms/" id ".jdn")))
  (def bins (get rt :bins {}))
  (def role (get vm :role "sandbox"))
  (def guest-cid (get vm :guestCid))
  (def vsock-port (get vm :vsockPort))
  (def clip-mode (get vm :clipboardMode "shared"))
  (def xdg (or (os/getenv "XDG_RUNTIME_DIR") ""))
  (def wl-disp (or (os/getenv "WAYLAND_DISPLAY") ""))
  (def sd (sys-fn :spawn-detached))
  (def sup (sys-fn :supervise))
  (def wp-wait (sys-fn :wait-path))

  (def sidecar-pids @[])
  (def gate-bin (get bins :kikkoVsockGate))
  (def fido-bin (get bins :kikkoFido2Broker))

  (when (and (get vm :audioEnable false) (not= xdg "") (get vm :audioPort))
    (def pt (resolve-pulse-target "vmgui" id (get vm :audioMic false) xdg))
    (when (and pt (not (sidecar-alive? id "audio")))
      (def ap (string (get vm :audioPort)))
      (def cid-s (string guest-cid))
      (when-let [pid (sd gate-bin [gate-bin "--listen" ap cid-s "--unix" pt] {:setsid false :null-stdio true})]
        (array/push sidecar-pids pid))))

  (when (and (get vm :fido2Enable false) (get vm :fido2Port))
    (when (not (sidecar-alive? id "fido2"))
      (def fp (string (get vm :fido2Port)))
      (def cid-s (string guest-cid))
      (def fenv {"KIKKO_VM_LABEL" id
                 "KIKKO_EXPECTED_CID" cid-s
                 "KIKKO_FIDO2_CONFIRM" (if (get vm :fido2Confirm true) "1" "0")
                 "KIKKO_FUZZEL_BIN" (get bins :fuzzel "fuzzel")
                 "KIKKO_NOTIFY_BIN" (get bins :notifySend "notify-send")})
      (when-let [pid (sd gate-bin [gate-bin "--listen" fp cid-s "--exec" fido-bin]
                         {:setsid false :null-stdio true :env fenv})]
        (array/push sidecar-pids pid))))

  (def waypipe-bin (get bins :waypipe))
  (def wp-argv @[waypipe-bin "--vsock" "-s" (string vsock-port) "--title-prefix" (string "[" id "] ")])
  (var wp-env nil)
  (var clip-proxy-sock nil)

  (if (= clip-mode "explicit")
    (do
      (def upstream (string xdg "/" wl-disp))
      (when (or (= xdg "") (= wl-disp "") (not (socket-exists? upstream)))
        (eprint "vmgui: gui.clipboard=explicit requires an active Host Wayland display socket.")
        (os/exit 1))
      (def pname (string ".kikko-clip-proxy-" id "-" (os/getpid) ".sock"))
      (set clip-proxy-sock (string xdg "/" pname))
      (def relay-bin (get bins :kikkoWaylandRelay))
      (def rpid (sd relay-bin
                    [relay-bin "--mode" "0600"
                     "--secctx" (string "kikko:kikko." id ":" id)
                     "--no-clipboard" clip-proxy-sock upstream]
                    {:setsid false :null-stdio true}))
      (when rpid (array/push sidecar-pids rpid))
      (when (or (nil? rpid) (not (and wp-wait (wp-wait clip-proxy-sock :socket 3000))))
        (when-let [kp (sys-fn :kill-pid)]
          (each p sidecar-pids (kp p 15)))
        (rm-quiet! clip-proxy-sock)
        (eprint "vmgui: failed to initialize clipboard-stripping Wayland security-context proxy (" clip-proxy-sock ").")
        (os/exit 1))
      (set wp-env {"WAYLAND_DISPLAY" pname}))
    (array/concat wp-argv ["--secctx" (string "kikko." id)]))

  (array/push wp-argv "client")
  (print "Listening for Wayland GUI windows from Guest VM " id " [" role "] on vsock port "
         vsock-port " (clipboard=" clip-mode ", Ctrl+C to stop)...")
  (print "Inside 'vmshell " id "', launch apps with: gui-run <cmd>  or  wine-gui <app.exe>")
  (def rc (sup waypipe-bin wp-argv sidecar-pids wp-env))
  (when clip-proxy-sock (rm-quiet! clip-proxy-sock))
  (os/exit rc))

# =============================================================================
# 3. `kikko-app` — COMPARTMENTALIZED DESKTOP GUI APP VM ORCHESTRATOR
# =============================================================================

(defn- run-priv-systemctl!
  [rt sc-args]
  (def priv (get rt :privCmd "sudo"))
  (def sc (get-in rt [:bins :systemctl] "systemctl"))
  (def foot-bin (get-in rt [:bins :foot] "foot"))
  (def argv (array/concat @[priv sc] sc-args))
  (if (or (os/isatty stdin) (= (or (os/getenv "WAYLAND_DISPLAY") "") ""))
    (run-interactive argv)
    (run-interactive (array/concat @[foot-bin "-a" "kikko-auth"
                                     "-T" (string "Authenticate: systemctl " (string/join sc-args " "))
                                     "-e"] argv))))

(defn- open-app-clip-fd
  [vm]
  (def clip-port (or (get vm :clipPort) 8200))
  (def hv (get vm :hypervisor "qemu-kvm"))
  (if (= hv "cloud-hypervisor")
    (let [ch-sock (string "/run/kikko-app-" (get vm :appKey) "/vsock.sock")
          ch-conn (sys-fn :ch-vsock-connect)]
      (when (and (socket-exists? ch-sock) ch-conn)
        (ch-conn ch-sock clip-port 2000)))
    (when-let [vc (sys-fn :vsock-connect)]
      (vc (get vm :guestCid) clip-port 2000))))

(defn- probe-app-guest-ready?
  [vm]
  (def fd (open-app-clip-fd vm))
  (when (nil? fd) (break false))
  (def w-all (sys-fn :fd-write-all))
  (def rline (sys-fn :fd-read-line))
  (def fclose (sys-fn :fd-close))
  (var ok false)
  (defer (fclose fd)
    (when (w-all fd "PING\n" true)
      (when-let [ack (rline fd 128 1500)]
        (set ok (string/has-prefix? "PONG" ack)))))
  ok)

(defn- send-app-guest-launch!
  [vm extra-args]
  (def fd (open-app-clip-fd vm))
  (when (nil? fd) (break false))
  (def w-all (sys-fn :fd-write-all))
  (def rline (sys-fn :fd-read-line))
  (def fclose (sys-fn :fd-close))
  (var ok false)
  (defer (fclose fd)
    (when (w-all fd (encode-launch-frame extra-args) true)
      (when-let [ack (rline fd 128 3000)]
        (set ok (string/has-prefix? "OK" ack)))))
  ok)

(defn- ensure-crosvm-wayland-relay!
  [rt ak &opt old-dev old-ino]
  (def jdn-path (string "/etc/kikko/app-vms/" ak ".jdn"))
  (when (not (regular-file? jdn-path)) (break true))
  (def [_ vm] (read-trusted-root-jdn jdn-path))
  (when (not= (get vm :guiAccel "waypipe") "crosvm-gpu") (break true))
  (def xdg (or (os/getenv "XDG_RUNTIME_DIR") ""))
  (def wl-disp (or (os/getenv "WAYLAND_DISPLAY") ""))
  (when (or (= xdg "") (= wl-disp "")) (break true))
  (def src-sock (string xdg "/" wl-disp))
  (when (not (socket-exists? src-sock)) (break true))

  (def relay-sock (string "/run/kikko-app-" ak "/host-wayland.sock"))
  (def need-spawn?
    (or (not (nil? old-dev))
        (not (sidecar-alive? ak "wayland-relay" relay-sock))))
  (when (not need-spawn?) (break true))

  (sidecar-stop! ak "wayland-relay")
  (def relay-bin (get-in rt [:bins :kikkoWaylandRelay]))
  (def rargv @[relay-bin "--secctx" (string "kikko:kikko." ak ":" ak)])
  (when (= (get vm :clipboardMode "shared") "explicit")
    (array/push rargv "--no-clipboard"))
  (array/concat rargv [relay-sock src-sock])
  (def sd (sys-fn :spawn-detached))
  (def pid (sd relay-bin rargv
               {:setsid true
                :null-stdio true
                :umask 8r007
                :wait-dir (string "/run/kikko-app-" ak)
                :wait-old-dev old-dev
                :wait-old-ino old-ino
                :wait-timeout-ms 60000}))
  (when pid
    (sidecar-write! ak "wayland-relay" pid "kikko-wayland-relay" relay-sock))
  true)

(defn- ensure-app-audio-sidecar!
  [rt vm]
  (def ak (get vm :appKey))
  (def xdg (or (os/getenv "XDG_RUNTIME_DIR") ""))
  (when (or (not (get vm :audioEnable false)) (= xdg "") (nil? (get vm :audioPort)))
    (break true))
  (def pt (resolve-pulse-target "kikko-app" ak (get vm :audioMic false) xdg))
  (when (nil? pt) (break false))
  (def sd (sys-fn :spawn-detached))
  (def aport (string (get vm :audioPort)))
  (def hv (get vm :hypervisor "qemu-kvm"))
  (if (= hv "cloud-hypervisor")
    (let [ch-sock (string "/run/kikko-app-" ak "/vsock.sock_" aport)]
      (when (and (dir-exists? (string "/run/kikko-app-" ak))
                 (not (sidecar-alive? ak "audio" ch-sock)))
        (sidecar-stop! ak "audio")
        (rm-quiet! ch-sock)
        (def vm-cli (get-in rt [:bins :kikkoVmCli]))
        (def bargv @[vm-cli "--mode=unix-bridge" "--listen" ch-sock "--mode" "0660"])
        (when (and (get rt :isolateVmUids false) (number? (get vm :vmUid)))
          (array/concat bargv ["--peer-uid" (string (get vm :vmUid))]))
        (array/concat bargv ["--unix" pt])
        (when-let [pid (sd vm-cli bargv {:setsid true :null-stdio true :umask 8r007})]
          (sidecar-write! ak "audio" pid "kikko-vm-cli" ch-sock))))
    (when (not (sidecar-alive? ak "audio"))
      (sidecar-stop! ak "audio")
      (def gate-bin (get-in rt [:bins :kikkoVsockGate]))
      (when-let [pid (sd gate-bin
                         [gate-bin "--listen" aport (string (get vm :guestCid)) "--unix" pt]
                         {:setsid true :null-stdio true})]
        (sidecar-write! ak "audio" pid "kikko-vsock-gate"))))
  true)

(defn- ensure-app-fido2-sidecar!
  [rt vm]
  (def ak (get vm :appKey))
  (when (or (not (get vm :fido2Enable false)) (nil? (get vm :fido2Port)))
    (break true))
  (def sd (sys-fn :spawn-detached))
  (def fport (string (get vm :fido2Port)))
  (def hv (get vm :hypervisor "qemu-kvm"))
  (def fido-bin (get-in rt [:bins :kikkoFido2Broker]))
  (def fenv-base {"KIKKO_VM_LABEL" ak
                  "KIKKO_FIDO2_CONFIRM" (if (get vm :fido2Confirm true) "1" "0")
                  "KIKKO_FUZZEL_BIN" (get-in rt [:bins :fuzzel] "fuzzel")
                  "KIKKO_NOTIFY_BIN" (get-in rt [:bins :notifySend] "notify-send")})
  (if (= hv "cloud-hypervisor")
    (let [ch-sock (string "/run/kikko-app-" ak "/vsock.sock_" fport)]
      (when (and (dir-exists? (string "/run/kikko-app-" ak))
                 (not (sidecar-alive? ak "fido2" ch-sock)))
        (sidecar-stop! ak "fido2")
        (rm-quiet! ch-sock)
        (def vm-cli (get-in rt [:bins :kikkoVmCli]))
        # Omit KIKKO_EXPECTED_CID on AF_UNIX Cloud Hypervisor bridge (isolated via per-VM 2770 dir + SO_PEERCRED)
        (def bargv @[vm-cli "--mode=unix-bridge" "--listen" ch-sock "--mode" "0660"])
        (when (and (get rt :isolateVmUids false) (number? (get vm :vmUid)))
          (array/concat bargv ["--peer-uid" (string (get vm :vmUid))]))
        (array/concat bargv ["--exec" fido-bin])
        (when-let [pid (sd vm-cli bargv {:setsid true :null-stdio true :umask 8r007 :env fenv-base})]
          (sidecar-write! ak "fido2" pid "kikko-vm-cli" ch-sock))))
    (when (not (sidecar-alive? ak "fido2"))
      (sidecar-stop! ak "fido2")
      (def gate-bin (get-in rt [:bins :kikkoVsockGate]))
      (def fenv-vsock (merge fenv-base {"KIKKO_EXPECTED_CID" (string (get vm :guestCid))}))
      (when-let [pid (sd gate-bin
                         [gate-bin "--listen" fport (string (get vm :guestCid)) "--exec" fido-bin]
                         {:setsid true :null-stdio true :env fenv-vsock})]
        (sidecar-write! ak "fido2" pid "kikko-vsock-gate"))))
  true)

(defn- print-kikko-app-help
  []
  (print ```
Usage:
  kikko-app <app-name> [args...]     Launch GUI app inside its App VM over AF_VSOCK Wayland
  kikko-app list                     List App VMs and live systemd state (ACTIVE / ACTIVE* / inactive)
  kikko-app status <app-name>        Show systemd status for `kikko-app-vm@<name>.service`
  kikko-app shell <app-name>         Attach to interactive console of a running App VM (`Ctrl-]` to detach)
  kikko-app stop <app-name>          Stop a running App VM (`kikko-app-vm@<name>.service`)
  kikko-app restart <app-name>       Restart an App VM to apply an updated VM config
  kikko-app restart-updated          Restart only running App VMs with pending VM updates
  kikko-app checkpoint <app> [label] Create live or cold zero-copy bcachefs subvolume checkpoint
  kikko-app checkpoints [<app>]      List App VM subvolume checkpoints in /var/lib/ai-vms/.checkpoints
  kikko-app rollback <app> <label>   Restore a stopped App VM state volume from a saved checkpoint
  kikko-app checkpoint-rm <app> <l>  Destroy an App VM bcachefs subvolume checkpoint
```))

(defn- handle-kikko-app
  [rt args]
  (def action (or (get args 0) "list"))
  (def alias-map (get rt :appAliasMap {}))
  (def app-keys (get rt :appKeys []))
  (def sys-cli (get-in rt [:bins :kikkoSysCli] "kikko-ctl"))

  (defn resolve-ak-or-exit [raw]
    (def ak (resolve-app-key-pure alias-map raw))
    (when (nil? ak)
      (eprint "Error: Unknown App VM '" raw "'. Run 'kikko-app list' to see configured App VMs.")
      (os/exit 1))
    ak)

  (case action
    "--help" (do (print-kikko-app-help) (break 0))
    "-h"     (do (print-kikko-app-help) (break 0))

    "list"
    (do
      (printf "%-16s %-10s %-14s %-18s %s\n" "APP_VM" "STATE" "BINARY" "HYPERVISOR" "DESCRIPTION")
      (printf "%-16s %-10s %-14s %-18s %s\n" "------" "-----" "------" "----------" "-----------")
      (def units (map |(string "kikko-app-vm@" $ ".service") app-keys))
      (def states (batch-unit-states rt units))
      (var has-pending false)
      (each ak app-keys
        (def jdn-p (string "/etc/kikko/app-vms/" ak ".jdn"))
        (def [_ vm] (read-trusted-root-jdn jdn-p))
        (def u (string "kikko-app-vm@" ak ".service"))
        (def st
          (if (= (get states u) "active")
            (if (jdn-pending-update? jdn-p (string "/run/kikko-app-" ak "/booted.jdn"))
              (do (set has-pending true) "ACTIVE*")
              "ACTIVE")
            "inactive"))
        (printf "%-16s %-10s %-14s %-18s %s\n"
                (get vm :shortAlias ak) st (get vm :appCommand ak)
                (get vm :hypervisor "qemu-kvm") (get vm :description "")))
      (when has-pending
        (print "")
        (print "  * ACTIVE* = running older generation; run 'kikko-app restart <app>' or 'kikko-app restart-updated' when ready."))
      (break 0))
    "--list" (break (handle-kikko-app rt @["list"]))
    "-l"     (break (handle-kikko-app rt @["list"]))

    "checkpoint"
    (do
      (def target (or (get args 1) ""))
      (def label (or (get args 2) "activated"))
      (when (= target "")
        (eprint "Usage: kikko-app checkpoint <app-name> [label]")
        (os/exit 2))
      (def ak (resolve-ak-or-exit target))
      (def short (if (string/has-prefix? "app-" ak) (string/slice ak 4) ak))
      (os/exit (run-interactive [sys-cli "--multicall=kikko-ctl" "app" "checkpoint" short label])))
    "--checkpoint" (break (handle-kikko-app rt (array/concat @["checkpoint"] (array/slice args 1))))

    "rollback"
    (do
      (def target (or (get args 1) ""))
      (def label (or (get args 2) ""))
      (when (or (= target "") (= label ""))
        (eprint "Usage: kikko-app rollback <app-name> <label>")
        (os/exit 2))
      (def ak (resolve-ak-or-exit target))
      (def short (if (string/has-prefix? "app-" ak) (string/slice ak 4) ak))
      (os/exit (run-interactive [sys-cli "--multicall=kikko-ctl" "app" "rollback" short label])))
    "--rollback" (break (handle-kikko-app rt (array/concat @["rollback"] (array/slice args 1))))

    "checkpoint-rm"
    (do
      (def target (or (get args 1) ""))
      (def label (or (get args 2) ""))
      (when (or (= target "") (= label ""))
        (eprint "Usage: kikko-app checkpoint-rm <app-name> <label>")
        (os/exit 2))
      (def ak (resolve-ak-or-exit target))
      (def short (if (string/has-prefix? "app-" ak) (string/slice ak 4) ak))
      (os/exit (run-interactive [sys-cli "--multicall=kikko-ctl" "app" "checkpoint-rm" short label])))
    "--checkpoint-rm" (break (handle-kikko-app rt (array/concat @["checkpoint-rm"] (array/slice args 1))))

    "checkpoints"
    (do
      (def target (or (get args 1) ""))
      (if (= target "")
        (os/exit (run-interactive [sys-cli "--multicall=kikko-ctl" "app" "checkpoints"]))
        (let [ak (resolve-ak-or-exit target)
              short (if (string/has-prefix? "app-" ak) (string/slice ak 4) ak)]
          (os/exit (run-interactive [sys-cli "--multicall=kikko-ctl" "app" "checkpoints" short])))))
    "--checkpoints" (break (handle-kikko-app rt (array/concat @["checkpoints"] (array/slice args 1))))

    "status"
    (do
      (def target (or (get args 1) ""))
      (when (= target "") (break (handle-kikko-app rt @["list"])))
      (def ak (resolve-ak-or-exit target))
      (def sc (get-in rt [:bins :systemctl] "systemctl"))
      (os/exit (run-interactive [sc "status" "--no-pager" (string "kikko-app-vm@" ak ".service")])))
    "--status" (break (handle-kikko-app rt (array/concat @["status"] (array/slice args 1))))

    "shell"
    (do
      (def target (or (get args 1) ""))
      (when (= target "")
        (eprint "Usage: kikko-app shell <app-name>")
        (os/exit 1))
      (def ak (resolve-ak-or-exit target))
      (def sock (string "/run/kikko-app-" ak "/console.sock"))
      (when (not (socket-exists? sock))
        (eprint "Error: App VM '" ak "' is not running (" sock " missing).")
        (os/exit 1))
      (print "Attached to " ak " console (press Ctrl-] to detach)...")
      (def attach (sys-fn :unix-tty-attach))
      (os/exit (attach sock nil 0x1d)))
    "--shell" (break (handle-kikko-app rt (array/concat @["shell"] (array/slice args 1))))

    "stop"
    (do
      (def target (or (get args 1) ""))
      (when (= target "") (eprint "Usage: kikko-app stop <app-name>") (os/exit 1))
      (def ak (resolve-ak-or-exit target))
      (cleanup-app-sidecars! ak)
      (os/exit (run-priv-systemctl! rt @["stop" (string "kikko-app-vm@" ak ".service")])))
    "--stop" (break (handle-kikko-app rt (array/concat @["stop"] (array/slice args 1))))

    "restart"
    (do
      (def target (or (get args 1) ""))
      (when (= target "") (eprint "Usage: kikko-app restart <app-name>") (os/exit 1))
      (def ak (resolve-ak-or-exit target))
      (cleanup-app-sidecars! ak)
      (def old-st (file-stat (string "/run/kikko-app-" ak) true))
      (ensure-crosvm-wayland-relay! rt ak (when old-st (get old-st :dev)) (when old-st (get old-st :ino)))
      (os/exit (run-priv-systemctl! rt @["restart" (string "kikko-app-vm@" ak ".service")])))
    "--restart" (break (handle-kikko-app rt (array/concat @["restart"] (array/slice args 1))))

    "restart-updated"
    (do
      (def units (map |(string "kikko-app-vm@" $ ".service") app-keys))
      (def states (batch-unit-states rt units))
      (def updated-units @[])
      (def updated-keys @[])
      (each ak app-keys
        (def u (string "kikko-app-vm@" ak ".service"))
        (when (and (= (get states u) "active")
                   (jdn-pending-update? (string "/etc/kikko/app-vms/" ak ".jdn")
                                        (string "/run/kikko-app-" ak "/booted.jdn")))
          (array/push updated-units u)
          (array/push updated-keys ak)))
      (if (= (length updated-units) 0)
        (print "All active App VMs are already running their latest configuration.")
        (do
          (print "Restarting updated App VMs: " (string/join updated-units " "))
          (each uk updated-keys
            (cleanup-app-sidecars! uk)
            (def old-st (file-stat (string "/run/kikko-app-" uk) true))
            (ensure-crosvm-wayland-relay! rt uk (when old-st (get old-st :dev)) (when old-st (get old-st :ino))))
          (os/exit (run-priv-systemctl! rt (array/concat @["restart"] updated-units)))))
      (break 0))
    "reload-updated" (break (handle-kikko-app rt @["restart-updated"])))

  # Launch App VM `<app-name> [args...]`
  (def ak (resolve-ak-or-exit action))
  (def extra-args (array/slice args 1))
  (def [_ vm] (read-trusted-root-jdn (string "/etc/kikko/app-vms/" ak ".jdn")))
  (def console-sock (string "/run/kikko-app-" ak "/console.sock"))
  (def unit (string "kikko-app-vm@" ak ".service"))
  (def wp-wait (sys-fn :wait-path))

  (ensure-crosvm-wayland-relay! rt ak)

  (when (not (unit-active? rt unit))
    (def rc (run-priv-systemctl! rt @["start" unit]))
    (when (not= rc 0) (os/exit rc))
    (when wp-wait (wp-wait console-sock :socket 15000)))

  (ensure-app-audio-sidecar! rt vm)
  (ensure-app-fido2-sidecar! rt vm)

  (when (not (socket-exists? console-sock))
    (eprint "Error: App VM '" ak "' console socket (" console-sock ") is not ready.")
    (os/exit 1))

  (when (not (probe-app-guest-ready? vm))
    (for _ 0 80
      (when (probe-app-guest-ready? vm) (break))
      (os/sleep 0.25)))

  (when (not= (get vm :guiAccel "waypipe") "crosvm-gpu")
    (def xdg (or (os/getenv "XDG_RUNTIME_DIR") ""))
    (def wl-disp (or (os/getenv "WAYLAND_DISPLAY") ""))
    (def sd (sys-fn :spawn-detached))
    (def waypipe-bin (get-in rt [:bins :waypipe]))
    (def wp-extra @["--title-prefix" (string "[" ak "] ")])
    (var wp-wl-display wl-disp)

    (if (= (get vm :clipboardMode "shared") "explicit")
      (do
        (def upstream (string xdg "/" wl-disp))
        (when (or (= xdg "") (= wl-disp "") (not (socket-exists? upstream)))
          (eprint "kikko-app: gui.clipboard=explicit requires an active Host Wayland display socket.")
          (os/exit 1))
        (def cname (string ".kikko-clip-proxy-" ak ".sock"))
        (def csock (string xdg "/" cname))
        (when (not (sidecar-alive? ak "clip-proxy" csock))
          (sidecar-stop! ak "clip-proxy")
          (rm-quiet! csock)
          (def relay-bin (get-in rt [:bins :kikkoWaylandRelay]))
          (def pid (sd relay-bin
                       [relay-bin "--mode" "0600"
                        "--secctx" (string "kikko:kikko." ak ":" ak)
                        "--no-clipboard" csock upstream]
                       {:setsid true :null-stdio true}))
          (when pid (sidecar-write! ak "clip-proxy" pid "kikko-wayland-relay" csock))
          (when (or (nil? pid) (not (and wp-wait (wp-wait csock :socket 3000))))
            (eprint "kikko-app: failed to initialize clipboard-stripping Wayland security-context proxy (" csock ").")
            (os/exit 1)))
        (set wp-wl-display cname))
      (array/concat wp-extra ["--secctx" (string "kikko." ak)]))

    (def hv (get vm :hypervisor "qemu-kvm"))
    (def wport (string (get vm :vsockPort)))
    (if (= hv "cloud-hypervisor")
      (let [ch-wsock (string "/run/kikko-app-" ak "/vsock.sock_" wport)]
        (when (not (sidecar-alive? ak "waypipe" ch-wsock))
          (sidecar-stop! ak "waypipe")
          (rm-quiet! ch-wsock)
          (def wa (array/concat @[waypipe-bin "-s" ch-wsock] wp-extra @["client"]))
          (when-let [pid (sd waypipe-bin wa {:setsid true :null-stdio true :umask 8r007
                                             :env {"WAYLAND_DISPLAY" wp-wl-display}})]
            (sidecar-write! ak "waypipe" pid "waypipe" ch-wsock))
          (when wp-wait (wp-wait ch-wsock :socket 2000))))
      (when (not (sidecar-alive? ak "waypipe"))
        (sidecar-stop! ak "waypipe")
        (def wa (array/concat @[waypipe-bin "--vsock" "-s" wport] wp-extra @["client"]))
        (when-let [pid (sd waypipe-bin wa {:setsid true :null-stdio true
                                           :env {"WAYLAND_DISPLAY" wp-wl-display}})]
          (sidecar-write! ak "waypipe" pid "waypipe"))
        (os/sleep 0.15))))

  (when (not (send-app-guest-launch! vm extra-args))
    (eprint "Error: Failed to dispatch LAUNCH request to App VM '" ak "' over AF_VSOCK.")
    (os/exit 1))
  0)

# =============================================================================
# 4. `vmfind` (`vmf`) — FUZZY VM FINDER & ACTION LAUNCHER
# =============================================================================

(defn- git-branch-of
  [git-bin dir]
  (def r (run-capture [git-bin "-C" dir "rev-parse" "--abbrev-ref" "HEAD"]))
  (if (= (get r :exit-code) 0)
    (let [b (string/trim (get r :stdout ""))]
      (if (= b "") "detached" b))
    "detached"))

(defn- vmfind-preview
  [rt id]
  (def jdn-p (string "/etc/kikko/vms/" id ".jdn"))
  (when (not (regular-file? jdn-p))
    (print "Unknown VM ID: " id)
    (break 0))
  (def [_ vm] (read-trusted-root-jdn jdn-p))
  (def state
    (if (unit-active? rt (string "ai-vm@" id ".service"))
      (if (jdn-pending-update? jdn-p (string "/run/ai-vm-" id "/booted.jdn"))
        "ACTIVE* (running — restart pending to apply updated VM config)"
        "ACTIVE (running)")
      "inactive (stopped)"))
  (def work-dir (string (get rt :devWorkspacesDir "/home/dev/workspaces") "/" id))
  (def git-bin (get-in rt [:bins :git] "git"))
  (print "========================================================================")
  (printf " VM %s [%s] — %s\n" id (get vm :role "sandbox") (get vm :description ""))
  (print "========================================================================")
  (printf " State      : %s\n" state)
  (printf " ProfileKey : %s\n" (get vm :profileKey ""))
  (printf " Kernel     : %s\n" (get vm :kernelTag "hardened-lts"))
  (printf " Network    : %s (Ports: %s)\n" (get vm :netMode "slirp") (get vm :portsStr "none"))
  (printf " Resources  : CPU <= %d%% | RAM <= %d%% | Disk %d GiB | Swap %d GiB | Quota %d GiB\n"
          (get vm :maxCpuPercent 50) (get vm :maxRamPercent 50)
          (get vm :diskSizeGiB 32) (get vm :swapFileGiB 4) (get vm :workspaceQuotaGiB 64))
  (printf " GUI / Wine : %s\n" (get vm :guiCaps "none"))
  (printf " Cross      : %s\n" (get vm :crossCaps "disabled"))
  (printf " Languages  : %s\n" (get vm :langsStr ""))
  (printf " LSPs       : %s\n" (get vm :lspsStr "disabled"))
  (printf " Workspace  : %s\n" work-dir)
  (when (dir-exists? work-dir)
    (if (dir-exists? (string work-dir "/.git"))
      (do
        (printf " Git Repo   : %s (branch: %s)\n" id (git-branch-of git-bin work-dir))
        (def sr (run-capture [git-bin "-C" work-dir "status" "-sb"]))
        (var n 0)
        (each ln (string/split "\n" (string/trimr (get sr :stdout "")))
          (when (and (< n 8) (not= ln ""))
            (print "   " ln)
            (++ n))))
      (try
        (each sub (os/dir work-dir)
          (def rdir (string work-dir "/" sub))
          (when (dir-exists? (string rdir "/.git"))
            (printf " Git Repo   : %s (branch: %s)\n" sub (git-branch-of git-bin rdir))))
        ([_] nil))))
  (print "------------------------------------------------------------------------")
  (print " Hotkeys    : [Enter] Action Menu  [Ctrl-A] Summon(admin)  [Ctrl-D] Summon(dev)")
  (print "              [Ctrl-G] GUI(vmgui)  [Ctrl-X] Power Off      [Ctrl-S] Checkpoint")
  0)

(defn- emit-vmfind-rows
  [rt]
  (def vm-ids (get rt :vmIds []))
  (def units (map |(string "ai-vm@" $ ".service") vm-ids))
  (def states (batch-unit-states rt units))
  (def git-bin (get-in rt [:bins :git] "git"))
  (def ws-root (get rt :devWorkspacesDir "/home/dev/workspaces"))
  (def buf @"")
  (each id vm-ids
    (def jdn-p (string "/etc/kikko/vms/" id ".jdn"))
    (when (regular-file? jdn-p)
      (def [_ vm] (read-trusted-root-jdn jdn-p))
      (def u (string "ai-vm@" id ".service"))
      (def st
        (if (= (get states u) "active")
          (if (jdn-pending-update? jdn-p (string "/run/ai-vm-" id "/booted.jdn")) "ACTIVE*" "ACTIVE")
          "inactive"))
      (var git-tag "git:none")
      (def wdir (string ws-root "/" id))
      (cond
        (dir-exists? (string wdir "/.git"))
        (set git-tag (string "git:" id "@" (git-branch-of git-bin wdir)))

        (dir-exists? wdir)
        (try
          (each sub (os/dir wdir)
            (def rdir (string wdir "/" sub))
            (when (dir-exists? (string rdir "/.git"))
              (set git-tag (string "git:" sub "@" (git-branch-of git-bin rdir)))
              (break)))
          ([_] nil)))
      (buffer/format buf
                     "%-16s %-8s %-14s %-38s | %s kernel:%s net:%s ports:%s gui:%s cross:%s lang:%s lsp:%s cpu:%d%% ram:%d%% disk:%dG quota:%dG profile:%s\n"
                     id st (get vm :role "sandbox") (get vm :description "")
                     git-tag (get vm :kernelTag "hardened-lts") (get vm :netMode "slirp")
                     (get vm :portsCsv "none") (get vm :guiCsv "none") (get vm :crossCsv "off")
                     (get vm :langCsv "") (get vm :lspCsv "none")
                     (get vm :maxCpuPercent 50) (get vm :maxRamPercent 50)
                     (get vm :diskSizeGiB 32) (get vm :workspaceQuotaGiB 64)
                     (get vm :profileKey ""))))
  (string buf))

(defn- run-vmfind-action!
  [rt id act gui-mode?]
  (def bins (get rt :bins {}))
  (def foot-bin (get bins :foot "foot"))
  (def vm-cli (get bins :kikkoVmCli))
  (def sys-cli (get bins :kikkoSysCli))
  (def ws-dir (string (get rt :devWorkspacesDir "/home/dev/workspaces") "/" id))
  (def state-img (string (get rt :vmBaseStateDir "/var/lib/ai-vms") "/" id "/root.ext4.img"))
  (def execv-fn (sys-fn :execv))

  (defn exec-or-foot [title argv]
    (if gui-mode?
      (execv-fn foot-bin (array/concat @[foot-bin "-T" title "-e"] argv))
      (execv-fn (get argv 0) argv)))

  (cond
    (or (string/has-prefix? "A" act) (= act "admin") (= act "ctrl-a"))
    (exec-or-foot (string "vm-" id "-admin") [vm-cli "--multicall=vmshell" id "--admin" "--auto-start" "-r"])

    (or (string/has-prefix? "B" act) (= act "dev") (= act "ctrl-d"))
    (exec-or-foot (string "vm-" id "-dev") [vm-cli "--multicall=vmshell" id "--auto-start" "-r"])

    (or (string/has-prefix? "C" act) (= act "gui") (= act "ctrl-g"))
    (exec-or-foot (string "vmgui-" id) [vm-cli "--multicall=vmgui" id])

    (or (string/has-prefix? "D" act) (= act "stop") (= act "ctrl-x"))
    (execv-fn sys-cli [sys-cli "--multicall=ai-vm-ctl" "stop" id])

    (or (string/has-prefix? "E" act) (= act "start"))
    (execv-fn sys-cli [sys-cli "--multicall=ai-vm-ctl" "start" id])

    (or (string/has-prefix? "F" act) (= act "restart") (= act "ctrl-r"))
    (execv-fn sys-cli [sys-cli "--multicall=ai-vm-ctl" "restart" id])

    (or (string/has-prefix? "G" act) (= act "snapshot") (= act "ctrl-s"))
    (do
      (def d (os/date (os/time) true))
      (def ts (string/format "%04d%02d%02d-%02d%02d%02d"
                             (get d :year) (+ 1 (get d :month)) (+ 1 (get d :month-day))
                             (get d :hours) (get d :minutes) (get d :seconds)))
      (print "Creating live QMP-quiesced CoW checkpoint of " id "...")
      (execv-fn sys-cli [sys-cli "--multicall=ai-vm-ctl" "checkpoint" id ts]))

    (or (string/has-prefix? "H" act) (= act "reset"))
    (do
      (print "Stopping VM " id " and wiping ephemeral root disk (" state-img ")...")
      (print "(Workspace " ws-dir " is preserved.)")
      (def unit (string "ai-vm@" id ".service"))
      (def priv-name (get rt :privCmd "sudo"))
      (def priv-abs (let [p (string "/run/wrappers/bin/" priv-name)]
                      (if (file-exists? p) p priv-name)))
      (def sc (get bins :systemctl "systemctl"))
      (def euid (if-let [f (sys-fn :euid)] (f) 1000))
      (def uname (if-let [f (sys-fn :username)] (f) ""))
      (def can-unlink-directly?
        (or (= euid 0)
            (and (not (get rt :isolateVmUids false)) (= uname (get rt :devUser "dev")))))
      (if can-unlink-directly?
        (do
          (when (unit-active? rt unit)
            (def sr (if (= euid 0) (run-interactive [sc "stop" unit]) (run-interactive [priv-abs sc "stop" unit])))
            (when (not= sr 0)
              (eprint "ERROR: Failed to stop " unit "; refusing to unlink live root.ext4.img.")
              (os/exit 1)))
          (when (unit-active? rt unit)
            (eprint "ERROR: " unit " is still active; refusing to unlink live root.ext4.img.")
            (os/exit 1))
          (when (file-exists? state-img)
            (try
              (os/rm state-img)
              ([err]
                (eprint "ERROR: Failed to remove " state-img ": " err)
                (os/exit 1)))))
        (do
          (def bash-bin (get bins :bash "/bin/sh"))
          (def sr (run-interactive
                    [priv-abs bash-bin "-euo" "pipefail" "-c"
                     "\"$1\" stop \"$2\"; ! \"$1\" is-active --quiet \"$2\"; rm -f -- \"$3\""
                     "_" sc unit state-img]))
          (when (not= sr 0) (os/exit sr))))
      (print "VM " id " root disk reset complete."))

    (or (string/has-prefix? "I" act) (= act "quota"))
    (do
      (print "==> Workspace & Quota Status for VM " id " (" ws-dir ")")
      (run-interactive [(get bins :du "du") "-sh" ws-dir])
      (if (= (get rt :filesystem "bcachefs") "zfs")
        (let [zfs-bin (get bins :zfs "zfs")
              zr (run-capture [zfs-bin "list" "-H" "-o" "name" (get rt :devWorkspacesDir "/home/dev/workspaces")])
              ds (let [s (string/trim (get zr :stdout ""))]
                   (if (= s "") (string (get rt :zfsPoolName "rpool") "/home") s))]
          (run-interactive [zfs-bin "projectspace" ds]))
        (let [rq (run-capture [(get bins :repquota "repquota") "-P" (get rt :workspaceQuotaMount "/home")])]
          (each ln (string/split "\n" (get rq :stdout ""))
            (when (or (string/find "Project" ln) (string/find id ln))
              (print ln)))))
      (when (dir-exists? (string ws-dir "/.git"))
        (run-interactive [(get bins :git "git") "-C" ws-dir "status" "-sb"])))

    (or (string/has-prefix? "J" act) (= act "logs"))
    (exec-or-foot (string "vm-" id "-logs") [sys-cli "--multicall=ai-vm-ctl" "logs" id])

    (or (string/has-prefix? "K" act) (= act "workspace"))
    (do
      (os/cd ws-dir)
      (print "Entered Host workspace directory: " ws-dir)
      (def sh (or (os/getenv "SHELL") (get bins :bash "/bin/sh")))
      (execv-fn sh [sh]))))

(defn- handle-vmfind
  [rt argv0 args]
  (when (= (get args 0) "--preview")
    (break (vmfind-preview rt (or (get args 1) (get rt :defaultVmId "")))))

  (var gui-mode false)
  (var action-direct "")
  (def query-parts @[])
  (var i 0)
  (while (< i (length args))
    (def a (get args i))
    (cond
      (or (= a "-g") (= a "--gui")) (set gui-mode true)
      (or (= a "-a") (= a "--action"))
      (do
        (++ i)
        (set action-direct (or (get args i) "")))
      (or (= a "-h") (= a "--help"))
      (do
        (print ```
Usage: vmfind [QUERY...] [-g|--gui] [-a|--action <admin|dev|gui|stop|start|restart|snapshot|reset|quota|logs|workspace>]
Alias: vmf

Fuzzy-searches Kikko Sandbox Guest VMs across name, state, role, git repo/branch,
kernel, network/ports, GUI/Wine, cross targets, languages, LSPs, and profile keys.
```)
        (os/exit 0))
      (array/push query-parts a))
    (++ i))

  (def init-query (string/join query-parts " "))
  (def rows (emit-vmfind-rows rt))
  (def admin-u (get rt :adminUser "admin"))
  (def dev-u (get rt :devUser "dev"))
  (def ws-root (get rt :devWorkspacesDir "/home/dev/workspaces"))
  (def self-preview (string (get-in rt [:bins :kikkoVmCli] argv0) " --multicall=vmfind --preview "))

  (if gui-mode
    (do
      (def fuzzel-bin (get-in rt [:bins :fuzzel] "fuzzel"))
      (def r (run-capture [fuzzel-bin "--dmenu" "--width=110" "--prompt=VMFIND // "
                           (string "--search=" init-query)] rows))
      (def sel (string/trim (get r :stdout "")))
      (when (= sel "") (break 0))
      (def vm-id (first (string/split " " sel)))
      (when (not= action-direct "")
        (break (run-vmfind-action! rt vm-id action-direct true)))
      (def menu
        (string/join
          [(string "A) Summon VM as " admin-u " (vmshell " vm-id " --admin --auto-start)")
           (string "B) Summon VM as " dev-u " (vmshell " vm-id " --auto-start)")
           (string "C) Summon Wayland GUI Listener (vmgui " vm-id ")")
           (string "D) Power Off / Stop VM (ai-vm-ctl stop " vm-id ")")
           (string "E) Start / Boot VM (ai-vm-ctl start " vm-id ")")
           (string "F) Reboot / Restart VM (ai-vm-ctl restart " vm-id ")")
           (string "G) Checkpoint VM State (ai-vm-ctl checkpoint " vm-id ")")
           "H) Reset / Wipe VM Ephemeral Root Disk (preserve workspace)"
           (string "J) Follow Live VM Logs (ai-vm-ctl logs " vm-id ")")]
          "\n"))
      (def ar (run-capture [fuzzel-bin "--dmenu" "--width=75"
                            (string "--prompt=VM " vm-id " ACTION // ")] menu))
      (def act (string/trim (get ar :stdout "")))
      (when (= act "") (break 0))
      (run-vmfind-action! rt vm-id act true))
    (do
      (def fzf-bin (get-in rt [:bins :fzf] "fzf"))
      (def r (run-capture
               [fzf-bin "--ansi"
                (string "--query=" init-query)
                "--header=Match: NAME | ACTIVE/inactive | role | git:<repo>@<branch> | kernel:* | net:* | gui:* | cross:* | lang:* | lsp:*"
                "--prompt=VMFIND // "
                "--expect=ctrl-a,ctrl-d,ctrl-g,ctrl-x,ctrl-r,ctrl-s"
                (string "--preview=" self-preview "{1}")
                "--preview-window=right:52%:wrap"]
               rows))
      (when (not= (get r :exit-code) 0) (break 0))
      (def out-lines (string/split "\n" (get r :stdout "")))
      (def key (string/trim (or (get out-lines 0) "")))
      (def line (string/trim (or (get out-lines 1) "")))
      (when (= line "") (break 0))
      (def vm-id (first (string/split " " line)))
      (when (not= action-direct "")
        (break (run-vmfind-action! rt vm-id action-direct false)))
      (when (not= key "")
        (break (run-vmfind-action! rt vm-id key false)))
      (def menu
        (string/join
          [(string "A) Summon VM as " admin-u "   — Enter VM " vm-id " on hvc1 as " admin-u " (auto-starts if stopped)")
           (string "B) Summon VM as " dev-u "     — Enter VM " vm-id " on hvc0 as " dev-u " (auto-starts if stopped)")
           (string "C) Summon GUI Listener   — Start Host Wayland waypipe listener (vmgui " vm-id ")")
           (string "D) Power Off VM          — Stop ai-vm@" vm-id ".service")
           (string "E) Start / Boot VM       — Start ai-vm@" vm-id ".service in background")
           (string "F) Reboot / Restart VM   — Restart ai-vm@" vm-id ".service")
           "G) Checkpoint VM State   — Create QMP-quiesced VM checkpoint (ai-vm-ctl checkpoint)"
           "H) Reset Root Disk       — Wipe ephemeral root.ext4.img (preserves workspace)"
           "I) Inspect Workspace     — Show workspace disk usage, project quota & git status"
           (string "J) Follow Live VM Logs   — Tail systemd/serial journal (ai-vm-ctl logs " vm-id ")")
           (string "K) Open Host Workspace   — Spawn shell in " ws-root "/" vm-id)]
          "\n"))
      (def ar (run-capture
                [fzf-bin
                 (string "--header=Selected VM " vm-id " — Choose Action:")
                 (string "--prompt=VM " vm-id " ACTION // ")
                 (string "--preview=" self-preview vm-id)
                 "--preview-window=right:52%:wrap"]
                menu))
      (when (not= (get ar :exit-code) 0) (break 0))
      (def act (string/trim (get ar :stdout "")))
      (when (= act "") (break 0))
      (run-vmfind-action! rt vm-id act false))))

# =============================================================================
# 5. SELF-TEST & MAIN DISPATCH
# =============================================================================

(defn self-test
  []
  (def amap {"firefox" "app-firefox" "app-firefox" "app-firefox"})
  (assert (= (resolve-app-key-pure amap "firefox") "app-firefox") "short alias resolve failed")
  (assert (= (resolve-app-key-pure amap "app-firefox") "app-firefox") "full appKey resolve failed")
  (assert (nil? (resolve-app-key-pure amap "unknown")) "unknown app must resolve nil")

  (assert (= (encode-launch-frame ["https://nixos.org" "--new-tab"])
             "LAUNCH\nhttps://nixos.org\0--new-tab\0")
          "LAUNCH NUL-framed payload failed")
  (assert (= (encode-launch-frame []) "LAUNCH\n") "empty LAUNCH frame failed")

  (assert (cmdline-matches-token? ["/nix/store/x/bin/kikko-wayland-relay" "--no-clipboard"] "kikko-wayland-relay")
          "cmdline token match failed")
  (assert (not (cmdline-matches-token? ["/usr/bin/vim" "notes.txt"] "kikko-wayland-relay"))
          "unrelated cmdline must not match")

  # Fail-closed PipeWire playback-only target resolution
  (assert (= (resolve-pulse-target "test" "vm1" false "/run/user/1001" |(= $ "/run/user/1001/pulse/kikko-vm-playback"))
             "/run/user/1001/pulse/kikko-vm-playback")
          "playback-only socket selection failed")
  (assert (nil? (resolve-pulse-target "test" "vm1" false "/run/user/1001" |(= $ "/run/user/1001/pulse/native")))
          "playback-only must refuse fail-open to native mic socket")
  (assert (= (resolve-pulse-target "test" "vm1" true "/run/user/1001" |(= $ "/run/user/1001/pulse/native"))
             "/run/user/1001/pulse/native")
          "mic-enabled native socket selection failed")

  (print "kikko-vm-tools self-test ok")
  0)

(defn main
  [& raw-args]
  (when (= (get raw-args 1) "--self-test")
    (break (self-test)))
  (def argv0 (or (get raw-args 0) "kikko-app"))
  (def generic? (or (string/has-suffix? "kikko-vm-cli" argv0)
                    (string/has-suffix? "kikko-vm-tools.janet" argv0)))
  (var mode
    (cond
      (string/has-suffix? "vmshell" argv0) "vmshell"
      (string/has-suffix? "vmgui" argv0)   "vmgui"
      (or (string/has-suffix? "vmfind" argv0) (string/has-suffix? "vmf" argv0)) "vmfind"
      "kikko-app"))
  (var start-idx 1)
  (when (and generic? (>= (length raw-args) 2) (string/has-prefix? "--mode=" (get raw-args 1)))
    (set mode (string/slice (get raw-args 1) 7))
    (set start-idx 2))
  (def clean (array/slice raw-args start-idx))

  (when (and (= (length clean) 1) (or (= (get clean 0) "-h") (= (get clean 0) "--help")))
    (case mode
      "kikko-app" (do (print-kikko-app-help) (break 0))
      "vmgui"     (do (print "Usage: vmgui [<vm>]") (break 0))
      "vmshell"   (do (print "Usage: vmshell [<vm>] [-a|--admin] [-r|--resize] [-s|--auto-start] [--nth <1..N>]") (break 0))
      "vmfind"    (do (print "Usage: vmfind [QUERY...] [-g|--gui] [-a|--action <act>]") (break 0))))

  (def [_ rt] (read-trusted-root-jdn default-runtime-jdn))
  (case mode
    "vmshell"   (handle-vmshell rt clean)
    "vmgui"     (handle-vmgui rt clean)
    "vmfind"    (handle-vmfind rt argv0 clean)
    "kikko-app" (handle-kikko-app rt clean)
    (do
      (eprint "kikko-vm-tools: unknown mode '" mode "'")
      (os/exit 2))))
